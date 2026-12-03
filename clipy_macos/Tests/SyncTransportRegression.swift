import Foundation
import Darwin
import Network

/// Transport-layer regression: default-key AES-GCM payload crypto,
/// length-prefixed framing, and the hello/welcome handshake over a real
/// socketpair. The remote side is scripted by hand because two managers in
/// one process share the same peerId (they would trip selfHandshake).
func runSyncTransportRegressionTests() {
    let defaults = UserDefaults.standard
    let previousArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(previousArguments, forName: UserDefaults.argumentDomain) }
    func useSecret(_ secret: String) {
        var arguments = previousArguments
        arguments["syncPairingSecret"] = secret
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
    runNetworkHandoffChecks()
    runRelayConfigurationChecks()
    let manager = SyncManager()
    let scanTime = Date()
    check(manager.reserveScanDial(host: "192.0.2.85", port: 5566, reason: "cache", now: scanTime), "cached dial blocked")
    check(!manager.reserveScanDial(host: "192.0.2.85", port: 5566, reason: "cache", now: scanTime), "duplicate concurrent cache dial bypassed throttling")
    check(manager.reserveScanDial(host: "192.0.2.85", port: 5566, reason: "scan", now: scanTime), "cached old identity suppressed explicit discovery")
    check(!manager.reserveScanDial(host: "192.0.2.85", port: 5566, reason: "scan", now: scanTime), "repeated scan bypassed throttling")
    check(manager.reserveScanDial(host: "192.0.2.85", port: 5566, reason: "scan", now: scanTime.addingTimeInterval(manager.dialDedupTTL)), "scan did not recover after cooldown")
    useSecret("transport-test-secret-A")
    runCryptoChecks(manager, useSecret: useSecret)
    useSecret("transport-test-secret-A")
    runFramingChecks(manager)
    // Refresh must retain a previous LAN route while that device is relayed.
    let oldCache = defaults.object(forKey: SyncManager.endpointCacheKey)
    manager.writeEndpointCacheEntries([.init(peerId: "relay-cache-test", name: "Fixture", host: "192.168.10.20", port: 5566, ts: Date().timeIntervalSince1970)])
    let relayPeer = DiscoveredPeer(peerId: "relay-cache-test", displayName: "Fixture", endpoint: .hostPort(host: "relay:relay-cache-test", port: 5566), host: "relay:relay-cache-test", port: 5566)
    manager.rewriteEndpointCacheAfterRefresh(livePeers: [relayPeer])
    check(manager.cachedEndpoint(for: "relay-cache-test")?.host == "192.168.10.20", "relay refresh overwrote LAN endpoint")
    manager.persistEndpoint(peerId: "relay-cache-test", name: "Fixture", host: "relay:relay-cache-test", port: 5566)
    check(manager.cachedEndpoint(for: "relay-cache-test")?.host == "192.168.10.20", "relay persistence overwrote LAN endpoint")
    defaults.set(oldCache, forKey: SyncManager.endpointCacheKey)
    var capability = SyncEnvelope.make(type: SyncType.hello, peerId: "capability-test")
    capability.sessionPolicy = "peer-id-v1"
    let capabilityData = try! JSONEncoder().encode(capability)
    check(SyncCodec.decodeEnvelope(capabilityData)?.sessionPolicy == "peer-id-v1", "optional session capability")
    capability.sessionPolicy = nil
    let legacyData = try! JSONEncoder().encode(capability)
    check(SyncCodec.decodeEnvelope(legacyData)?.sessionPolicy == nil, "legacy handshake without capability")
    runHandshakeChecks(manager, useSecret: useSecret)
    useSecret("transport-test-secret-A")
    runSessionReaderChecks(manager)
    runInboundBackpressureChecks()
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), "SyncTransportRegression: " + message)
}

