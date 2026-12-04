import AppKit
import Darwin
import Foundation
import Network

/// Framed Unix-domain-socket IPC shared between the thin Resident Host and the
/// ephemeral UI/Capture Worker (`ClipyClone --clipy-ui-child`).
///
/// Framing: `[4-byte UInt32 big-endian length][UTF-8 JSON payload]`.
enum UIWorkerIPC {
    static let maxFrameBytes = 8 * 1_048_576
    static let socketBufferBytes: Int32 = 262_144
    static let socketPathEnv = "CLIPY_UI_SOCKET"
    static let tokenEnv = "CLIPY_UI_TOKEN"
    static let hostPIDEnv = "CLIPY_HOST_PID"
    static let captureStagePrefix = "clipy-cap-"

    static func encodeFrame(_ message: UIWorkerMessage) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let body = try? encoder.encode(message),
              !body.isEmpty,
              body.count <= maxFrameBytes else { return nil }
        var length = UInt32(body.count).bigEndian
        var frame = Data(capacity: 4 + body.count)
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    static func decodeMessage(_ data: Data) -> UIWorkerMessage? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(UIWorkerMessage.self, from: data)
    }

    /// Writes the full frame to a blocking or non-blocking Unix socket fd.
    /// Used in tests and small synchronous fallback paths; production Host and
    /// Worker sockets use `UIWorkerSocketWriter` for non-blocking full-duplex I/O.
    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                } else if written == -1 && errno == EINTR {
                    continue
                } else if written == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let rc = Darwin.poll(&pfd, 1, 2000)
                    if rc == -1 && errno == EINTR { continue }
                    if rc <= 0 { return false }
                } else {
                    return false
                }
            }
            return true
        }
    }

    static func setNonBlocking(_ fd: Int32, _ enabled: Bool) {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return }
        _ = fcntl(fd, F_SETFL, enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK))
    }

    static func setNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func configureSocketBuffers(_ fd: Int32) {
        var size = socketBufferBytes
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    static func verifyPeerUID(_ fd: Int32) -> Bool {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else { return false }
        return euid == geteuid()
    }

    /// Reads the peer process PID from the kernel via `LOCAL_PEERPID`.
    static func peerPID(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0 else {
            return nil
        }
        return pid
    }

    /// Private `0700` staging directory for captured PNG handoff between Worker and Host.
    static func captureStagingDirectory() -> URL? {
        let base = FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("clipy-cap-stage-\(getuid())", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            } catch {
                return nil
            }
        }
        // Verify ownership and non-symlink status to prevent local tmp races.
        var st = stat()
        guard lstat(dir.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid() else {
            return nil
        }
        _ = chmod(dir.path, 0o700)
        return dir
    }

    /// Validates that `filePath` is a regular, non-symlink file inside the private capture
    /// staging directory with the expected filename prefix and owned by the current UID.
    static func validateStagedCapturePath(_ filePath: String) -> URL? {
        guard let stageDir = captureStagingDirectory() else { return nil }
        let stageCanonical = stageDir.resolvingSymlinksInPath().standardizedFileURL.path
        let candidate = URL(fileURLWithPath: filePath)
        guard candidate.lastPathComponent.hasPrefix(captureStagePrefix),
              candidate.pathExtension.lowercased() == "png" else { return nil }
        let parentCanonical = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        guard parentCanonical == stageCanonical else { return nil }
        var st = stat()
        guard lstat(candidate.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid() else { return nil }
        return candidate
    }

    /// Removes orphaned `clipy-ui-<deadPid>-*` directories left behind by crashed hosts.
    static func cleanupStaleSocketDirectories() {
        let fm = FileManager.default
        let searchRoots = Set([
            fm.temporaryDirectory.standardizedFileURL,
            URL(fileURLWithPath: "/tmp", isDirectory: true).standardizedFileURL
        ])
        for root in searchRoots {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
            for item in items {
                let name = item.lastPathComponent
                guard name.hasPrefix("clipy-ui-") else { continue }
                let parts = name.split(separator: "-")
                guard parts.count >= 3, let pid = pid_t(parts[2]), pid > 1 else { continue }
                if kill(pid, 0) != 0 && errno == ESRCH {
                    var st = stat()
                    if lstat(item.path, &st) == 0 && st.st_uid == geteuid() {
                        try? fm.removeItem(at: item)
                    }
                }
            }
        }
    }
}

/// Non-blocking event-driven FIFO writer confined to `queue`.
///
/// Mirrors `SyncSocketWriter` so full-duplex large frames (>8 KB macOS Unix
/// socket default buffer) never deadlock `ioQueue` in `poll(POLLOUT)` and any
/// write error/timeout tears down the connection cleanly instead of leaving a
/// half-written frame in the stream.
final class UIWorkerSocketWriter {
    private struct Frame {
        let data: Data
        let completion: ((Bool) -> Void)?
    }

    private let fd: Int32
    private let queue: DispatchQueue
    private let byteLimit: Int
    private let timeout: TimeInterval
    private let onFailure: () -> Void
    private var frames: [Frame] = []
    private var retainedBytes = 0
    private var offset = 0
    private var source: DispatchSourceWrite?
    private var timer: DispatchSourceTimer?
    private var lastProgress = DispatchTime.now()
    private var suspended = true
    private(set) var isClosed = false

    init(
        fd: Int32,
        queue: DispatchQueue,
        byteLimit: Int = 16 * 1_048_576,
        timeout: TimeInterval = 10.0,
        onFailure: @escaping () -> Void
    ) {
        self.fd = fd
        self.queue = queue
        self.byteLimit = byteLimit
        self.timeout = timeout
        self.onFailure = onFailure
    }

    @discardableResult
    func enqueue(_ data: Data, completion: ((Bool) -> Void)? = nil) -> Bool {
        guard !isClosed, frames.count < 512, data.count <= byteLimit - retainedBytes else {
            completion?(false)
            return false
        }
        if data.isEmpty {
            completion?(true)
            return true
        }
        let wasEmpty = frames.isEmpty
        frames.append(Frame(data: data, completion: completion))
        retainedBytes += data.count
        if source == nil {
            let src = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.drain() }
            self.source = src
        }
        if wasEmpty {
            lastProgress = .now()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + timeout, repeating: timeout)
            t.setEventHandler { [weak self] in
                guard let self, !self.frames.isEmpty else { return }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - self.lastProgress.uptimeNanoseconds) / 1_000_000_000
                if elapsed >= self.timeout {
                    self.fail()
                }
            }
            self.timer = t
            t.resume()
            if suspended {
                suspended = false
                source?.resume()
            }
        }
        return true
    }

    private func drain() {
        guard !isClosed else { return }
        var budget = 512 * 1024
        while !frames.isEmpty && budget > 0 {
            let count = frames[0].data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.send(fd, base.advanced(by: offset), min(raw.count - offset, budget), 0)
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
            guard count > 0 else {
                fail()
                return
            }
            lastProgress = .now()
            offset += count
            budget -= count
            if offset == frames[0].data.count {
                let frame = frames.removeFirst()
                retainedBytes -= frame.data.count
                offset = 0
                frame.completion?(true)
                if isClosed { return }
            }
        }
        if frames.isEmpty {
            frames = []
            timer?.cancel()
            timer = nil
            if !suspended {
                suspended = true
                source?.suspend()
            }
        }
    }

    private func fail() {
        guard !isClosed else { return }
        onFailure()
    }

    func cancel(completion: @escaping () -> Void) {
        guard !isClosed else {
            completion()
            return
        }
        isClosed = true
        timer?.cancel()
        timer = nil
        let pending = frames
        frames = []
        retainedBytes = 0
        offset = 0
        if let source {
            source.setCancelHandler(handler: completion)
            source.cancel()
            if suspended {
                suspended = false
                source.resume()
            }
            self.source = nil
        } else {
            completion()
        }
        for frame in pending {
            frame.completion?(false)
        }
    }
}

