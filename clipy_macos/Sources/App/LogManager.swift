import Foundation
import Darwin

class LogManager: ObservableObject {
    static let shared = LogManager()

    /// Zero-ICU timestamp formatting using POSIX `localtime_r` so Resident Host
    /// never pulls in Foundation/ICU DateFormatter locale tables (~500 KB).
    private static func localComponents(for date: Date) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, ms: Int) {
        let interval = date.timeIntervalSince1970
        let whole = floor(interval)
        let ms = max(0, min(999, Int(((interval - whole) * 1000.0).rounded(.down))))
        var t = time_t(whole)
        var tmVal = tm()
        localtime_r(&t, &tmVal)
        return (
            Int(tmVal.tm_year) + 1900,
            Int(tmVal.tm_mon) + 1,
            Int(tmVal.tm_mday),
            Int(tmVal.tm_hour),
            Int(tmVal.tm_min),
            Int(tmVal.tm_sec),
            ms
        )
    }

    static func formatShortTime(_ date: Date) -> String {
        let c = localComponents(for: date)
        return String(format: "%02d:%02d:%02d.%03d", c.hour, c.minute, c.second, c.ms)
    }

    static func formatFileTimestamp(_ date: Date) -> String {
        let c = localComponents(for: date)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d.%03d", c.year, c.month, c.day, c.hour, c.minute, c.second, c.ms)
    }

    static func formatDay(_ date: Date) -> String {
        let c = localComponents(for: date)
        return String(format: "%04d-%02d-%02d", c.year, c.month, c.day)
    }

    struct LogEntry: Identifiable, Equatable {
        let id: String
        let timestamp: Date
        let message: String
        let level: LogLevel
        let preformattedTime: String?

        init(id: String = UUID().uuidString, timestamp: Date, message: String, level: LogLevel, preformattedTime: String? = nil) {
            self.id = id
            self.timestamp = timestamp
            self.message = message
            self.level = level
            self.preformattedTime = preformattedTime
        }

        var formattedTimestamp: String {
            preformattedTime ?? LogManager.formatShortTime(timestamp)
        }
    }

    enum LogLevel: String {
        case info = "INFO"
        case error = "ERROR"
        case warning = "WARN"
        case debug = "DEBUG"
    }

    @Published var logs: [LogEntry] = []
    // In-memory ring for the Log window only; the full history lives in the
    // daily files under ~/Library/Logs/ClipyClone/.
    private let maxLogs = 200

    /// Batch buffer: log lines land here first so hot paths (sync/file transfer)
    /// don't hit the main thread once per line.
    private let bufferQueue = DispatchQueue(label: "com.clipy.log-buffer")
    private var pendingEntries: [LogEntry] = []
    private var flushScheduled = false

    private var fileHandleDay: String?
    private var clearedFileDay: String?
    private var clearedFileOffset: UInt64 = 0
    private var lastLoadedFileDay: String?
    private var lastLoadedFileSize: UInt64 = 0

    static let retentionDays = 7

    /// `~/Library/Logs/ClipyClone` — survives relaunches, readable in Console.app.
    static var logDirectory: URL {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
        return base.appendingPathComponent("Logs/ClipyClone", isDirectory: true)
    }

    static var currentLogFile: URL {
        logDirectory.appendingPathComponent("ClipyClone-\(formatDay(Date())).log")
    }

    private init() {}

    /// Writes the session banner and drops expired files. Call once at launch.
    func startSession() {
        bufferQueue.async {
            self.pruneExpiredFiles()
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
            self.writeToFile(
                "\n===== session start · v\(version) (\(build)) · pid \(ProcessInfo.processInfo.processIdentifier) "
                + "· macOS \(ProcessInfo.processInfo.operatingSystemVersionString) =====\n"
            )
        }
    }

    func log(_ message: String, level: LogLevel = .info) {
        let entry = LogEntry(timestamp: Date(), message: message, level: level)

        #if DEBUG
        print("[\(entry.formattedTimestamp)] [\(level.rawValue)] \(message)")
        #endif

        bufferQueue.async {
            self.pendingEntries.append(entry)
            if !self.flushScheduled {
                self.flushScheduled = true
                self.bufferQueue.asyncAfter(deadline: .now() + 0.5) {
                    self.flushPending()
                }
            }
        }
    }

    /// Synchronously drains buffered entries to disk (used before clean UI worker exit).
    func flushSynchronously() {
        let pending = bufferQueue.sync { () -> [LogEntry] in
            let entries = pendingEntries
            pendingEntries = []
            flushScheduled = false
            return entries
        }
        guard !pending.isEmpty else { return }
        writeToFile(pending.map(Self.fileLine).joined(), sync: false)
    }

    /// Synchronous, buffer-bypassing write for the moments before the process dies.
    func logFatalSynchronously(_ message: String) {
        let line = "[\(Self.formatFileTimestamp(Date()))] [FATAL] \(message)\n"
        let pending = bufferQueue.sync { () -> [LogEntry] in
            let entries = pendingEntries
            pendingEntries = []
            return entries
        }
        writeToFile(pending.map(Self.fileLine).joined(), sync: true)
        writeToFile(line, sync: true)
    }

    private func flushPending() {
        let entries = pendingEntries
        pendingEntries = []
        flushScheduled = false
        guard !entries.isEmpty else { return }

        writeToFile(entries.map(Self.fileLine).joined())

        // Resident Host has no LogWindow: skip retaining an in-memory log ring.
        guard !ClipyProcessRole.isResidentHost else { return }

        DispatchQueue.main.async {
            // Newest first, mirroring the previous insert(at: 0) behaviour.
            self.logs.insert(contentsOf: entries.reversed(), at: 0)
            if self.logs.count > self.maxLogs {
                self.logs.removeLast(self.logs.count - self.maxLogs)
            }
        }
    }

    private static func fileLine(_ entry: LogEntry) -> String {
        "[\(formatFileTimestamp(entry.timestamp))] [\(entry.level.rawValue)] \(entry.message)\n"
    }

    // MARK: - File output

    private func writeToFile(_ text: String, sync: Bool = false) {
        guard !text.isEmpty, let data = text.data(using: .utf8) else { return }
        let day = Self.formatDay(Date())
        let directory = Self.logDirectory
        if fileHandleDay != day {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fileHandleDay = day
        }
        let path = directory.appendingPathComponent("ClipyClone-\(day).log").path
        // Atomic O_APPEND lets Resident Host and UI Worker share one daily log safely.
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o644))
        guard fd >= 0 else { return }
        defer { close(fd) }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 { offset += n }
                else if n == -1 && errno == EINTR { continue }
                else { break }
            }
        }
        if sync { _ = fsync(fd) }
    }

    /// Parses a UTF-8 log tail safely even if `baseOffset > 0` landed in the middle
    /// of a multi-byte character, assigning deterministic line IDs so SwiftUI lists
    /// keep scroll position and text selection stable across refreshes.
    static func parseLogTail(
        data: Data,
        baseOffset: UInt64,
        limit: Int = 200
    ) -> [LogEntry] {
        guard !data.isEmpty, limit > 0 else { return [] }
        // Split at raw newline bytes (0x0A never occurs inside a multi-byte UTF-8 sequence).
        var sliceStart = 0
        if baseOffset > 0 {
            if let firstNewline = data.firstIndex(of: 0x0A) {
                sliceStart = firstNewline + 1
            } else {
                return []
            }
        }
        guard sliceStart < data.count else { return [] }
        var lineRanges: [(start: Int, end: Int)] = []
        var cursor = sliceStart
        while cursor < data.count {
            let end = data[cursor...].firstIndex(of: 0x0A) ?? data.count
            if end > cursor {
                lineRanges.append((cursor, end))
            }
            cursor = end + 1
        }
        let selected = lineRanges.suffix(limit)
        var parsed: [LogEntry] = []
        parsed.reserveCapacity(selected.count)
        let now = Date()
        for range in selected.reversed() {
            let lineData = data[range.start..<range.end]
            let line = String(decoding: lineData, as: UTF8.self)
            let lineId = "disk:\(baseOffset + UInt64(range.start))"
            if line.hasPrefix("["), line.count > 26,
               let closeTime = line.firstIndex(of: "]") {
                let timePart = String(line[line.index(after: line.startIndex)..<closeTime])
                let shortTime = timePart.split(separator: " ").last.map(String.init) ?? timePart
                let afterTime = line[line.index(after: closeTime)...].drop(while: { $0 == " " })
                if afterTime.hasPrefix("["), let closeLevel = afterTime.firstIndex(of: "]") {
                    let levelStr = String(afterTime[afterTime.index(after: afterTime.startIndex)..<closeLevel])
                    let level = LogLevel(rawValue: levelStr) ?? .info
                    let message = String(afterTime[afterTime.index(after: closeLevel)...]).trimmingCharacters(in: .whitespaces)
                    parsed.append(LogEntry(id: lineId, timestamp: now, message: message, level: level, preformattedTime: shortTime))
                    continue
                }
            }
            parsed.append(LogEntry(id: lineId, timestamp: now, message: line, level: .info, preformattedTime: ""))
        }
        return parsed
    }

    /// Loads the latest entries from today's log file so UI Worker's LogWindow
    /// displays Resident Host + Worker logs without keeping a ring in Resident Host.
    func loadRecentFromDisk(limit: Int = 200, force: Bool = false) {
        bufferQueue.async {
            let day = Self.formatDay(Date())
            if self.clearedFileDay != day {
                self.clearedFileDay = nil
                self.clearedFileOffset = 0
            }
            let fileURL = Self.logDirectory.appendingPathComponent("ClipyClone-\(day).log")
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return }
            defer { try? handle.close() }
            let fileSize = (try? handle.seekToEnd()) ?? 0
            if !force && self.lastLoadedFileDay == day && self.lastLoadedFileSize == fileSize {
                return
            }
            self.lastLoadedFileDay = day
            self.lastLoadedFileSize = fileSize

            let minOffset = self.clearedFileDay == day ? min(self.clearedFileOffset, fileSize) : 0
            guard fileSize > minOffset else {
                DispatchQueue.main.async {
                    if !self.logs.isEmpty { self.logs.removeAll() }
                }
                return
            }
            let maxReadBytes: UInt64 = 128 * 1024
            let startOffset = max(minOffset, fileSize > maxReadBytes ? fileSize - maxReadBytes : 0)
            try? handle.seek(toOffset: startOffset)
            guard let data = try? handle.readToEnd() else { return }
            let parsed = Self.parseLogTail(data: data, baseOffset: startOffset, limit: limit)
            DispatchQueue.main.async {
                if self.logs != parsed {
                    self.logs = parsed
                }
            }
        }
    }

    private func pruneExpiredFiles() {
        let directory = Self.logDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-Double(Self.retentionDays) * 86_400)
        for file in files where file.pathExtension == "log" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Clears the in-memory view only — files on disk are the crash record and stay put.
    /// Records the current file end offset so `loadRecentFromDisk()` does not immediately
    /// resurrect cleared lines on the next UI Worker refresh tick.
    func clear() {
        bufferQueue.async {
            self.pendingEntries.removeAll()
            let day = Self.formatDay(Date())
            let fileURL = Self.logDirectory.appendingPathComponent("ClipyClone-\(day).log")
            let currentSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
            self.clearedFileDay = day
            self.clearedFileOffset = currentSize
            self.lastLoadedFileDay = day
            self.lastLoadedFileSize = currentSize
        }
        DispatchQueue.main.async {
            self.logs.removeAll()
        }
    }
}

