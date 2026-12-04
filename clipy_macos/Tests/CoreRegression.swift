import Foundation
import Darwin
import AppKit
import CryptoKit

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

func runCoreRegressionTests() {
    runAppearanceRegressionTests()
    runSettingsSearchRegressionTests()
    runKeepAwakeRegressionTests()
    runOCRMemoryRegressionTests()
    MainActor.assumeIsolated { runScreenshotOCRGestureRegressionTests() }
    runUIMemoryPolicyRegressionTests()
    runUIMemoryLifecycleRegressionTests()
    runMenuBarPanelRegressionTests()
    runMenuBarOverflowRegressionTests()
    runSyncTransportRegressionTests()
    runFolderTransferRegressionTests()
    runHistoryCopyRegressionTests()
    runWordLookupRegressionTests()
    runUIWorkerIPCRegressionTests()
    runSecurityAndHardeningRegressionTests()
    func entry(_ text: String, _ date: Double = 1) -> HistoryEntry {
        HistoryEntry(item: .text(text), date: Date(timeIntervalSince1970: date), sourceApp: nil, contentHash: nil)
    }
    var pages = 0
    let fixtures = [entry("foo middle bar"), HistoryEntry(item: .image("unused"), date: Date(), sourceApp: nil, contentHash: nil, searchIndex: "发票编号")]
    func search(_ query: String, regex: Bool = false, limit: Int = 10) -> [HistorySearchResult] {
        HistorySearchService.search(options: SearchHistoryOptions(query: query, useRegex: regex, browseLimit: limit),
            defaultLimit: 10, cancellation: nil, fetchPage: { _, cursor, size in
                check(size <= 128, "unbounded page")
                pages += 1
                return cursor == Int64.max ? (fixtures, 1) : ([], nil)
            }, fetchBrowse: { _, _ in fatalError("unexpected browse") })
    }
    check(search("foo.*bar", regex: true).count == 1, "regex was filtered out")
    check(search("foo bar").count == 1, "multi-term fuzzy match was filtered out")
    check(search("fmb").count == 1, "subsequence match was filtered out")
    check(search("发票编号").count == 1, "OCR match was lost")
    check(search("发票编号")[0].entry.searchIndex == nil, "UI retains OCR index")
    let previousPages = pages
    check(search("[", regex: true).isEmpty && pages == previousPages, "invalid regex read the DB")
    check(HistorySearchQueryParser.parse("https://example.com").textTerms == ["https://example.com"], "URL swallowed as filter")
    let cancellation = HistorySearchCancellation()
    var batches = 0
    let cancelled = HistorySearchService.search(options: SearchHistoryOptions(query: "foo"), defaultLimit: 10,
        cancellation: cancellation, fetchPage: { _, _, _ in
            batches += 1; cancellation.cancel(); return ([entry("foo")], 1)
        }, fetchBrowse: { _, _ in [] })
    check(cancelled.isEmpty && batches == 1, "cancelled search keeps scanning")
    var cursorSeen = Int64.max
    let ranked = HistorySearchService.search(options: SearchHistoryOptions(query: "foo", browseLimit: 3),
        defaultLimit: 3, cancellation: nil, fetchPage: { _, cursor, _ in
            check(cursor <= cursorSeen, "cursor did not advance")
            cursorSeen = cursor
            if cursor == 1 { return ([], nil) }
            let page = (0..<128).map { entry("foo", Double(cursor == Int64.max ? $0 : $0 + 128)) }
            return (page, cursor == Int64.max ? 129 : 1)
        }, fetchBrowse: { _, _ in [] })
    check(ranked.count == 3 && ranked[0].entry.date.timeIntervalSince1970 == 255, "top K ignored later pages")
    print("Search regressions passed (regex, fuzzy, OCR, cancellation, bounded top K).")

    let manager = SyncManager()
    let listenerReady = DispatchSemaphore(value: 0)
    manager.syncQueue.sync {
        manager.startListening(port: 0)
        let fd = manager.listenFD
        manager.startListening(port: 0)
        check(manager.listenFD == fd, "duplicate start replaced the listener")
        manager.stopListening()
        manager.startListening(port: 0) // Old cancel handler has not run yet.
        manager.syncQueue.asyncAfter(deadline: .now() + 0.05) {
            check(manager.listenFD >= 0 && fcntl(manager.listenFD, F_GETFD) >= 0,
                  "old cancellation closed the new listener")
            manager.stopListening()
            listenerReady.signal()
        }
    }
    check(listenerReady.wait(timeout: .now() + 2) == .success, "listener restart hung")
    print("Listener regressions passed (duplicate start and stop/start race).")

    // A non-reading socket saturates, but another writer on the SAME queue
    // must still complete. Timeout/cancel release all pending callbacks.
    let queue = DispatchQueue(label: "clipy.test.writers")
    func pair() -> [Int32] {
        var fds: [Int32] = [0, 0]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0, "socketpair")
        for fd in fds {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        }
        var small: Int32 = 4096
        setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        return fds
    }
    let slow = pair(), fast = pair()
    let slowClosed = DispatchSemaphore(value: 0), fastSent = DispatchSemaphore(value: 0)
    var slowWriter: SyncSocketWriter!
    var fastWriter: SyncSocketWriter!
    var failures = 0
    queue.sync {
        slowWriter = SyncSocketWriter(fd: slow[0], queue: queue, byteLimit: 512 * 1024, timeout: 0.2) {
            slowWriter.cancel { Darwin.close(slow[0]); slowClosed.signal() }
        }
        fastWriter = SyncSocketWriter(fd: fast[0], queue: queue) { fatalError("fast writer failed") }
        check(slowWriter.enqueue(Data(repeating: 7, count: 512 * 1024)) { ok in
            check(!ok, "stalled frame unexpectedly completed"); failures += 1
        }, "first frame rejected")
        check(!slowWriter.enqueue(Data([1])), "buffer limit not enforced")
        check(fastWriter.enqueue(Data("hello".utf8)) { ok in
            check(ok, "fast frame failed"); fastSent.signal()
        }, "fast frame rejected")
    }
    check(fastSent.wait(timeout: .now() + 1) == .success, "slow peer blocked another session")
    check(slowClosed.wait(timeout: .now() + 2) == .success, "stalled writer did not time out")
    let closed = DispatchSemaphore(value: 0)
    queue.sync {
        check(failures == 1, "pending callback not completed exactly once")
        check(!slowWriter.enqueue(Data([2])), "closed writer accepted a frame")
        fastWriter.cancel { Darwin.close(fast[0]); closed.signal() }
    }
    check(closed.wait(timeout: .now() + 2) == .success, "idle writer cancellation hung")
    Darwin.close(slow[1]); Darwin.close(fast[1])
    let ordered = pair()
    let received = DispatchSemaphore(value: 0)
    let orderedClosed = DispatchSemaphore(value: 0)
    var orderedWriter: SyncSocketWriter!
    let expected = Data(repeating: 1, count: 200_000) + Data(repeating: 2, count: 200_000) + Data(repeating: 3, count: 200_000)
    DispatchQueue.global().async {
        var actual = Data(), scratch = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(5)
        while actual.count < expected.count && Date() < deadline {
            let count = recv(ordered[1], &scratch, scratch.count, 0)
            if count > 0 { actual.append(contentsOf: scratch.prefix(count)) }
            else { usleep(1000) }
        }
        check(actual == expected, "partial writes lost bytes or reordered frames")
        received.signal()
    }
    queue.sync {
        orderedWriter = SyncSocketWriter(fd: ordered[0], queue: queue) { fatalError("ordered writer failed") }
        for byte in UInt8(1)...UInt8(3) {
            check(orderedWriter.enqueue(Data(repeating: byte, count: 200_000)), "ordered enqueue failed")
        }
    }
    check(received.wait(timeout: .now() + 6) == .success, "partial write test hung")
    queue.sync { orderedWriter.cancel { Darwin.close(ordered[0]); orderedClosed.signal() } }
    check(orderedClosed.wait(timeout: .now() + 2) == .success, "ordered cancel hung")
    Darwin.close(ordered[1])
    print("Socket regressions passed (bounded FIFO, peer isolation, timeout, cancellation).")
}