/// Incremental decoder for length-prefixed JSON frames on a stream socket.
final class UIWorkerFrameBuffer {
    enum ParseResult {
        case messages([UIWorkerMessage])
        case framingError
        case decodeError
    }

    private var buffer = Data()
    private var readOffset = 0

    func parse(_ chunk: Data) -> ParseResult {
        buffer.append(chunk)
        var messages: [UIWorkerMessage] = []
        while buffer.count - readOffset >= 4 {
            let length = buffer.withUnsafeBytes { ptr -> Int in
                let b0 = Int(ptr[readOffset]) << 24
                let b1 = Int(ptr[readOffset + 1]) << 16
                let b2 = Int(ptr[readOffset + 2]) << 8
                let b3 = Int(ptr[readOffset + 3])
                return b0 | b1 | b2 | b3
            }
            guard length > 0, length <= UIWorkerIPC.maxFrameBytes else {
                reset()
                return .framingError
            }
            let frameEnd = readOffset + 4 + length
            guard buffer.count >= frameEnd else { break }
            let payload = buffer.subdata(in: (readOffset + 4)..<frameEnd)
            readOffset = frameEnd
            guard let message = UIWorkerIPC.decodeMessage(payload) else {
                reset()
                return .decodeError
            }
            messages.append(message)
        }
        if readOffset >= buffer.count {
            reset()
        } else if readOffset > 65_536 && readOffset * 2 >= buffer.count {
            buffer = Data(buffer[readOffset...])
            readOffset = 0
        }
        return .messages(messages)
    }

