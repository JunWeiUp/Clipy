import Foundation
import CryptoKit

/// Chunked file transfer over the v2 session protocol (see docs/PROTOCOL.md).
///
/// - `file.meta`  sender → receiver, encrypted JSON metadata, `hash` = sha256.
/// - `file.chunk` sender → receiver, encrypted `u32 BE index ‖ bytes`, msgId = fileId.
/// - `file.ack`   receiver → sender, encrypted JSON `{fileId, ok, error?}`.
///
/// Transfers are interactive one-shots: nothing is enqueued into
/// `PendingSyncRepository`; if the session drops mid-transfer both sides
/// discard state and the user can simply retry.
extension SyncManager {
    static let fileChunkSize = 1024 * 1024
    static let fileMaxBytes = 1024 * 1024 * 1024
    static let fileIncomingIdleTimeout: TimeInterval = 120
    /// Kernel buffer sizing for throughput; correctness no longer relies on a
    /// whole frame fitting here because writes are event-driven.
    static let fileSendBufferSize = 4 * 1024 * 1024
    /// Pipelined chunk writes: this many frames may sit in flight before the
    /// sender pauses and waits. 2 × ~1.4 MiB ≈ 2.8 MiB burst memory.
    static let fileMaxInflightChunks = 2
    /// Bounds concurrent unauthenticated inbound transfers so LAN peers cannot exhaust RLIMIT_NOFILE or disk.
    static let maxIncomingFilesPerPeer = 4
    static let maxIncomingFilesGlobal = 8
    static let maxIncomingAggregateBytes = 2 * 1024 * 1024 * 1024

    private struct FileMeta: Decodable {
        let fileId: String
        let name: String
        let size: Int
        let chunkSize: Int
        let chunks: Int
        let sha256: String
        let folderFormat: String?
        let folderName: String?
    }

    // MARK: - Sending

