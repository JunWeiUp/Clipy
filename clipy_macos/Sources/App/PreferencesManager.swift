import AppKit
import Foundation

class PreferencesManager {
    static let shared = PreferencesManager()
    
    private let defaults: UserDefaults = {
        #if CLIPY_CORE_TESTS
        if let directory = ProcessInfo.processInfo.environment["CLIPY_WINDOW_SNAPSHOT_DIR"] {
            let name = "clipy.snapshot." + String(directory.hashValue)
            let fixture = UserDefaults(suiteName: name)!
            fixture.removePersistentDomain(forName: name)
            fixture.register(defaults: ["appLanguage": "zh", "deviceName": "Example Mac", "syncPeerId": "fixture-peer", "excludedApps": ["example.private"], "manualSyncPeers": [], "authorizedPeerIds": [], "clipboardSyncPeerIds": [], "notificationSyncPeerIds": [], "authorizedPeerIdsMigrated": true, "dualSyncAuthMigrated": true])
            return fixture
        }
        #endif
        return .standard
    }()
    private let historyLimitKey = "historyLimit"
    private let historyLoadCountKey = "historyLoadCount"
    private let excludedAppsKey = "excludedApps"
    private let historyRetentionDaysKey = "historyRetentionDays"
    private let syncEnabledKey = "syncEnabled"
    private let syncPortKey = "syncPort"
    /// New key on purpose: the old `syncSecret` slot could hold a per-install
    /// random value that was never used for anything, and reading it as a
    /// pairing secret would derive a key no other device shares.
    private let authorizedDevicesKey = "authorizedDevices"
    private let authorizedPeerIdsKey = "authorizedPeerIds"
    private let clipboardSyncPeerIdsKey = "clipboardSyncPeerIds"
    private let notificationSyncPeerIdsKey = "notificationSyncPeerIds"
    private let syncPeerIdKey = "syncPeerId"
    private let authorizedPeerIdsMigratedKey = "authorizedPeerIdsMigrated"
    private let dualSyncAuthMigratedKey = "dualSyncAuthMigrated"
    private let deviceNameKey = "deviceName"
    private let appLanguageKey = "appLanguage"
    private let launchAtLoginKey = "launchAtLogin"
    private let keepAwakeEnabledKey = "keepAwakeEnabled"
    private let historyEncryptionEnabledKey = "historyEncryptionEnabled"
    private let historyImageOCRIndexingKey = "historyImageOCRIndexing"
    private let searchGlobalShortcutEnabledKey = "searchGlobalShortcutEnabled"
    private let searchHistoryShortcutKey = "searchHistoryShortcut"
    private let screenshotShortcutEnabledKey = "screenshotShortcutEnabled"
    private let screenshotShortcutKey = "screenshotShortcut"
    private let screenshotDefaultModeKey = "screenshotDefaultMode"
    private let screenshotMagnifierEnabledKey = "screenshotMagnifierEnabled"
    private let screenshotElementSnapEnabledKey = "screenshotElementSnapEnabled"
    private let screenshotAutoSaveEnabledKey = "screenshotAutoSaveEnabled"
    private let screenshotSaveDirectoryKey = "screenshotSaveDirectory"
    private let screenshotResolutionKey = "screenshotResolution"
    private let screenshotPostCaptureActionKey = "screenshotPostCaptureAction"
    private let screenshotOCRLanguageKey = "screenshotOCRLanguage"
    private let screenshotTextFontSizeKey = "screenshotTextFontSize"
    private let screenshotTextBoldKey = "screenshotTextBold"
    private let screenshotTextItalicKey = "screenshotTextItalic"
    private let screenshotTextUnderlineKey = "screenshotTextUnderline"
    private let screenshotTextBackgroundEnabledKey = "screenshotTextBackgroundEnabled"
    
    /// `Host.current().localizedName` can hit mDNS/DNS resolution and block for
    /// seconds. The device name is read on hot paths (every sync handshake and
    /// menu build), so resolve it at most once per launch.
    private static let fallbackDeviceName: String = {
        // gethostname()-backed, unlike Host.current() — strip the ".local" suffix
        // and turn the hyphens Bonjour inserts back into spaces.
        let shortName = ProcessInfo.processInfo.hostName
            .components(separatedBy: ".")
            .first?
            .replacingOccurrences(of: "-", with: " ") ?? ""
        return shortName.isEmpty ? "Mac" : shortName
    }()