    /// Convenience wrapper preserving test compatibility.
    func append(_ chunk: Data) -> [UIWorkerMessage]? {
        switch parse(chunk) {
        case .messages(let msgs): return msgs
        case .framingError, .decodeError: return nil
        }
    }

    private func reset() {
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
    }
}

// MARK: - Codable DTOs

struct RectDTO: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(_ rect: CGRect) {
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.width = rect.size.width
        self.height = rect.size.height
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct PeerDTO: Codable, Equatable {
    var peerId: String
    var displayName: String
    var host: String
    var port: UInt16

    init(_ peer: DiscoveredPeer) {
        self.peerId = peer.peerId
        self.displayName = peer.displayName
        self.host = peer.host
        self.port = peer.port
    }

    func toDiscoveredPeer() -> DiscoveredPeer {
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? 5566
        )
        return DiscoveredPeer(peerId: peerId, displayName: displayName, endpoint: endpoint, host: host, port: port)
    }
}

struct RelayStateDTO: Codable, Equatable {
    var status: String
    var onlineDevices: [String]
    var peerNames: [String: String]
    var presenceKnown: Bool

    static func capture(_ state: SyncRelayConnectionState) -> RelayStateDTO {
        let rawStatus: String
        switch state.status {
        case .disabled: rawStatus = "disabled"
        case .connecting: rawStatus = "connecting"
        case .connected: rawStatus = "connected"
        case .authenticationRequired: rawStatus = "authenticationRequired"
        case .unavailable: rawStatus = "unavailable"
        }
        return RelayStateDTO(
            status: rawStatus,
            onlineDevices: Array(state.onlineDevices),
            peerNames: state.peerNames,
            presenceKnown: state.presenceKnown
        )
    }

    var parsedStatus: SyncRelayConnectionState.Status {
        switch status {
        case "connecting": return .connecting
        case "connected": return .connected
        case "authenticationRequired": return .authenticationRequired
        case "unavailable": return .unavailable
        default: return .disabled
        }
    }
}

struct SyncStateSnapshot: Codable, Equatable {
    var peers: [PeerDTO]
    var relay: RelayStateDTO
}