/// Captures both uncaught Objective-C exceptions and fatal POSIX signals so a
/// trace always lands in the log file before the process dies.
///
/// Why two mechanisms: `NSSetUncaughtExceptionHandler` only catches ObjC
/// `NSException` — it never fires for a signal-driven crash (SIGABRT from a
/// TCC privacy violation, SIGSEGV/SIGBUS from native code, etc.), which is why
/// earlier "the app just crashed" incidents left no trace in this file. The
/// signal handler below closes that gap using only async-signal-safe POSIX
/// calls, then re-raises the signal so macOS `ReportCrash` still emits a
/// system `.ips` report (full machine stack) plus the "unexpectedly quit" dialog.
enum CrashReporter {
    /// Today's log path, captured at `install()` time (main context — safe) and
    /// leaked on purpose: the process is about to die, and the signal handler
    /// must not call `FileManager`/`DateFormatter` to recompute it.
    private static var crashLogPath: UnsafeMutablePointer<CChar>?

    /// Preallocated backtrace buffer so the signal handler never `malloc`s
    /// (malloc is not async-signal-safe). One crash is terminal, so a single
    /// shared buffer is fine — there is no re-entrancy to worry about.
    private static var backtraceBuffer: UnsafeMutablePointer<UnsafeMutableRawPointer?>?