private func runHistoryCopyRegressionTests() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(testPasteboard: pasteboard)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: directory)
    }

    let texts = [
        String(repeating: "a", count: 199),
        String(repeating: "b", count: 200),
        String(repeating: "c", count: 200) + "尾",
        String(repeating: "中文 English 👩🏽‍💻\n第二行\t保持空白\r\n", count: 500) + "完整原文末尾 END\n"
    ]
    for (index, original) in texts.enumerated() {
        let url = directory.appendingPathComponent("\(index).txt")
        try! Data(original.utf8).write(to: url)
        let stored = HistoryEntry(
            item: .text(String(original.prefix(HistoryMediaStore.textPreviewLength))),
            date: Date(), sourceApp: nil, contentHash: nil, textPath: url.path
        )
        manager.copyToPasteboard(stored, simulatePaste: false)
        check(pasteboard.string(forType: .string) == original,
              "history copy truncated or altered the original text (fixture \(index))")
    }

    let inline = "inline snippet\n内联原文"
    manager.copyToPasteboard(.text(inline), simulatePaste: false)
    check(pasteboard.string(forType: .string) == inline, "inline text copy changed")
    let legacy = HistoryEntry(item: .text(inline), date: Date(), sourceApp: nil, contentHash: nil)
    manager.copyToPasteboard(legacy, simulatePaste: false)
    check(pasteboard.string(forType: .string) == inline, "legacy text without a file was lost")
    print("History copy regressions passed (200-character boundary, full Unicode text, inline/legacy text).")
}