struct DiagnosticsRowDTO: Codable, Equatable {
    var peerId: String
    var name: String?
    var host: String?
    var sessionUpAt: Date?
    var sessionDownAt: Date?
    var lastSentAt: Date?
    var lastAckAt: Date?
    var lastReceivedAt: Date?
    var lastError: String?
    var lastErrorAt: Date?
    var displayName: String
    var isOnline: Bool
    var isAuthorized: Bool
    var pendingCount: Int

    init(_ row: SyncManager.DiagnosticsRow) {
        self.peerId = row.record.peerId
        self.name = row.record.name
        self.host = row.record.host
        self.sessionUpAt = row.record.sessionUpAt
        self.sessionDownAt = row.record.sessionDownAt
        self.lastSentAt = row.record.lastSentAt
        self.lastAckAt = row.record.lastAckAt
        self.lastReceivedAt = row.record.lastReceivedAt
        self.lastError = row.record.lastError
        self.lastErrorAt = row.record.lastErrorAt
        self.displayName = row.displayName
        self.isOnline = row.isOnline
        self.isAuthorized = row.isAuthorized
        self.pendingCount = row.pendingCount
    }

    func toDiagnosticsRow() -> SyncManager.DiagnosticsRow {
        let record = SyncDiagnostics.PeerRecord(
            peerId: peerId,
            name: name,
            host: host,
            sessionUpAt: sessionUpAt,
            sessionDownAt: sessionDownAt,
            lastSentAt: lastSentAt,
            lastAckAt: lastAckAt,
            lastReceivedAt: lastReceivedAt,
            lastError: lastError,
            lastErrorAt: lastErrorAt
        )
        return SyncManager.DiagnosticsRow(
            record: record,
            displayName: displayName,
            isOnline: isOnline,
            isAuthorized: isAuthorized,
            pendingCount: pendingCount
        )
    }
}

struct KeepAwakeStateSnapshot: Codable, Equatable {
    var session: KeepAwakeSession?
    var settings: KeepAwakeSettings
    var isActive: Bool
    var isPausedOnBattery: Bool
    var lastError: Int32?
    var lastStopReason: String?

    static func capture(_ manager: KeepAwakeManager) -> KeepAwakeStateSnapshot {
        let reason: String?
        switch manager.lastStopReason {
        case .user: reason = "user"
        case .expired: reason = "expired"
        case .appExited: reason = "appExited"
        case .lowBattery: reason = "lowBattery"
        case nil: reason = nil
        }
        return KeepAwakeStateSnapshot(
            session: manager.session,
            settings: manager.settings,
            isActive: manager.isActive,
            isPausedOnBattery: manager.isPausedOnBattery,
            lastError: manager.lastError,
            lastStopReason: reason
        )
    }

    var parsedStopReason: KeepAwakeStopReason? {
        switch lastStopReason {
        case "user": return .user
        case "expired": return .expired
        case "appExited": return .appExited
        case "lowBattery": return .lowBattery
        default: return nil
        }
    }
}

struct RPCResponsePayload: Codable {
    var ok: Bool
    var intValue: Int?
    var errorMessage: String?
    var removedEntries: [HistoryEntry]?
    var diagnosticsRows: [DiagnosticsRowDTO]?
    var keepAwakeState: KeepAwakeStateSnapshot?
    var accessibilityRequired: Bool?

    static func simple(
        _ ok: Bool,
        intValue: Int? = nil,
        errorMessage: String? = nil,
        accessibilityRequired: Bool? = nil
    ) -> RPCResponsePayload {
        RPCResponsePayload(
            ok: ok,
            intValue: intValue,
            errorMessage: errorMessage,
            removedEntries: nil,
            diagnosticsRows: nil,
            keepAwakeState: nil,
            accessibilityRequired: accessibilityRequired
        )
    }
}

// MARK: - Message Envelope

struct UIWorkerMessage: Codable {
    var requestId: String?
    var commandSeq: UInt64?
    var kind: UIWorkerMessageKind

    init(requestId: String? = nil, commandSeq: UInt64? = nil, kind: UIWorkerMessageKind) {
        self.requestId = requestId
        self.commandSeq = commandSeq
        self.kind = kind
    }
}

