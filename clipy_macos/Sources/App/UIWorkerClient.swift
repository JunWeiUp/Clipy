import AppKit
import Darwin
import Foundation

/// Ephemeral UI/Capture worker (`ClipyClone --clipy-ui-child`).
///
/// Hosts all SwiftUI windows, the menu-bar control panel, screenshots, recording,
/// detached editors, floating pins, onboarding, and logs. Connects back to the
/// Resident Host over the private Unix domain socket using non-blocking
/// full-duplex I/O and coordinates two-phase idle exit once all UI/capture
/// surfaces have closed for `idleExitDelay`.
final class UIWorkerClient: NSObject {
    static let shared = UIWorkerClient()

    private final class AppDelegateBridge: NSObject, NSApplicationDelegate, ScreenshotAppIntegration {
        func applicationDidFinishLaunching(_ notification: Notification) {
            UIWorkerClient.shared.handleDidFinishLaunching()
        }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            LogManager.shared.flushSynchronously()
            return .terminateNow
        }

        func returnFocusIfNeeded() {
            NSApp.setActivationPolicy(.accessory)
            UIWorkerClient.shared.noteActivity()
        }

        func showPin(image: NSImage, screenRect: NSRect?) {
            PinPanelController.shared.pin(image: image, at: screenRect, skipIngest: false)
            UIWorkerClient.shared.noteActivity()
        }