    /// Local-only opt-in; never synchronized to other devices.
    var menuBarOverflowEnabled: Bool {
        get { defaults.bool(forKey: "menuBarOverflowEnabled") }
        set { defaults.set(newValue, forKey: "menuBarOverflowEnabled") }
    }

    /// Local-only power assertion preference; never synchronized to other devices.
    /// Legacy single switch (≤ v1.0.41). Read once to migrate into `keepAwakeSessionData`.
    var keepAwakeEnabled: Bool {
        get { defaults.bool(forKey: keepAwakeEnabledKey) }
        set { defaults.set(newValue, forKey: keepAwakeEnabledKey) }
    }

    /// JSON-encoded `KeepAwakeSettings` (mode, last duration, power conditions, behaviour).
    var keepAwakeSettingsData: Data? {
        get { defaults.data(forKey: "keepAwakeSettings") }
        set { defaults.set(newValue, forKey: "keepAwakeSettings") }
    }

    /// JSON-encoded active `KeepAwakeSession`; nil when Keep Awake is off.
    var keepAwakeSessionData: Data? {
        get { defaults.data(forKey: "keepAwakeSession") }
        set {
            if let newValue { defaults.set(newValue, forKey: "keepAwakeSession") }
            else { defaults.removeObject(forKey: "keepAwakeSession") }
        }
    }

    func hasKeepAwakeSessionKey() -> Bool { defaults.object(forKey: "keepAwakeSession") != nil }

    var deviceName: String {
        get { defaults.string(forKey: deviceNameKey) ?? Self.fallbackDeviceName }
        set { defaults.set(newValue, forKey: deviceNameKey) }
    }

    var appAppearance: AppAppearancePreference {
        get { AppAppearancePreference.read(from: defaults) }
        set {
            newValue.store(in: defaults)
            newValue.apply()
            if ClipyProcessRole.isUIWorker {
                defaults.synchronize()
                UIWorkerClient.shared.sendOneWay(.preferencesChanged(topics: ["appearance"]))
            }
        }
    }

    /// 密码工具中配置的随机密码生成偏好（供密码工具与片段快捷悬浮窗共享）。
    var passwordOptions: PasswordOptions {
        get { PasswordOptionsStore.load(from: defaults) }
        set {
            let normalized = newValue.clamped()
            guard PasswordOptionsStore.load(from: defaults) != normalized else { return }
            PasswordOptionsStore.save(normalized, to: defaults)
            NotificationCenter.default.post(name: .passwordOptionsDidChange, object: normalized)
            if ClipyProcessRole.isUIWorker {
                defaults.synchronize()
                UIWorkerClient.shared.sendOneWay(.preferencesChanged(topics: ["passwordOptions"]))
            }
        }
    }

    /// 最近一次成功发送过内容的设备；从未发送过时为 nil（快捷发送按钮隐藏）。
    var lastSentDevice: LastSentDevice? {
        get { LastSentDeviceStore.load(from: defaults) }
        set {
            guard LastSentDeviceStore.load(from: defaults) != newValue else { return }
            LastSentDeviceStore.save(newValue, to: defaults)
            NotificationCenter.default.post(name: .lastSentDeviceDidChange, object: newValue)
            if ClipyProcessRole.isUIWorker {
                defaults.synchronize()
                UIWorkerClient.shared.sendOneWay(.preferencesChanged(topics: ["lastSentDevice"]))
            }
        }
    }

    var appLanguage: AppLanguage {
        get {
            guard let rawValue = defaults.string(forKey: appLanguageKey),
                  let language = AppLanguage(rawValue: rawValue) else {
                return AppLanguage.systemDefault
            }
            return language
        }
        set {
            guard appLanguage != newValue else { return }
            defaults.set(newValue.rawValue, forKey: appLanguageKey)
            NotificationCenter.default.post(name: .appLanguageDidChange, object: nil)
            if ClipyProcessRole.isUIWorker {
                defaults.synchronize()
                UIWorkerClient.shared.sendOneWay(.preferencesChanged(topics: ["language"]))
            }
        }
    }
    
    var historyLimit: Int {
        get { defaults.integer(forKey: historyLimitKey) == 0 ? 1000 : defaults.integer(forKey: historyLimitKey) }
        set { defaults.set(newValue, forKey: historyLimitKey) }
    }