private func runCryptoChecks(_ m: SyncManager, useSecret: (String) -> Void) {
    let text = "剪贴板 clipboard 😀 " + String(repeating: "x", count: 4096)
    guard let sealed = m.encrypt(text) else { preconditionFailure("encrypt failed") }
    check(m.decrypt(sealed) == text, "text round-trip")
    check(m.encrypt(text) != sealed, "nonce reused")
    let bytes = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    guard let sealedBytes = m.encryptBytes(bytes) else { preconditionFailure("encryptBytes failed") }
    check(m.decryptToBytes(sealedBytes) == bytes, "bytes round-trip")

    var tampered = Data(base64Encoded: sealed)!
    tampered[tampered.count / 2] ^= 0x01
    check(m.decrypt(tampered.base64EncodedString()) == nil, "tampered ciphertext accepted")
    check(m.decrypt("not base64!") == nil, "garbage accepted")
    check(m.decrypt(Data(count: 28).base64EncodedString()) == nil, "short input accepted")

    for legacy in ["", "different-previous-code"] {
        useSecret(legacy)
        check(m.decrypt(sealed) == text, "legacy pairing preference changed default key")
        check(m.decryptToBytes(sealedBytes) == bytes, "legacy preference changed binary key")
    }
    let fixture = "AAECAwQFBgcICQoLhdUwCui4zMJDC8GLd3CsDGCvgcc2/Zua+hgmwEW4aNreepO2aYY99Q=="
    check(m.decrypt(fixture) == "default transport 世界", "Dart/default-key fixture must interoperate")
}

private func makePair() -> (Int32, Int32) {
    var fds: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    var yes: Int32 = 1
    for fd in fds { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) }
    return (fds[0], fds[1])
}

private func rawWrite(_ fd: Int32, _ data: Data) {
    let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    check(written == data.count, "fixture write short")
}

private func lengthPrefix(_ length: UInt32) -> Data {
    var big = length.bigEndian
    return Data(bytes: &big, count: 4)
}

private func runFramingChecks(_ m: SyncManager) {
    let env = SyncEnvelope.make(type: SyncType.history, peerId: "peer-x", name: "名字", port: 5566,
                                hash: "h1", payload: m.encrypt("payload"))
    guard let frame = m.encodeFrame(env) else { preconditionFailure("encodeFrame failed") }
    let length = frame.prefix(4).withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
    check(length == frame.count - 4, "length prefix mismatch")
    let decoded = m.decodeEnvelope(frame.dropFirst(4))
    check(decoded?.type == env.type && decoded?.msgId == env.msgId && decoded?.name == "名字"
          && decoded?.hash == "h1" && decoded?.payload == env.payload, "envelope round-trip")
    check(m.decodeEnvelope(Data("{".utf8)) == nil, "broken JSON decoded")
    let huge = SyncEnvelope.make(type: SyncType.history, peerId: "p",
                                 payload: String(repeating: "a", count: SyncManager.maxFrameLength))
    check(m.encodeFrame(huge) == nil, "oversized frame encoded")

    // Fragmented delivery is reassembled.
    do {
        let (a, b) = makePair(); defer { Darwin.close(a); Darwin.close(b) }
        DispatchQueue.global().async {
            rawWrite(b, frame.prefix(2)); usleep(50_000)
            rawWrite(b, frame.subdata(in: 2..<40)); usleep(50_000)
            rawWrite(b, frame.suffix(from: 40))
        }
        check(m.readOneFrame(fd: a, timeout: 2) == frame.dropFirst(4), "fragmented frame not reassembled")
    }
    // Coalesced handshake + business frames must not lose the second frame.
    do {
        let (a, b) = makePair(); defer { Darwin.close(a); Darwin.close(b) }
        rawWrite(b, frame + frame)
        check(m.readOneFrame(fd: a, timeout: 1) == frame.dropFirst(4), "first coalesced frame")
        check(m.readOneFrame(fd: a, timeout: 1) == frame.dropFirst(4), "coalesced next frame lost")
    }
    // Zero / oversized length prefixes and silence all fail cleanly.
    for (prefix, label) in [(lengthPrefix(0), "zero length"),
                            (lengthPrefix(UInt32(SyncManager.maxHandshakeFrameLength + 1)), "oversized handshake frame")] {
        let (a, b) = makePair(); defer { Darwin.close(a); Darwin.close(b) }
        rawWrite(b, prefix + Data(count: 8))
        check(m.readOneFrame(fd: a, timeout: 1) == nil, label + " accepted")
    }
    do {
        let (a, b) = makePair(); defer { Darwin.close(a); Darwin.close(b) }
        let started = Date()
        check(m.readOneFrame(fd: a, timeout: 0.3) == nil, "silent peer returned a frame")
        check(Date().timeIntervalSince(started) < 1.5, "readOneFrame ignored its timeout")
    }
    do {
        let (a, b) = makePair(); defer { Darwin.close(a) }
        rawWrite(b, lengthPrefix(10) + Data(count: 3)); Darwin.close(b)
        check(m.readOneFrame(fd: a, timeout: 1) == nil, "truncated frame at EOF accepted")
    }
}

