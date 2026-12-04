import AppKit

class MenuController: NSObject {
    private var statusItem: NSStatusItem!
    private var controlPanelStorage: MenuBarPanelController?
    private var controlPanel: MenuBarPanelController {
        if let controlPanelStorage { return controlPanelStorage }
        let panel = MenuBarPanelController()
        panel.onAction = { [weak self] action in self?.performPanelAction(action) }
        panel.onVisibilityChanged = { [weak self] visible in
            self?.statusItem.button?.state = visible ? .on : .off
        }
        controlPanelStorage = panel
        return panel
    }
    private let clipboardManager = ClipboardManager.shared
    private let snippetManager = SnippetManager.shared

    /// Skip idle memory reclamation while the control panel is visible.
    var isMenuBarMenuOpen: Bool {
        ClipyProcessRole.isResidentHost ? UIWorkerHost.shared.isControlPanelVisible : (controlPanelStorage?.isVisible == true)
    }
    /// The live instance (MenuController is created by AppDelegate, not a
    /// singleton). The idle memory monitor reads the panel visibility through
    /// it, from the main thread only.
    private(set) static weak var active: MenuController?

    override init() {
        super.init()
        MenuController.active = self
        setupStatusItem()
        if ClipyProcessRole.isResidentHost {
            UIWorkerHost.shared.onPanelVisibilityChanged = { [weak self] visible in
                self?.statusItem.button?.state = visible ? .on : .off
            }
        } else {
            MenuBarOverflowManager.shared.start()
        }
        setupClipboardObserver()
        setupSnippetObserver()
        setupHotKeyObserver()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(registerGlobalHotKeys),
            name: .globalHotKeysShouldRegister,
            object: nil
        )
        registerGlobalHotKeys()
        NotificationManager.shared.onNotificationsChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.refreshControlPanel()
            }
        }
    }
    
    private func setupHotKeyObserver() {
        snippetManager.onHotKeyTriggered = { [weak self] item in
            if let snippet = item as? Snippet {
                self?.clipboardManager.copyToPasteboard(.text(snippet.content))
            } else if let folder = item as? SnippetFolder {
                self?.showFolderMenu(folder)
            }
        }
    }
    
    private func showFolderMenu(_ folder: SnippetFolder) {
        if ClipyProcessRole.isResidentHost {
            UIWorkerHost.shared.showFolderMenu(folderId: folder.id, mouseLocation: NSEvent.mouseLocation)
            return
        }
        let menu = buildSnippetSubmenu(for: folder)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    func buildSnippetSubmenu(for folder: SnippetFolder) -> NSMenu {
        let menu = AppMenuStyle.menu()
        let search = actionItem(L10n.t(.searchHistory), symbol: "magnifyingglass", action: #selector(openSearch))
        if PreferencesManager.shared.isSearchGlobalShortcutEnabled {
            AppMenuStyle.applyShortcut(PreferencesManager.shared.searchHistoryShortcut, to: search)
        }
        menu.addItem(search)
        let randomPassword = actionItem(L10n.t(.quickRandomPassword), symbol: "key.horizontal",
                                        action: #selector(generateRandomPasswordFromMenu))
        let passwordSummary = PreferencesManager.shared.passwordOptions.summary(
            chinese: PreferencesManager.shared.appLanguage == .zh
        )
        randomPassword.toolTip = L10n.format(.quickRandomPasswordHint, passwordSummary)
        menu.addItem(randomPassword)
        if let lastDevice = QuickDeviceSender.resolvedLastSentDevice() {
            let sendTitle = L10n.format(.quickSendToLastDevice, AppMenuStyle.compactTitle(lastDevice.displayName))
            let sendItem = actionItem(sendTitle, symbol: "paperplane", action: #selector(sendClipboardToLastDeviceFromMenu))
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
            let item = actionItem(AppMenuStyle.compactTitle(snippet.title), symbol: "text.alignleft",
                                  action: #selector(menuItemClicked(_:)), key: index < 10 ? "\((index + 1) % 10)" : "")
            item.representedObject = SnippetMenuReference(snippetId: snippet.id)
            item.toolTip = snippet.title
            menu.addItem(item)
        }

        return menu
    }

    private func setupSnippetObserver() {
        snippetManager.onSnippetsChanged = { [weak self] _ in
            self?.refreshControlPanel()
        }
    }
    
    /// 固定 autosaveName：系统按它记住位置（⌘ 拖动后的位置也会保留）。
    private static let statusItemAutosaveName = "ClipyStatusItem"
    private static let statusItemPositionSeededKey = "clipy.statusItemRightmostSeeded"

    private func setupStatusItem() {
        // 首次启动预置系统的 "NSStatusItem Preferred Position <name>"（离屏幕右缘的距离，越小越靠右），
        // 让图标尽量排在最右侧（系统控制中心/时钟仍由 macOS 固定在最右）。只写一次，之后尊重用户拖动。
        let defaults = UserDefaults.standard
        let positionKey = "NSStatusItem Preferred Position \(Self.statusItemAutosaveName)"
        if !defaults.bool(forKey: Self.statusItemPositionSeededKey) {
            defaults.set(1, forKey: positionKey)
            defaults.set(true, forKey: Self.statusItemPositionSeededKey)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = Self.statusItemAutosaveName

        if let button = statusItem.button {
            // Static alpha-only CoreGraphics template bitmap: avoids loading CoreSVG /
            // SF Symbols catalogs and wide-gamut ColorSync LUTs (~2–6 MB saved in the
            // resident agent) while matching the native monochrome clipboard silhouette.
            button.image = Self.makeStatusBarClipboardIcon()
            button.image?.isTemplate = true
            button.image?.accessibilityDescription = "Clipy"
            button.target = self
            button.action = #selector(statusButtonClicked(_:))
            button.sendAction(on: [.leftMouseUp])
        }

        SyncManager.shared.onDevicesChanged = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.controlPanelStorage?.refreshSnapshots()
            }
        }
    }

    /// 18×18 pt (@2x 36×36 px) alpha-only monochrome template clipboard glyph.
    private static func makeStatusBarClipboardIcon() -> NSImage {
        let width = 36
        let height = 36
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else {
            return NSImage(size: NSSize(width: 18, height: 18))
        }
        ctx.setShouldAntialias(true)
        ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
        ctx.setFillColor(gray: 1.0, alpha: 1.0)

        // Outer clipboard board (rounded rect, stroked 2.6 px at @2x = 1.3 pt)
        let board = CGRect(x: 7.5, y: 4.5, width: 21.0, height: 24.5)
        let boardPath = CGPath(roundedRect: board, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
        ctx.addPath(boardPath)
        ctx.setLineWidth(2.6)
        ctx.strokePath()

        // Clear notch at top center where the clip sits, then draw the rounded clip cap.
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(CGRect(x: 12.5, y: 26.5, width: 11.0, height: 5.5))
        ctx.restoreGState()

        let clip = CGRect(x: 13.0, y: 26.5, width: 10.0, height: 5.2)
        let clipPath = CGPath(roundedRect: clip, cornerWidth: 2.4, cornerHeight: 2.4, transform: nil)
        ctx.addPath(clipPath)
        ctx.setLineWidth(2.4)
        ctx.strokePath()

        // Two subtle lines representing clipboard content
        ctx.setLineWidth(2.2)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: 12.5, y: 19.0))
        ctx.addLine(to: CGPoint(x: 23.5, y: 19.0))
        ctx.move(to: CGPoint(x: 12.5, y: 13.0))
        ctx.addLine(to: CGPoint(x: 20.5, y: 13.0))
        ctx.strokePath()

        guard let cgImage = ctx.makeImage() else {
            return NSImage(size: NSSize(width: 18, height: 18))
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: 18, height: 18))
        image.isTemplate = true
        return image
    }

    private func anchorRect(for button: NSStatusBarButton) -> CGRect? {
        guard let buttonWindow = button.window else { return nil }
        return buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
    }

    func showControlPanel() {
        guard let button = statusItem.button else { return }
        if ClipyProcessRole.isResidentHost {
            guard let rect = anchorRect(for: button) else { return }
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            UIWorkerHost.shared.showControlPanel(anchorRect: rect, previousAppPID: frontPID)
            return
        }
        controlPanel.show(from: button)
    }

    @objc private func statusButtonClicked(_ sender: NSStatusBarButton) {
        if ClipyProcessRole.isResidentHost {
            guard let rect = anchorRect(for: sender) else { return }
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            UIWorkerHost.shared.toggleControlPanel(anchorRect: rect, previousAppPID: frontPID)
            return
        }
        controlPanel.toggle(from: sender)
    }

    private func performPanelAction(_ action: MenuBarPanelModel.Action) {
        switch action {
        case .search(let query):
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showHistory(initialQuery: query)
        case .snippets: openSnippetEditor()
        case .preferences: openPreferences()
        case .syncSettings:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showDevices(page: .devices)
        case .notifications: openNotifications()
        case .word: openWordLookup()
        case .wordBook: openWordBook()
        case .password: openPasswordGenerator()
        case .toggleKeepAwake:
            if !KeepAwakeManager.shared.toggle() {
                controlPanelStorage?.model.notice = L10n.t(.keepAwakeFailed)
            } else {
                controlPanelStorage?.model.notice = nil
            }
        case .keepAwakeSettings:
            AppWindowPresentation.activateApplication()
            MainWindow.shared.showTools(.keepAwake)
        case .region: startScreenshotRegion()
        case .window: startScreenshotWindow()
        case .fullscreen: startScreenshotFullscreen()
        case .screenshotSettings: openScreenshotPreferences()
        case .permission: grantOverflowPermission()
        case .sendText(let peerID):
            sendText(to: peerID)
        case .sendFile(let peerID):
            sendFile(to: peerID)
        }
    }

    private func setupClipboardObserver() {
        clipboardManager.onHistoryChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.refreshControlPanel()
            }
        }
    }

    private func refreshControlPanel() {
        controlPanelStorage?.refreshHistory()
        controlPanelStorage?.refreshSnapshots()
    }

    private func grantOverflowPermission() {
        DispatchQueue.main.async {
            AccessibilityManager.requestSystemPrompt()
            AccessibilityManager.openSettings()
        }
    }

    private func actionItem(_ title: String, symbol: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title.replacingOccurrences(of: "...", with: "…"), action: action, keyEquivalent: key)
        item.target = self
        item.image = AppMenuStyle.icon(symbol)
        return item
    }

    @objc private func menuItemClicked(_ sender: NSMenuItem) {
        if let reference = sender.representedObject as? SnippetMenuReference,
           let snippet = snippetManager.snippet(id: reference.snippetId) {
            clipboardManager.copyToPasteboard(.text(snippet.content))
        }
    }

    @objc private func generateRandomPasswordFromMenu() {
        let password = PasswordGenerator.generateQuick(options: PreferencesManager.shared.passwordOptions)
        guard !password.isEmpty else { return }
        clipboardManager.copyToPasteboard(.text(password))
    }

    @objc private func sendClipboardToLastDeviceFromMenu() {
        guard let target = QuickDeviceSender.resolvedLastSentDevice() else { return }
        QuickDeviceSender.sendCurrentClipboard(to: target) { result in
            switch result {
            case .success:
                break
            case .failure(.emptyClipboard):
                Self.showSendFailedAlert(detail: L10n.t(.quickSendEmptyClipboard))
            case .failure(.folderPreparationFailed):
                Self.showSendFailedAlert(detail: L10n.t(.folderSendPreparationFailed))
            case .failure(.sendFailed):
                Self.showSendFailedAlert()
            }
        }
    }

    func sendText(to peerId: String) {
        DeviceSendDialogs.sendText(to: peerId)
    }

    func sendFile(to peerId: String) {
        DeviceSendDialogs.sendFile(to: peerId)
    }

    private static func showSendFailedAlert(detail: String? = nil) {
        DeviceSendDialogs.showSendFailedAlert(detail: detail)
    }
    
    @objc private func openNotifications() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.showNotifications()
    }

    @objc private func openPreferences() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.showSettings()
    }

    @objc private func openScreenshotPreferences() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.showSettings(page: ScreenshotSettingsView.pagePrefix + "capture")
    }
    
    @objc private func openSnippetEditor() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.show(.snippets)
    }
    
    @objc private func openSearch() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.show(.history)
    }

    @objc private func openWordBook() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.showTools(.book)
    }

    @objc private func openWordLookup() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.showTools(.lookup)
    }

    @objc private func openPasswordGenerator() {
        AppWindowPresentation.activateApplication()
        MainWindow.shared.showTools(.utilities)
    }

    @objc private func registerGlobalHotKeys() {
        _ = registerGlobalHotKeysAndReturnWordStatus()
    }

    @discardableResult
    func registerGlobalHotKeysAndReturnWordStatus() -> Bool {
        SearchGlobalHotKeyManager.register()
        let wordOK = WordGlobalHotKeyManager.register()
        ScreenshotGlobalHotKeyManager.register()
        return wordOK
    }

    @objc private func startScreenshotRegion() {
        MainActor.assumeIsolated { ScreenshotSessionCoordinator.shared.startCapture(mode: .region, fromMenu: true) }
    }

    @objc private func startScreenshotWindow() {
        MainActor.assumeIsolated { ScreenshotSessionCoordinator.shared.startCapture(mode: .window, fromMenu: true) }
    }

    @objc private func startScreenshotFullscreen() {
        MainActor.assumeIsolated { ScreenshotSessionCoordinator.shared.startCapture(mode: .fullscreen, fromMenu: true) }
    }

}
