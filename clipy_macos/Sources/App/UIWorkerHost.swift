import AppKit
import Combine
import Darwin
import Foundation

/// Resident-host side of the split-process architecture.
///
/// Spawns `ClipyClone --clipy-ui-child` on demand whenever UI or screen capture
/// is needed, relays commands and live state snapshots over a private 0600 Unix
/// domain socket with non-blocking full-duplex I/O, handles RPC mutations on
/// the authoritative resident managers, and coordinates race-free two-phase
/// idle exit.
final class UIWorkerHost {
    static let shared = UIWorkerHost()

    /// Owns one accepted Unix socket FD and coordinates read/write source
    /// cancellation before closing the descriptor so the kernel cannot reuse
    /// the FD while either DispatchSource is still active.
    private final class SocketConnection {
        let generation: UInt64
        let fd: Int32
        let readSource: DispatchSourceRead
        let writer: UIWorkerSocketWriter
        let frameBuffer = UIWorkerFrameBuffer()
        var authTimeout: DispatchWorkItem?
        private var closing = false
        private var pendingCancels = 0

        init(
            generation: UInt64,
            fd: Int32,
            queue: DispatchQueue,
            onReadable: @escaping () -> Void,
            onWriteFailure: @escaping () -> Void
        ) {
            self.generation = generation
            self.fd = fd
            self.writer = UIWorkerSocketWriter(fd: fd, queue: queue, onFailure: onWriteFailure)
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler(handler: onReadable)
            self.readSource = src
        }

        func start() {
            readSource.resume()
        }

        @discardableResult
        func write(_ message: UIWorkerMessage) -> Bool {
            guard !closing, let frame = UIWorkerIPC.encodeFrame(message) else { return false }
            return writer.enqueue(frame)
        }

        func close() {
            guard !closing else { return }
            closing = true
            authTimeout?.cancel()
            authTimeout = nil
            pendingCancels = 2
            let fdToClose = fd
            let release: () -> Void = { [weak self] in
                guard let self else { return }
                self.pendingCancels -= 1
                if self.pendingCancels == 0 {
                    Darwin.close(fdToClose)
                }
            }
            readSource.setCancelHandler(handler: release)
            readSource.cancel()
            writer.cancel(completion: release)
        }
    }

    private let ioQueue = DispatchQueue(label: "com.clipy.ui-worker-host")
    private var socketDirURL: URL?
    private var socketPath: String?
    private var authToken = UIWorkerIPC.generateToken()
    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?

    private var nextGeneration: UInt64 = 1
    private var pendingConnections: [UInt64: SocketConnection] = [:]
    private var activeConnection: SocketConnection?
    private var handshakeCompleted = false
    private var hostCommandSeq: UInt64 = 0

    private var workerProcess: Process?
    private var workerPID: Int32 = 0
    private var spawnWatchdog: DispatchWorkItem?
    private var workerExiting = false
    private var pendingCommands: [UIWorkerMessage] = []
    private var observersInstalled = false
    private var cancellables: [AnyCancellable] = []

    /// Tracks whether the worker currently has the menu-bar control panel visible.
    private(set) var isControlPanelVisible = false
    /// Tracks whether a live UI worker is connected (keeps pasteboard polling responsive).
    private(set) var hasActiveWorker = false
    var onPanelVisibilityChanged: ((Bool) -> Void)?
    var onWorkerPresenceChanged: ((Bool) -> Void)?
    var onReloadHotKeys: (() -> Bool)?

    private init() {}

    // MARK: - Lifecycle

    func start() {
        guard ClipyProcessRole.isResidentHost else { return }
        installStateObserversIfNeeded()
        ioQueue.async { [weak self] in
            UIWorkerIPC.cleanupStaleSocketDirectories()
            self?.ensureListenerLocked()
        }
    }

    func shutdown() {
        ioQueue.sync {
            closeAllPendingLocked()
            disconnectActiveLocked()
            terminateWorkerProcessLocked(wait: true)
            stopListenerLocked()
            if let dir = socketDirURL {
                try? FileManager.default.removeItem(at: dir)
                socketDirURL = nil
            }
            socketPath = nil
        }
    }

    // MARK: - Commands (Host -> Worker)