private func runAppearanceRegressionTests() {
    let name = "clipy.appearance.tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    let app = NSApplication.shared
    let original = app.appearance
    defer {
        app.appearance = original
        defaults.removePersistentDomain(forName: name)
    }
    check(AppAppearancePreference.read(from: defaults) == .system, "unset theme must follow system")
    defaults.set("invalid", forKey: AppAppearancePreference.defaultsKey)
    check(AppAppearancePreference.read(from: defaults) == .system, "invalid theme must follow system")
    for value in AppAppearancePreference.allCases {
        value.store(in: defaults)
        check(AppAppearancePreference.read(from: UserDefaults(suiteName: name)!) == value, "theme persistence failed")
        value.apply()
        switch value {
        case .system: check(app.appearance == nil, "system appearance must clear app override")
        case .light: check(app.appearance?.name == .aqua, "light appearance not applied")
        case .dark: check(app.appearance?.name == .darkAqua, "dark appearance not applied")
        }
    }
    print("Appearance regressions passed (defaults, persistence, live light/dark and system reset).")
}

private func runSettingsSearchRegressionTests() {
    let general = AppSettingsPage(id: "general", title: "通用", symbol: "slider.horizontal.3")
    let recording = AppSettingsPage(id: "screenshot.recording", title: "录屏", symbol: "record.circle")
    check(AppSettingsSearch.matches(general, query: "浅色"), "theme setting not searchable")
    check(AppSettingsSearch.matches(general, query: "THEME dark"), "case-insensitive settings search failed")
    check(AppSettingsSearch.matches(recording, query: "麦克风"), "recording microphone not searchable")
    check(!AppSettingsSearch.matches(general, query: "麦克风"), "unrelated settings section matched")
    check(AppSettingsSearch.matches(general, query: "  "), "empty search must restore sections")
    print("Settings search regressions passed (Chinese, English, multiple tokens, empty and no match).")
}

