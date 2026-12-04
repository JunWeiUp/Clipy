import AppKit
import Foundation
import CoreGraphics
import ApplicationServices
import CryptoKit

class ClipboardManager {
    static let shared = ClipboardManager()

    let pasteboard: NSPasteboard
    var changeCount: Int
    private var timer: Timer?
    private var pollingObserverTokens: [NSObjectProtocol] = []
    private var workspaceObserverTokens: [NSObjectProtocol] = []
    private(set) var recentSummaries: [HistorySummary] = []
    private(set) var isMenuMemoryRetained = false
    /// Lazily refreshed: every insert used to run a synchronous `COUNT(*)` on
    /// the main thread even though only Settings and the search window read it.
    private var cachedHistoryCount = 0
    private var isHistoryCountStale = true
    var totalHistoryCount: Int {
        if isHistoryCountStale {
            cachedHistoryCount = repository.count()
            isHistoryCountStale = false
        }
        return cachedHistoryCount
    }
    /// The menu bar only ever renders `MenuController.menuDisplayLimit` (50)
    /// items, so loading more into `recentSummaries` is pure waste. Cap the
    /// in-memory load at 50 regardless of the (search-window) page size
    /// `historyLoadCount`, which the search window still uses for paging.
    private var menuHistoryLimit: Int { min(PreferencesManager.shared.historyLoadCount, 50) }
    private var maxHistoryItems: Int { PreferencesManager.shared.historyLimit }
    private let repository = HistoryRepository.shared
    /// Path of the legacy standalone file-history JSON. Kept only so
    /// `migrateFileHistoryToMainIfNeeded()` can read+archive it; no longer read
    /// or written at runtime after migration.
    private let fileHistoryURL: URL
    /// Recent remote-origin hashes, used as a loopback guard in addition to the
    /// changeCount check. Single-field `lastSyncHash` is fragile under burst
    /// pushes and lost on restart; a bounded TTL set covers both.
    /// Keep aligned with the Android side's _recentRemoteHashes.
    private var recentRemoteHashes: [(hash: String, at: Date)] = []
    private static let recentRemoteHashMax = 20
    private static let recentRemoteHashTTL: TimeInterval = 60
    private var lastSyncHash: String?
    
    // Performance optimization: debounce and content tracking
    private var lastCheckTime: Date = Date()
    private var pendingContentCheck: Bool = false
    private let minCheckInterval: TimeInterval = 0.3 // Reduced from 0.5s to 0.3s with better logic
    /// Slower poll interval used while the app is idle (no windows, not active).
    private let idleCheckInterval: TimeInterval = 2.0
    private var currentPollInterval: TimeInterval = 0.3
    private var pruneWorkItem: DispatchWorkItem?
    /// Heavy ingest work (media store writes, hashing, index building, DB insert).
    private let ingestQueue = DispatchQueue(label: "com.clipy.ingest", qos: .userInitiated)
    private var recentContentHashes: Set<String> = []
    private let recentContentHashesMaxSize = 50
    private var pendingIndexHashes: Set<String> = []
    private var pasteEventTap: CFMachPort?
    private var pasteEventTapRunLoopSource: CFRunLoopSource?

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let dateStr = try container.decode(String.self)

            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = isoFormatter.date(from: dateStr) {
                return date
            }

            isoFormatter.formatOptions = [.withInternetDateTime]
            if let date = isoFormatter.date(from: dateStr) {
                return date
            }