    func toggleControlPanel(anchorRect: CGRect, previousAppPID: pid_t?) {
        sendCommandEnsuringWorker(.toggleControlPanel(anchor: RectDTO(anchorRect), previousAppPID: previousAppPID))
    }

    func showControlPanel(anchorRect: CGRect, previousAppPID: pid_t?) {
        sendCommandEnsuringWorker(.showControlPanel(anchor: RectDTO(anchorRect), previousAppPID: previousAppPID))
    }

    func showMainWindow(
        section: String,
        initialQuery: String? = nil,
        settingsPage: String? = nil,
        devicesPage: String? = nil,
        toolsPage: String? = nil
    ) {
        sendCommandEnsuringWorker(.showMainWindow(
            section: section,
            initialQuery: initialQuery,
            settingsPage: settingsPage,
            devicesPage: devicesPage,
            toolsPage: toolsPage
        ))
    }

    func showOnboarding() {
        sendCommandEnsuringWorker(.showOnboarding)
    }

    func startCapture(mode: String, fromMenu: Bool, previousAppPID: pid_t?) {
        sendCommandEnsuringWorker(.startCapture(mode: mode, fromMenu: fromMenu, previousAppPID: previousAppPID))
    }

    func showFolderMenu(folderId: UUID, mouseLocation: NSPoint) {
        sendCommandEnsuringWorker(.showFolderMenu(
            folderId: folderId.uuidString,
            mouseX: mouseLocation.x,
            mouseY: mouseLocation.y
        ))
    }

    // MARK: - State Push (Host -> Worker, only when handshake completed)

    func pushIfConnected(_ kind: UIWorkerMessageKind) {
        ioQueue.async { [weak self] in
            guard let self, self.handshakeCompleted, !self.workerExiting,
                  let conn = self.activeConnection else { return }
            if !conn.write(UIWorkerMessage(kind: kind)) {
                self.handleWriteFailureLocked(generation: conn.generation)
            }
        }
    }

    func pushSyncState() {
        ioQueue.async { [weak self] in
            guard let self, self.handshakeCompleted, !self.workerExiting,
                  self.activeConnection != nil else { return }
            DispatchQueue.main.async {
                let snapshot = Self.captureSyncSnapshot()
                self.pushIfConnected(.syncState(snapshot))
            }
        }
    }

    func pushKeepAwakeState() {
        ioQueue.async { [weak self] in
            guard let self, self.handshakeCompleted, !self.workerExiting,
                  self.activeConnection != nil else { return }
            DispatchQueue.main.async {
                let snapshot = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.pushIfConnected(.keepAwakeState(snapshot))
            }
        }
    }

    private static func captureSyncSnapshot() -> SyncStateSnapshot {
        let peers = SyncManager.shared.availablePeers.map(PeerDTO.init)
        let relay = RelayStateDTO.capture(SyncRelayConnectionState.shared)
        return SyncStateSnapshot(peers: peers, relay: relay)
    }

    // MARK: - State Observers

    private func installStateObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        center.addObserver(forName: .clipboardHistoryDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.pushIfConnected(.historyChanged)
        }
        center.addObserver(forName: .historyEncryptionDidFinish, object: nil, queue: .main) { [weak self] _ in
            self?.pushIfConnected(.historyEncryptionFinished)
        }
        center.addObserver(forName: .phoneNotificationsDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.pushIfConnected(.notificationsChanged(count: NotificationManager.shared.notificationCount))
        }
        center.addObserver(forName: .syncAvailableDevicesDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.pushSyncState()
        }
        center.addObserver(forName: .lastSentDeviceDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.pushIfConnected(.lastSentDeviceChanged)
        }
        center.addObserver(forName: .passwordOptionsDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.pushIfConnected(.passwordOptionsChanged)
        }

        let relay = SyncRelayConnectionState.shared
        relay.$status.dropFirst().sink { [weak self] _ in self?.pushSyncState() }.store(in: &cancellables)
        relay.$onlineDevices.dropFirst().sink { [weak self] _ in self?.pushSyncState() }.store(in: &cancellables)
        relay.$peerNames.dropFirst().sink { [weak self] _ in self?.pushSyncState() }.store(in: &cancellables)

