import Foundation
import Darwin
import Network

extension SyncManager {
    enum ConnectFailure: Hashable {
        case timeout, refused, unreachable, other
        init(errno err: Int32) {
            switch err {
            case ECONNREFUSED: self = .refused
            case EHOSTUNREACH, ENETUNREACH: self = .unreachable
            default: self = .other
            }
        }
        init(soError err: Int32) { self.init(errno: err) }
        var label: String {
            switch self {
            case .timeout: return "timeout"
            case .refused: return "refused"
            case .unreachable: return "unreachable"
            case .other: return "other"
            }
        }
    }

    enum HandshakeFailure {
        case writeFail, readTimeout, versionMismatch, selfHandshake, badType, peerIdentityChanged
        var label: String {
            switch self {
            case .writeFail: return "writeFail"
            case .readTimeout: return "readTimeout"
            case .versionMismatch: return "versionMismatch"
            case .selfHandshake: return "selfHandshake"
            case .badType: return "badType"
            case .peerIdentityChanged: return "peerIdentityChanged"
            }
        }
    }

    final class ScanStats {
        private let lock = NSLock()
        private var attempted = 0
        private var connectOk = 0
        private var connectFail: [ConnectFailure: Int] = [:]
        private var handshakeFail: [HandshakeFailure: Int] = [:]
        func recordAttempt() { lock.lock(); defer { lock.unlock() }; attempted += 1 }
        func recordConnectOk() { lock.lock(); defer { lock.unlock() }; connectOk += 1 }
        func recordConnectFailure(_ failure: ConnectFailure) { lock.lock(); defer { lock.unlock() }; connectFail[failure, default: 0] += 1 }
        func recordHandshakeFailure(_ failure: HandshakeFailure) { lock.lock(); defer { lock.unlock() }; handshakeFail[failure, default: 0] += 1 }
        func summary() -> String {
            lock.lock(); defer { lock.unlock() }
            let handshakeFailureTotal = handshakeFail.values.reduce(0, +)
            let connectFailures = connectFail.sorted { $0.key.label < $1.key.label }.map { "\($0.key.label)=\($0.value)" }.joined(separator: ",")
            let handshakeFailures = handshakeFail.sorted { $0.key.label < $1.key.label }.map { "\($0.key.label)=\($0.value)" }.joined(separator: ",")
            return "attempted=\(attempted) connect_ok=\(connectOk) handshake_ok=\(max(connectOk - handshakeFailureTotal, 0)) | connect_fail{\(connectFailures)} handshake_fail{\(handshakeFailures)}"
        }
    }

    var currentGeneration: Int {
        scanStateLock.lock()
        defer { scanStateLock.unlock() }
        return serviceGeneration
    }

    func dial(host: String, port: UInt16, reason: String, peerId: String? = nil, timeout: TimeInterval = SyncManager.connectTimeout) {
        scanQueue.async { [weak self] in
            self?.dialOnScanQueue(host: host, port: port, reason: reason, peerId: peerId, timeout: timeout, stats: nil)
        }
    }

    /// Non-`scan`/`direct` dials require an authorized peerId (clipboard ∪ notification).
    /// `direct` = device-list one-shot send (text/file); no mutual auth.
    func allowsProactiveDial(reason: String, peerId: String?) -> Bool {
        if reason == "scan" || reason == "direct" { return true }
        guard let peerId, !peerId.isEmpty else { return false }
        return Set(PreferencesManager.shared.authorizedPeerIds).contains(peerId)
    }

    func resolvePeerId(host: String, port: UInt16) -> String? {
        if let id = syncQueue.sync(execute: { sessions.first(where: { $0.value.host == host })?.key }) {
            return id
        }
        peersLock.lock()
        let fromMemory = discoveredPeers.values.first(where: { $0.host == host && $0.port == port })?.peerId
        peersLock.unlock()
        if let fromMemory { return fromMemory }
        return loadEndpointCacheEntries().first(where: { $0.host == host && $0.port == port })?.peerId
    }