    static func install() {
        // --- Capture everything that is NOT async-signal-safe while still on the
        // main queue: the log path, and force symbol binding for backtrace()/
        // backtrace_symbols_fd (their *first* call would otherwise hit lazy
        // binding, which is unsafe inside a signal handler). ---
        let path = LogManager.currentLogFile.path
        crashLogPath = strdup(path)

        let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 64)
        frames.initialize(repeating: nil, count: 64)
        backtraceBuffer = frames
        let devNull = open("/dev/null", O_WRONLY)
        if devNull >= 0 {
            let n = backtrace(frames, 64)
            backtrace_symbols_fd(frames, n, devNull)
            close(devNull)
        }

        // ObjC NSException handler — unchanged. Swift cannot catch these, the
        // file is the only trace besides the system crash report.
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n    ")
            LogManager.shared.logFatalSynchronously(
                "Uncaught \(exception.name.rawValue): \(exception.reason ?? "no reason")\n    \(stack)"
            )
        }

        // POSIX signal handler. `@convention(c)` so it can be stored as a raw
        // `sighandler_t`. The body only calls async-signal-safe code.
        let handler: @convention(c) (Int32) -> Void = { sig in
            CrashReporter.writeSignalTrace(sig)
            // Restore the default disposition and re-raise so ReportCrash still
            // produces the system .ips report + "unexpectedly quit" dialog.
            signal(sig, SIG_DFL)
            raise(sig)
            // Should not return; guarantee termination if it somehow does.
            _exit(128 + sig)
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGILL] {
            signal(sig, handler)
        }
        // A sync peer closing its socket mid-write must not abort us.
        signal(SIGPIPE, SIG_IGN)
    }

    /// Async-signal-safe crash trace writer.
    ///
    /// Only uses POSIX primitives documented safe inside a signal handler:
    /// `open`/`write`/`fsync`/`close`, `backtrace`/`backtrace_symbols_fd`,
    /// `time`/`ctime_r`, plus trivial byte/integer arithmetic. No `snprintf`
    /// (variadic — unavailable in Swift), no `Foundation` formatting. It
    /// deliberately does NOT touch `logFatalSynchronously` (uses
    /// `bufferQueue.sync`, `DateFormatter`, `FileHandle.synchronize`) — those
    /// would deadlock or crash a second time from this context.
    private static func writeSignalTrace(_ sig: Int32) {
        guard let pathPtr = crashLogPath, let frames = backtraceBuffer else { return }
        let fd = open(pathPtr, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o644))
        guard fd >= 0 else { return }
        defer { close(fd) }

        var now: time_t = 0
        time(&now)
        var timebuf = [CChar](repeating: 0, count: 32)
        ctime_r(&now, &timebuf)

        // Header: "[<time>] [FATAL] signal <n> captured ...\nCall stack:\n"
        // Assembled by hand to stay async-signal-safe (no printf/string interp).
        writeStr(fd, "[")
        writeCStr(fd, timebuf)
        writeStr(fd, "] [FATAL] signal ")
        writeInt32(fd, sig)
        writeStr(fd, " captured — see ~/Library/Logs/DiagnosticReports for the full system .ips\nCall stack:\n")

        let count = backtrace(frames, 64)
        backtrace_symbols_fd(frames, count, fd)

        writeStr(fd, "\n==============================\n")

        fsync(fd)
    }

    /// Writes a StaticString literal directly from static rodata without heap allocation.
    @inline(__always)
    private static func writeStr(_ fd: Int32, _ s: StaticString) {
        _ = write(fd, s.utf8Start, s.utf8CodeUnitCount)
    }

    /// Writes a NUL-terminated C string buffer (e.g. ctime_r output).
    @inline(__always)
    private static func writeCStr(_ fd: Int32, _ buf: [CChar]) {
        buf.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            var len = 0
            while len < ptr.count && base[len] != 0 { len += 1 }
            _ = write(fd, base, len)
        }
    }

    /// Writes a signed Int32 in decimal using stack storage only (zero heap allocation).
    @inline(__always)
    private static func writeInt32(_ fd: Int32, _ value: Int32) {
        var stackBuf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                       UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &stackBuf) { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var pos = 16
            var v = value < 0 ? UInt32(bitPattern: 0 &- value) : UInt32(value)
            if v == 0 {
                pos -= 1
                ptr[pos] = 48
            } else {
                while v > 0 && pos > 1 {
                    pos -= 1
                    ptr[pos] = UInt8(v % 10) + 48
                    v /= 10
                }
            }
            if value < 0 && pos > 0 {
                pos -= 1
                ptr[pos] = 45
            }
            _ = write(fd, ptr.advanced(by: pos), 16 - pos)
        }
    }
}

// 全局便捷方法
func appLog(_ message: String, level: LogManager.LogLevel = .info) {
    LogManager.shared.log(message, level: level)
}