        let ka = KeepAwakeManager.shared
        ka.$session.dropFirst().sink { [weak self] _ in self?.pushKeepAwakeState() }.store(in: &cancellables)
        ka.$settings.dropFirst().sink { [weak self] _ in self?.pushKeepAwakeState() }.store(in: &cancellables)
        ka.$isActive.dropFirst().sink { [weak self] _ in self?.pushKeepAwakeState() }.store(in: &cancellables)
        ka.$isPausedOnBattery.dropFirst().sink { [weak self] _ in self?.pushKeepAwakeState() }.store(in: &cancellables)
    }

    // MARK: - Socket Listener & Worker Spawning (ioQueue)

    private func sendCommandEnsuringWorker(_ kind: UIWorkerMessageKind) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.ensureListenerLocked()
            self.hostCommandSeq &+= 1
            let message = UIWorkerMessage(commandSeq: self.hostCommandSeq, kind: kind)

            if self.handshakeCompleted, !self.workerExiting, let conn = self.activeConnection {
                if conn.write(message) {
                    return
                }
                self.handleWriteFailureLocked(generation: conn.generation)
            }

            // Worker is absent, still handshaking, or already exiting — queue and ensure a fresh worker.
            self.pendingCommands.append(message)
            if self.pendingCommands.count > 16 {
                self.pendingCommands.removeFirst(self.pendingCommands.count - 16)
            }
            if self.workerExiting {
                // Old worker already got exitApproved and is exiting; detach cleanly so the
                // replacement worker owns the next connection.
                self.disconnectActiveLocked()
                self.workerProcess = nil
                self.workerPID = 0
                self.workerExiting = false
            }
            if self.workerProcess == nil || self.workerProcess?.isRunning == false {
                self.spawnWorkerLocked()
            }
        }
    }

    private func ensureListenerLocked() {
        guard listenFD < 0 else { return }
        let suffix = "clipy-ui-\(getpid())-\(UUID().uuidString.prefix(8))"
        let candidateRoots = [
            FileManager.default.temporaryDirectory,
            URL(fileURLWithPath: "/tmp", isDirectory: true)
        ]

        var addr = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        var chosenDir: URL?
        var chosenPath: String?

        for root in candidateRoots {
            let dir = root.appendingPathComponent(suffix, isDirectory: true)
            let path = dir.appendingPathComponent("ipc.sock").path
            if path.utf8CString.count <= maxLen {
                chosenDir = dir
                chosenPath = path
                break
            }
        }

        guard let dir = chosenDir, let path = chosenPath else {
            appLog("UIWorkerHost: unable to construct Unix socket path within sun_path limit", level: .error)
            return
        }

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            appLog("UIWorkerHost: failed to create socket directory: \(error)", level: .error)
            return
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: dir)
            return
        }
        UIWorkerIPC.setNonBlocking(fd, true)
        UIWorkerIPC.setNoSigPipe(fd)

        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<pathBytes.count {
                buf[i] = UInt8(bitPattern: pathBytes[i])
            }
        }
        unlink(path)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            appLog("UIWorkerHost: bind failed errno=\(errno)", level: .error)
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: dir)
            return
        }
        chmod(path, 0o600)
        guard Darwin.listen(fd, 4) == 0 else {
            appLog("UIWorkerHost: listen failed errno=\(errno)", level: .error)
            Darwin.close(fd)
            unlink(path)
            try? FileManager.default.removeItem(at: dir)
            return
        }

        socketDirURL = dir
        socketPath = path
        listenFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.acceptIncomingLocked()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        listenSource = source
    }

    private func stopListenerLocked() {
        listenSource?.cancel()
        listenSource = nil
        listenFD = -1
        if let path = socketPath {
            unlink(path)
        }
    }

    private func spawnWorkerLocked() {
        guard let executable = Bundle.main.executableURL, let socketPath else {
            appLog("UIWorkerHost: missing executable or socket path", level: .error)
            return
        }
        spawnWatchdog?.cancel()
        spawnWatchdog = nil
        authToken = UIWorkerIPC.generateToken()
        let process = Process()
        process.executableURL = executable
        process.arguments = [ClipyProcessRole.uiWorkerArgument]
        var env = ProcessInfo.processInfo.environment
        env[UIWorkerIPC.socketPathEnv] = socketPath
        env[UIWorkerIPC.tokenEnv] = authToken
        env[UIWorkerIPC.hostPIDEnv] = String(getpid())
        env[MallocTuning.variable] = "0"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] terminated in
            self?.ioQueue.async {
                guard let self else { return }
                if self.workerProcess === terminated {
                    self.spawnWatchdog?.cancel()
                    self.spawnWatchdog = nil
                    self.workerProcess = nil
                    self.workerPID = 0
                    self.workerExiting = false
                    self.pendingCommands.removeAll()
                    self.disconnectActiveLocked()
                    self.setPanelVisible(false)
                }
            }
        }
        do {
            try process.run()
            workerProcess = process
            workerPID = process.processIdentifier
            workerExiting = false
            let spawnedPID = workerPID
            let watchdog = DispatchWorkItem { [weak self] in
                guard let self, self.workerPID == spawnedPID, !self.handshakeCompleted else { return }
                appLog("UIWorkerHost: worker pid=\(spawnedPID) failed to complete handshake within 5s, terminating", level: .warning)
                self.disconnectActiveLocked()
                self.terminateWorkerProcessLocked(wait: false)
                self.pendingCommands.removeAll()
            }
            spawnWatchdog = watchdog
            ioQueue.asyncAfter(deadline: .now() + 5.0, execute: watchdog)
            appLog("UIWorkerHost: spawned UI worker pid=\(workerPID)", level: .info)
        } catch {
            appLog("UIWorkerHost: failed to launch UI worker: \(error)", level: .error)
            pendingCommands.removeAll()
        }
    }

    private func terminateWorkerProcessLocked(wait: Bool) {
        spawnWatchdog?.cancel()
        spawnWatchdog = nil
        guard let process = workerProcess else {
            workerPID = 0
            workerExiting = false
            return
        }
        let pid = process.processIdentifier
        workerProcess = nil
        workerPID = 0
        workerExiting = false
        guard process.isRunning else { return }
        process.terminate()
        if wait {
            let deadline = Date().addingTimeInterval(0.8)
            while process.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if process.isRunning {
                kill(pid, SIGKILL)
            }
        } else {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                if process.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private func acceptIncomingLocked() {
        guard listenFD >= 0 else { return }
        while true {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let accepted = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &len)
                }
            }
            if accepted < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                break
            }
            guard UIWorkerIPC.verifyPeerUID(accepted), pendingConnections.count < 4 else {
                Darwin.close(accepted)
                continue
            }
            UIWorkerIPC.setNonBlocking(accepted, true)
            UIWorkerIPC.setNoSigPipe(accepted)
            UIWorkerIPC.configureSocketBuffers(accepted)

            let gen = nextGeneration
            nextGeneration &+= 1
            let conn = SocketConnection(
                generation: gen,
                fd: accepted,
                queue: ioQueue,
                onReadable: { [weak self] in self?.readFromConnectionLocked(generation: gen) },
                onWriteFailure: { [weak self] in self?.handleWriteFailureLocked(generation: gen) }
            )
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, let pending = self.pendingConnections.removeValue(forKey: gen) else { return }
                appLog("UIWorkerHost: closing unauthenticated connection after timeout", level: .warning)
                pending.close()
            }
            conn.authTimeout = timeout
            pendingConnections[gen] = conn
            conn.start()
            ioQueue.asyncAfter(deadline: .now() + 3.0, execute: timeout)
        }
    }

    private func closeAllPendingLocked() {
        for (_, conn) in pendingConnections {
            conn.close()
        }
        pendingConnections.removeAll()
    }

    private func disconnectActiveLocked() {
        activeConnection?.close()
        activeConnection = nil
        handshakeCompleted = false
        setWorkerActive(false)
    }

    private func handleWriteFailureLocked(generation: UInt64) {
        if let pending = pendingConnections.removeValue(forKey: generation) {
            pending.close()
            return
        }
        guard activeConnection?.generation == generation else { return }
        appLog("UIWorkerHost: IPC write failure/timeout; tearing down worker", level: .warning)
        disconnectActiveLocked()
        terminateWorkerProcessLocked(wait: false)
        setPanelVisible(false)
    }

    private func readFromConnectionLocked(generation: UInt64) {
        let isPending: Bool
        let conn: SocketConnection
        if let pending = pendingConnections[generation] {
            isPending = true
            conn = pending
        } else if let active = activeConnection, active.generation == generation {
            isPending = false
            conn = active
        } else {
            return
        }

        var temp = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(conn.fd, &temp, temp.count)
            if n > 0 {
                let chunk = Data(temp[0..<n])
                switch conn.frameBuffer.parse(chunk) {
                case .messages(let messages):
                    for message in messages {
                        if isPending {
                            if !authenticatePendingLocked(conn, firstMessage: message) {
                                return
                            }
                            // Authenticated and promoted; process any remaining frames in this read.
                        } else {
                            guard activeConnection?.generation == generation else { return }
                            handleClientMessageLocked(message, connection: conn)
                        }
                    }
                    // If promoted during the loop, subsequent reads continue as active.
                    if isPending && activeConnection?.generation != generation {
                        return
                    }
                case .framingError, .decodeError:
                    appLog("UIWorkerHost: protocol framing/decode error, closing worker socket", level: .warning)
                    if isPending {
                        pendingConnections.removeValue(forKey: generation)?.close()
                    } else {
                        disconnectActiveLocked()
                        terminateWorkerProcessLocked(wait: false)
                        setPanelVisible(false)
                    }
                    return
                }
            } else if n == 0 {
                if isPending {
                    pendingConnections.removeValue(forKey: generation)?.close()
                } else {
                    disconnectActiveLocked()
                    setPanelVisible(false)
                }
                return
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else if errno == EINTR {
                continue
            } else {
                if isPending {
                    pendingConnections.removeValue(forKey: generation)?.close()
                } else {
                    disconnectActiveLocked()
                    setPanelVisible(false)
                }
                return
            }
        }
    }

    /// Validates `hello(token, pid)` on a pending connection before replacing any
    /// active connection. Prevents pre-auth same-UID DoS against a live UI worker.
    private func authenticatePendingLocked(_ conn: SocketConnection, firstMessage: UIWorkerMessage) -> Bool {
        let gen = conn.generation
        pendingConnections.removeValue(forKey: gen)
        conn.authTimeout?.cancel()
        conn.authTimeout = nil

        guard case .hello(let token, let claimedPID) = firstMessage.kind,
              UIWorkerIPC.constantTimeEquals(token, authToken) else {
            appLog("UIWorkerHost: rejected unauthenticated worker connection", level: .warning)
            conn.close()
            return false
        }

        let actualPID = UIWorkerIPC.peerPID(conn.fd) ?? claimedPID
        if workerPID > 0 && actualPID != workerPID && actualPID != getpid() {
            appLog("UIWorkerHost: rejected connection from unexpected pid=\(actualPID) expected=\(workerPID)", level: .warning)
            conn.close()
            return false
        }

        spawnWatchdog?.cancel()
        spawnWatchdog = nil
        disconnectActiveLocked()
        activeConnection = conn
        handshakeCompleted = false
        workerPID = actualPID
        workerExiting = false
        setWorkerActive(true)

        let reqId = firstMessage.requestId
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let syncSnap = Self.captureSyncSnapshot()
            let kaSnap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
            let notifCount = NotificationManager.shared.notificationCount
            let reencrypting = ClipboardManager.shared.isReencryptingHistory
            self.ioQueue.async {
                guard let current = self.activeConnection, current.generation == gen else { return }
                let ack = UIWorkerMessage(
                    requestId: reqId,
                    kind: .helloAck(
                        sync: syncSnap,
                        keepAwake: kaSnap,
                        notificationCount: notifCount,
                        isReencryptingHistory: reencrypting
                    )
                )
                guard current.write(ack) else {
                    self.handleWriteFailureLocked(generation: gen)
                    return
                }
                let queued = self.pendingCommands
                self.pendingCommands.removeAll()
                for cmd in queued {
                    guard current.write(cmd) else {
                        self.handleWriteFailureLocked(generation: gen)
                        return
                    }
                }
                self.handshakeCompleted = true
            }
        }
        return true
    }

    private func sendRPCResponse(requestId: String?, generation: UInt64, payload: RPCResponsePayload) {
        guard let requestId else { return }
        ioQueue.async { [weak self] in
            guard let self, let conn = self.activeConnection, conn.generation == generation else { return }
            if !conn.write(UIWorkerMessage(requestId: requestId, kind: .rpcResponse(payload))) {
                self.handleWriteFailureLocked(generation: generation)
            }
        }
    }

    private func setPanelVisible(_ visible: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isControlPanelVisible != visible {
                self.isControlPanelVisible = visible
                self.onPanelVisibilityChanged?(visible)
            }
        }
    }

    private func setWorkerActive(_ active: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.hasActiveWorker != active {
                self.hasActiveWorker = active
                self.onWorkerPresenceChanged?(active)
            }
        }
    }

    // MARK: - Message Dispatch (ioQueue)

    private func handleClientMessageLocked(_ message: UIWorkerMessage, connection conn: SocketConnection) {
        let gen = conn.generation
        let reqId = message.requestId

        switch message.kind {
        case .hello, .helloAck, .exitApproved, .rpcResponse,
             .toggleControlPanel, .showControlPanel, .dismissControlPanel,
             .showMainWindow, .showOnboarding, .startCapture, .showFolderMenu,
             .syncState, .keepAwakeState, .historyChanged, .notificationsChanged,
             .snippetsChanged, .lastSentDeviceChanged, .passwordOptionsChanged,
             .historyEncryptionFinished:
            break

        case .workerRequestExit(let lastCommandSeq):
            // Approve idle exit ONLY if no newer UI command was sent or queued.
            guard lastCommandSeq == hostCommandSeq, pendingCommands.isEmpty else {
                appLog("UIWorkerHost: declined idle exit (workerSeq=\(lastCommandSeq), hostSeq=\(hostCommandSeq))", level: .debug)
                return
            }
            workerExiting = true
            setPanelVisible(false)
            _ = conn.write(UIWorkerMessage(kind: .exitApproved))

        case .quitApp:
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }

        case .panelVisibilityChanged(let visible):
            setPanelVisible(visible)

        case .preferencesChanged(let topics):
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                for topic in topics {
                    switch topic {
                    case "language":
                        NotificationCenter.default.post(name: .appLanguageDidChange, object: nil)
                        NotificationManager.shared.refreshNotificationCategories()
                    case "hotKeys":
                        _ = self.onReloadHotKeys?()
                    case "appearance":
                        PreferencesManager.shared.appAppearance.apply()
                    case "notificationPrefs":
                        NotificationManager.shared.reloadPreferences()
                    case "lastSentDevice":
                        NotificationCenter.default.post(name: .lastSentDeviceDidChange, object: PreferencesManager.shared.lastSentDevice)
                    case "passwordOptions":
                        NotificationCenter.default.post(name: .passwordOptionsDidChange, object: PreferencesManager.shared.passwordOptions)
                    case "launchAtLogin":
                        LaunchAtLoginManager.syncWithPreference()
                    case "screenControl":
                        ScreenControlManager.shared.notifyExternalChange()
                    default:
                        break
                    }
                }
            }

        case .snippetsSaved(let reregisterHotKeys):
            DispatchQueue.main.async {
                SnippetManager.shared.reloadFromDisk(reregisterHotKeys: reregisterHotKeys)
            }

        case .screenControlChanged:
            DispatchQueue.main.async {
                ScreenControlManager.shared.notifyExternalChange()
            }

        // MARK: Clipboard RPCs
        case .clipboardRefreshPasteboard:
            DispatchQueue.main.async {
                ClipboardManager.shared.refreshFromPasteboardIfNeeded()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .clipboardWrite(let item, let textPath):
            DispatchQueue.main.async {
                ClipboardManager.shared.writeToPasteboard(item, textPath: textPath)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true, intValue: NSPasteboard.general.changeCount))
            }

        case .clipboardWritePlainText(let item, let textPath):
            // Resolve RTF/PDF text off Host's main thread so OCRSubprocess never stalls the run loop.
            DispatchQueue.global(qos: .userInitiated).async {
                let text = ClipboardManager.shared.plainText(for: item, textPath: textPath)
                DispatchQueue.main.async {
                    ClipboardManager.shared.writeResolvedPlainTextToPasteboard(text)
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true, intValue: NSPasteboard.general.changeCount))
                }
            }

        case .clipboardWriteFileNames(let urls):
            DispatchQueue.main.async {
                ClipboardManager.shared.writeFileNamesToPasteboard(urls.map { URL(fileURLWithPath: $0) })
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true, intValue: NSPasteboard.general.changeCount))
            }

        case .clipboardSimulatePaste(let targetPID):
            DispatchQueue.main.async {
                if let targetPID {
                    let ok = ClipboardManager.shared.simulatePasteIfTrusted(to: targetPID)
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(ok))
                } else if !AccessibilityManager.isTrusted {
                    // Never open a modal NSAlert inside Resident Host; let UI Worker present it.
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(false, accessibilityRequired: true))
                } else {
                    ClipboardManager.shared.simulatePasteIfTrusted()
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
                }
            }

        case .clipboardMoveToFront(let entry):
            DispatchQueue.main.async {
                ClipboardManager.shared.moveHistoryEntryToFront(entry)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .clipboardTogglePin(let entry):
            DispatchQueue.main.async {
                ClipboardManager.shared.togglePin(for: entry)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .clipboardRemoveEntries(let entries):
            DispatchQueue.main.async {
                let removed = ClipboardManager.shared.removeHistoryEntries(entries)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: true, intValue: nil, errorMessage: nil,
                    removedEntries: removed, diagnosticsRows: nil, keepAwakeState: nil, accessibilityRequired: nil
                ))
            }

        case .clipboardRestoreEntries(let entries):
            DispatchQueue.main.async {
                ClipboardManager.shared.restoreHistoryEntries(entries)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .clipboardClearHistory:
            DispatchQueue.main.async {
                ClipboardManager.shared.clearHistory()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .clipboardApplyLimit(let limit, let retentionDays):
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                PreferencesManager.shared.historyLimit = limit
                PreferencesManager.shared.historyRetentionDays = retentionDays
                ClipboardManager.shared.applyHistoryLimit()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .clipboardSetEncryption(let enabled):
            DispatchQueue.main.async {
                _ = ClipboardManager.shared.setHistoryEncryptionEnabled(enabled) { ok in
                    UserDefaults.standard.synchronize()
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(ok))
                }
            }

        case .clipboardIngestCapturedImage(let filePath, let copyToPasteboard):
            DispatchQueue.global(qos: .userInitiated).async {
                guard let url = UIWorkerIPC.validateStagedCapturePath(filePath) else {
                    appLog("UIWorkerHost: rejected invalid capture stage path", level: .warning)
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(false))
                    return
                }
                let data: Data? = autoreleasepool {
                    defer { try? FileManager.default.removeItem(at: url) }
                    return try? Data(contentsOf: url)
                }
                guard let data, !data.isEmpty else {
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(false))
                    return
                }
                ClipboardManager.shared.ingestCapturedImageFromBackground(data, copyToPasteboard: copyToPasteboard) {
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                        MemoryFootprintReclaimer.reclaimAfterScreenshot()
                    }
                }
            }

        // MARK: Sync RPCs
        case .syncStart:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.start()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncStop:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.stop()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncRestartService:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.restartService()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncRestartRelay:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.restartRelayConfiguration()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncRefreshRelayPeers:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.refreshRelayPeers()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncRefreshDiscovery(let pruneCache, let scanFullSubnet):
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.refreshDiscovery(pruneCache: pruneCache, scanFullSubnet: scanFullSubnet)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncTriggerCrossBandDiscovery:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.triggerCrossBandDiscovery()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncDialManualPeer(let host, let port):
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.dialManualPeer(host: host, port: port)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncRefreshPendingDelivery(let peerId):
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                SyncManager.shared.refreshPendingDelivery(for: peerId)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncSendText(let content, let hash, let peerId):
            DispatchQueue.main.async {
                SyncManager.shared.sendTextToPeer(content, hash: hash, peerId: peerId) { ok in
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(ok))
                }
            }

        case .syncSendFile(let path, let peerId):
            DispatchQueue.main.async {
                SyncManager.shared.sendFileToPeer(at: URL(fileURLWithPath: path), peerId: peerId) { ok, error in
                    self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(ok, errorMessage: error?.localizedDescription))
                }
            }

        case .syncBroadcastNotification(let type, let content, let hash):
            DispatchQueue.main.async {
                SyncManager.shared.broadcastNotificationMessage(type: type, content: content, hash: hash)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .syncDiagnosticsRows:
            DispatchQueue.global(qos: .userInitiated).async {
                let rows = SyncManager.shared.diagnosticsRows().map(DiagnosticsRowDTO.init)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: true, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: rows, keepAwakeState: nil, accessibilityRequired: nil
                ))
            }

        case .syncDiagnosticsReset:
            SyncManager.shared.diagnostics.reset()
            sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))

        // MARK: Notification RPCs
        case .notificationRemove(let id):
            DispatchQueue.main.async {
                NotificationManager.shared.removeNotification(id)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .notificationRemoveMany(let ids):
            DispatchQueue.main.async {
                NotificationManager.shared.removeNotifications(ids)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .notificationClearAllLocal:
            DispatchQueue.main.async {
                NotificationManager.shared.clearAllLocal()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .notificationDismissOnRemote(let entry):
            DispatchQueue.main.async {
                NotificationManager.shared.dismissOnRemote(entry)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .notificationClearAllOnRemote:
            DispatchQueue.main.async {
                NotificationManager.shared.clearAllOnRemote()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .notificationSyncAllowedPackages:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                NotificationManager.shared.reloadPreferences()
                NotificationManager.shared.syncAllowedPackagesToRemote()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        case .notificationReloadPreferences:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                NotificationManager.shared.reloadPreferences()
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(true))
            }

        // MARK: KeepAwake RPCs
        case .keepAwakeToggle:
            DispatchQueue.main.async {
                let ok = KeepAwakeManager.shared.toggle()
                let snap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: ok, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: nil, keepAwakeState: snap, accessibilityRequired: nil
                ))
            }

        case .keepAwakeSetEnabled(let enabled):
            DispatchQueue.main.async {
                let ok = KeepAwakeManager.shared.setEnabled(enabled)
                let snap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: ok, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: nil, keepAwakeState: snap, accessibilityRequired: nil
                ))
            }

        case .keepAwakeStartMinutes(let minutes):
            DispatchQueue.main.async {
                let ok = KeepAwakeManager.shared.start(minutes: minutes)
                let snap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: ok, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: nil, keepAwakeState: snap, accessibilityRequired: nil
                ))
            }

        case .keepAwakeStartUntil(let timestamp):
            DispatchQueue.main.async {
                let ok = KeepAwakeManager.shared.start(until: Date(timeIntervalSince1970: timestamp))
                let snap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: ok, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: nil, keepAwakeState: snap, accessibilityRequired: nil
                ))
            }

        case .keepAwakeStartUntilAppExit(let pid, let bundleID, let name):
            DispatchQueue.main.async {
                let ok = KeepAwakeManager.shared.start(untilExitOf: pid, bundleID: bundleID, name: name)
                let snap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: ok, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: nil, keepAwakeState: snap, accessibilityRequired: nil
                ))
            }

        case .keepAwakeExtend(let seconds):
            DispatchQueue.main.async {
                KeepAwakeManager.shared.extend(by: seconds)
                let snap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: true, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: nil, keepAwakeState: snap, accessibilityRequired: nil
                ))
            }

        case .keepAwakeStop:
            DispatchQueue.main.async {
                KeepAwakeManager.shared.stop()
                let snap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: true, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: nil, keepAwakeState: snap, accessibilityRequired: nil
                ))
            }

        case .keepAwakeUpdateSettings(let settings):
            DispatchQueue.main.async {
                KeepAwakeManager.shared.update { $0 = settings }
                let snap = KeepAwakeStateSnapshot.capture(KeepAwakeManager.shared)
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: RPCResponsePayload(
                    ok: true, intValue: nil, errorMessage: nil,
                    removedEntries: nil, diagnosticsRows: nil, keepAwakeState: snap, accessibilityRequired: nil
                ))
            }

        case .reloadGlobalHotKeys:
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                let wordOK = self.onReloadHotKeys?() ?? true
                self.sendRPCResponse(requestId: reqId, generation: gen, payload: .simple(wordOK))
            }
        }
    }
}