    /// Cache/manual attempts validate a remembered identity. They must not hide
    /// the same address from a user scan, which may discover a replacement peer.
    /// Keep separate buckets for scan vs. non-scan dials so concurrent cache/manual/direct
    /// dials to the same endpoint are deduplicated without suppressing an explicit scan.
    func reserveScanDial(host: String, port: UInt16, reason: String, now: Date = Date()) -> Bool {
        let bucket = (reason == "scan") ? "scan" : "dial"
        let key = "\(bucket):\(host):\(port)"
        dialDedupLock.lock()
        defer { dialDedupLock.unlock() }
        if let last = lastDialAt[key], now.timeIntervalSince(last) < dialDedupTTL { return false }
        lastDialAt[key] = now
        return true
    }

    func dialOnScanQueue(host: String, port: UInt16, reason: String, peerId: String? = nil, timeout: TimeInterval, stats: ScanStats?) {
        guard !host.hasPrefix("relay:") else { return }
        let resolvedPeerId = peerId ?? (reason == "scan" ? nil : resolvePeerId(host: host, port: port))
        if !allowsProactiveDial(reason: reason, peerId: resolvedPeerId) {
            return
        }
        guard reserveScanDial(host: host, port: port, reason: reason) else { return }
        if syncQueue.sync(execute: { sessions.values.contains { $0.host == host } }) { return }

        if reason == "scan" { stats?.recordAttempt() }
        var failure: ConnectFailure?
        guard let fd = tcpConnectDiag(host: host, port: port, timeout: timeout, failure: &failure) else {
            if reason == "scan" { stats?.recordConnectFailure(failure ?? .other) }
            else {
                appLog("Dial \(reason) \(host):\(port) failed: connect(\(failure?.label ?? "unknown"))", level: .warning)
                // A dead authorized endpoint is the auto-rediscover signal;
                // scan/direct dials have no stable peer identity to count against.
                if let resolvedPeerId {
                    noteAuthorizedDialFailure(peerId: resolvedPeerId)
                    diagnostics.noteError(peerId: resolvedPeerId, host: host, "connect(\(failure?.label ?? "unknown"))")
                }
            }
            return
        }
        if reason == "scan" { stats?.recordConnectOk() }
        performHandshake(fd: fd, host: host, port: port, inbound: false, expectedPeerId: peerId) { handshakeFailure in
            if reason == "scan" { stats?.recordHandshakeFailure(handshakeFailure) }
            else {
                appLog("Dial \(reason) \(host):\(port) failed: handshake(\(handshakeFailure.label))", level: .warning)
                if let resolvedPeerId {
                    self.diagnostics.noteError(peerId: resolvedPeerId, host: host, "handshake(\(handshakeFailure.label))")
                }
            }
        }
    }