    func sendFileToPeer(at url: URL, peerId targetId: String, completion: ((Bool, Error?) -> Void)? = nil) {
        if ClipyProcessRole.isUIWorker {
            workerSendFile(at: url, peerId: targetId, completion: completion)
            return
        }
        guard PreferencesManager.shared.isSyncEnabled else { completion?(false, nil); return }
        fileTransferQueue.async { [weak self] in
            guard let self else { DispatchQueue.main.async { completion?(false, nil) }; return }
            var prepared: FolderTransferArchive.Prepared?
            defer { prepared?.remove() }
            do {
                if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    prepared = try FolderTransferArchive.prepare(url, maxBytes: Self.fileMaxBytes)
                }
                let ok = self.sendFileToPeerSync(at: prepared?.url ?? url, peerId: targetId, folderName: prepared?.folderName)
                if ok { self.recordLastSentDevice(peerId: targetId) }
                DispatchQueue.main.async { completion?(ok, nil) }
            } catch {
                appLog("Folder preparation failed: \(error)", level: .warning)
                DispatchQueue.main.async { completion?(false, error) }
            }
        }
    }

    func sendFile(at url: URL, toDevice targetName: String) {
        guard let peer = availablePeers.first(where: { $0.displayName == targetName }) else { return }
        sendFileToPeer(at: url, peerId: peer.peerId)
    }

    /// Runs on `fileTransferQueue`; at most two chunks await asynchronous writes.
    /// Retaining the writer identity prevents writes into a replaced session.
    private func sendFileToPeerSync(at url: URL, peerId targetId: String, folderName: String? = nil) -> Bool {
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { return false }
        } catch {
            appLog("sendFile: cannot stat \(url.lastPathComponent): \(error)", level: .warning)
            return false
        }
        let length = values.fileSize ?? 0
        if length > Self.fileMaxBytes {
            appLog("sendFile: \(url.lastPathComponent) exceeds \(Self.fileMaxBytes) bytes", level: .warning)
            return false
        }

        guard let writer = waitForSessionWriter(peerId: targetId, timeout: 8) else {
            appLog("sendFile: no session with \(targetId.prefix(8))", level: .warning)
            return false
        }

        let fileId = UUID().uuidString
        let fileName = folderName.map { $0 + ".zip" } ?? url.lastPathComponent
        let chunkSize = Self.fileChunkSize
        let chunkCount = length == 0 ? 0 : (length + chunkSize - 1) / chunkSize

        guard let sha256Hex = hashFile(at: url) else {
            appLog("sendFile: cannot read \(fileName)", level: .warning)
            return false
        }

        // Register the ack waiter before the first frame goes out — the peer
        // may reject immediately after reading file.meta.
        let waiterKey = IncomingFileKey(peerId: targetId, fileId: fileId)
        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var ackResult: Bool?
        syncQueue.sync {
            fileAckWaiters[waiterKey] = { ok in
                resultLock.lock(); ackResult = ok; resultLock.unlock()
                semaphore.signal()
            }
        }

        func fail(_ reason: String) -> Bool {
            appLog("sendFile \(fileName): \(reason)", level: .warning)
            syncQueue.sync { _ = fileAckWaiters.removeValue(forKey: waiterKey) }
            return false
        }

        var metadata: [String: Any] = [
            "fileId": fileId, "name": fileName, "size": length,
            "chunkSize": chunkSize, "chunks": chunkCount, "sha256": sha256Hex,
        ]
        if let folderName {
            metadata["folderFormat"] = FolderTransferArchive.format
            metadata["folderName"] = folderName
        }
        guard let metaPayload = encodeFileTransferJSON(metadata) else { return fail("meta encode failed") }
        let metaEnvelope = SyncEnvelope.make(
            type: SyncType.fileMeta, peerId: peerId, name: displayName,
            hash: sha256Hex, payload: metaPayload
        )
        guard let metaData = encodeFrame(metaEnvelope) else { return fail("meta encode failed") }
        let metaSent = DispatchSemaphore(value: 0)
        let metaLock = NSLock()
        var metaOK = false
        syncQueue.async {
            self.enqueueFileFrame(metaData, writer: writer) { ok in
                metaLock.lock(); metaOK = ok; metaLock.unlock()
                metaSent.signal()
            }
        }
        metaSent.wait()
        metaLock.lock(); let didSendMeta = metaOK; metaLock.unlock()
        guard didSendMeta else { return fail("meta write failed") }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return fail("cannot open file") }
        defer { try? handle.close() }

        // Pipelined writes: dispatch frames to syncQueue and keep reading +
        // encrypting the next chunk while the previous one drains. Bounded by
        // a semaphore so memory stays capped; DispatchGroup awaits drain cleanly.
        let inflight = DispatchSemaphore(value: Self.fileMaxInflightChunks)
        let inFlightGroup = DispatchGroup()
        let flightLock = NSLock()
        var writeFailed = false

        func checkWriteFailed() -> Bool {
            flightLock.lock(); defer { flightLock.unlock() }
            return writeFailed
        }

        func dispatchFrame(_ frame: Data) {
            inflight.wait()
            inFlightGroup.enter()
            syncQueue.async { [weak self] in
                guard let self else {
                    flightLock.lock(); writeFailed = true; flightLock.unlock()
                    inflight.signal(); inFlightGroup.leave()
                    return
                }
                self.enqueueFileFrame(frame, writer: writer) { ok in
                    if !ok {
                        flightLock.lock(); writeFailed = true; flightLock.unlock()
                    }
                    inflight.signal()
                    inFlightGroup.leave()
                }
            }
        }

        var index: UInt32 = 0
        var truncatedSource = false
        while Int(index) < chunkCount {
            // Peer rejected mid-stream or a write already failed → stop.
            if checkWriteFailed() { return fail("chunk write failed") }
            if !syncQueue.sync(execute: { fileAckWaiters[waiterKey] != nil }) {
                resultLock.lock(); let rejected = ackResult == false; resultLock.unlock()
                if rejected { return fail("rejected by peer") }
            }
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                truncatedSource = true
                break
            }
            var plain = Data(count: 4)
            plain.reserveCapacity(4 + chunk.count)
            plain.withUnsafeMutableBytes { $0.storeBytes(of: index.bigEndian, as: UInt32.self) }
            plain.append(chunk)
            guard let payload = encryptBytes(plain) else { return fail("chunk encrypt failed") }
            let envelope = SyncEnvelope(
                v: SyncEnvelope.version, type: SyncType.fileChunk, msgId: fileId,
                peerId: peerId, name: displayName, port: nil,
                ts: Date().timeIntervalSince1970, hash: nil, payload: payload
            )
            guard let frame = encodeFrame(envelope) else { return fail("chunk encode failed") }
            dispatchFrame(frame)
            index &+= 1
        }

        // Wait until every dispatched frame has actually hit the socket.
        _ = inFlightGroup.wait(timeout: .now() + .seconds(30))
        if truncatedSource || Int(index) != chunkCount { return fail("source file changed during read") }
        if checkWriteFailed() { return fail("chunk write failed") }

        let timeout = max(45, length / (200 * 1024))
        if semaphore.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
            return fail("no ack within \(timeout)s")
        }
        resultLock.lock(); let ok = ackResult == true; resultLock.unlock()
        if ok { appLog("sendFile: \(fileName) (\(length) bytes) delivered to \(targetId.prefix(8))") }
        else { appLog("sendFile: \(fileName) rejected by \(targetId.prefix(8))", level: .warning) }
        syncQueue.sync { _ = fileAckWaiters.removeValue(forKey: waiterKey) }
        return ok
    }

    /// Producer retains at most two frames while waiting for FIFO space. Retry
    /// capacity without blocking the session queue or copying frame bytes.
    private func enqueueFileFrame(_ data: Data, writer: SyncSocketWriter,
                                  deadline: DispatchTime = .now() + 10,
                                  completion: @escaping (Bool) -> Void) {
        guard !writer.isClosed, DispatchTime.now() < deadline else { completion(false); return }
        if writer.canEnqueue(data) { writer.enqueue(data, completion: completion); return }
        syncQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { completion(false); return }
            self.enqueueFileFrame(data, writer: writer, deadline: deadline, completion: completion)
        }
    }

    /// Poll briefly for a live session, dialing `direct` (no auth, like the
    /// text send) once along the way.
    private func waitForSessionWriter(peerId: String, timeout: TimeInterval) -> SyncSocketWriter? {
        let deadline = Date().addingTimeInterval(timeout)
        var dialed = false
        while Date() < deadline {
            if let writer = syncQueue.sync(execute: { sessions[peerId]?.writer }) {
                return writer
            }
            if !dialed {
                dialed = true
                if let peer = peerSnapshot(peerId) {
                    dial(host: peer.host, port: peer.port, reason: "direct", peerId: peerId)
                } else if let cached = cachedEndpoint(for: peerId) {
                    dial(host: cached.host, port: cached.port, reason: "direct", peerId: peerId)
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return syncQueue.sync(execute: { sessions[peerId]?.writer })
    }

    private func hashFile(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            // `read(upToCount:)` returns nil (not empty Data) at EOF — only a
            // thrown error is a real failure. Treating nil as an error made
            // every transfer fail with "hash mismatch (got nil)".
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 1024 * 1024) } catch { return nil }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Receiving (all handlers run on syncQueue)

    func handleFileMeta(_ env: SyncEnvelope, from peerId: String) {
        guard let payload = env.payload, let plain = decrypt(payload),
              let data = plain.data(using: .utf8), let meta = try? JSONDecoder().decode(FileMeta.self, from: data)
        else {
            appLog("file.meta undecodable from \(peerId.prefix(8))", level: .warning)
            return
        }
        if meta.size < 0 || meta.size > Self.fileMaxBytes || meta.chunkSize <= 0
            || meta.chunkSize > Self.fileChunkSize || meta.sha256.isEmpty {
            appLog("file.meta rejected (invalid) from \(peerId.prefix(8))", level: .warning)
            sendFileAck(to: peerId, fileId: meta.fileId, ok: false, error: "tooLarge")
            return
        }
        guard meta.chunks == (meta.size == 0 ? 0 : (meta.size + meta.chunkSize - 1) / meta.chunkSize),
              (meta.folderFormat == nil && meta.folderName == nil)
                || (meta.folderFormat == FolderTransferArchive.format && meta.folderName?.isEmpty == false)
        else {
            sendFileAck(to: peerId, fileId: meta.fileId, ok: false, error: "invalidMetadata")
            return
        }

        let key = IncomingFileKey(peerId: peerId, fileId: meta.fileId)
        // A duplicate meta for the same (peerId, fileId) restarts the transfer.
        discardIncomingFile(key: key)

        let peerCount = incomingFiles.keys.filter { $0.peerId == peerId }.count
        let aggregateBytes = incomingFiles.values.reduce(0) { $0 + $1.fileSize }
        if peerCount >= Self.maxIncomingFilesPerPeer
            || incomingFiles.count >= Self.maxIncomingFilesGlobal
            || aggregateBytes + meta.size > Self.maxIncomingAggregateBytes {
            appLog("file.meta rejected (transfer cap reached) from \(peerId.prefix(8))", level: .warning)
            sendFileAck(to: peerId, fileId: meta.fileId, ok: false, error: "busy")
            return
        }

        // Never interpolate the remote fileId into a local filesystem path.
        let partURL = incomingFileDirectory().appendingPathComponent(".incoming-\(UUID().uuidString).part")
        FileManager.default.createFile(atPath: partURL.path, contents: nil)
        var state = IncomingFileState(
            peerId: peerId,
            senderName: env.name ?? String(peerId.prefix(8)),
            fileId: meta.fileId,
            fileName: Self.sanitizeFileName(meta.folderName ?? meta.name),
            fileSize: meta.size,
            chunkSize: meta.chunkSize,
            chunkCount: meta.chunks,
            sha256: meta.sha256,
            partURL: partURL,
            folderName: meta.folderName
        )
        // One persistent append handle instead of open/write/close per chunk.
        do {
            let handle = try FileHandle(forWritingTo: partURL)
            try handle.seekToEnd()
            state.handle = handle
        } catch {
            try? FileManager.default.removeItem(at: partURL)
            appLog("file.meta part file unavailable: \(error)", level: .error)
            sendFileAck(to: peerId, fileId: meta.fileId, ok: false, error: "ioError")
            return
        }
        incomingFiles[key] = state
        armIncomingIdleTimer(key: key)
        appLog("file.meta from \(peerId.prefix(8)): \(meta.name) (\(meta.size) bytes, \(meta.chunks) chunks)")
        // Zero-byte files carry no chunks; finish immediately.
        if meta.chunks == 0 {
            completeChunkedFile(key: key)
        }
    }

    func handleFileChunk(_ env: SyncEnvelope, from peerId: String) {
        // Chunks carry msgId = fileId.
        let key = IncomingFileKey(peerId: peerId, fileId: env.msgId)
        guard var state = incomingFiles[key],
              let payload = env.payload, let plain = decryptToBytes(payload), plain.count > 4
        else { return }
        let index = Int(plain.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        guard index < state.chunkCount else { return }
        let data = plain.dropFirst(4)
        guard index == state.received.count,
              data.count == min(state.chunkSize, state.fileSize - index * state.chunkSize) else {
            discardIncomingFile(key: key)
            sendFileAck(to: peerId, fileId: state.fileId, ok: false, error: "invalidChunk")
            return
        }
        do {
            guard let handle = state.handle else { return }
            try handle.write(contentsOf: data)
        } catch {
            appLog("file.chunk write failed: \(error)", level: .error)
            discardIncomingFile(key: key)
            sendFileAck(to: peerId, fileId: state.fileId, ok: false, error: "ioError")
            return
        }
        state.received.insert(index)
        incomingFiles[key] = state
        armIncomingIdleTimer(key: key)
        if state.received.count >= state.chunkCount {
            completeChunkedFile(key: key)
        }
    }

    /// Pull the finished state out of the map (closing the part-file handle)
    /// and hand the heavy verification tail to the separate receive queue.
    private func completeChunkedFile(key: IncomingFileKey) {
        guard var state = incomingFiles.removeValue(forKey: key) else { return }
        state.idleWork?.cancel()
        let handle = state.handle
        state.handle = nil
        if let handle { try? handle.close() }
        fileReceiveQueue.async { [weak self] in
            self?.completeIncomingFile(state)
        }
    }

    func handleFileAck(_ env: SyncEnvelope, from peerId: String) {
        guard let payload = env.payload, let plain = decrypt(payload),
              let data = plain.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fileId = json["fileId"] as? String
        else { return }
        let ok = json["ok"] as? Bool ?? false
        fileAckWaiters.removeValue(forKey: IncomingFileKey(peerId: peerId, fileId: fileId))?(ok)
    }

    /// Heavy tail of the receive path: hash verification, move into
    /// ~/Downloads/Clipy, history insert, ack. Runs on fileReceiveQueue with
    /// an isolated copy of the state (already removed from the live map).
    private func completeIncomingFile(_ state: IncomingFileState) {
        let sha256Hex = hashFile(at: state.partURL)
        if sha256Hex != state.sha256 {
            appLog("file transfer hash mismatch for \(state.fileName) (got \(sha256Hex?.prefix(8) ?? "nil"))", level: .warning)
            try? FileManager.default.removeItem(at: state.partURL)
            sendFileAckOnQueue(to: state.peerId, fileId: state.fileId, ok: false, error: "hashMismatch")
            return
        }
        let directory = incomingFileDirectory()
        let destination: URL
        do {
            if let folderName = state.folderName {
                destination = try FolderTransferArchive.unpack(state.partURL, folderName: folderName,
                                                               in: directory, maxBytes: Self.fileMaxBytes)
                try? FileManager.default.removeItem(at: state.partURL)
            } else {
                destination = Self.dedupeDestination(in: directory, fileName: state.fileName)
                try FileManager.default.moveItem(at: state.partURL, to: destination)
            }
        } catch {
            appLog("file receive move failed: \(error)", level: .error)
            try? FileManager.default.removeItem(at: state.partURL)
            sendFileAckOnQueue(to: state.peerId, fileId: state.fileId, ok: false, error: "ioError")
            return
        }
        let senderName = state.senderName
        #if !CLIPY_CORE_TESTS
        let fileName = destination.lastPathComponent
        DispatchQueue.main.async {
            ClipboardManager.shared.handleRemoteFileSync(url: destination, senderName: senderName)
            TransferNotifier.shared.notifyFileReceived(name: fileName, sender: senderName, destination: destination)
        }
        #endif
        sendFileAckOnQueue(to: state.peerId, fileId: state.fileId, ok: true)
        appLog("Received file \(state.fileName) (\(state.fileSize) bytes) from \(senderName)")
    }

    private func sendFileAckOnQueue(to peerId: String, fileId: String, ok: Bool, error: String? = nil) {
        syncQueue.async { [weak self] in
            self?.sendFileAck(to: peerId, fileId: fileId, ok: ok, error: error)
        }
    }

    private func sendFileAck(to peerId: String, fileId: String, ok: Bool, error: String? = nil) {
        var object: [String: Any] = ["fileId": fileId, "ok": ok]
        if let error { object["error"] = error }
        guard let payload = encodeFileTransferJSON(object) else { return }
        let env = SyncEnvelope.make(type: SyncType.fileAck, peerId: self.peerId, payload: payload)
        guard let data = encodeFrame(env), let fd = sessions[peerId]?.fd, sendSessionFrame(fd, data) else { return }
    }

    private func armIncomingIdleTimer(key: IncomingFileKey) {
        incomingFiles[key]?.idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let entry = self.incomingFiles.removeValue(forKey: key) else { return }
            appLog("Incoming file \(entry.fileName) timed out; discarded", level: .warning)
            if let handle = entry.handle { try? handle.close() }
            try? FileManager.default.removeItem(at: entry.partURL)
            self.sendFileAck(to: entry.peerId, fileId: entry.fileId, ok: false, error: "timeout")
        }
        incomingFiles[key]?.idleWork = work
        syncQueue.asyncAfter(deadline: .now() + Self.fileIncomingIdleTimeout, execute: work)
    }

    /// Drop an incoming transfer (state + part file). Session close and
    /// duplicate meta both funnel through here.
    func discardIncomingFile(key: IncomingFileKey) {
        guard let state = incomingFiles.removeValue(forKey: key) else { return }
        state.idleWork?.cancel()
        if let handle = state.handle { try? handle.close() }
        try? FileManager.default.removeItem(at: state.partURL)
    }

    func discardIncomingFiles(from peerId: String) {
        for key in incomingFiles.keys where key.peerId == peerId {
            discardIncomingFile(key: key)
        }
    }

    func failFileAckWaiters(for peerId: String) {
        let matching = fileAckWaiters.keys.filter { $0.peerId == peerId }
        for key in matching {
            fileAckWaiters.removeValue(forKey: key)?(false)
        }
    }

    func failAllFileAckWaiters() {
        let all = fileAckWaiters
        fileAckWaiters.removeAll()
        for (_, waiter) in all {
            waiter(false)
        }
    }

    /// Removes orphaned `.incoming-*.part` and `.folder-*` temp artifacts left by crashes.
    static func sweepOrphanedTransferTempFiles() {
        let dir = fileReceiveDirectory()
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let name = item.lastPathComponent
            if (name.hasPrefix(".incoming-") && name.hasSuffix(".part")) || name.hasPrefix(".folder-") {
                try? fm.removeItem(at: item)
            }
        }
    }

    private func encodeFileTransferJSON(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return encrypt(json)
    }

    // MARK: - Paths

    private func incomingFileDirectory() -> URL {
        #if CLIPY_CORE_TESTS
        if let directory = fileReceiveDirectoryForTesting { return directory }
        #endif
        return Self.fileReceiveDirectory()
    }

    /// Parts live next to the destination so the final move stays on one
    /// volume (atomic rename).
    static func fileReceiveDirectory() -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = downloads.appendingPathComponent("Clipy", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func sanitizeFileName(_ name: String) -> String {
        var cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\u{0}", with: "")
        // Keep the receive dir browsable: no hidden/dot-prefixed results.
        while cleaned.hasPrefix(".") { cleaned = String(cleaned.dropFirst()) }
        return cleaned.isEmpty ? "file" : cleaned
    }

    static func dedupeDestination(in directory: URL, fileName: String, isDirectory: Bool = false) -> URL {
        func exists(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path)
                || (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
        }
        var candidate = directory.appendingPathComponent(fileName)
        guard exists(candidate) else { return candidate }
        let stem = isDirectory ? fileName : (fileName as NSString).deletingPathExtension
        let ext = isDirectory ? "" : (fileName as NSString).pathExtension
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            candidate = directory.appendingPathComponent(name)
            if !exists(candidate) { return candidate }
            n += 1
        }
    }
}