/// Runs `performHandshake` on the manager's side of a socketpair while
/// `script` plays the remote. syncQueue is held until the handshake returns
/// and the generation is bumped, so a successful handshake's adoptSession is
/// discarded (it closes the fd) instead of touching real session state.
private func handshake(_ m: SyncManager, expectedPeerId: String? = nil, script: (Int32) -> Void) -> SyncManager.HandshakeFailure? {
    let (local, remote) = makePair()
    defer { Darwin.close(remote) }
    let hold = DispatchSemaphore(value: 0)
    m.syncQueue.async { hold.wait() }
    var failure: SyncManager.HandshakeFailure?
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        m.performHandshake(fd: local, host: "127.0.0.1", port: 5566, inbound: true, expectedPeerId: expectedPeerId) { failure = $0 }
        m.scanStateLock.lock(); m.serviceGeneration &+= 1; m.scanStateLock.unlock()
        done.signal()
    }
    script(remote)
    check(done.wait(timeout: .now() + 5) == .success, "handshake hung")
    hold.signal()
    m.syncQueue.sync {}
    return failure
}

private func sendHello(_ fd: Int32, _ m: SyncManager, peerId: String, payload: String? = nil, version: Int = SyncEnvelope.version) {
    var hello = SyncEnvelope.make(type: SyncType.hello, peerId: peerId, name: "Fixture", port: 5566, payload: payload)
    hello.v = version
    rawWrite(fd, m.encodeFrame(hello)!)
}

private func runHandshakeChecks(_ m: SyncManager, useSecret: (String) -> Void) {
    let remoteId = "transport-fixture-peer"
    check(SyncRelayClient.validURL("wss://relay.example/relay/v1/ws"), "valid relay URL rejected")
    for url in ["ws://relay.example/clipy-relay", "wss://secret@relay.example/clipy-relay", "wss://relay.example/clipy-relay?key=secret"] {
        check(!SyncRelayClient.validURL(url), "unsafe relay URL accepted")
    }
    check(handshake(m, expectedPeerId: "expected-relay-peer") { fd in
        _ = m.readOneFrame(fd: fd, timeout: 2)
        sendHello(fd, m, peerId: remoteId)
    } == .peerIdentityChanged, "relay tunnel adopted an unexpected peer")
    do {
        let (local, remote) = makePair(); defer { Darwin.close(remote) }
        m.performHandshake(fd: local, host: "relay:old", port: 5566, inbound: false,
                           expectedPeerId: "old", expectedGeneration: m.currentGeneration - 1)
        var byte: UInt8 = 0
        check(Darwin.recv(remote, &byte, 1, 0) == 0, "late relay bridge survived stop generation")
    }
    for legacy in ["", "old-code-A", "old-code-B"] {
        useSecret(legacy)
        var welcome: SyncEnvelope?
        let failure = handshake(m) { fd in
            guard let frame = m.readOneFrame(fd: fd, timeout: 2), let hello = m.decodeEnvelope(frame) else {
                preconditionFailure("no hello from manager")
            }
            check(hello.type == SyncType.hello && hello.payload == nil, "hello requires pairing")
            sendHello(fd, m, peerId: remoteId)
            welcome = m.readOneFrame(fd: fd, timeout: 2).flatMap(m.decodeEnvelope)
        }
        check(failure == nil && welcome?.type == SyncType.welcome && welcome?.payload == nil,
              "default handshake failed with old preference")
    }
    let cases: [(String, Int, SyncManager.HandshakeFailure)] = [
        (m.peerId, SyncEnvelope.version, .selfHandshake),
        (remoteId, 2, .versionMismatch),
    ]
    for (sender, version, expected) in cases {
        let failure = handshake(m) { fd in
            _ = m.readOneFrame(fd: fd, timeout: 2)
            sendHello(fd, m, peerId: sender, version: version)
            check(m.readOneFrame(fd: fd, timeout: 2) == nil, "invalid handshake got reply")
        }
        check(failure == expected, "incorrect handshake rejection")
    }
    m.diagnostics.reset()

    check(handshake(m) { fd in
        _ = m.readOneFrame(fd: fd, timeout: 2)
        rawWrite(fd, lengthPrefix(5) + Data("nope!".utf8))
    } == .readTimeout, "undecodable reply not rejected")

    let started = Date()
    check(handshake(m) { fd in _ = m.readOneFrame(fd: fd, timeout: 2) } == .readTimeout, "silent peer not timed out")
    check(Date().timeIntervalSince(started) < SyncManager.handshakeTimeout + 2, "handshake timeout not honoured")

}