    func performHandshake(fd: Int32, host: String, port: UInt16, inbound: Bool, expectedPeerId: String? = nil, expectedGeneration: Int? = nil, onFailure: ((HandshakeFailure) -> Void)? = nil) {
        let generation = expectedGeneration ?? currentGeneration
        guard generation == currentGeneration else { Darwin.close(fd); return }
        let hello = SyncEnvelope.make(type: SyncType.hello, peerId: peerId, name: displayName, port: Int(syncPort))
        guard let helloData = encodeFrame(hello), writeAll(fd, helloData) else {
            onFailure?(.writeFail); Darwin.close(fd); return
        }
        guard let frame = readOneFrame(fd: fd, timeout: Self.handshakeTimeout), let env = decodeEnvelope(frame) else {
            onFailure?(.readTimeout); Darwin.close(fd); return
        }
        guard env.v == SyncEnvelope.version else { onFailure?(.versionMismatch); Darwin.close(fd); return }
        guard env.type == SyncType.welcome || env.type == SyncType.hello,
              env.peerId != peerId, !env.peerId.isEmpty, env.peerId.count <= 128 else {
            onFailure?(env.peerId == peerId ? .selfHandshake : .badType); Darwin.close(fd); return
        }
        guard expectedPeerId == nil || expectedPeerId == env.peerId else { onFailure?(.peerIdentityChanged); Darwin.close(fd); return }
        let validatedPort: UInt16
        if let rawPort = env.port {
            guard let exact = UInt16(exactly: rawPort) else {
                onFailure?(.badType); Darwin.close(fd); return
            }
            validatedPort = exact
        } else {
            validatedPort = port
        }
        let safeName = String((env.name ?? env.peerId).prefix(128))
        if env.type == SyncType.hello {
            let welcome = SyncEnvelope.make(type: SyncType.welcome, peerId: peerId, name: displayName, port: Int(syncPort))
            if let data = encodeFrame(welcome), !writeAll(fd, data) {
                appLog("welcome send failed (\(inbound ? "inbound" : "outbound")) to \(env.peerId.prefix(8))", level: .warning)
            }
        }
        adoptSession(peerId: env.peerId, name: safeName, host: host, port: validatedPort, fd: fd, generation: generation)
    }