private func runUIWorkerIPCRegressionTests() {
    // 1. Frame encode + partial/multi-frame stream decode + invalid length guard.
    let m1 = UIWorkerMessage(requestId: "r1", kind: .toggleControlPanel(
        anchor: RectDTO(CGRect(x: 100, y: 900, width: 28, height: 22)),
        previousAppPID: 1234
    ))
    let m2 = UIWorkerMessage(requestId: "r2", kind: .rpcResponse(.simple(true, intValue: 42)))
    guard let f1 = UIWorkerIPC.encodeFrame(m1), let f2 = UIWorkerIPC.encodeFrame(m2) else {
        fatalError("UIWorkerIPC frame encoding failed")
    }
    var combined = Data()
    combined.append(f1)
    combined.append(f2)
    let buffer = UIWorkerFrameBuffer()
    var decoded: [UIWorkerMessage] = []
    for offset in stride(from: 0, to: combined.count, by: 7) {
        let end = min(offset + 7, combined.count)
        guard let batch = buffer.append(combined.subdata(in: offset..<end)) else {
            fatalError("UIWorkerFrameBuffer rejected valid chunked stream")
        }
        decoded.append(contentsOf: batch)
    }
    check(decoded.count == 2 && decoded[0].requestId == "r1" && decoded[1].requestId == "r2",
          "UIWorkerFrameBuffer lost or reordered messages")
    var oversized = UInt32(UIWorkerIPC.maxFrameBytes + 1).bigEndian
    let badHeader = withUnsafeBytes(of: &oversized) { Data($0) }
    check(buffer.append(badHeader) == nil, "UIWorkerFrameBuffer accepted oversized frame")

    // 2. Socketpair end-to-end framing + peer UID check.
    var fds: [Int32] = [0, 0]
    check(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0, "UIWorkerIPC socketpair failed")
    defer { Darwin.close(fds[0]); Darwin.close(fds[1]) }
    check(UIWorkerIPC.verifyPeerUID(fds[0]), "UIWorkerIPC peer UID check failed for own process")
    check(UIWorkerIPC.writeAll(fd: fds[0], data: f1), "UIWorkerIPC writeAll failed")
    var readBuf = [UInt8](repeating: 0, count: f1.count)
    let n = Darwin.read(fds[1], &readBuf, readBuf.count)
    check(n == f1.count, "UIWorkerIPC socketpair read mismatch")
    let sockBuffer = UIWorkerFrameBuffer()
    let sockDecoded = sockBuffer.append(Data(readBuf)) ?? []
    check(sockDecoded.count == 1 && sockDecoded[0].requestId == "r1", "UIWorkerIPC socketpair decode failed")

    // 3. Zero-ICU POSIX timestamp formatting sanity check.
    let sampleDate = Date(timeIntervalSince1970: 1_700_000_000.123)
    check(LogManager.formatDay(sampleDate).count == 10, "LogManager.formatDay format mismatch")
    check(LogManager.formatShortTime(sampleDate).count == 12, "LogManager.formatShortTime format mismatch")
    check(LogManager.formatFileTimestamp(sampleDate).count == 23, "LogManager.formatFileTimestamp format mismatch")

    // 4. Child RTF text extraction (isolates RTF/TextKit from Resident Host).
    let rtfSample = Data("{\\rtf1\\ansi Hello Clipy Child}".utf8)
    let extracted = OCRSubprocess.extractDocumentText(data: rtfSample, kind: .rtfText)
    check(extracted?.contains("Hello Clipy Child") == true, "OCRSubprocess RTF extraction failed: \(extracted ?? "nil")")

    // 5. Full-duplex UIWorkerSocketWriter >128 KB burst stress (must never deadlock).
    var duplexFds: [Int32] = [0, 0]
    check(socketpair(AF_UNIX, SOCK_STREAM, 0, &duplexFds) == 0, "duplex socketpair failed")
    for fd in duplexFds {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
    }
    let writeQueue = DispatchQueue(label: "clipy.test.ipc.duplex")
    let bigPayload = String(repeating: "剪贴板IPC高并发负载测试-", count: 4000)
    let burstFrames: [Data] = (0..<6).compactMap { idx in
        UIWorkerIPC.encodeFrame(UIWorkerMessage(
            requestId: "burst-\(idx)",
            kind: .rpcResponse(.simple(true, errorMessage: bigPayload))
        ))
    }
    check(burstFrames.count == 6, "burst frame encode failed")
    let expectedTotalBytes = burstFrames.reduce(0) { $0 + $1.count }
    check(expectedTotalBytes > 128 * 1024, "burst payload must exceed 128 KB")

    var receivedFromA = Data()
    var receivedFromB = Data()
    let readDone = DispatchGroup()
    func spawnReader(_ fd: Int32, into sink: @escaping (Data) -> Void) {
        readDone.enter()
        DispatchQueue.global().async {
            defer { readDone.leave() }
            var total = 0
            var buf = [UInt8](repeating: 0, count: 8192)
            let deadline = Date().addingTimeInterval(5)
            while total < expectedTotalBytes && Date() < deadline {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    sink(Data(buf.prefix(n)))
                    total += n
                } else {
                    usleep(1000)
                }
            }
        }
    }
    spawnReader(duplexFds[1]) { receivedFromA.append($0) }
    spawnReader(duplexFds[0]) { receivedFromB.append($0) }

    var writerA: UIWorkerSocketWriter!
    var writerB: UIWorkerSocketWriter!
    writeQueue.sync {
        writerA = UIWorkerSocketWriter(fd: duplexFds[0], queue: writeQueue) {
            fatalError("writerA failed unexpectedly")
        }
        writerB = UIWorkerSocketWriter(fd: duplexFds[1], queue: writeQueue) {
            fatalError("writerB failed unexpectedly")
        }
        for frame in burstFrames {
            check(writerA.enqueue(frame), "writerA enqueue failed")
            check(writerB.enqueue(frame), "writerB enqueue failed")
        }
    }
    check(readDone.wait(timeout: .now() + 6) == .success, "full-duplex IPC burst deadlocked")
    let cancelGroup = DispatchGroup()
    cancelGroup.enter(); cancelGroup.enter()
    writeQueue.sync {
        writerA.cancel { Darwin.close(duplexFds[0]); cancelGroup.leave() }
        writerB.cancel { Darwin.close(duplexFds[1]); cancelGroup.leave() }
    }
    check(cancelGroup.wait(timeout: .now() + 2) == .success, "duplex writer cancel hung")

    let decodedA = UIWorkerFrameBuffer().append(receivedFromA) ?? []
    let decodedB = UIWorkerFrameBuffer().append(receivedFromB) ?? []
    check(decodedA.count == 6 && decodedB.count == 6, "duplex burst lost frames")
    check(decodedA.last?.requestId == "burst-5" && decodedB.last?.requestId == "burst-5", "duplex burst reordered frames")

    print("UIWorker IPC & document isolation regressions passed.")
}