/// Session read path: fragmented frames are reassembled, a bad length prefix
/// drops the session, undecryptable payloads are recorded — all visible in
/// diagnostics.
private func runSessionReaderChecks(_ m: SyncManager) {
    let remote = "transport-session-peer"
    let (local, peer) = makePair()
    defer { Darwin.close(peer) }
    _ = fcntl(local, F_SETFL, fcntl(local, F_GETFL, 0) | O_NONBLOCK)
    let reader = DispatchSource.makeReadSource(fileDescriptor: local, queue: m.syncQueue)
    reader.setEventHandler { m.onSessionReadable(peerId: remote) }
    m.syncQueue.sync {
        let writer = SyncSocketWriter(fd: local, queue: m.syncQueue) {}
        // isClient=false: a keepalive-driven close must not schedule a redial.
        m.sessions[remote] = SyncManager.Session(peerId: remote, host: "127.0.0.1", port: 0,
                                                 fd: local, readSource: reader, writer: writer, isClient: false)
    }
    reader.resume()
    m.diagnostics.reset()

    let ping = m.encodeFrame(SyncEnvelope.make(type: SyncType.ping, peerId: remote))!
    rawWrite(peer, ping.prefix(3)); usleep(50_000); rawWrite(peer, ping.suffix(from: 3))
    let pong = m.readOneFrame(fd: peer, timeout: 2).flatMap(m.decodeEnvelope)
    check(pong?.type == SyncType.pong, "fragmented ping not answered")

    let bogus = SyncEnvelope.make(type: SyncType.history, peerId: remote, hash: "h", payload: "AAAA" + String(repeating: "B", count: 60))
    rawWrite(peer, m.encodeFrame(bogus)!)
    func waitFor(_ what: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline { usleep(10_000) }
        check(condition(), what)
    }
    waitFor("decrypt failure not recorded") { m.diagnostics.snapshot()[remote]?.lastError == "decryptFailed" }
    check(m.diagnostics.snapshot()[remote]?.lastReceivedAt != nil, "received frame not recorded")

    rawWrite(peer, lengthPrefix(UInt32(SyncManager.maxFrameLength + 1)))
    waitFor("bad length did not drop the session") { m.syncQueue.sync { m.sessions[remote] == nil } }
    let record = m.diagnostics.snapshot()[remote]
    check(record?.lastError?.hasPrefix("badFrameLength") == true && record?.sessionDownAt != nil, "session drop not diagnosed")
    // closeSession closes the fd; the fixture end sees EOF.
    var byte: UInt8 = 0
    waitFor("session fd not closed") { Darwin.read(peer, &byte, 1) == 0 }
    m.diagnostics.reset()
}