    func adoptSession(peerId: String, name: String, host: String, port: UInt16, fd: Int32, generation: Int) {
        syncQueue.async { [weak self] in
            guard let self else { Darwin.close(fd); return }
            guard generation == self.currentGeneration else { Darwin.close(fd); return }
            if let existing = self.sessions[peerId] {
                if !host.hasPrefix("relay:") && existing.host.hasPrefix("relay:") &&
                    (!self.incomingFiles.isEmpty || !self.fileAckWaiters.isEmpty) { Darwin.close(fd); return }
                if host.hasPrefix("relay:") && !existing.host.hasPrefix("relay:") { Darwin.close(fd); return }
                appLog("Replacing session for \(peerId.prefix(8)) (existing last pong \(Int(Date().timeIntervalSince(existing.lastPong)))s ago)")
                self.closeSession(peerId: peerId, scheduleReconnect: false, reason: "replaced(new=\(host.hasPrefix("relay:") ? "relay" : host))")
            }
            var session = Session(peerId: peerId, host: host, port: port, fd: fd, isClient: self.peerId < peerId)
            session.inboundGeneration = generation
            setNonBlocking(fd)
            // Chunked file transfer writes single frames up to ~1.4MB; make sure
            // the kernel buffers can absorb several of them so a blocking
            // send()/recv() can't wedge syncQueue while the peer drains.
            var sendBuffer = Int32(SyncManager.fileSendBufferSize)
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout.size(ofValue: sendBuffer)))
            var recvBuffer = Int32(SyncManager.fileSendBufferSize)
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuffer, socklen_t(MemoryLayout.size(ofValue: recvBuffer)))
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.syncQueue)
            source.setEventHandler { [weak self] in
                guard let self, self.sessions[peerId]?.fd == fd else { return }
                self.onSessionReadable(peerId: peerId)
            }
            let writer = SyncSocketWriter(fd: fd, queue: self.syncQueue, onDrained: { [weak self] in
                guard let self, self.sessions[peerId]?.fd == fd else { return }
                self.pumpHistoryReplay(for: peerId)
                self.flushPending(for: peerId)
            }) { [weak self] in
                guard let self, self.sessions[peerId]?.fd == fd else { return }
                self.closeSession(peerId: peerId, scheduleReconnect: true, reason: "writeFailed")
            }
            session.writer = writer
            session.readSource = source
            self.sessions[peerId] = session
            source.resume()
            self.reconnectBackoffs[peerId] = 1
            self.pendingReconnects.removeValue(forKey: peerId)?.cancel()
            self.noteSessionEstablished()
            self.recordPeer(peerId: peerId, name: name, host: host, port: port)
            if !host.hasPrefix("relay:") { self.persistEndpoint(peerId: peerId, name: name, host: host, port: port) }
            self.flushPending(for: peerId)
            self.diagnostics.noteSessionUp(peerId: peerId, name: name, host: host)
            appLog("Session up with \(name) (\(peerId.prefix(8))) @ \(host):\(port)")
        }
    }

    func recordPeer(peerId: String, name: String, host: String, port: UInt16) {
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 5566)
        let peer = DiscoveredPeer(peerId: peerId, displayName: name, endpoint: endpoint, host: host, port: port)
        peersLock.lock(); discoveredPeers[peerId] = peer; let peers = Array(discoveredPeers.values); peersLock.unlock()
        PreferencesManager.shared.migrateAuthorizedPeerIds(from: peers)
        notifyPeersChanged()
    }

    func onSessionReadable(peerId: String) {
        guard var session = sessions[peerId], !session.readSuspended else { return }
        if receiveScratch.count < 262144 { receiveScratch = Data(count: 262144) }
        // Drain everything available in one event: chunked file transfers push
        // multi-megabyte back-to-back frames, and one 64KB recv per event
        // multiplies scheduler round-trips for nothing.
        while true {
            let count = receiveScratch.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(session.fd, base, raw.count, 0)
            }
            if count > 0 {
                session.buffer.append(receiveScratch.prefix(count))
                session.lastInbound = Date()
                sessions[peerId] = session
                drainBuffer(peerId: peerId)
                guard let current = sessions[peerId], current.inboundID == session.inboundID,
                      !current.readSuspended else { return }
                session = current
                continue
            }
            if count == 0 {
                closeSession(peerId: peerId, scheduleReconnect: true, keepaliveDriven: true, reason: "peerEOF")
            } else if errno == EINTR {
                continue
            } else if errno != EAGAIN && errno != EWOULDBLOCK {
                let err = errno
                appLog("recv error errno=\(err) from \(peerId.prefix(8))")
                diagnostics.noteError(peerId: peerId, "recvError(\(err))")
                closeSession(peerId: peerId, scheduleReconnect: true, keepaliveDriven: true, reason: "recvError(\(err))")
            }
            return
        }
    }

    func drainBuffer(peerId: String) {
        guard var session = sessions[peerId] else { return }
        while true {
            guard session.buffer.count >= 4 else { sessions[peerId] = session; return }
            let length = session.buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard length > 0, length <= Self.maxFrameLength else {
                diagnostics.noteError(peerId: peerId, "badFrameLength(\(length))")
                closeSession(peerId: peerId, scheduleReconnect: true, keepaliveDriven: true, reason: "badFrameLength(\(length))"); return
            }
            guard session.buffer.count >= 4 + length else { sessions[peerId] = session; return }
            guard let ticket = inboundBudget.reserve(bytes: length, sessionID: session.inboundID) else {
                // Do not consume/drop the denied frame, or recv more bytes behind it.
                pauseInboundReader(peerId: peerId)
                return
            }
            let frame = session.buffer.subdata(in: 4..<(4 + length))
            if session.buffer.count == 4 + length { session.buffer = Data() } else { session.buffer.removeSubrange(0..<(4 + length)) }
            sessions[peerId] = session
            handleFrame(frame, from: peerId, host: session.host, ticket: ticket)
            guard let current = sessions[peerId], current.inboundID == session.inboundID else { return }
            session = current
        }
    }

    func closeSession(peerId: String, scheduleReconnect: Bool, keepaliveDriven: Bool = false, reason: String = "unspecified") {
        guard let session = sessions.removeValue(forKey: peerId) else { return }
        let closedAt = Date()
        let cancellations = DispatchGroup()
        if let source = session.readSource {
            cancellations.enter()
            source.setCancelHandler { cancellations.leave() }
            source.cancel()
            // A suspended dispatch source never invokes its cancel handler until
            // balanced. Otherwise the group (and fd/writer) leak forever on stop.
            if session.readSuspended { source.resume() }
        }
        if let writer = session.writer {
            cancellations.enter()
            writer.cancel { cancellations.leave() }
        }
        cancellations.notify(queue: syncQueue) { Darwin.close(session.fd) }
        if sessions.isEmpty { receiveScratch = Data() }
        inFlightHashes.removeValue(forKey: peerId)
        // Mid-transfer file chunks/ACKs will never arrive on this socket again.
        discardIncomingFiles(from: peerId)
        failFileAckWaiters(for: peerId)
        diagnostics.noteSessionDown(peerId: peerId)
        appLog("Session closed with \(peerId.prefix(8)) reason=\(reason) host=\(session.host.hasPrefix("relay:") ? "relay" : session.host) age=\(String(format: "%.1f", closedAt.timeIntervalSince(session.createdAt)))s lastPong=\(String(format: "%.1f", closedAt.timeIntervalSince(session.lastPong)))s lastInbound=\(String(format: "%.1f", closedAt.timeIntervalSince(session.lastInbound)))s")
        if scheduleReconnect { relayClient?.refreshPeers(userInitiated: false) }
        guard scheduleReconnect, !(keepaliveDriven && !session.isClient) else { return }
        self.scheduleReconnect(peerId: peerId)
    }

    func startListening(port requestedPort: UInt16? = nil) {
        guard listenSource == nil else { return }
        if listenerClosing { listenerStartRequested = true; listenerRequestedPort = requestedPort; return }
        let port = requestedPort ?? syncPort, fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { appLog("Failed to create listen socket", level: .error); return }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        let bindResult = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bindResult == 0, Darwin.listen(fd, 32) == 0 else { appLog("Failed to bind/listen on \(port): \(errno)", level: .error); Darwin.close(fd); return }
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: syncQueue)
        source.setEventHandler { [weak self] in
            guard let self, self.listenFD == fd else { return }
            self.acceptClient()
        }
        source.setCancelHandler { [weak self] in
            Darwin.close(fd)
            guard let self else { return }
            self.listenerClosing = false
            if self.listenerStartRequested {
                self.listenerStartRequested = false
                let requestedPort = self.listenerRequestedPort
                self.listenerRequestedPort = nil
                self.startListening(port: requestedPort)
            }
        }
        listenSource = source; source.resume()
        appLog("Listening on 0.0.0.0:\(port)")
    }

    func stopListening() {
        listenerStartRequested = false
        listenerRequestedPort = nil
        guard let source = listenSource else { return }
        listenerClosing = true
        listenSource = nil
        listenFD = -1
        source.cancel()
    }

    func acceptClient() {
        var addr = sockaddr_in(); var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFD = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listenFD, $0, &length) } }
        guard clientFD >= 0 else { return }
        var hostBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN)); inet_ntop(AF_INET, &addr.sin_addr, &hostBuffer, socklen_t(INET_ADDRSTRLEN))
        let host = String(cString: hostBuffer)
        guard inboundHandshakeSemaphore.wait(timeout: .now()) == .success else {
            appLog("Inbound connection from \(host) rejected (handshake limit reached)", level: .warning)
            Darwin.close(clientFD)
            return
        }
        setNonBlocking(clientFD)
        appLog("Inbound connection from \(host)")
        scanQueue.async { [weak self] in
            guard let self else { Darwin.close(clientFD); return }
            defer { self.inboundHandshakeSemaphore.signal() }
            self.performHandshake(fd: clientFD, host: host, port: self.syncPort, inbound: true) { appLog("Inbound handshake failed from \(host): \($0.label)", level: .warning) }
        }
    }

    func tcpConnectDiag(host: String, port: UInt16, timeout: TimeInterval, failure: inout ConnectFailure?) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { failure = .other; return nil }
        let flags = fcntl(fd, F_GETFL, 0); _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { failure = .other; Darwin.close(fd); return nil }
        let result = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if result == 0 { setTCPNoDelay(fd); return fd }
        guard errno == EINPROGRESS else { failure = ConnectFailure(errno: errno); Darwin.close(fd); return nil }
        var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pollFD, 1, Int32(timeout * 1000)) > 0 else { failure = .timeout; Darwin.close(fd); return nil }
        var error: Int32 = 0; var errorLength = socklen_t(MemoryLayout<Int32>.size); getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &errorLength)
        guard error == 0 else { failure = ConnectFailure(soError: error); Darwin.close(fd); return nil }
        setTCPNoDelay(fd); setKeepalive(fd); return fd
    }

    func setTCPNoDelay(_ fd: Int32) { var value: Int32 = 1; setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &value, socklen_t(MemoryLayout.size(ofValue: value))) }
    func setKeepalive(_ fd: Int32) { var value: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &value, socklen_t(MemoryLayout.size(ofValue: value))) }

    /// Session sockets stay non-blocking: the read loop drains until EAGAIN
    /// and writes poll for room. A blocking socket would wedge the serial
    /// syncQueue forever the moment a peer stalls (one dead recv stalled
    /// accepts/pings/everything — the "device unreachable" bug).
    func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return }
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    /// Non-blocking send + poll(POLLOUT) with a total deadline. macOS has no
    /// SO_SNDTIMEO for TCP; a plain blocking send() on a stalled peer would
    /// freeze syncQueue (and thus every session + the listener).
    @discardableResult func writeAll(_ fd: Int32, _ data: Data, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let count = Darwin.send(fd, base + sent, raw.count - sent, 0)
                if count > 0 { sent += count; continue }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let remain = deadline.timeIntervalSinceNow
                    guard remain > 0 else { return false }
                    let rc = poll(&pollFD, 1, Int32(remain * 1000))
                    if rc == -1 && errno == EINTR { continue }
                    guard rc > 0 else { return false }
                    continue
                }
                return false
            }
            return true
        }
    }

    /// Accepted into a bounded session FIFO; only the handshake uses writeAll.
    @discardableResult
    func sendSessionFrame(_ fd: Int32, _ data: Data) -> Bool {
        guard let writer = sessions.values.first(where: { $0.fd == fd })?.writer else { return false }
        return writer.enqueue(data)
    }

    func readOneFrame(fd: Int32, timeout: TimeInterval, maxLength: Int = SyncManager.maxHandshakeFrameLength) -> Data? {
        var buffer = Data(), scratch = Data(count: 16384); let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if buffer.count >= 4 {
                let length = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
                guard length > 0, length <= maxLength else { return nil }
                if buffer.count >= 4 + length { return buffer.subdata(in: 4..<(4 + length)) }
            }
            guard buffer.count <= 4 + maxLength else { return nil }
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remain = deadline.timeIntervalSinceNow
            guard remain > 0 else { return nil }
            let rc = poll(&pollFD, 1, Int32(remain * 1000))
            if rc == -1 && errno == EINTR { continue }
            guard rc > 0 else { return nil }
            // Do not eat a coalesced business frame after hello/welcome. It must
            // remain on the socket for the adopted, budgeted session reader.
            let needed: Int
            if buffer.count < 4 { needed = 4 - buffer.count }
            else {
                let length = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
                needed = 4 + length - buffer.count
            }
            let count = scratch.withUnsafeMutableBytes { raw -> Int in guard let base = raw.baseAddress else { return -1 }; return Darwin.recv(fd, base, min(raw.count, needed), 0) }
            // Non-blocking fd: a spurious wakeup or EINTR can leave nothing to read.
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { continue }
            guard count > 0 else { return nil }; buffer.append(scratch.prefix(count))
        }
        return nil
    }
}