    /// 每次从磁盘加载到内存的历史条数（默认 100）
    var historyLoadCount: Int {
        get {
            let value = defaults.integer(forKey: historyLoadCountKey)
            return value == 0 ? 100 : value
        }
        set { defaults.set(newValue, forKey: historyLoadCountKey) }
    }
    
    /// Days to keep unpinned history; 0 keeps it forever.
    var historyRetentionDays: Int {
        get { defaults.integer(forKey: historyRetentionDaysKey) }
        set { defaults.set(max(0, newValue), forKey: historyRetentionDaysKey) }
    }

    var excludedApps: [String] {
        get { defaults.stringArray(forKey: excludedAppsKey) ?? ["com.agilebits.onepassword7", "com.apple.keychainaccess"] }
        set {
            defaults.set(newValue, forKey: excludedAppsKey)
            if ClipyProcessRole.isUIWorker {
                defaults.synchronize()
                UIWorkerClient.shared.sendOneWay(.preferencesChanged(topics: ["excludedApps"]))
            }
        }
    }

    var isSyncEnabled: Bool {
        get { defaults.bool(forKey: syncEnabledKey) }
        set { defaults.set(newValue, forKey: syncEnabledKey) }
    }

    var syncPort: Int {
        get { 
            let port = defaults.integer(forKey: syncPortKey)
            return port == 0 ? 5566 : port
        }
        set { defaults.set(newValue, forKey: syncPortKey) }
    }

    var syncPeerId: String {
        get {
            if let id = defaults.string(forKey: syncPeerIdKey), !id.isEmpty, Self.isValidUuid(id) {
                return id
            }
            // Regenerate if empty OR not a canonical UUID. Protocol-v1 stored
            // peerId as "Android-<8hex>" / "iOS-<8hex>"; those legacy values
            // revive verbatim and corrupt session identity (adoptSession dedup,
            // role arbitration, auth lists).
            if let stale = defaults.string(forKey: syncPeerIdKey), !stale.isEmpty {
                pruneLegacyAuthorizedPeerIds(oldPeerId: stale)
                appLog("syncPeerId invalid format, regenerating: \(stale)", level: .warning)
            }
            let id = UUID().uuidString
            defaults.set(id, forKey: syncPeerIdKey)
            pruneLegacyAuthorizedPeerIds()
            return id
        }
    }