            let formats = [
                "yyyy-MM-dd'T'HH:mm:ss.SSSSSS",
                "yyyy-MM-dd'T'HH:mm:ss.SSS",
                "yyyy-MM-dd'T'HH:mm:ss"
            ]
            let df = DateFormatter()
            df.calendar = Calendar(identifier: .iso8601)
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = TimeZone(secondsFromGMT: 0)
            for format in formats {
                df.dateFormat = format
                if let date = df.date(from: dateStr) {
                    return date
                }
            }

            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date format: \(dateStr)")
        }
        return decoder
    }()

    var onHistoryChanged: (() -> Void)?

    private init() {
        self.pasteboard = .general
        self.changeCount = pasteboard.changeCount

        // Setup storage
        let paths = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let appSupport = paths[0].appendingPathComponent("ClipyClone")
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        self.fileHistoryURL = appSupport.appendingPathComponent("file_history.json")

        if !ClipyProcessRole.isUIWorker {
            HistoryRepository.shared.migrateFromLegacyJSONIfNeeded()
        }
        loadHistory()
        guard !ClipyProcessRole.isUIWorker else { return }
        migrateFileHistoryToMainIfNeeded()
        startPolling()
        startPasteUsageMonitoringIfNeeded()
        updateRecentContentHashes()

        // Maintenance work (index cleanup/backfill, orphan pruning) runs off the critical path
        // and off the main thread so OCRSubprocess never stalls hotkeys or UIWorker IPC.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.ingestQueue.async { [weak self] in
                guard let self else { return }
                HistoryRepository.shared.clearTextSearchIndexes()
                self.backfillSearchIndexesIfNeeded()
                DispatchQueue.main.async {
                    self.applyHistoryLimit()
                    self.schedulePruneUnreferencedMediaFiles()
                    AppDatabase.shared.shrinkMemory()
                }
            }
        }
    }
    
    private func updateRecentContentHashes() {
        recentContentHashes.removeAll()
        for summary in recentSummaries.prefix(recentContentHashesMaxSize) {
            if let hash = summary.contentHash {
                recentContentHashes.insert(hash)
            }
        }
    }
    
    /// One-shot migration: imports the legacy `file_history.json` (the old
    /// standalone "File History" submenu store) into the main SQLite history as
    /// `.files` entries, preserving each item's original timestamp and sender.
    /// Runs at launch right after `loadHistory()`. After a successful import the
    /// JSON file is renamed to `.bak` so this never runs twice and the source of
    /// truth becomes the main history DB. Idempotent: missing/corrupt file
    /// or already-migrated (`.bak` present) → no-op.
    ///
    /// Uses `prepareHistoryInsert` directly (not `addToHistory`) so each row is
    /// written to the DB without per-row UI refresh / OCR scheduling — the UI is
    /// refreshed once after the whole batch, since this runs during init before
    /// the menu/window observers are wired up.
    private func migrateFileHistoryToMainIfNeeded() {
        guard FileManager.default.fileExists(atPath: fileHistoryURL.path) else { return }
        guard let data = try? Data(contentsOf: fileHistoryURL),
              let legacyItems = try? decoder.decode([FileHistoryItem].self, from: data),
              !legacyItems.isEmpty else {
            appLog("File history migration: failed to decode legacy file_history.json, archiving it anyway", level: .warning)
            archiveLegacyFileHistory()
            return
        }
        appLog("File history migration: importing \(legacyItems.count) legacy file record(s) into main history")
        let syncHash = lastSyncHash
        let remoteHashes = Set(recentRemoteHashes.map { $0.hash })
        // `prepareHistoryInsert` already inserts into the DB (and trims once per
        // call). We deliberately let trim run: per the agreed behavior, the main
        // history respects its max-history cap, so legacy file records older than
        // the current window will be naturally evicted — only those recent enough
        // to fit under the limit survive. This keeps a single source of truth and
        // avoids growing the DB beyond the user-configured cap.
        for item in legacyItems.reversed() {
            let url = URL(fileURLWithPath: item.filePath)
            _ = prepareHistoryInsert(
                .files([url]),
                sourceApp: item.senderName,
                sourceBundleId: nil,
                lastKnownSyncHash: syncHash,
                recentRemoteHashes: remoteHashes,
                pasteboardPlainText: nil,
                date: item.timestamp
            )
        }
        appLog("File history migration: imported \(legacyItems.count) legacy record(s) (subject to history cap)")
        reloadLoadedSummaries()
        notifyHistoryChanged()
        archiveLegacyFileHistory()
    }

    private func archiveLegacyFileHistory() {
        let backupURL = fileHistoryURL.deletingPathExtension().appendingPathExtension("json.bak")
        do {
            if FileManager.default.fileExists(atPath: backupURL.path) {
                try FileManager.default.removeItem(at: backupURL)
            }
            try FileManager.default.moveItem(at: fileHistoryURL, to: backupURL)
            appLog("File history migration: archived legacy file_history.json → \(backupURL.lastPathComponent)")
        } catch {
            appLog("File history migration: failed to archive legacy json: \(error)", level: .warning)
        }
    }

    /// Inserts a file received from a remote peer into the main clipboard
    /// history, so it shows up in the history list, global search, and the
    /// "Files" type filter — matching the behavior of locally-copied files and
    /// remotely-synced text. `addToHistory` is private, hence this wrapper.
    /// Files history entries are stored as URL path references, so no extra
    /// copy is needed; `plainTextForLANSync` returns nil for `.files`, so this
    /// never loops back to other devices.
    func addReceivedFileToHistory(_ url: URL, senderName: String) {
        addToHistory(.files([url]), sourceApp: senderName, sourceBundleId: nil)
    }

    /// Inserts a file the user just sent to a remote peer into the main
    /// clipboard history. Mirrors `addReceivedFileToHistory` so both directions
    /// of a transfer are recorded in the same place. `sourceApp` carries the
    /// recipient so it appears in the history list / source filter.
    func addSentFileToHistory(_ url: URL, recipientName: String) {
        addToHistory(.files([url]), sourceApp: "Me (Sent to \(recipientName))", sourceBundleId: nil)
    }

    
    private func loadHistory() {
        if !ClipyProcessRole.isUIWorker, HistoryMediaStore.shared.consumeLegacyMigrationNeeded() {
            reimportHistoryForLegacyMediaMigration()
        }
        isHistoryCountStale = true
    }

    func ensureMenuSummariesLoaded() {
        isMenuMemoryRetained = true
        recentSummaries = repository.fetchSummaries(limit: menuHistoryLimit)
    }

    func releaseMenuMemory() {
        isMenuMemoryRetained = false
        recentSummaries.removeAll(keepingCapacity: false)
    }

    /// 打开菜单前同步检查剪贴板，避免轮询防抖导致记录滞后。
    func refreshFromPasteboardIfNeeded() {
        if ClipyProcessRole.isUIWorker { workerRefreshPasteboard(); return }
        guard pasteboard.changeCount != changeCount else { return }
        lastCheckTime = Date()
        pendingContentCheck = false
        // 临时保留内存，让 addToHistory 写入后立即填充 recentSummaries。
        let wasRetained = isMenuMemoryRetained
        isMenuMemoryRetained = true
        // Menu is about to open: ingest synchronously so the new entry is visible now.
        processClipboardContent(synchronous: true)
        if !wasRetained {
            // 调用方通常会立刻 ensureMenuSummariesLoaded；这里也重拉一次确保完整。
            recentSummaries = repository.fetchSummaries(limit: menuHistoryLimit)
        }
    }

    func reloadLoadedSummaries() {
        isHistoryCountStale = true
        guard isMenuMemoryRetained else { return }
        recentSummaries = repository.fetchSummaries(limit: menuHistoryLimit)
    }

    func resolveEntry(_ summary: HistorySummary) -> HistoryEntry {
        repository.fetchByRowid(summary.rowid) ?? summary.asEntry()
    }

    private func reimportHistoryForLegacyMediaMigration() {
        let all = repository.fetchAll(includeSearchIndex: true)
        for entry in all {
            _ = repository.insertOrReplace(entry)
        }
    }

    /// True while a re-encryption pass is running; the settings toggle stays
    /// disabled until it finishes so the two passes can't interleave.
    private(set) var isReencryptingHistory = false

    func setWorkerReencryptingFlag(_ active: Bool) {
        isReencryptingHistory = active
    }

    /// Flips at-rest encryption and rewrites every referenced media file.
    ///
    /// Paths are snapshotted inside `ingestQueue` so prior queued writes are included,
    /// and the preference flag flips after the rewrite completes (with magic-header
    /// decryption keeping reads self-healing throughout).
    @discardableResult
    func setHistoryEncryptionEnabled(_ enabled: Bool, completion: ((Bool) -> Void)? = nil) -> Bool {
        if ClipyProcessRole.isUIWorker { return workerSetHistoryEncryptionEnabled(enabled, completion: completion) }
        let previous = PreferencesManager.shared.isHistoryEncryptionEnabled
        guard previous != enabled else {
            completion?(true)
            return true
        }
        guard !isReencryptingHistory else {
            completion?(false)
            return false
        }

        isReencryptingHistory = true
        if enabled {
            HistoryThumbnailCache.removeAllThumbnailFiles()
        }
        ingestQueue.async { [weak self] in
            guard let self else { return }
            let paths = self.repository.referencedStoragePaths()
            HistoryMediaStore.shared.reencryptReferencedFiles(keeping: paths, wasEncrypted: previous, targetEncrypted: enabled)
            DispatchQueue.main.async {
                PreferencesManager.shared.isHistoryEncryptionEnabled = enabled
                self.isReencryptingHistory = false
                NotificationCenter.default.post(name: .historyEncryptionDidFinish, object: nil)
                completion?(true)
            }
        }
        return true
    }

    private func startPolling() {
        startPollingTimer(interval: minCheckInterval)

        // Idempotent: a second call would otherwise stack duplicate observers,
        // each re-running adjustPollingInterval on every activation.
        guard pollingObserverTokens.isEmpty else { return }

        // Poll fast while the user is interacting with this Mac session; ease off when
        // the app is idle so the RunLoop is not woken 3x per second around the clock.
        let center = NotificationCenter.default
        pollingObserverTokens.append(
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.adjustPollingInterval()
            })
        pollingObserverTokens.append(
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.adjustPollingInterval()
            })
        // Wake events arrive on NSWorkspace's own notification center.
        workspaceObserverTokens.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.adjustPollingInterval()
            })
    }


    private func startPollingTimer(interval: TimeInterval) {
        timer?.invalidate()
        currentPollInterval = interval
        let newTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.checkPasteboardWithDebounce()
        }
        newTimer.tolerance = interval * 0.2
        timer = newTimer
    }

    func refreshPollingInterval() {
        adjustPollingInterval()
    }

    private func adjustPollingInterval() {
        let hasVisibleWindows = NSApp.windows.contains { $0.isVisible && !($0 is NSPanel) }
        let workerActive = ClipyProcessRole.isResidentHost && UIWorkerHost.shared.hasActiveWorker
        let desired = (NSApp.isActive || hasVisibleWindows || workerActive) ? minCheckInterval : idleCheckInterval
        if desired != currentPollInterval {
            startPollingTimer(interval: desired)
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
        for token in pollingObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        pollingObserverTokens.removeAll()
        for token in workspaceObserverTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObserverTokens.removeAll()
    }

    private func checkPasteboardWithDebounce() {
        let now = Date()
        let timeSinceLastCheck = now.timeIntervalSince(lastCheckTime)
        
        // If clipboard hasn't changed, skip processing
        guard pasteboard.changeCount != changeCount else { return }
        
        // Implement debounce: if we've checked recently, delay this check
        if timeSinceLastCheck < minCheckInterval {
            if !pendingContentCheck {
                pendingContentCheck = true
                // Schedule a check after the debounce period
                DispatchQueue.main.asyncAfter(deadline: .now() + (minCheckInterval - timeSinceLastCheck)) { [weak self] in
                    self?.processPendingContentCheck()
                }
            }
            return
        }
        
        // Process immediately if enough time has passed
        lastCheckTime = now
        pendingContentCheck = false
        processClipboardContent()
    }
    
    private func processPendingContentCheck() {
        if pendingContentCheck {
            pendingContentCheck = false
            lastCheckTime = Date()
            processClipboardContent()
        }
    }
    
    private func processClipboardContent(synchronous: Bool = false) {
        changeCount = pasteboard.changeCount

        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let sourceApp = frontmostApp?.localizedName
        let bundleIdentifier = frontmostApp?.bundleIdentifier

        // Clipy feature: Exclude sensitive apps (e.g., Password managers)
        if let bundleID = bundleIdentifier, PreferencesManager.shared.excludedApps.contains(bundleID) {
            return
        }

        // Pasteboard reads stay on the main thread; the payload is then plain
        // value data that heavy processing can consume from any thread.
        guard let payload = readPasteboardPayload() else { return }

        // A synchronous ingest is only worth it when it is cheap. Text and file
        // lists need no media-store write, so the entry can be in the menu the
        // moment it opens; images/PDF/RTF mean encoding, hashing and possibly
        // encrypting tens of megabytes, which would stall the menu instead.
        if synchronous && payload.isCheapToIngestSynchronously {
            let item = historyItem(from: payload)
            addToHistory(item, sourceApp: sourceApp, sourceBundleId: bundleIdentifier)
            return
        }

        // Media store writes, SHA256, RTF/HTML/PDF index parsing and the DB insert can
        // take hundreds of ms for large payloads; keep them off the main thread.
        let capturedSyncHash = lastSyncHash
        // Snapshot the loopback set on the main thread (it is mutated here only);
        // the heavy ingest runs off-thread and must not race the live list.
        let capturedRemoteHashes = Set(recentRemoteHashes.map { $0.hash })
        let capturedPlainText = pasteboard.string(forType: .string)
        ingestQueue.async { [weak self] in
            guard let self else { return }
            let item = self.historyItem(from: payload)
            let prepared = self.prepareHistoryInsert(
                item,
                sourceApp: sourceApp,
                sourceBundleId: bundleIdentifier,
                lastKnownSyncHash: capturedSyncHash,
                recentRemoteHashes: capturedRemoteHashes,
                pasteboardPlainText: capturedPlainText
            )
            DispatchQueue.main.async {
                self.finalizeHistoryInsert(prepared)
            }
        }
    }

    private enum PasteboardPayload {
        case files([URL])
        case text(String)
        case rtf(Data)
        case html(Data)
        case pdf(Data)
        case image(Data)

        var isCheapToIngestSynchronously: Bool {
            switch self {
            case .files, .text: return true
            case .rtf, .html, .pdf, .image: return false
            }
        }
    }

    private func readPasteboardPayload() -> PasteboardPayload? {
        if let fileURLs = readFileURLsFromPasteboard(), !fileURLs.isEmpty {
            return .files(fileURLs)
        }
        // Prefer plain text when the pasteboard also carries HTML/RTF (common for browsers and editors).
        if let newString = pasteboard.string(forType: .string), !newString.isEmpty {
            return .text(newString)
        }
        if let rtfData = pasteboard.data(forType: .rtf) {
            return .rtf(rtfData)
        }
        if let htmlData = pasteboard.data(forType: .html) {
            return .html(htmlData)
        }
        if let pdfData = pasteboard.data(forType: .pdf) {
            return .pdf(pdfData)
        }
        if let imageData = pasteboard.data(forType: .tiff) ?? pasteboard.data(forType: .png) {
            return .image(imageData)
        }
        return nil
    }

    private func historyItem(from payload: PasteboardPayload) -> HistoryItem {
        let store = HistoryMediaStore.shared
        switch payload {
        case .files(let urls):
            return .files(urls)
        case .text(let text):
            return .text(text)
        case .rtf(let data):
            return .rtf(store.store(data: data, kind: .rtf))
        case .html(let data):
            return .html(store.store(data: data, kind: .html))
        case .pdf(let data):
            return .pdf(store.store(data: data, kind: .pdf))
        case .image(let data):
            return .image(store.store(data: data, kind: .image))
        }
    }

    func startPasteUsageMonitoringIfNeeded() {
        guard AccessibilityManager.isTrusted, pasteEventTap == nil else { return }

        let eventMask = (1 << CGEventType.keyDown.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            // Listen-only: we only observe ⌘V and never modify events. An active
            // filter tap makes the window server wait for our main run loop on
            // every system-wide keystroke; when the app is idle/napping that
            // stalls the first key press after a long pause.
            options: .listenOnly,
            eventsOfInterest: CGEventMask(eventMask),
            // The event is borrowed from the tap machinery, which keeps owning it
            // after the callback returns. passRetained added a +1 nobody balanced,
            // leaking one CGEvent per keystroke.
            callback: { _, type, event, refcon in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    let manager = Unmanaged<ClipboardManager>.fromOpaque(refcon).takeUnretainedValue()
                    if let tap = manager.pasteEventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                guard type == .keyDown else {
                    return Unmanaged.passUnretained(event)
                }

                let flags = event.flags
                guard flags.contains(.maskCommand),
                      !flags.contains(.maskAlternate),
                      event.getIntegerValueField(.keyboardEventKeycode) == 0x09 else {
                    return Unmanaged.passUnretained(event)
                }

                let manager = Unmanaged<ClipboardManager>.fromOpaque(refcon).takeUnretainedValue()
                DispatchQueue.main.async {
                    manager.recordUsageIfPasteboardMatchesHistory()
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            return
        }

        pasteEventTap = tap
        pasteEventTapRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let pasteEventTapRunLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), pasteEventTapRunLoopSource, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func recordUsageIfPasteboardMatchesHistory() {
        // Only match cheap text/file payloads on ⌘V; reading full image/PDF/RTF
        // blobs off NSPasteboard and writing them to HistoryMediaStore on every
        // paste wastes disk I/O and spikes resident memory.
        let item: HistoryItem
        if let fileURLs = readFileURLsFromPasteboard(), !fileURLs.isEmpty {
            item = .files(fileURLs)
        } else if let text = pasteboard.string(forType: .string), !text.isEmpty {
            item = .text(text)
        } else {
            return
        }
        guard let entry = historyEntry(matching: item) else { return }
        recordHistoryUsage(entry)
        moveHistoryEntryToFront(entry)
    }

    private func historyEntry(matching item: HistoryItem) -> HistoryEntry? {
        let hash = contentHash(for: item)
        if let entry = repository.findMatching(item: item, contentHash: hash) {
            return entry
        }
        if case .text(let text) = item {
            return repository.findFileEntryMatchingPlainText(text)
        }
        return nil
    }

    private func moveLoadedSummaryToFront(rowid: Int64, date: Date, isPinned: Bool) {
        guard let index = recentSummaries.firstIndex(where: { $0.rowid == rowid }) else {
            reloadLoadedSummaries()
            return
        }
        var updated = recentSummaries.remove(at: index)
        updated.date = date
        updated.isPinned = isPinned
        recentSummaries.insert(updated, at: 0)
    }

    func ingestCapturedImage(_ pngData: Data, copyToPasteboard: Bool = true) {
        if ClipyProcessRole.isUIWorker { workerIngestCapturedImage(pngData, copyToPasteboard: copyToPasteboard); return }
        let path = HistoryMediaStore.shared.store(data: pngData, kind: .image)
        commitCapturedImagePath(path, copyToPasteboard: copyToPasteboard)
    }

    /// Background-safe variant used by Resident Host IPC so PNG storage happens off the main thread.
    func ingestCapturedImageFromBackground(_ pngData: Data, copyToPasteboard: Bool, completion: @escaping () -> Void) {
        ingestQueue.async { [weak self] in
            let path = autoreleasepool { HistoryMediaStore.shared.store(data: pngData, kind: .image) }
            DispatchQueue.main.async {
                self?.commitCapturedImagePath(path, copyToPasteboard: copyToPasteboard)
                completion()
            }
        }
    }

    private func commitCapturedImagePath(_ path: String, copyToPasteboard: Bool) {
        let item = HistoryItem.image(path)
        if let hash = contentHash(for: item) {
            lastSyncHash = hash
        }
        addToHistory(item, sourceApp: "Clipy Screenshot", sourceBundleId: Bundle.main.bundleIdentifier)
        if copyToPasteboard {
            writeToPasteboard(item)
        }
    }

    private struct PreparedHistoryInsert {
        let entry: HistoryEntry
        let hash: String?
    }

    private func addToHistory(_ item: HistoryItem, sourceApp: String?, sourceBundleId: String? = nil, date: Date? = nil) {
        let prepared = prepareHistoryInsert(
            item,
            sourceApp: sourceApp,
            sourceBundleId: sourceBundleId,
            lastKnownSyncHash: lastSyncHash,
            recentRemoteHashes: Set(recentRemoteHashes.map { $0.hash }),
            pasteboardPlainText: nil,
            date: date
        )
        finalizeHistoryInsert(prepared)
    }

    /// Heavy half of the insert (hashing, index build, DB write). Safe on any thread:
    /// the repository is internally serialized and the media store only touches disk.
    ///
    /// `pasteboardPlainText` must be sampled by the caller on the main thread —
    /// NSPasteboard is not thread-safe and this runs on `ingestQueue`.
    private func prepareHistoryInsert(
        _ item: HistoryItem,
        sourceApp: String?,
        sourceBundleId: String?,
        lastKnownSyncHash: String?,
        recentRemoteHashes: Set<String>,
        pasteboardPlainText: String?,
        date: Date? = nil
    ) -> PreparedHistoryInsert {
        let hash = contentHash(for: item)
        appLog("Adding to history: \(item.title), Hash: \(hash?.prefix(8) ?? "N/A")")

        // Broadcast unless this content was just delivered by a remote peer
        // (loopback). Both the single-slot lastKnownSyncHash and the time-windowed
        // set are checked: either match means we keep it local.
        if let sync = plainTextForLANSync(from: item, pasteboardPlainText: pasteboardPlainText),
           sync.hash != lastKnownSyncHash,
           !recentRemoteHashes.contains(sync.hash) {
            SyncManager.shared.broadcastSync(content: sync.text, hash: sync.hash)
        }

        let searchIndex = HistorySearchIndexBuilder.buildIndex(for: item)
        let existing = repository.findMatching(item: item, contentHash: hash)
        let entry = HistoryEntry(
            item: item,
            date: date ?? Date(),
            sourceApp: sourceApp,
            sourceBundleId: sourceBundleId,
            contentHash: hash,
            isPinned: existing?.isPinned ?? false,
            searchIndex: searchIndex,
            lastUsedAt: existing?.lastUsedAt,
            useCount: existing?.useCount ?? 0
        )

        _ = repository.insertOrReplace(entry)
        repository.trimToLimit(maxHistoryItems)
        if trimExpiredHistory() > 0 {
            DispatchQueue.main.async { [weak self] in self?.schedulePruneUnreferencedMediaFiles() }
        }
        return PreparedHistoryInsert(entry: entry, hash: hash)
    }

    /// Main-thread half: updates in-memory summaries and notifies the UI.
    private func finalizeHistoryInsert(_ prepared: PreparedHistoryInsert) {
        reloadLoadedSummaries()

        scheduleImageOCRIfNeeded(for: prepared.entry)

        if let hash = prepared.hash {
            recentContentHashes.insert(hash)
            if recentContentHashes.count > recentContentHashesMaxSize {
                updateRecentContentHashes()
            }
        }

        notifyHistoryChanged()
    }

    func notifyHistoryChanged() {
        onHistoryChanged?()
        NotificationCenter.default.post(name: .clipboardHistoryDidChange, object: nil)
    }
    
    func handleRemoteSync(content: String, hash: String) {
        let normalizedHash = contentHash(for: .text(content))
        let effectiveHash = hash.isEmpty ? (normalizedHash ?? UUID().uuidString) : hash
        appLog("Handling remote sync: \(effectiveHash.prefix(8))")

        lastSyncHash = normalizedHash ?? effectiveHash
        rememberRemoteHash(effectiveHash)
        if let normalizedHash, normalizedHash != effectiveHash {
            rememberRemoteHash(normalizedHash)
        }

        pasteboard.clearContents()
        pasteboard.setString(content, forType: .string)
        changeCount = pasteboard.changeCount

        addToHistory(.text(content), sourceApp: "Remote Device")
    }

    /// A file received over LAN sync, already moved to its final destination.
    /// Unlike text sync the pasteboard is not touched — the entry appears in
    /// history / search with the usual "reveal in Finder" affordances.
    /// Main thread only (addToHistory touches main-thread state).
    func handleRemoteFileSync(url: URL, senderName: String) {
        rememberRemoteHash("file:\(url.path)")
        addToHistory(.files([url]), sourceApp: senderName.isEmpty ? "Remote Device" : senderName)
    }

    /// Records a remote-origin hash so a subsequent local copy of the same
    /// content is treated as a loopback rather than re-broadcast.
    private func rememberRemoteHash(_ hash: String) {
        recentRemoteHashes.append((hash: hash, at: Date()))
        pruneRemoteHashes()
    }

    private func pruneRemoteHashes() {
        let cutoff = Date().addingTimeInterval(-Self.recentRemoteHashTTL)
        recentRemoteHashes.removeAll { $0.at < cutoff }
        while recentRemoteHashes.count > Self.recentRemoteHashMax {
            recentRemoteHashes.removeFirst()
        }
    }

    func contentHashForPlainText(_ text: String) -> String? {
        contentHash(for: .text(text))
    }

    func availableSourceApps() -> [String] {
        repository.distinctSourceApps()
    }

    func searchHistory(
        query: String,
        typeFilter: HistoryTypeFilter = .all,
        sourceApp: String? = nil
    ) -> [HistoryEntry] {
        searchHistory(options: SearchHistoryOptions(
            query: query,
            typeFilter: typeFilter,
            sourceApp: sourceApp
        )).map(\.entry)
    }

    func searchHistory(options: SearchHistoryOptions, cancellation: HistorySearchCancellation? = nil) -> [HistorySearchResult] {
        HistorySearchService.search(options: options, repository: repository,
                                    defaultLimit: menuHistoryLimit, cancellation: cancellation)
    }

    func removeHistoryEntry(_ entry: HistoryEntry) {
        if ClipyProcessRole.isUIWorker { workerRemoveHistoryEntry(entry); return }
        let hash = entry.contentHash ?? contentHash(for: entry.item)
        guard repository.delete(contentHash: hash, item: entry.item) else { return }
        reloadLoadedSummaries()
        updateRecentContentHashes()
        schedulePruneUnreferencedMediaFiles()
        notifyHistoryChanged()
    }

    /// Deletes entries and returns the stored rows that were removed, so the
    /// caller can offer undo via `restoreHistoryEntries(_:)`.
    @discardableResult
    func removeHistoryEntries(_ entries: [HistoryEntry]) -> [HistoryEntry] {
        if ClipyProcessRole.isUIWorker { return workerRemoveHistoryEntries(entries) }
        guard !entries.isEmpty else { return [] }
        var removed: [HistoryEntry] = []
        for entry in entries {
            let hash = entry.contentHash ?? contentHash(for: entry.item)
            let stored = repository.findMatching(item: entry.item, contentHash: hash)
            if repository.delete(contentHash: hash, item: entry.item) {
                removed.append(stored ?? entry)
            }
        }
        guard !removed.isEmpty else { return [] }
        reloadLoadedSummaries()
        updateRecentContentHashes()
        schedulePruneUnreferencedMediaFiles()
        notifyHistoryChanged()
        return removed
    }

    /// Re-inserts rows returned by `removeHistoryEntries(_:)`. Their text/media
    /// files survive until the delayed prune (30s), which only drops files no
    /// row references, so restoring within that window keeps content intact.
    func restoreHistoryEntries(_ entries: [HistoryEntry]) {
        if ClipyProcessRole.isUIWorker { workerRestoreHistoryEntries(entries); return }
        guard !entries.isEmpty else { return }
        for entry in entries {
            _ = repository.insertOrReplace(entry)
        }
        reloadLoadedSummaries()
        updateRecentContentHashes()
        notifyHistoryChanged()
    }

    func recordHistoryUsage(_ entry: HistoryEntry) {
        let hash = entry.contentHash ?? contentHash(for: entry.item)
        guard repository.update(contentHash: hash, item: entry.item, transform: { stored in
            stored.useCount += 1
            stored.lastUsedAt = Date()
        }) != nil else { return }
    }

    func togglePin(for entry: HistoryEntry) {
        if ClipyProcessRole.isUIWorker { workerTogglePin(for: entry); return }
        let hash = entry.contentHash ?? contentHash(for: entry.item)
        guard repository.update(contentHash: hash, item: entry.item, transform: { stored in
            stored.isPinned.toggle()
            stored.date = Date()
        }) != nil else { return }
        reloadLoadedSummaries()
        notifyHistoryChanged()
    }

    func clearHistory() {
        if ClipyProcessRole.isUIWorker { workerClearHistory(); return }
        _ = repository.deleteAll()
        HistoryMediaStore.shared.removeAllManagedFiles()
        HistoryThumbnailCache.removeAllThumbnailFiles()
        reloadLoadedSummaries()
        updateRecentContentHashes()
        notifyHistoryChanged()
    }

    /// Applies the time-based retention preference (0 = keep forever).
    @discardableResult
    private func trimExpiredHistory() -> Int {
        let days = PreferencesManager.shared.historyRetentionDays
        guard days > 0 else { return 0 }
        return repository.trimOlderThan(Date().addingTimeInterval(-Double(days) * 86_400))
    }

    func applyHistoryLimit() {
        if ClipyProcessRole.isUIWorker { workerApplyHistoryLimit(); return }
        let previousTotal = totalHistoryCount
        repository.trimToLimit(maxHistoryItems)
        trimExpiredHistory()
        reloadLoadedSummaries()
        guard totalHistoryCount != previousTotal else { return }
        updateRecentContentHashes()
        schedulePruneUnreferencedMediaFiles()
        notifyHistoryChanged()
    }

    func moveHistoryEntryToFront(_ entry: HistoryEntry) {
        if ClipyProcessRole.isUIWorker { workerMoveHistoryEntryToFront(entry); return }
        let hash = entry.contentHash ?? contentHash(for: entry.item)
        guard let updated = repository.update(contentHash: hash, item: entry.item, transform: { stored in
            stored.date = Date()
        }) else { return }
        if let rowid = repository.fetchRowid(contentHash: hash, item: entry.item) {
            moveLoadedSummaryToFront(rowid: rowid, date: updated.date, isPinned: updated.isPinned)
        } else {
            reloadLoadedSummaries()
        }
        updateRecentContentHashes()
        notifyHistoryChanged()
    }

    /// Full-table path scan + directory walk; debounced and run off the main thread.
    private func schedulePruneUnreferencedMediaFiles() {
        pruneWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let referenced = self.repository.referencedStoragePaths()
            HistoryMediaStore.shared.removeUnreferencedFiles(keeping: referenced)
            HistoryThumbnailCache.pruneUnreferenced(keepingSourcePaths: referenced)
        }
        pruneWorkItem = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30, execute: work)
    }

    func writePlainTextToPasteboard(_ item: HistoryItem, textPath: String? = nil) {
        if ClipyProcessRole.isUIWorker { workerWritePlainTextToPasteboard(item, textPath: textPath); return }
        writeResolvedPlainTextToPasteboard(plainText(for: item, textPath: textPath))
    }

    func writeResolvedPlainTextToPasteboard(_ text: String?) {
        pasteboard.clearContents()
        if let text {
            pasteboard.setString(text, forType: .string)
            changeCount = pasteboard.changeCount
        }
    }

    func plainText(for item: HistoryItem, textPath: String? = nil) -> String? {
        if let textPath, let text = HistoryMediaStore.shared.text(at: textPath) {
            return text
        }
        switch item {
        case .text(let str):
            return str
        case .rtf(let path):
            return HistorySearchIndexBuilder.buildIndex(for: .rtf(path))
        case .html(let path):
            return HistorySearchIndexBuilder.buildIndex(for: .html(path))
        case .pdf(let path):
            return HistorySearchIndexBuilder.buildIndex(for: .pdf(path))
        case .image:
            return nil
        case .files(let urls):
            return urls.map(\.lastPathComponent).joined(separator: "\n")
        }
    }

    func plainText(for entry: HistoryEntry) -> String? {
        plainText(for: entry.item, textPath: entry.textPath)
    }

    func applyHistoryEntry(_ entry: HistoryEntry, action: HistorySelectAction) {
        switch action {
        case .copyOnly:
            if case .files(let urls) = entry.item {
                writeFileNamesToPasteboard(urls)
            } else {
                writeToPasteboard(entry.item, textPath: entry.textPath)
            }
            moveHistoryEntryToFront(entry)
        case .pastePlainAndClose, .pastePlainKeepOpen:
            writePlainTextToPasteboard(entry.item, textPath: entry.textPath)
            moveHistoryEntryToFront(entry)
            let keepOpen = action == .pastePlainKeepOpen
            if !keepOpen { MainWindow.shared.close(ifShowing: .history) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.simulatePasteIfTrusted() }
        case .pasteKeepOpen:
            performPaste(entry: entry, pasteFileAsName: true, closeWindow: false)
        case .pasteAndClose:
            performPaste(entry: entry, pasteFileAsName: true, closeWindow: true)
        }
    }

    private func performPaste(entry: HistoryEntry, pasteFileAsName: Bool, closeWindow: Bool) {
        moveHistoryEntryToFront(entry)

        let shouldAutoPaste: Bool
        if case .files(let urls) = entry.item, pasteFileAsName {
            writeFileNamesToPasteboard(urls)
            shouldAutoPaste = true
        } else if case .files = entry.item {
            writeToPasteboard(entry.item)
            shouldAutoPaste = false
        } else {
            writeToPasteboard(entry.item, textPath: entry.textPath)
            shouldAutoPaste = itemSupportsAutoPaste(entry.item)
        }

        if closeWindow {
            MainWindow.shared.close(ifShowing: .history)
        }

        guard shouldAutoPaste else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.simulatePasteIfTrusted() }
    }

    private func backfillSearchIndexesIfNeeded() {
        let pending = repository.entriesNeedingSearchIndex(limit: 100)
        guard !pending.isEmpty else { return }

        var changed = false
        for entry in pending {
            if let built = buildSearchIndex(for: entry), let hash = entry.contentHash {
                if repository.updateSearchIndex(contentHash: hash, text: built) {
                    changed = true
                }
            }
            if case .image = entry.item {
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleImageOCRIfNeeded(for: entry)
                }
            }
        }
        if changed {
            DispatchQueue.main.async { [weak self] in
                self?.notifyHistoryChanged()
            }
        }
    }

    private func buildSearchIndex(for entry: HistoryEntry) -> String? {
        if case .text = entry.item { return nil }
        return HistorySearchIndexBuilder.buildIndex(for: entry.item)
    }

    private func scheduleImageOCRIfNeeded(for entry: HistoryEntry) {
        guard case .image = entry.item, let hash = entry.contentHash else { return }
        // Ingesting any image (paste, screenshot, sync) decodes the full
        // bitmap and briefly holds several large buffers; schedule the
        // debounced reclaim that presses the pages back to the system.
        MemoryFootprintReclaimer.scheduleDelayedReclaim()
        // Recognition runs in a short-lived child. This preference controls
        // searchable image text and background CPU, not parent model residency.
        guard PreferencesManager.shared.isHistoryImageOCRIndexingEnabled else { return }
        guard !pendingIndexHashes.contains(hash) else { return }
        pendingIndexHashes.insert(hash)
        HistorySearchIndexBuilder.scheduleOCR(for: entry, contentHash: hash) { [weak self] contentHash, text in
            guard let self else { return }
            self.pendingIndexHashes.remove(contentHash)
            if self.pendingIndexHashes.isEmpty {
                // OCR is the last big allocator in a capture flow: Vision loads
                // its models and staging buffers on first use and regularly
                // outlives the 10s delayed reclaim (serial utility queue).
                // Re-arm once the queue drains so those pages are returned too.
                MemoryFootprintReclaimer.scheduleDelayedReclaim()
            }
            // Empty text = unreadable image or no OCR result; the hash is
            // still cleared above so future edits can retry indexing.
            guard !text.isEmpty else { return }
            if self.repository.updateSearchIndex(contentHash: contentHash, text: text) {
                self.notifyHistoryChanged()
            }
        }
    }

    #if CLIPY_CORE_TESTS
    init(testPasteboard: NSPasteboard) {
        self.pasteboard = testPasteboard
        self.changeCount = testPasteboard.changeCount
        self.fileHistoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("unused-history.json")
    }
    #endif
}