private func runRelayConfigurationChecks() {
    let original: [String: Any] = ["app": "clipy", "group": "personal", "device": "mac_old",
        "token": String(repeating: "a", count: 32), "secret_key": String(repeating: "01", count: 32),
        "trusted_peers": ["phone": String(repeating: "02", count: 32)]]
    let raw = String(decoding: try! JSONSerialization.data(withJSONObject: original), as: UTF8.self)
    let rotated = try! SyncRelaySettings.preparedConfiguration(existing: raw, deviceID: "mac_old", accessKey: String(repeating: "b", count: 32), enrollment: "")
    let parsed = SyncRelayClient.Access.parse(rotated)!
    check(parsed.device == "mac_old" && parsed.token == String(repeating: "b", count: 32), "key rotation changed device")
    check(parsed.secret_key == (original["secret_key"] as! String) && parsed.trusted_peers.count == 1, "key rotation lost identity/trust")
    let renamed = try! SyncRelaySettings.preparedConfiguration(existing: rotated, deviceID: "mac_new", accessKey: "", enrollment: "")
    check(SyncRelayClient.Access.parse(renamed)?.token == parsed.token, "ID edit erased saved key")
    check((try? SyncRelaySettings.preparedConfiguration(existing: raw, deviceID: "bad id", accessKey: "", enrollment: "")) == nil, "invalid device accepted")
    check((try? SyncRelaySettings.preparedConfiguration(existing: raw, deviceID: "mac_old", accessKey: "short", enrollment: "")) == nil, "short key accepted")
    var imported = original
    imported["password"] = "Fixture-Only!"
    let importedRaw = String(decoding: try! JSONSerialization.data(withJSONObject: imported), as: UTF8.self)
    let sanitized = try! SyncRelaySettings.preparedConfiguration(existing: "", deviceID: "mac_old", accessKey: "", enrollment: importedRaw)
    let sanitizedObject = try! JSONSerialization.jsonObject(with: Data(sanitized.utf8)) as! [String:Any]
    check(sanitizedObject["password"] == nil, "Enrollment JSON persisted a server access password")
    check(SyncRelayClient.Access.parse(sanitized)?.secret_key == parsed.secret_key, "Password sanitization lost identity")
    check(SyncRelayClient.Access.parse(sanitized)?.trusted_peers == parsed.trusted_peers, "Password sanitization lost trusted peers")
    let noChange = try! SyncRelaySettings.preparedConfiguration(existing: raw, deviceID: "mac_old", accessKey: "", enrollment: "")
    check(noChange == raw, "Unchanged settings should not restart relay or LAN")
    check(!SyncRelayGroups.isAuthenticationFailure(NSError(domain: "network", code: 401)), "Unrelated NSError code was reported as relay authentication failure")
    check(SyncRelayGroups.isAuthenticationFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorUserAuthenticationRequired)), "URLSession auth failure was not recognized")
    let lan = "12345678-1234-1234-1234-123456789abc"
    check(SyncRelayClient.lanPeerID(relayID: "phone_new", presence: ["peerId": lan]) == lan, "custom relay ID lost LAN identity")
    check(SyncRelayClient.lanPeerID(relayID: lan, presence: [:]) == lan, "legacy identity mapping")
    check(SyncRelayClient.lanPeerID(relayID: "phone_new", presence: [:]) == nil, "unknown alias treated as LAN identity")
}