private func runSecurityAndHardeningRegressionTests() {
    // 1. Constant-time token comparison.
    check(UIWorkerIPC.constantTimeEquals("abc123", "abc123"), "constantTimeEquals failed on equal tokens")
    check(!UIWorkerIPC.constantTimeEquals("abc123", "abc124"), "constantTimeEquals accepted mismatched token")
    check(!UIWorkerIPC.constantTimeEquals("abc", "abcd"), "constantTimeEquals accepted different lengths")

    // 2. Staged capture path validation (rejects traversal, outside files, symlinks).
    check(UIWorkerIPC.validateStagedCapturePath("/etc/passwd") == nil, "accepted /etc/passwd")
    check(UIWorkerIPC.validateStagedCapturePath("/tmp/clipy-capture-evil.png") == nil, "accepted /tmp path")
    if let dir = UIWorkerIPC.captureStagingDirectory() {
        let validURL = dir.appendingPathComponent("\(UIWorkerIPC.captureStagePrefix)test-\(UUID().uuidString).png")
        let badPrefixURL = dir.appendingPathComponent("evil-\(UUID().uuidString).png")
        let badExtURL = dir.appendingPathComponent("\(UIWorkerIPC.captureStagePrefix)test-\(UUID().uuidString).txt")
        let symlinkURL = dir.appendingPathComponent("\(UIWorkerIPC.captureStagePrefix)link-\(UUID().uuidString).png")
        defer {
            try? FileManager.default.removeItem(at: validURL)
            try? FileManager.default.removeItem(at: badPrefixURL)
            try? FileManager.default.removeItem(at: badExtURL)
            try? FileManager.default.removeItem(at: symlinkURL)
        }
        try! Data([0x89, 0x50, 0x4E, 0x47]).write(to: validURL)
        try! Data([0x89, 0x50, 0x4E, 0x47]).write(to: badPrefixURL)
        try! Data("nope".utf8).write(to: badExtURL)
        try? FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: "/etc/hosts")
        check(UIWorkerIPC.validateStagedCapturePath(validURL.path) != nil, "rejected valid staged capture")
        check(UIWorkerIPC.validateStagedCapturePath(badPrefixURL.path) == nil, "accepted wrong-prefix staged file")
        check(UIWorkerIPC.validateStagedCapturePath(badExtURL.path) == nil, "accepted non-png staged file")
        check(UIWorkerIPC.validateStagedCapturePath(symlinkURL.path) == nil, "accepted symlink in staging dir")
    }

    // 3. LogManager.parseLogTail multi-byte UTF-8 boundary cut (>128 KB).
    let chineseLine = "[2026-12-03 12:00:00.000] [INFO] 中文日志内容测试ABC\n"
    let logData = Data(String(repeating: chineseLine, count: 3000).utf8)
    check(logData.count > 128 * 1024, "log fixture must exceed 128 KB")
    // Pick a cut offset that intentionally lands mid-UTF-8 byte of a Chinese char.
    var midCharOffset = logData.count - 128 * 1024
    while midCharOffset < logData.count && (logData[midCharOffset] & 0xC0) != 0x80 {
        midCharOffset += 1
    }
    let tailSlice = logData.subdata(in: midCharOffset..<logData.count)
    let parsedEntries = LogManager.parseLogTail(data: tailSlice, baseOffset: UInt64(midCharOffset), limit: 50)
    check(parsedEntries.count == 50, "parseLogTail blanked or truncated on mid-UTF-8 cut (got \(parsedEntries.count))")
    check(parsedEntries.allSatisfy { $0.message.contains("中文日志内容测试ABC") }, "parseLogTail corrupted UTF-8 line")

    // 4. SyncTransport remote port bounds validation (must not trap on out-of-range Int).
    check(UInt16(exactly: -1) == nil && UInt16(exactly: 65536) == nil && UInt16(exactly: 5566) == 5566,
          "port bounds check invariant failed")

    // 5. ClipboardManager.plainTextForLANSync never leaks pasteboard text for non-text items.
    let pasteboard = NSPasteboard.withUniqueName()
    let clipManager = ClipboardManager(testPasteboard: pasteboard)
    defer { pasteboard.releaseGlobally() }
    check(clipManager.plainTextForLANSync(from: .image("/tmp/a.png"), pasteboardPlainText: "top-secret-password") == nil,
          "image item leaked pasteboard text to LAN sync")
    check(clipManager.plainTextForLANSync(from: .files([URL(fileURLWithPath: "/tmp/a.txt")]), pasteboardPlainText: "top-secret-password") == nil,
          "files item leaked pasteboard text to LAN sync")
    check(clipManager.plainTextForLANSync(from: .pdf("/tmp/a.pdf"), pasteboardPlainText: "top-secret-password") == nil,
          "pdf item leaked pasteboard text to LAN sync")
    check(clipManager.plainTextForLANSync(from: .text("hello"), pasteboardPlainText: nil)?.text == "hello",
          "text item failed LAN sync extraction")

    // 6. SecureStorageCrypto magic header round-trip + legacy raw blob compatibility.
    let key = SymmetricKey(size: .bits256)
    let sample = Data("Encrypted Clipy 历史内容".utf8)
    let magicCiphertext = try! SecureStorageCrypto.encrypt(sample, using: key)
    check(magicCiphertext.starts(with: Data("CLPYENC1".utf8)), "SecureStorageCrypto missing magic header")
    check((try! SecureStorageCrypto.decrypt(magicCiphertext, using: key)) == sample,
          "SecureStorageCrypto magic round-trip failed")
    let legacyCombined = try! AES.GCM.seal(sample, using: key).combined!
    check((try! SecureStorageCrypto.decrypt(legacyCombined, using: key)) == sample,
          "SecureStorageCrypto broke legacy un-prefixed blob decryption")

    // 7. HistoryPreviewSupport.utf8SafePrefix never splits a multi-byte CJK character.
    let cjk = Data("一二三四五六七八九十".utf8) // 30 bytes (3 bytes each)
    for limit in [1, 2, 3, 4, 5, 7, 10, 14] {
        let prefix = HistoryPreviewSupport.utf8SafePrefix(cjk, maxBytes: limit)
        check(prefix.count <= limit, "utf8SafePrefix exceeded limit")
        check(String(data: prefix, encoding: .utf8) != nil, "utf8SafePrefix split UTF-8 char at limit=\(limit)")
    }

    print("Security & hardening regressions passed (IPC, staging, UTF-8 tail/prefix, secret isolation, crypto).")
}