    /// Canonical UUID v4 format: 8-4-4-4-12 hex digits with hyphens.
    static let uuidPattern: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
    }()

    static func isValidUuid(_ id: String) -> Bool {
        let range = NSRange(id.startIndex..., in: id)
        return uuidPattern.firstMatch(in: id, options: [], range: range) != nil
    }

    /// Remove legacy non-UUID entries (e.g. "Android-066f3806", raw display names)
    /// from all three auth lists. These point at identities that no longer exist
    /// after peerId regeneration or protocol-v1→v2 upgrade, and would silently
    /// block fanout to the real peer (which now has a proper UUID).
    func pruneLegacyAuthorizedPeerIds(oldPeerId: String? = nil) {
        func prune(_ key: String) {
            let list = defaults.stringArray(forKey: key) ?? []
            let kept = list.filter { Self.isValidUuid($0) && $0 != oldPeerId }
            if kept.count != list.count {
                defaults.set(kept, forKey: key)
            }
        }
        prune(clipboardSyncPeerIdsKey)
        prune(notificationSyncPeerIdsKey)
        prune(authorizedPeerIdsKey)
        // Legacy v1 list stored display names, never valid peerIds — clear once.
        if defaults.object(forKey: authorizedDevicesKey) != nil {
            defaults.removeObject(forKey: authorizedDevicesKey)
        }
    }

    /// Union of clipboard + notification outbound targets (stale UI / discovery hints).
    var authorizedPeerIds: [String] {
        get {
            migrateDualSyncAuthIfNeeded()
            return Array(Set(clipboardSyncPeerIds).union(notificationSyncPeerIds)).sorted()
        }
        set {
            // Legacy single-list writes apply to both capabilities.
            clipboardSyncPeerIds = newValue
            notificationSyncPeerIds = newValue
            defaults.set(newValue, forKey: authorizedPeerIdsKey)
        }
    }

    /// Peers this device may push clipboard/history to (outbound only).
    var clipboardSyncPeerIds: [String] {
        get {
            migrateDualSyncAuthIfNeeded()
            return defaults.stringArray(forKey: clipboardSyncPeerIdsKey) ?? []
        }
        set {
            defaults.set(newValue, forKey: clipboardSyncPeerIdsKey)
            syncAuthorizedPeerIdsUnion()
        }
    }

    /// Peers this device may push notifications to (outbound only).
    var notificationSyncPeerIds: [String] {
        get {
            migrateDualSyncAuthIfNeeded()
            return defaults.stringArray(forKey: notificationSyncPeerIdsKey) ?? []
        }
        set {
            defaults.set(newValue, forKey: notificationSyncPeerIdsKey)
            syncAuthorizedPeerIdsUnion()
        }
    }

    var authorizedDevices: [String] {
        get { defaults.stringArray(forKey: authorizedDevicesKey) ?? [] }
        set { defaults.set(newValue, forKey: authorizedDevicesKey) }
    }

    /// One-shot: copy legacy `authorizedPeerIds` into both capability lists (both on).
    private func migrateDualSyncAuthIfNeeded() {
        guard !defaults.bool(forKey: dualSyncAuthMigratedKey) else { return }
        let legacy = defaults.stringArray(forKey: authorizedPeerIdsKey) ?? []
        if defaults.object(forKey: clipboardSyncPeerIdsKey) == nil {
            defaults.set(legacy, forKey: clipboardSyncPeerIdsKey)
        }
        if defaults.object(forKey: notificationSyncPeerIdsKey) == nil {
            defaults.set(legacy, forKey: notificationSyncPeerIdsKey)
        }
        defaults.set(true, forKey: dualSyncAuthMigratedKey)
        syncAuthorizedPeerIdsUnion()
    }

    private func syncAuthorizedPeerIdsUnion() {
        let union = Array(
            Set(defaults.stringArray(forKey: clipboardSyncPeerIdsKey) ?? [])
                .union(defaults.stringArray(forKey: notificationSyncPeerIdsKey) ?? [])
        ).sorted()
        defaults.set(union, forKey: authorizedPeerIdsKey)
    }

    func setClipboardSync(peerId: String, enabled: Bool) {
        var ids = Set(clipboardSyncPeerIds)
        if enabled { ids.insert(peerId) } else { ids.remove(peerId) }
        clipboardSyncPeerIds = ids.sorted()
    }

    func setNotificationSync(peerId: String, enabled: Bool) {
        var ids = Set(notificationSyncPeerIds)
        if enabled { ids.insert(peerId) } else { ids.remove(peerId) }
        notificationSyncPeerIds = ids.sorted()
    }

    /// Remove a peer from both capability lists (stale offline row delete).
    func removeAuthorizedPeer(_ peerId: String) {
        var clip = Set(clipboardSyncPeerIds)
        var notif = Set(notificationSyncPeerIds)
        clip.remove(peerId)
        notif.remove(peerId)
        clipboardSyncPeerIds = clip.sorted()
        notificationSyncPeerIds = notif.sorted()
    }

    /// Manually configured peers (format "host:port") for cross-band /
    /// cross-subnet discovery when mDNS multicast is isolated by the router.
    private let manualSyncPeersKey = "manualSyncPeers"
    var manualSyncPeers: [String] {
        get { defaults.stringArray(forKey: manualSyncPeersKey) ?? [] }
        set {
            defaults.set(newValue, forKey: manualSyncPeersKey)
            if ClipyProcessRole.isUIWorker {
                defaults.synchronize()
            }
        }
    }

    func addManualPeer(_ peer: String) {
        var peers = manualSyncPeers
        if !peers.contains(peer) {
            peers.append(peer)
            manualSyncPeers = peers
        }
    }

    func removeManualPeer(_ peer: String) {
        var peers = manualSyncPeers
        peers.removeAll { $0 == peer }
        manualSyncPeers = peers
    }

    /// Maps legacy display-name authorizations to stable peer IDs when peers are discovered.
    func migrateAuthorizedPeerIds(from peers: [DiscoveredPeer]) {
        guard !defaults.bool(forKey: authorizedPeerIdsMigratedKey) else { return }

        var peerIds = Set(authorizedPeerIds)
        for legacyName in authorizedDevices {
            if let match = peers.first(where: { $0.displayName == legacyName }) {
                peerIds.insert(match.peerId)
            } else {
                // Pre-peerId builds used the mDNS service name as SyncMessage.deviceId.
                peerIds.insert(legacyName)
            }
        }
        authorizedPeerIds = peerIds.sorted()
        defaults.set(true, forKey: authorizedPeerIdsMigratedKey)
    }

    var launchAtLogin: Bool {
        get { defaults.bool(forKey: launchAtLoginKey) }
        set {
            defaults.set(newValue, forKey: launchAtLoginKey)
            if ClipyProcessRole.isUIWorker {
                defaults.synchronize()
                UIWorkerClient.shared.sendOneWay(.preferencesChanged(topics: ["launchAtLogin"]))
            }
        }
    }

    var isHistoryEncryptionEnabled: Bool {
        get { defaults.bool(forKey: historyEncryptionEnabledKey) }
        set { defaults.set(newValue, forKey: historyEncryptionEnabledKey) }
    }

    /// Whether image history entries are OCR-indexed for search. Defaults ON;
    /// the first recognition loads Vision's models (~100MB resident for the
    /// process lifetime), which is the single largest component of the
    /// post-screenshot memory floor.
    var isHistoryImageOCRIndexingEnabled: Bool {
        get {
            if defaults.object(forKey: historyImageOCRIndexingKey) == nil { return true }
            return defaults.bool(forKey: historyImageOCRIndexingKey)
        }
        set { defaults.set(newValue, forKey: historyImageOCRIndexingKey) }
    }

    var isSearchGlobalShortcutEnabled: Bool {
        get {
            if defaults.object(forKey: searchGlobalShortcutEnabledKey) == nil { return true }
            return defaults.bool(forKey: searchGlobalShortcutEnabledKey)
        }
        set { defaults.set(newValue, forKey: searchGlobalShortcutEnabledKey) }
    }

    var isWordShortcutEnabled: Bool {
        get { defaults.object(forKey: "wordShortcutEnabled") == nil || defaults.bool(forKey: "wordShortcutEnabled") }
        set { defaults.set(newValue, forKey: "wordShortcutEnabled") }
    }

    var wordLookupShortcut: ShortcutCombo? {
        get {
            // An explicit clear must survive restart instead of restoring the default.
            guard defaults.object(forKey: "wordLookupShortcut") != nil else {
                return ShortcutCombo(keyCode: 0x02, modifierFlags: NSEvent.ModifierFlags([.control, .option]).rawValue)
            }
            guard let data = defaults.data(forKey: "wordLookupShortcut") else { return nil }
            return try? JSONDecoder().decode(ShortcutCombo.self, from: data)
        }
        set {
            defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: "wordLookupShortcut")
        }
    }

    var searchHistoryShortcut: ShortcutCombo? {
        get {
            if let data = defaults.data(forKey: searchHistoryShortcutKey),
               let combo = try? JSONDecoder().decode(ShortcutCombo.self, from: data) {
                return combo
            }
            return ShortcutCombo(keyCode: 0x03, modifierFlags: NSEvent.ModifierFlags([.command, .shift]).rawValue)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: searchHistoryShortcutKey)
            } else {
                defaults.removeObject(forKey: searchHistoryShortcutKey)
            }
        }
    }

    var isScreenshotShortcutEnabled: Bool {
        get {
            if defaults.object(forKey: screenshotShortcutEnabledKey) == nil { return true }
            return defaults.bool(forKey: screenshotShortcutEnabledKey)
        }
        set { defaults.set(newValue, forKey: screenshotShortcutEnabledKey) }
    }

    var screenshotShortcut: ShortcutCombo? {
        get {
            if let data = defaults.data(forKey: screenshotShortcutKey),
               let combo = try? JSONDecoder().decode(ShortcutCombo.self, from: data) {
                return combo
            }
            return ShortcutCombo(keyCode: 0x17, modifierFlags: NSEvent.ModifierFlags([.command, .shift]).rawValue)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: screenshotShortcutKey)
            } else {
                defaults.removeObject(forKey: screenshotShortcutKey)
            }
        }
    }

    var screenshotDefaultMode: ScreenshotCaptureMode {
        get {
            guard let raw = defaults.string(forKey: screenshotDefaultModeKey),
                  let mode = ScreenshotCaptureMode(rawValue: raw) else {
                return .region
            }
            return mode
        }
        set { defaults.set(newValue.rawValue, forKey: screenshotDefaultModeKey) }
    }

    var isScreenshotMagnifierEnabled: Bool {
        get {
            if defaults.object(forKey: screenshotMagnifierEnabledKey) == nil { return true }
            return defaults.bool(forKey: screenshotMagnifierEnabledKey)
        }
        set { defaults.set(newValue, forKey: screenshotMagnifierEnabledKey) }
    }

    var isScreenshotElementSnapEnabled: Bool {
        get {
            if defaults.object(forKey: screenshotElementSnapEnabledKey) == nil { return true }
            return defaults.bool(forKey: screenshotElementSnapEnabledKey)
        }
        set { defaults.set(newValue, forKey: screenshotElementSnapEnabledKey) }
    }

    var isScreenshotAutoSaveEnabled: Bool {
        get { defaults.bool(forKey: screenshotAutoSaveEnabledKey) }
        set { defaults.set(newValue, forKey: screenshotAutoSaveEnabledKey) }
    }

    var screenshotSaveDirectoryPath: String {
        get {
            if let path = defaults.string(forKey: screenshotSaveDirectoryKey), !path.isEmpty {
                return path
            }
            return Self.defaultScreenshotSaveDirectoryPath
        }
        set { defaults.set(newValue, forKey: screenshotSaveDirectoryKey) }
    }

    var screenshotSaveDirectory: URL {
        URL(fileURLWithPath: screenshotSaveDirectoryPath, isDirectory: true)
    }

    var screenshotResolution: ScreenshotResolution {
        get {
            if let raw = defaults.string(forKey: screenshotResolutionKey),
               let resolution = ScreenshotResolution(rawValue: raw) {
                return resolution
            }
            if defaults.object(forKey: screenshotResolutionKey) != nil {
                return ScreenshotResolution.fromLegacyDPI(defaults.integer(forKey: screenshotResolutionKey)) ?? .default
            }
            return .default
        }
        set { defaults.set(newValue.rawValue, forKey: screenshotResolutionKey) }
    }

    var screenshotPostCaptureAction: ScreenshotPostCaptureAction {
        get {
            guard let raw = defaults.string(forKey: screenshotPostCaptureActionKey),
                  let action = ScreenshotPostCaptureAction(rawValue: raw) else {
                return .default
            }
            return action
        }
        set { defaults.set(newValue.rawValue, forKey: screenshotPostCaptureActionKey) }
    }

    var screenshotOCRLanguage: ScreenshotOCRLanguage {
        get {
            guard let raw = defaults.string(forKey: screenshotOCRLanguageKey),
                  let language = ScreenshotOCRLanguage(rawValue: raw) else {
                return .default
            }
            return language
        }
        set { defaults.set(newValue.rawValue, forKey: screenshotOCRLanguageKey) }
    }

    var screenshotTextFontSize: CGFloat {
        get {
            let value = defaults.object(forKey: screenshotTextFontSizeKey) as? Double
            return CGFloat(min(96, max(12, value ?? 18)))
        }
        set { defaults.set(Double(min(96, max(12, newValue))), forKey: screenshotTextFontSizeKey) }
    }

    var screenshotTextBold: Bool {
        get { defaults.bool(forKey: screenshotTextBoldKey) }
        set { defaults.set(newValue, forKey: screenshotTextBoldKey) }
    }

    var screenshotTextItalic: Bool {
        get { defaults.bool(forKey: screenshotTextItalicKey) }
        set { defaults.set(newValue, forKey: screenshotTextItalicKey) }
    }

    var screenshotTextUnderline: Bool {
        get { defaults.bool(forKey: screenshotTextUnderlineKey) }
        set { defaults.set(newValue, forKey: screenshotTextUnderlineKey) }
    }

    var screenshotTextBackgroundEnabled: Bool {
        get { defaults.bool(forKey: screenshotTextBackgroundEnabledKey) }
        set { defaults.set(newValue, forKey: screenshotTextBackgroundEnabledKey) }
    }

    // MARK: - Recording

    /// Action when a recording finishes: "editor" (default), "finder", "clipboard".
    var recordingOnStop: String {
        get { defaults.string(forKey: "recordingOnStop") ?? "editor" }
        set { defaults.set(newValue, forKey: "recordingOnStop") }
    }
    /// Recording frame rate (default 30).
    var recordingFPS: Int {
        get { defaults.object(forKey: "recordingFPS") as? Int ?? 30 }
        set { defaults.set(newValue, forKey: "recordingFPS") }
    }
    /// Hide the floating timer HUD during recording.
    var hideRecordingHUD: Bool {
        get { defaults.bool(forKey: "hideRecordingHUD") }
        set { defaults.set(newValue, forKey: "hideRecordingHUD") }
    }
    var recordSystemAudio: Bool {
        get { defaults.bool(forKey: "recordSystemAudio") }
        set { defaults.set(newValue, forKey: "recordSystemAudio") }
    }
    var recordMicAudio: Bool {
        get { defaults.bool(forKey: "recordMicAudio") }
        set { defaults.set(newValue, forKey: "recordMicAudio") }
    }
    var recordWebcam: Bool {
        get { defaults.bool(forKey: "recordWebcam") }
        set { defaults.set(newValue, forKey: "recordWebcam") }
    }
    var recordMouseHighlight: Bool {
        get { defaults.bool(forKey: "recordMouseHighlight") }
        set { defaults.set(newValue, forKey: "recordMouseHighlight") }
    }
    var recordKeystroke: Bool {
        get { defaults.bool(forKey: "recordKeystroke") }
        set { defaults.set(newValue, forKey: "recordKeystroke") }
    }
    /// Keystroke display mode: true = all keys, false = shortcuts only (default).
    var keystrokeShowAll: Bool {
        get { defaults.bool(forKey: "keystrokeShowAll") }
        set { defaults.set(newValue, forKey: "keystrokeShowAll") }
    }
    var webcamPosition: String {
        get { defaults.string(forKey: "webcamPosition") ?? "bottomRight" }
        set { defaults.set(newValue, forKey: "webcamPosition") }
    }
    var webcamSize: String {
        get { defaults.string(forKey: "webcamSize") ?? "medium" }
        set { defaults.set(newValue, forKey: "webcamSize") }
    }
    var webcamShape: String {
        get { defaults.string(forKey: "webcamShape") ?? "circle" }
        set { defaults.set(newValue, forKey: "webcamShape") }
    }

    // MARK: - Output & thumbnail

    /// Show the floating thumbnail after capture (default on).
    var showFloatingThumbnail: Bool {
        get { defaults.object(forKey: "showFloatingThumbnail") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showFloatingThumbnail") }
    }
    /// Stack successive thumbnails (default on).
    var thumbnailStacking: Bool {
        get { defaults.object(forKey: "thumbnailStacking") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "thumbnailStacking") }
    }
    /// Thumbnail scale multiplier (default 1.0 → 240×160).
    var thumbnailScale: Double {
        get { defaults.object(forKey: "thumbnailScale") as? Double ?? 1.0 }
        set { defaults.set(newValue, forKey: "thumbnailScale") }
    }
    var thumbnailCorner: String {
        get { defaults.string(forKey: "thumbnailCorner") ?? "bottomRight" }
        set { defaults.set(newValue, forKey: "thumbnailCorner") }
    }
    /// Quick-capture action: 0=save, 1=copy (default), 2=both, 3=thumbnail only.
    var quickCaptureMode: Int {
        get { defaults.object(forKey: "quickCaptureMode") as? Int ?? 1 }
        set { defaults.set(newValue, forKey: "quickCaptureMode") }
    }
    /// Include the mouse cursor in captures (default off).
    var captureCursor: Bool {
        get { defaults.bool(forKey: "captureCursor") }
        set { defaults.set(newValue, forKey: "captureCursor") }
    }
    /// Saved image format (default png).
    var imageFormat: String {
        get { defaults.string(forKey: "imageFormat") ?? "png" }
        set { defaults.set(newValue, forKey: "imageFormat") }
    }
    /// Lossy quality 0.1–1.0 (default 0.85).
    var imageQuality: Double {
        get { defaults.object(forKey: "imageQuality") as? Double ?? 0.85 }
        set { defaults.set(newValue, forKey: "imageQuality") }
    }
    /// Downscale Retina (2×) captures to 1× (default off).
    var downscaleRetina: Bool {
        get { defaults.bool(forKey: "downscaleRetina") }
        set { defaults.set(newValue, forKey: "downscaleRetina") }
    }
    /// Play the capture sound on confirm (default on).
    var playCopySound: Bool {
        get { defaults.object(forKey: "playCopySound") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "playCopySound") }
    }

    // MARK: - Scroll capture

    /// Max stitched height in pixels (default 30000).
    var scrollMaxHeight: Int {
        get { defaults.object(forKey: "scrollMaxHeight") as? Int ?? 30000 }
        set { defaults.set(newValue, forKey: "scrollMaxHeight") }
    }
    var scrollAutoScrollEnabled: Bool {
        get { defaults.bool(forKey: "scrollAutoScrollEnabled") }
        set { defaults.set(newValue, forKey: "scrollAutoScrollEnabled") }
    }
    var scrollAutoScrollSpeed: Int {
        get { defaults.object(forKey: "scrollAutoScrollSpeed") as? Int ?? 3 }
        set { defaults.set(newValue, forKey: "scrollAutoScrollSpeed") }
    }
    var scrollFrozenDetection: Bool {
        get { defaults.object(forKey: "scrollFrozenDetection") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "scrollFrozenDetection") }
    }

    // MARK: - Drawing aids

    /// Show alignment snap guides while drawing (default on).
    var snapGuidesEnabled: Bool {
        get { defaults.object(forKey: "snapGuidesEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "snapGuidesEnabled") }
    }
    /// Remember the last-used tool across sessions (default on).
    var rememberLastTool: Bool {
        get { defaults.object(forKey: "rememberLastTool") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "rememberLastTool") }
    }
    /// Show single-key tool shortcut hints in tooltips (default off).
    var showToolShortcutsInTooltips: Bool {
        get { defaults.bool(forKey: "showToolShortcutsInTooltips") }
        set { defaults.set(newValue, forKey: "showToolShortcutsInTooltips") }
    }
    /// Pencil pressure sensitivity (Apple Pencil; default off).
    var pencilPressureEnabled: Bool {
        get { defaults.bool(forKey: "pencilPressureEnabled") }
        set { defaults.set(newValue, forKey: "pencilPressureEnabled") }
    }
    /// Pencil smoothing: 0=None, 1=Smooth (default), 2=Refined.
    var pencilSmoothMode: Int {
        get { defaults.object(forKey: "pencilSmoothMode") as? Int ?? 1 }
        set { defaults.set(newValue, forKey: "pencilSmoothMode") }
    }
    /// Smart marker snaps to text line height via Vision (default off).
    var smartMarkerEnabled: Bool {
        get { defaults.bool(forKey: "smartMarkerEnabled") }
        set { defaults.set(newValue, forKey: "smartMarkerEnabled") }
    }

    // MARK: - Beautify & effects defaults

    var beautifyEnabled: Bool {
        get { defaults.bool(forKey: "beautifyEnabled") }
        set { defaults.set(newValue, forKey: "beautifyEnabled") }
    }
    /// Beautify gradient style index; -1 = custom background image.
    var beautifyStyleIndex: Int {
        get { defaults.integer(forKey: "beautifyStyleIndex") }
        set { defaults.set(newValue, forKey: "beautifyStyleIndex") }
    }
    /// Beautify mode: 0=window, 1=rounded.
    var beautifyMode: Int {
        get { defaults.integer(forKey: "beautifyMode") }
        set { defaults.set(newValue, forKey: "beautifyMode") }
    }
    var beautifyPadding: Double {
        get { defaults.object(forKey: "beautifyPadding") as? Double ?? 48 }
        set { defaults.set(newValue, forKey: "beautifyPadding") }
    }
    var beautifyCornerRadius: Double {
        get { defaults.object(forKey: "beautifyCornerRadius") as? Double ?? 10 }
        set { defaults.set(newValue, forKey: "beautifyCornerRadius") }
    }
    var beautifyShadowRadius: Double {
        get { defaults.object(forKey: "beautifyShadowRadius") as? Double ?? 20 }
        set { defaults.set(newValue, forKey: "beautifyShadowRadius") }
    }
    /// Effects preset: 0=none (default).
    var effectsPreset: Int {
        get { defaults.integer(forKey: "effectsPreset") }
        set { defaults.set(newValue, forKey: "effectsPreset") }
    }
    var effectsBrightness: Double {
        get { defaults.object(forKey: "effectsBrightness") as? Double ?? 0 }
        set { defaults.set(newValue, forKey: "effectsBrightness") }
    }
    var effectsContrast: Double {
        get { defaults.object(forKey: "effectsContrast") as? Double ?? 1 }
        set { defaults.set(newValue, forKey: "effectsContrast") }
    }
    var effectsSaturation: Double {
        get { defaults.object(forKey: "effectsSaturation") as? Double ?? 1 }
        set { defaults.set(newValue, forKey: "effectsSaturation") }
    }
    var effectsSharpness: Double {
        get { defaults.object(forKey: "effectsSharpness") as? Double ?? 0 }
        set { defaults.set(newValue, forKey: "effectsSharpness") }
    }

    static var defaultScreenshotSaveDirectoryPath: String {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return pictures.appendingPathComponent("ClipyScreenshots", isDirectory: true).path
    }
    
    private init() {}
}