enum UIWorkerMessageKind: Codable {
    // Handshake & lifecycle
    case hello(token: String, pid: Int32)
    case helloAck(sync: SyncStateSnapshot, keepAwake: KeepAwakeStateSnapshot, notificationCount: Int, isReencryptingHistory: Bool)
    case workerRequestExit(lastCommandSeq: UInt64)
    case exitApproved
    case quitApp

    // Host -> Worker UI commands
    case toggleControlPanel(anchor: RectDTO, previousAppPID: Int32?)
    case showControlPanel(anchor: RectDTO, previousAppPID: Int32?)
    case dismissControlPanel
    case showMainWindow(section: String, initialQuery: String?, settingsPage: String?, devicesPage: String?, toolsPage: String?)
    case showOnboarding
    case startCapture(mode: String, fromMenu: Bool, previousAppPID: Int32?)
    case showFolderMenu(folderId: String, mouseX: Double, mouseY: Double)

    // Host -> Worker state pushes
    case syncState(SyncStateSnapshot)
    case keepAwakeState(KeepAwakeStateSnapshot)
    case historyChanged
    case notificationsChanged(count: Int)
    case snippetsChanged
    case lastSentDeviceChanged
    case passwordOptionsChanged
    case historyEncryptionFinished

    // Worker -> Host events
    case panelVisibilityChanged(visible: Bool)
    case preferencesChanged(topics: [String])
    case snippetsSaved(reregisterHotKeys: Bool)
    case screenControlChanged

    // Worker -> Host RPCs
    case clipboardRefreshPasteboard
    case clipboardWrite(item: HistoryItem, textPath: String?)
    case clipboardWritePlainText(item: HistoryItem, textPath: String?)
    case clipboardWriteFileNames(urls: [String])
    case clipboardSimulatePaste(targetPID: Int32?)
    case clipboardMoveToFront(entry: HistoryEntry)
    case clipboardTogglePin(entry: HistoryEntry)
    case clipboardRemoveEntries(entries: [HistoryEntry])
    case clipboardRestoreEntries(entries: [HistoryEntry])
    case clipboardClearHistory
    case clipboardApplyLimit(limit: Int, retentionDays: Int)
    case clipboardSetEncryption(enabled: Bool)
    case clipboardIngestCapturedImage(filePath: String, copyToPasteboard: Bool)

    case syncStart
    case syncStop
    case syncRestartService
    case syncRestartRelay
    case syncRefreshRelayPeers
    case syncRefreshDiscovery(pruneCache: Bool, scanFullSubnet: Bool)
    case syncTriggerCrossBandDiscovery
    case syncDialManualPeer(host: String, port: UInt16)
    case syncRefreshPendingDelivery(peerId: String)
    case syncSendText(content: String, hash: String, peerId: String)
    case syncSendFile(path: String, peerId: String)
    case syncBroadcastNotification(type: String, content: String, hash: String)
    case syncDiagnosticsRows
    case syncDiagnosticsReset

    case notificationRemove(id: String)
    case notificationRemoveMany(ids: [String])
    case notificationClearAllLocal
    case notificationDismissOnRemote(entry: NotificationManager.NotificationEntry)
    case notificationClearAllOnRemote
    case notificationSyncAllowedPackages
    case notificationReloadPreferences

    case keepAwakeToggle
    case keepAwakeSetEnabled(enabled: Bool)
    case keepAwakeStartMinutes(minutes: Int)
    case keepAwakeStartUntil(timestamp: Double)
    case keepAwakeStartUntilAppExit(pid: Int32, bundleID: String?, name: String)
    case keepAwakeExtend(seconds: Double)
    case keepAwakeStop
    case keepAwakeUpdateSettings(settings: KeepAwakeSettings)

    case reloadGlobalHotKeys

    // Host -> Worker RPC response
    case rpcResponse(RPCResponsePayload)
}