private func runNetworkHandoffChecks() {
    let manager = SyncManager()
    var peers: [String:Int32] = [:]
    manager.syncQueue.sync {
        for id in ["stale", "healthy", "busy", "replacement"] {
            var fds: [Int32] = [0,0]
            precondition(socketpair(AF_UNIX,SOCK_STREAM,0,&fds) == 0)
            peers[id] = fds[1]
            manager.sessions[id] = SyncManager.Session(peerId:id,host:"127.0.0.1",port:0,fd:fds[0],isClient:false)
        }
        manager.probeNetworkSessions(delay:0.05)
        let first = manager.networkProbe
        manager.probeNetworkSessions(delay:2)
        check(manager.networkProbe === first,"repeat scan preserves probe deadline")
        manager.sessions["healthy"]!.lastPong = Date().addingTimeInterval(1)
        // A backlog flush may queue the pong behind data; inbound bytes prove liveness.
        manager.sessions["busy"]!.lastInbound = Date().addingTimeInterval(1)
        // A replacement reader identity must survive a late probe even with the same fd.
        let fd = manager.sessions["replacement"]!.fd
        manager.sessions["replacement"]!.readSource = DispatchSource.makeReadSource(fileDescriptor:fd,queue:manager.syncQueue)
        manager.sessions["replacement"]!.readSource!.resume()
    }
    // A shared CI runner may not dispatch a 50ms timer within a fixed 150ms
    // sleep. Wait for the probe itself, then assert the same session outcomes.
    let deadline = Date().addingTimeInterval(3)
    while manager.syncQueue.sync(execute: { manager.networkProbe != nil }) && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    manager.syncQueue.sync {
        check(manager.networkProbe == nil, "network probe completes within deadline")
        check(manager.sessions["stale"] == nil,"network probe retires stale session")
        check(manager.sessions["healthy"] != nil,"pong preserves healthy LAN")
        check(manager.sessions["busy"] != nil,"inbound data preserves busy session without pong")
        check(manager.sessions["replacement"] != nil,"late probe preserves replacement")
        // Relay re-announces after every refresh; peer-available probes must not re-arm.
        manager.lastRelayPeerProbe = Date()
        manager.probeNetworkSessions(delay:0.05, trigger:"relayPeerAvailable")
        check(manager.networkProbe == nil,"relay peer-available probe respects cooldown")
        manager.lastRelayPeerProbe = Date().addingTimeInterval(-SyncManager.relayPeerProbeCooldown)
        manager.probeNetworkSessions(delay:0.05, trigger:"relayPeerAvailable")
        check(manager.networkProbe != nil,"relay peer-available probe runs after cooldown")
        manager.networkProbe?.cancel(); manager.networkProbe = nil
        for id in Array(manager.sessions.keys) { manager.closeSession(peerId:id,scheduleReconnect:false) }
    }
    for fd in peers.values { Darwin.close(fd) }
}