        func showFloatingThumbnail(
            image: NSImage,
            annotationData: CaptureAnnotationData?,
            historyEntryID: String?,
            captureScreenRect: NSRect?
        ) {
            UIWorkerClient.shared.beginAsyncWork()
            DispatchQueue.global(qos: .userInitiated).async {
                guard let data = ImageEncoder.encodePNG(image) else {
                    UIWorkerClient.shared.endAsyncWork()
                    return
                }
                ClipboardManager.shared.workerIngestCapturedImageAsync(data, copyToPasteboard: false) {
                    UIWorkerClient.shared.endAsyncWork()
                }
            }
        }
    }

    private struct PendingRPC {
        let completion: (RPCResponsePayload?) -> Void
        let timeoutWork: DispatchWorkItem
    }

    private final class SyncRPCBox {
        private let lock = NSLock()
        private var payload: RPCResponsePayload?
        private var completed = false
        private let semaphore = DispatchSemaphore(value: 0)

        func finish(_ value: RPCResponsePayload?) {
            lock.lock()
            let shouldSignal = !completed
            if shouldSignal {
                payload = value
                completed = true
            }
            lock.unlock()
            if shouldSignal {
                semaphore.signal()
            }
        }

        func wait(timeout: TimeInterval) -> RPCResponsePayload? {
            _ = semaphore.wait(timeout: .now() + timeout)
            lock.lock()
            let result = payload
            lock.unlock()
            return result
        }
    }

    private var appDelegateBridge: AppDelegateBridge?
    private let ioQueue = DispatchQueue(label: "com.clipy.ui-worker-client")
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var writer: UIWorkerSocketWriter?
    private var parentExitSource: DispatchSourceProcess?
    private var frameBuffer = UIWorkerFrameBuffer()

    private let rpcLock = NSLock()
    private var pendingRPCs: [String: PendingRPC] = [:]

    private var controlPanelStorage: MenuBarPanelController?
    private var idleTimer: Timer?
    private var lastActivityAt = Date()
    private var lastHostCommandSeq: UInt64 = 0
    private var inFlightWorkCount = 0
    private var activeMenuTrackingCount = 0
    private var awaitingExitApproval = false
    private var isShuttingDown = false
    private let idleExitDelay: TimeInterval = 5.0

    private override init() {
        super.init()
    }

    // MARK: - Entrypoint

    static func run() -> Never {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let bridge = AppDelegateBridge()
            shared.appDelegateBridge = bridge
            app.delegate = bridge
            app.run()
        }
        LogManager.shared.flushSynchronously()
        exit(0)
    }

    private func handleDidFinishLaunching() {
        PreferencesManager.shared.appAppearance.apply()
        CrashReporter.install()
        setupMainMenu()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(languageDidChange),
            name: .appLanguageDidChange,
            object: nil
        )
        monitorParentProcess()
        guard connectToHost() else {
            _exit(1)
        }
        startIdleWatchdog()
    }

    // MARK: - Activity Tracking & Two-Phase Auto-Exit

    func noteActivity() {
        if Thread.isMainThread {
            lastActivityAt = Date()
            awaitingExitApproval = false
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.lastActivityAt = Date()
                self?.awaitingExitApproval = false
            }
        }
    }

    func beginAsyncWork() {
        if Thread.isMainThread {
            inFlightWorkCount += 1
            lastActivityAt = Date()
            awaitingExitApproval = false
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.inFlightWorkCount += 1
                self?.lastActivityAt = Date()
                self?.awaitingExitApproval = false
            }
        }
    }

    func endAsyncWork() {
        if Thread.isMainThread {
            inFlightWorkCount = max(0, inFlightWorkCount - 1)
            lastActivityAt = Date()
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.inFlightWorkCount = max(0, self.inFlightWorkCount - 1)
                self.lastActivityAt = Date()
            }
        }
    }

    private func hasPendingRPCs() -> Bool {
        rpcLock.lock()
        let nonEmpty = !pendingRPCs.isEmpty
        rpcLock.unlock()
        return nonEmpty
    }

    private func startIdleWatchdog() {
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.evaluateIdleExit()
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    @MainActor
    private func isBusy() -> Bool {
        if inFlightWorkCount > 0 || activeMenuTrackingCount > 0 || hasPendingRPCs() { return true }
        if NSApp.modalWindow != nil { return true }
        if controlPanelStorage?.isVisible == true { return true }
        if ScreenshotSessionCoordinator.shared.isCapturing { return true }
        if ScreenshotRecorder.shared.isActive { return true }
        if ScreenshotScroller.shared.isActive { return true }
        if FloatingThumbnailPresenter.shared.hasActivePresentations { return true }
        if PinPanelController.shared.hasVisiblePanels { return true }
        if MenuBarOverflowManager.shared.hasActiveAction { return true }
        for window in NSApp.windows where window.isVisible || window.isMiniaturized {
            if NSStringFromClass(type(of: window)).contains("StatusBar") { continue }
            return true
        }
        return false
    }

    private func evaluateIdleExit() {
        guard !isShuttingDown else { return }
        MainActor.assumeIsolated {
            if isBusy() {
                // Keep grace period anchored to when the last active surface closes.
                lastActivityAt = Date()
                awaitingExitApproval = false
                return
            }
            guard !awaitingExitApproval else { return }
            let now = Date()
            guard now.timeIntervalSince(lastActivityAt) >= idleExitDelay else { return }
            awaitingExitApproval = true
            sendOneWay(.workerRequestExit(lastCommandSeq: lastHostCommandSeq))
        }
    }

    private func performCleanShutdownOnMain() {
        guard !isShuttingDown else { return }
        MainActor.assumeIsolated {
            guard awaitingExitApproval, !isBusy() else {
                awaitingExitApproval = false
                return
            }
            isShuttingDown = true
            idleTimer?.invalidate()
            idleTimer = nil
            failAllPendingRPCs()
            LogManager.shared.flushSynchronously()
            NSApp.terminate(nil)
            // Fallback in case AppKit run loop defers termination.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                LogManager.shared.flushSynchronously()
                _exit(0)
            }
        }
    }

    /// Immediate termination when parent dies or socket fails (safe from ioQueue).
    private func terminateImmediatelyFromBackground() -> Never {
        failAllPendingRPCs()
        LogManager.shared.flushSynchronously()
        _exit(0)
    }

    // MARK: - Parent Process Monitor

    private func monitorParentProcess() {
        guard let pidText = ProcessInfo.processInfo.environment[UIWorkerIPC.hostPIDEnv],
              let parentPID = pid_t(pidText), parentPID > 1 else { return }
        if kill(parentPID, 0) != 0 && errno == ESRCH {
            _exit(0)
        }
        let source = DispatchSource.makeProcessSource(identifier: parentPID, eventMask: .exit, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.terminateImmediatelyFromBackground()
        }
        source.resume()
        parentExitSource = source
    }

    // MARK: - Socket Connection

    private func connectToHost() -> Bool {
        guard let socketPath = ProcessInfo.processInfo.environment[UIWorkerIPC.socketPathEnv],
              let token = ProcessInfo.processInfo.environment[UIWorkerIPC.tokenEnv],
              !socketPath.isEmpty, !token.isEmpty else {
            return false
        }
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        UIWorkerIPC.setNoSigPipe(sock)
        UIWorkerIPC.configureSocketBuffers(sock)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(sock)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<bytes.count {
                buf[i] = UInt8(bitPattern: bytes[i])
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(sock)
            return false
        }
        UIWorkerIPC.setNonBlocking(sock, true)
        fd = sock

        let sockWriter = UIWorkerSocketWriter(fd: sock, queue: ioQueue) { [weak self] in
            self?.terminateImmediatelyFromBackground()
        }
        writer = sockWriter

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.readFromHostLocked()
        }
        source.setCancelHandler {
            Darwin.close(sock)
        }
        source.resume()
        readSource = source

        sendOneWay(.hello(token: token, pid: getpid()))
        return true
    }

    private func readFromHostLocked() {
        guard fd >= 0 else { return }
        var temp = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &temp, temp.count)
            if n > 0 {
                let chunk = Data(temp[0..<n])
                switch frameBuffer.parse(chunk) {
                case .messages(let messages):
                    for msg in messages {
                        handleHostMessageLocked(msg)
                    }
                case .framingError, .decodeError:
                    terminateImmediatelyFromBackground()
                }
            } else if n == 0 {
                terminateImmediatelyFromBackground()
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else if errno == EINTR {
                continue
            } else {
                terminateImmediatelyFromBackground()
            }
        }
    }

    // MARK: - Outbound IPC (Worker -> Host)

    func sendOneWay(_ kind: UIWorkerMessageKind) {
        let message = UIWorkerMessage(kind: kind)
        ioQueue.async { [weak self] in
            guard let self, let writer = self.writer, let frame = UIWorkerIPC.encodeFrame(message) else { return }
            if !writer.enqueue(frame) {
                self.terminateImmediatelyFromBackground()
            }
        }
    }

    func requestAsync(
        _ kind: UIWorkerMessageKind,
        timeout: TimeInterval = 30.0,
        completion: @escaping (RPCResponsePayload?) -> Void
    ) {
        let requestId = UUID().uuidString
        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.completeRPC(requestId: requestId, response: nil)
        }
        rpcLock.lock()
        pendingRPCs[requestId] = PendingRPC(completion: completion, timeoutWork: timeoutWork)
        rpcLock.unlock()

        let message = UIWorkerMessage(requestId: requestId, kind: kind)
        ioQueue.async { [weak self] in
            guard let self, let writer = self.writer, let frame = UIWorkerIPC.encodeFrame(message),
                  writer.enqueue(frame) else {
                self?.completeRPC(requestId: requestId, response: nil)
                return
            }
            self.ioQueue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
        }
    }

    @discardableResult
    func requestSync(_ kind: UIWorkerMessageKind, timeout: TimeInterval = 3.0) -> RPCResponsePayload? {
        let box = SyncRPCBox()
        requestAsync(kind, timeout: timeout) { payload in
            box.finish(payload)
        }
        return box.wait(timeout: timeout + 0.25)
    }

    private func completeRPC(requestId: String, response: RPCResponsePayload?) {
        rpcLock.lock()
        let entry = pendingRPCs.removeValue(forKey: requestId)
        rpcLock.unlock()
        entry?.timeoutWork.cancel()
        entry?.completion(response)
    }

    private func failAllPendingRPCs() {
        rpcLock.lock()
        let all = pendingRPCs
        pendingRPCs.removeAll()
        rpcLock.unlock()
        for (_, entry) in all {
            entry.timeoutWork.cancel()
            entry.completion(nil)
        }
    }

    // MARK: - Inbound Dispatch (Host -> Worker)

    private func handleHostMessageLocked(_ message: UIWorkerMessage) {
        if case .rpcResponse(let payload) = message.kind {
            if let reqId = message.requestId {
                completeRPC(requestId: reqId, response: payload)
            }
            return
        }

        let seq = message.commandSeq
        DispatchQueue.main.async { [weak self] in
            self?.handleHostMessageOnMain(message.kind, commandSeq: seq)
        }
    }

    private func handleHostMessageOnMain(_ kind: UIWorkerMessageKind, commandSeq: UInt64?) {
        if let seq = commandSeq, seq > lastHostCommandSeq {
            lastHostCommandSeq = seq
            awaitingExitApproval = false
            lastActivityAt = Date()
        }

        switch kind {
        case .helloAck(let sync, let keepAwake, let notificationCount, let isReencrypting):
            SyncManager.shared.applyWorkerSyncSnapshot(sync)
            KeepAwakeManager.shared.applyWorkerSnapshot(keepAwake)
            NotificationManager.shared.applyWorkerNotificationCount(notificationCount)
            ClipboardManager.shared.applyWorkerReencryptionState(isReencrypting)

        case .exitApproved:
            performCleanShutdownOnMain()

        case .syncState(let sync):
            SyncManager.shared.applyWorkerSyncSnapshot(sync)
            controlPanelStorage?.refreshSnapshots()

        case .keepAwakeState(let keepAwake):
            KeepAwakeManager.shared.applyWorkerSnapshot(keepAwake)

        case .historyChanged:
            ClipboardManager.shared.handleWorkerHistoryChanged()
            controlPanelStorage?.refreshHistory()

        case .notificationsChanged(let count):
            NotificationManager.shared.applyWorkerNotificationCount(count)
            controlPanelStorage?.refreshSnapshots()

        case .snippetsChanged:
            SnippetManager.shared.reloadFromDisk(reregisterHotKeys: false)
            controlPanelStorage?.refreshSnapshots()

        case .lastSentDeviceChanged:
            UserDefaults.standard.synchronize()
            NotificationCenter.default.post(name: .lastSentDeviceDidChange, object: PreferencesManager.shared.lastSentDevice)

        case .passwordOptionsChanged:
            UserDefaults.standard.synchronize()
            NotificationCenter.default.post(name: .passwordOptionsDidChange, object: PreferencesManager.shared.passwordOptions)

        case .historyEncryptionFinished:
            UserDefaults.standard.synchronize()
            ClipboardManager.shared.applyWorkerReencryptionState(false)
            NotificationCenter.default.post(name: .historyEncryptionDidFinish, object: nil)

        case .toggleControlPanel(let anchor, let previousAppPID):
            noteActivity()
            let panel = ensureControlPanel()
            if panel.isVisible {
                panel.dismiss()
            } else {
                panel.show(anchorRect: anchor.cgRect, previousAppPID: previousAppPID)
            }

        case .showControlPanel(let anchor, let previousAppPID):
            noteActivity()
            ensureControlPanel().show(anchorRect: anchor.cgRect, previousAppPID: previousAppPID)

        case .dismissControlPanel:
            controlPanelStorage?.dismiss()

        case .showMainWindow(let sectionRaw, let initialQuery, let settingsPage, let devicesPage, let toolsPage):
            noteActivity()
            AppWindowPresentation.activateApplication()
            if let settingsPage {
                MainWindow.shared.showSettings(page: settingsPage.isEmpty ? nil : settingsPage)
            } else if let devicesPage {
                let page: DevicesPage
                switch devicesPage {
                case "lan": page = .lan
                case "relay": page = .relay
                case "screenControl": page = .screenControl
                case "diagnostics": page = .diagnostics
                default: page = .devices
                }
                MainWindow.shared.showDevices(page: page)
            } else if let toolsPage {
                let page: WordWorkspacePage
                switch toolsPage {
                case "book": page = .book
                case "utilities": page = .utilities
                case "keepAwake": page = .keepAwake
                default: page = .lookup
                }
                MainWindow.shared.showTools(page)
            } else if let initialQuery {
                MainWindow.shared.showHistory(initialQuery: initialQuery)
            } else if let section = MainWindowSection(rawValue: sectionRaw) {
                if section == .notifications {
                    MainWindow.shared.showNotifications()
                } else {
                    MainWindow.shared.show(section)
                }
            } else {
                MainWindow.shared.show(.history)
            }

        case .showOnboarding:
            noteActivity()
            AppWindowPresentation.activateApplication()
            OnboardingWindow.shared.show()

        case .startCapture(let modeRaw, let fromMenu, let previousAppPID):
            noteActivity()
            let mode: ScreenshotSessionCoordinator.Mode
            switch modeRaw {
            case "window": mode = .window
            case "fullscreen": mode = .fullscreen
            default: mode = .region
            }
            MainActor.assumeIsolated {
                ScreenshotSessionCoordinator.shared.startCapture(
                    mode: mode,
                    fromMenu: fromMenu,
                    previousAppPID: previousAppPID
                )
            }

        case .showFolderMenu(let folderIdString, let mouseX, let mouseY):
            noteActivity()
            SnippetManager.shared.reloadFromDisk(reregisterHotKeys: false)
            guard let uuid = UUID(uuidString: folderIdString),
                  let folder = SnippetManager.shared.folders.first(where: { $0.id == uuid }) else { return }
            let menu = buildFolderMenu(for: folder)
            activeMenuTrackingCount += 1
            defer {
                activeMenuTrackingCount = max(0, activeMenuTrackingCount - 1)
                noteActivity()
            }
            menu.popUp(positioning: nil, at: NSPoint(x: mouseX, y: mouseY), in: nil)

        default:
            break
        }
    }

    // MARK: - Control Panel & Actions

    private func ensureControlPanel() -> MenuBarPanelController {
        if let existing = controlPanelStorage { return existing }
        MenuBarOverflowManager.shared.start()
        let panel = MenuBarPanelController()
        panel.onAction = { [weak self] action in
            self?.performPanelAction(action)
        }
        panel.onVisibilityChanged = { [weak self] visible in
            self?.noteActivity()
            self?.sendOneWay(.panelVisibilityChanged(visible: visible))
        }
        controlPanelStorage = panel
        return panel
    }

    private func performPanelAction(_ action: MenuBarPanelModel.Action) {
        noteActivity()
        switch action {
        case .search(let query):
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showHistory(initialQuery: query)
        case .snippets:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.show(.snippets)
        case .preferences:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showSettings()
        case .syncSettings:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showDevices(page: .devices)
        case .notifications:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showNotifications()
        case .word:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showTools(.lookup)
        case .wordBook:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showTools(.book)
        case .password:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showTools(.utilities)
        case .toggleKeepAwake:
            if !KeepAwakeManager.shared.toggle() {
                controlPanelStorage?.model.notice = L10n.t(.keepAwakeFailed)
            } else {
                controlPanelStorage?.model.notice = nil
            }
        case .keepAwakeSettings:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showTools(.keepAwake)
        case .region:
            MainActor.assumeIsolated { ScreenshotSessionCoordinator.shared.startCapture(mode: .region, fromMenu: true) }
        case .window:
            MainActor.assumeIsolated { ScreenshotSessionCoordinator.shared.startCapture(mode: .window, fromMenu: true) }
        case .fullscreen:
            MainActor.assumeIsolated { ScreenshotSessionCoordinator.shared.startCapture(mode: .fullscreen, fromMenu: true) }
        case .screenshotSettings:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showSettings(page: ScreenshotSettingsView.pagePrefix + "capture")
        case .permission:
            DispatchQueue.main.async {
                AccessibilityManager.requestSystemPrompt()
                AccessibilityManager.openSettings()
            }
        case .sendText(let peerID):
            DeviceSendDialogs.sendText(to: peerID)
        case .sendFile(let peerID):
            DeviceSendDialogs.sendFile(to: peerID)
        }
    }

    // MARK: - Folder Hotkey Menu

    private func buildFolderMenu(for folder: SnippetFolder) -> NSMenu {
        let menu = AppMenuStyle.menu()
        let search = folderActionItem(L10n.t(.searchHistory), symbol: "magnifyingglass", action: #selector(folderOpenSearch))
        if PreferencesManager.shared.isSearchGlobalShortcutEnabled {
            AppMenuStyle.applyShortcut(PreferencesManager.shared.searchHistoryShortcut, to: search)
        }
        menu.addItem(search)
        let randomPassword = folderActionItem(L10n.t(.quickRandomPassword), symbol: "key.horizontal",
                                              action: #selector(folderGeneratePassword))
        let passwordSummary = PreferencesManager.shared.passwordOptions.summary(
            chinese: PreferencesManager.shared.appLanguage == .zh
        )
        randomPassword.toolTip = L10n.format(.quickRandomPasswordHint, passwordSummary)
        menu.addItem(randomPassword)
        if let lastDevice = QuickDeviceSender.resolvedLastSentDevice() {
            let sendTitle = L10n.format(.quickSendToLastDevice, AppMenuStyle.compactTitle(lastDevice.displayName))
            let sendItem = folderActionItem(sendTitle, symbol: "paperplane", action: #selector(folderQuickSend))
            let chinese = PreferencesManager.shared.appLanguage == .zh
            sendItem.toolTip = QuickClipboardSendPayload.read()?.summary(chinese: chinese)
                ?? L10n.t(.quickSendDefaultHint)
            menu.addItem(sendItem)
        }
        menu.addItem(.separator())
        menu.addItem(AppMenuStyle.header(AppMenuStyle.compactTitle(folder.title)))
        if folder.snippets.isEmpty {
            menu.addItem(AppMenuStyle.detail(L10n.t(.noSnippets)))
        }
        for (index, snippet) in folder.snippets.enumerated() {
            let item = folderActionItem(AppMenuStyle.compactTitle(snippet.title), symbol: "text.alignleft",
                                        action: #selector(folderSnippetClicked(_:)),
                                        key: index < 10 ? "\((index + 1) % 10)" : "")
            item.representedObject = SnippetMenuReference(snippetId: snippet.id)
            item.toolTip = snippet.title
            menu.addItem(item)
        }
        return menu
    }

    private func folderActionItem(_ title: String, symbol: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title.replacingOccurrences(of: "...", with: "…"), action: action, keyEquivalent: key)
        item.target = self
        item.image = AppMenuStyle.icon(symbol)
        return item
    }

    @objc private func folderOpenSearch() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.show(.history)
    }

    @objc private func folderGeneratePassword() {
        let password = PasswordGenerator.generateQuick(options: PreferencesManager.shared.passwordOptions)
        guard !password.isEmpty else { return }
        ClipboardManager.shared.copyToPasteboard(.text(password))
    }

    @objc private func folderQuickSend() {
        guard let target = QuickDeviceSender.resolvedLastSentDevice() else { return }
        QuickDeviceSender.sendCurrentClipboard(to: target) { result in
            switch result {
            case .success: break
            case .failure(.emptyClipboard): DeviceSendDialogs.showSendFailedAlert(detail: L10n.t(.quickSendEmptyClipboard))
            case .failure(.folderPreparationFailed): DeviceSendDialogs.showSendFailedAlert(detail: L10n.t(.folderSendPreparationFailed))
            case .failure(.sendFailed): DeviceSendDialogs.showSendFailedAlert()
            }
        }
    }

    @objc private func folderSnippetClicked(_ sender: NSMenuItem) {
        if let reference = sender.representedObject as? SnippetMenuReference,
           let snippet = SnippetManager.shared.snippet(id: reference.snippetId) {
            ClipboardManager.shared.copyToPasteboard(.text(snippet.content))
        }
    }

    // MARK: - Main Menu (UI Worker owns all regular windows)

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        let preferencesItem = NSMenuItem(
            title: L10n.t(.preferences) + "…",
            action: #selector(openPreferencesFromMenu),
            keyEquivalent: ","
        )
        preferencesItem.target = self
        appMenu.addItem(preferencesItem)
        appMenu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(
            title: L10n.t(.quitClipy),
            action: #selector(quitWholeApplication),
            keyEquivalent: "q"
        )
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: L10n.t(.editMenu))
        editMenu.addItem(NSMenuItem(title: L10n.t(.undo), action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: L10n.t(.redo), action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: L10n.t(.cut), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: L10n.t(.copy), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: L10n.t(.paste), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: L10n.t(.selectAll), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: PreferencesManager.shared.appLanguage == .zh ? "窗口" : "Window")
        MainWindow.makeWindowMenuItems(target: self, action: #selector(showMainWindowSection(_:)))
            .forEach(windowMenu.addItem)
        windowMenu.addItem(NSMenuItem.separator())
        windowMenu.addItem(NSMenuItem(
            title: PreferencesManager.shared.appLanguage == .zh ? "关闭窗口" : "Close Window",
            action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"
        ))
        windowMenuItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func openPreferencesFromMenu() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.showSettings()
    }

    @objc private func showMainWindowSection(_ sender: NSMenuItem) {
        guard let section = MainWindow.section(forMenuTag: sender.tag) else { return }
        MainWindow.shared.show(section)
    }

    @objc private func quitWholeApplication() {
        sendOneWay(.quitApp)
    }

    @objc private func languageDidChange() {
        setupMainMenu()
    }
}