/// No sleep, app launch, clipboard, DB, or timing-based producer/consumer race:
/// manually advance the main executor while the real socket reader is budgeted.
private func runInboundBackpressureChecks() {
    for host in ["127.0.0.1", "relay:fixture"] {
        let m = SyncManager(), peerID = "inbound-fixture"
        var jobs: [() -> Void] = [], stored: [String] = []
        m.inboundMainDispatchForTesting = { jobs.append($0) }
        m.inboundApplyForTesting = { type, text in
            stored.append(text ?? type)
            if type == SyncType.notifPost { m.sendNotificationAck(hash: "notice", to: peerID) }
        }
        func install() -> Int32 {
            let (local, remote) = makePair()
            m.setNonBlocking(local)
            let source = DispatchSource.makeReadSource(fileDescriptor: local, queue: m.syncQueue)
            source.setEventHandler {} // Tests explicitly advance the reader on its queue.
            m.sessions[peerID] = SyncManager.Session(peerId: peerID, host: host, port: 0,
                fd: local, readSource: source, writer: SyncSocketWriter(fd: local, queue: m.syncQueue) {},
                isClient: false)
            source.resume()
            return remote
        }
        func frame(_ type: String, _ text: String, hash: String) -> Data {
            m.encodeFrame(SyncEnvelope.make(type: type, peerId: peerID, hash: hash, payload: m.encrypt(text)))!
        }
        let one = frame(SyncType.history, "one", hash: "one")
        let two = frame(SyncType.notifPost, "two", hash: "notice")
        let three = frame(SyncType.historyDirect, "three", hash: "three")
        var remote: Int32 = -1
        m.syncQueue.sync {
            m.inboundBudget = SyncInboundBudget(limits: .init(sessionBytes: 4096, sessionTasks: 2,
                                                              globalBytes: 8192, globalTasks: 2))
            remote = install()
            rawWrite(remote, one + two + three)
            m.onSessionReadable(peerId: peerID)
            check(jobs.count == 2 && m.inboundBudget.total.tasks == 2, "burst admission bound")
            check(m.sessions[peerID]!.readSuspended, "reader must pause")
            check(m.sessions[peerID]!.buffer == three, "denied frame retained verbatim")
            m.onSessionReadable(peerId: peerID)
            check(jobs.count == 2, "stale readable callback must not bypass pause")
        }
        var byte: UInt8 = 0
        check(Darwin.recv(remote, &byte, 1, MSG_DONTWAIT) == -1 && errno == EAGAIN,
              "ACK must not precede main-thread store")
        jobs.removeFirst()()
        m.syncQueue.sync {
            check(stored == ["one"], "first store ordering")
            check(jobs.count == 2, "completion must drain already buffered frame without new socket data")
            check(m.sessions[peerID]!.buffer.isEmpty && !m.sessions[peerID]!.readSuspended,
                  "buffer must drain before reader resumes")
        }
        check(m.readOneFrame(fd: remote, timeout: 2).flatMap(m.decodeEnvelope)?.hash == "one", "post-store history ACK")
        jobs.removeFirst()()
        m.syncQueue.sync {}
        check(m.readOneFrame(fd: remote, timeout: 2).flatMap(m.decodeEnvelope)?.type == SyncType.notifAck,
              "post-store notification ACK")
        jobs.removeFirst()()
        m.syncQueue.sync {
            check(stored == ["one", "two", "three"], "mixed business frame FIFO")
            check(m.inboundBudget.total == .init(), "all charges released")
        }
        _ = m.readOneFrame(fd: remote, timeout: 2)

        // Fill again, close while suspended, and replace before old jobs run.
        m.syncQueue.sync {
            rawWrite(remote, one + two + three)
            m.onSessionReadable(peerId: peerID)
            check(m.sessions[peerID]!.readSuspended, "replacement fixture paused")
            m.closeSession(peerId: peerID, scheduleReconnect: false)
        }
        var pfd = pollfd(fd: remote, events: Int16(POLLIN), revents: 0)
        check(poll(&pfd, 1, 2000) > 0 && Darwin.recv(remote, &byte, 1, 0) == 0,
              "suspended source cancellation must close descriptor")
        Darwin.close(remote)
        m.syncQueue.sync {
            remote = install()
            rawWrite(remote, three)
            m.onSessionReadable(peerId: peerID)
            check(m.sessions[peerID]!.readSuspended && jobs.count == 2,
                  "retired jobs must stay globally charged across replacement")
        }
        jobs.removeFirst()() // Stale job skipped; releases capacity for the new session.
        m.syncQueue.sync { check(jobs.count == 2, "new session drains after stale completion") }
        jobs.removeFirst()() // Second stale job.
        m.syncQueue.sync {}
        check(stored == ["one", "two", "three"], "old task reentered replacement")
        jobs.removeFirst()() // New session's three.
        m.syncQueue.sync {
            check(stored == ["one", "two", "three", "three"], "replacement store")
            check(m.inboundBudget.total == .init(), "replacement leaked budget")
        }
        check(m.readOneFrame(fd: remote, timeout: 2).flatMap(m.decodeEnvelope)?.hash == "three",
              "old session ACK leaked to replacement")

        // Generation invalidation is immediate even before queued stop cleanup.
        m.syncQueue.sync { rawWrite(remote, one); m.onSessionReadable(peerId: peerID) }
        m.scanStateLock.lock(); m.serviceGeneration &+= 1; m.scanStateLock.unlock()
        jobs.removeFirst()()
        m.syncQueue.sync {
            check(stored.count == 4 && m.inboundBudget.total == .init(), "stop generation rejected stale store")
            m.closeSession(peerId: peerID, scheduleReconnect: false)
        }
        Darwin.close(remote)
        m.inboundApplyForTesting = nil
        m.inboundMainDispatchForTesting = nil
    }
}
