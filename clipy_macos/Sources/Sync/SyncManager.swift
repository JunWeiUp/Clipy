import Foundation
import AppKit
import Network
import CryptoKit

/// Public synchronization facade. Transport, discovery, crypto, and reliability
/// implementation details live in the sibling Sync*.swift extensions.
final class SyncManager: NSObject {
    static let shared = SyncManager()

    var onDevicesChanged: (([String]) -> Void)?
    var onPeersChanged: (([DiscoveredPeer]) -> Void)?

    let syncQueue = DispatchQueue(label: "com.clipy.sync.v2")
    let scanQueue = DispatchQueue(label: "com.clipy.scan.v2", attributes: .concurrent)
    let dialDedupLock = NSLock()
    /// Allocated on first recv — a 64KB buffer used to live here even when
    /// sync was disabled entirely.
    var receiveScratch = Data()
    // Owned by syncQueue. Retired-session work stays charged until main completes.
    var inboundBudget = SyncInboundBudget()
    // Main-thread-only scope: NotificationManager's existing post-store ACK is
    // routed back to the exact receiving session, never a replacement connection.
    var inboundNotificationAckHandler: ((String, String) -> Void)?
    #if CLIPY_CORE_TESTS
    var inboundMainDispatchForTesting: ((@escaping () -> Void) -> Void)?
    var inboundApplyForTesting: ((String, String?) -> Void)?
    #endif

    static let maxFrameLength = 2 * 1024 * 1024
    static let maxHandshakeFrameLength = 64 * 1024
    static let defaultPort: UInt16 = 5566
    static let discoveryDebounce: TimeInterval = 0.6
    static let handshakeTimeout: TimeInterval = 2.0
    static let connectTimeout: TimeInterval = 3.0
    static let scanConnectTimeout: TimeInterval = 0.35
    static let pingInterval: TimeInterval = 30
    static let pendingQueueMax = 500
    static let pendingQueueTTL: TimeInterval = 24 * 60 * 60
    static let pendingAckRetryAge: TimeInterval = 120
    static let maxStaleRetries = 8
    static let maxStaleRetryInterval: TimeInterval = 30 * 60
    static let endpointCacheKey = "clipy.peerEndpoints.v2"
    static let endpointCacheTTL: TimeInterval = 86400
    static let maxReconnectBackoff: TimeInterval = 30
    static let minReconnectInterval: TimeInterval = 2
    static let scanConcurrency = 48
    static let subnetScanCooldown: TimeInterval = 60
    /// Align with Android history.fetch *request* throttle (15 min).
    static let historyFetchThrottle: TimeInterval = 15 * 60

    var displayName: String { PreferencesManager.shared.deviceName }
    var peerId: String { PreferencesManager.shared.syncPeerId }
    var syncPort: UInt16 {
        UInt16(clamping: PreferencesManager.shared.syncPort == 0 ? Int(Self.defaultPort) : PreferencesManager.shared.syncPort)
    }

    let diagnostics = SyncDiagnostics()
    private var relayConfigurationGenerationStorage = 0
    var currentRelayGeneration: Int {
        scanStateLock.lock(); defer { scanStateLock.unlock() }
        return relayConfigurationGenerationStorage
    }
    func bumpRelayGeneration() {
        scanStateLock.lock(); relayConfigurationGenerationStorage &+= 1; scanStateLock.unlock()
    }
    let inboundHandshakeSemaphore = DispatchSemaphore(value: 16)
    static let defaultEncryptionKey = SymmetricKey(data: SHA256.hash(data: Data("ClipySyncSecret2026".utf8)))


    var discoveredPeers: [String: DiscoveredPeer] = [:]
    let peersLock = NSLock()
    var pendingDiscoveryWork: DispatchWorkItem?
    var isRefreshingDiscovery = false
    let scanStateLock = NSLock()
    var isScanning = false
    var lastScanFinishedAt: Date?
    var serviceGeneration = 0
    var lastDialAt: [String: Date] = [:]
    let dialDedupTTL: TimeInterval = 4

    // Auto-rediscovers a peer whose cached endpoint died (e.g. its DHCP lease
    // moved): after this many consecutive authorized dial failures, fall back
    // to one full /24 scan — throttled so a dead address can't scan on every
    // discovery cycle. Guarded by selfHealLock: dials run on the concurrent
    // scanQueue while adoption runs on syncQueue.
    static let autoRediscoverFailThreshold = 2
    static let autoRediscoverCooldown: TimeInterval = 10 * 60
    let selfHealLock = NSLock()
    var authorizedDialFailStreak = 0
    var lastAutoRediscoverAt: Date?

    /// A full /24 scan writes a dedup entry per dial (~254). They are only
    /// meaningful for `dialDedupTTL` seconds, so drop the stale ones once the
    /// scan finishes instead of keeping the map growing forever.
    func pruneStaleDialTimestamps() {
        let now = Date()
        dialDedupLock.lock()
        lastDialAt = lastDialAt.filter { now.timeIntervalSince($0.value) < 30 }
        dialDedupLock.unlock()
    }

    struct Session {
        let peerId: String
        let host: String
        let port: UInt16
        var fd: Int32
        var readSource: DispatchSourceRead?
        let inboundID = UUID()
        var inboundGeneration: Int?
        var readSuspended = false
        var writer: SyncSocketWriter?
        var historyReplayRows: [Int64] = []
        var buffer = Data()
        var lastPong = Date()
        /// Diagnostics only: session age and last inbound byte time for close-reason logs.
        let createdAt = Date()
        var lastInbound = Date()
        var screenAuthorization: ScreenControlChallenge?
        let isClient: Bool
    }
    var sessions: [String: Session] = [:]
    var lastRelayPeerProbe: Date?
    var reconnectBackoffs: [String: TimeInterval] = [:]
    var pendingReconnects: [String: DispatchWorkItem] = [:]
    var lastReconnectAttempt: [String: Date] = [:]

    var relayClient: SyncRelayClient?
    var relayConnecting = Set<String>()
    var listenFD: Int32 = -1
    var listenSource: DispatchSourceRead?
    var listenerClosing = false
    var listenerStartRequested = false
    var listenerRequestedPort: UInt16?
    var inFlightHashes: [String: Set<String>] = [:]
    var staleRetryState: [String: (count: Int, lastAt: Date)] = [:]
    var lastHistoryFetchResponse: [String: Date] = [:]
    var pingTimer: DispatchSourceTimer?
    var pathMonitor: NWPathMonitor?
    var lastPathStatus: NWPath.Status = .requiresConnection
    var networkProbe: DispatchWorkItem?
    var lastPathSignature: String?

    // MARK: File transfer state (SyncFileTransfer.swift)
    // incomingFiles / fileAckWaiters are only touched on syncQueue.
    struct IncomingFileState {
        let peerId: String
        let senderName: String
        let fileId: String
        let fileName: String
        let fileSize: Int
        let chunkSize: Int
        let chunkCount: Int
        let sha256: String
        let partURL: URL
        let folderName: String?
        /// Persistent append handle opened at file.meta; closed by
        /// completeChunkedFile / discardIncomingFile.
        var handle: FileHandle?
        var received: Set<Int> = []
        var idleWork: DispatchWorkItem?
    }
    struct IncomingFileKey: Hashable {
        let peerId: String
        let fileId: String
    }

    var incomingFiles: [IncomingFileKey: IncomingFileState] = [:]
    var fileAckWaiters: [IncomingFileKey: (Bool) -> Void] = [:]
    let fileTransferQueue = DispatchQueue(label: "com.clipy.sync.filetransfer")
    // A send waits for the remote ACK. Receiving must remain independent so
    // two Macs sending at the same time can still finish each other's files.
    let fileReceiveQueue = DispatchQueue(label: "com.clipy.sync.filereceive")
    #if CLIPY_CORE_TESTS
    var fileReceiveDirectoryForTesting: URL?
    #endif

    // MARK: - Lifecycle

    func start() {
        if ClipyProcessRole.isUIWorker {
            UserDefaults.standard.synchronize()
            UIWorkerClient.shared.sendOneWay(.syncStart)
            return
        }
        appLog("SyncManager v3 starting...")
        guard PreferencesManager.shared.isSyncEnabled || NotificationManager.shared.notificationSyncEnabled else { return }
        syncQueue.async { [weak self] in
            guard let self else { return }
            let defaults = UserDefaults.standard
            if defaults.integer(forKey: "syncTransportVersion") != SyncEnvelope.version {
                // Stored v2 ciphertext cannot be replayed with the default v3 key.
                // Local history and device sharing choices remain intact.
                PendingSyncRepository.shared.clearAll()
                defaults.removeObject(forKey: "syncPairingSecret")
                defaults.removeObject(forKey: "syncSecret")
                defaults.set(SyncEnvelope.version, forKey: "syncTransportVersion")
            }
            // Old private-key encoded frames cannot be replayed with pairing-free LAN.
            if defaults.integer(forKey: "lanDefaultKeyVersion") != 1 {
                PendingSyncRepository.shared.clearAll()
                defaults.set(1, forKey: "lanDefaultKeyVersion")
            }
            PendingSyncRepository.shared.cleanOld(ttl: Self.pendingQueueTTL)
            DispatchQueue.global(qos: .utility).async {
                Self.sweepOrphanedTransferTempFiles()
            }
            DispatchQueue.main.async { [weak self] in
                ScreenControlManager.shared.start()
                ScreenControlManager.shared.onChange = { [weak self] in
                    self?.syncQueue.async { [weak self] in
                        guard let self else { return }
                        for id in self.sessions.keys { self.sendScreenState(to: id) }
                    }
                }
            }
            self.startListening()
            self.startRelay()
            self.startPingTimer()
            self.startPathMonitoring()
            if PreferencesManager.shared.isSyncEnabled {
                // Authorized cache dial only — full /24 scan is user refresh.
                // runDiscovery already dials cached + manual authorized peers, so avoid
                // calling loadEndpointCache() immediately before it (which doubled dials).
                self.scheduleDiscovery(immediate: true, scanFullSubnet: false)
            }
        }
    }

    func stop() {
        if ClipyProcessRole.isUIWorker {
            UserDefaults.standard.synchronize()
            UIWorkerClient.shared.sendOneWay(.syncStop)
            return
        }
        appLog("SyncManager v3 stopping...")
        scanStateLock.lock(); serviceGeneration &+= 1; scanStateLock.unlock()
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.relayClient?.stop(); self.relayClient = nil
            self.relayConnecting.removeAll()
            DispatchQueue.main.async { ScreenControlManager.shared.stop() }
            self.stopPathMonitoring()
            self.pingTimer?.cancel(); self.pingTimer = nil
            self.pendingDiscoveryWork?.cancel(); self.pendingDiscoveryWork = nil
            self.pendingReconnects.values.forEach { $0.cancel() }
            self.pendingReconnects.removeAll(); self.reconnectBackoffs.removeAll()
            self.staleRetryState.removeAll()
            for id in Array(self.sessions.keys) { self.closeSession(peerId: id, scheduleReconnect: false, reason: "stop") }
            self.failAllFileAckWaiters()
            self.stopListening()
            self.peersLock.lock(); self.discoveredPeers.removeAll(); self.peersLock.unlock()
            self.notifyPeersChanged()
        }
    }

    func restartService() {
        if ClipyProcessRole.isUIWorker {
            UserDefaults.standard.synchronize()
            UIWorkerClient.shared.sendOneWay(.syncRestartService)
            return
        }
        stop()
        syncQueue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.start() }
    }

    /// - Parameters:
    ///   - pruneCache: drop unauthorized ghosts from disk (user refresh button).
    ///   - scanFullSubnet: dial entire /24 (only user refresh).
    func refreshDiscovery(pruneCache: Bool = true, scanFullSubnet: Bool = true) {
        if ClipyProcessRole.isUIWorker {
            UIWorkerClient.shared.sendOneWay(.syncRefreshDiscovery(pruneCache: pruneCache, scanFullSubnet: scanFullSubnet))
            return
        }
        guard PreferencesManager.shared.isSyncEnabled else { return }
        syncQueue.async { [weak self] in
            guard let self, !self.isRefreshingDiscovery else { return }
            self.isRefreshingDiscovery = true
            self.probeNetworkSessions(trigger: "refreshDiscovery")
            self.relayClient?.refreshPeers()
            let liveSessions = self.sessions
            var cached: [String: CachedEndpoint] = [:]
            for entry in self.loadEndpointCacheEntries() {
                cached[entry.peerId] = entry
            }
            self.peersLock.lock()
            var kept: [String: DiscoveredPeer] = [:]
            for (id, session) in liveSessions {
                if let existing = self.discoveredPeers[id] { kept[id] = existing }
                else {
                    let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(session.host), port: NWEndpoint.Port(rawValue: session.port) ?? 5566)
                    kept[id] = DiscoveredPeer(peerId: id, displayName: cached[id]?.name ?? id, endpoint: endpoint, host: session.host, port: session.port)
                }
            }
            self.discoveredPeers = kept
            let keptList = Array(kept.values)
            self.peersLock.unlock()
            if pruneCache {
                self.rewriteEndpointCacheAfterRefresh(livePeers: keptList)
            }
            self.notifyPeersChanged()
            self.scheduleDiscovery(immediate: true, scanFullSubnet: scanFullSubnet)
            self.syncQueue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.isRefreshingDiscovery = false }
        }
    }

    func triggerCrossBandDiscovery() {
        if ClipyProcessRole.isUIWorker {
            UIWorkerClient.shared.sendOneWay(.syncTriggerCrossBandDiscovery)
            return
        }
        guard PreferencesManager.shared.isSyncEnabled else { return }
        scheduleDiscovery(immediate: false, scanFullSubnet: false)
    }

    /// Counts a failed proactive dial to an authorized peer (its cached
    /// address is dead — typically the peer moved to a new DHCP lease) and,
    /// once the streak trips the threshold and the cooldown has elapsed,
    /// falls back to a full /24 scan so the peer is re-found without a manual
    /// refresh.
    func noteAuthorizedDialFailure(peerId: String?) {
        guard let peerId, !peerId.isEmpty,
              Set(PreferencesManager.shared.authorizedPeerIds).contains(peerId) else { return }
        var shouldScan = false
        selfHealLock.lock()
        authorizedDialFailStreak += 1
        let streak = authorizedDialFailStreak
        if streak >= Self.autoRediscoverFailThreshold {
            let last = lastAutoRediscoverAt
            if last == nil || Date().timeIntervalSince(last!) >= Self.autoRediscoverCooldown {
                lastAutoRediscoverAt = Date()
                authorizedDialFailStreak = 0
                shouldScan = true
            }
        }
        selfHealLock.unlock()
        guard shouldScan else { return }
        appLog("Auto rediscover: \(streak) consecutive authorized dial failures — scanning /24 for missing peers")
        scheduleDiscovery(immediate: true, scanFullSubnet: true)
    }

    func noteSessionEstablished() {
        selfHealLock.lock()
        authorizedDialFailStreak = 0
        selfHealLock.unlock()
    }

    // MARK: - Public queries

    var availablePeers: [DiscoveredPeer] {
        peersLock.lock(); defer { peersLock.unlock() }
        return discoveredPeers.values.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }
    var availableDeviceNames: [String] { availablePeers.map(\.displayName) }
    var availableDeviceEntries: [DeviceEntry] {
        let peers = availablePeers
        let counts = peers.reduce(into: [String: Int]()) { $0[$1.displayName, default: 0] += 1 }
        return peers.map {
            DeviceEntry(
                displayName: (counts[$0.displayName] ?? 0) > 1 ? "\($0.displayName) (\($0.peerId.prefix(6)))" : $0.displayName,
                peerId: $0.peerId,
                originalName: $0.displayName,
                host: $0.host,
                port: $0.port
            )
        }
    }
    func enumerateLocalIPv4s() -> [String] { Self.localIPv4Addresses() }

    // MARK: - Broadcast APIs

    func broadcastSync(content: String, hash: String) {
        guard PreferencesManager.shared.isSyncEnabled else { appLog("broadcastSync skipped: sync disabled", level: .warning); return }
        guard let payload = encrypt(content) else { appLog("broadcastSync skipped: encryption failed", level: .warning); return }
        let env = SyncEnvelope.make(type: SyncType.history, peerId: peerId, name: displayName, hash: hash, payload: payload)
        appLog("broadcastSync: history hash \(hash.prefix(8)) to \(clipboardAuthIds()) auth peer(s)")
        fanoutReliable(env, requireAuth: true)
    }

    func broadcastNotificationMessage(type: String, content: String, hash: String) {
        if ClipyProcessRole.isUIWorker {
            UIWorkerClient.shared.sendOneWay(.syncBroadcastNotification(type: type, content: content, hash: hash))
            return
        }
        let mapped = mapNotificationType(type)
        guard mapped != nil || type.hasPrefix("notif.") else { appLog("Unknown notification type: \(type)", level: .warning); return }
        guard let payload = encrypt(content) else { return }
        fanoutReliable(SyncEnvelope.make(type: mapped ?? type, peerId: peerId, name: displayName, hash: hash.isEmpty ? nil : hash, payload: payload), requireAuth: true, allowWithoutClipboardSync: true)
    }

    func sendNotificationAck(hash: String, to senderPeerId: String) {
        guard !hash.isEmpty, !senderPeerId.isEmpty else { return }
        if Thread.isMainThread, let handler = inboundNotificationAckHandler {
            handler(hash, senderPeerId)
            return
        }
        sendEnvelope(SyncEnvelope.make(type: SyncType.notifAck, peerId: peerId, hash: hash), to: senderPeerId, reliable: false)
    }

    func sendTextToPeer(_ content: String, hash: String, peerId targetId: String, completion: ((Bool) -> Void)? = nil) {
        if ClipyProcessRole.isUIWorker {
            workerSendText(content, hash: hash, peerId: targetId, completion: completion)
            return
        }
        appLog("direct send requested peer=\(targetId.prefix(8)) chars=\(content.count)")
        guard PreferencesManager.shared.isSyncEnabled, let payload = encrypt(content) else { appLog("direct send rejected: sync disabled or encryption failed", level: .warning); completion?(false); return }
        // Device-list send: history.direct bypasses mutual authorization on both ends.
        sendEnvelope(
            SyncEnvelope.make(type: SyncType.historyDirect, peerId: peerId, name: displayName, hash: hash, payload: payload),
            to: targetId,
            reliable: true,
            dialReason: "direct",
            completion: { [weak self] ok in
                if ok { self?.recordLastSentDevice(peerId: targetId) }
                completion?(ok)
            }
        )
    }

    func recordLastSentDevice(peerId targetId: String) {
        guard !targetId.isEmpty else { return }
        let liveName = availableDeviceEntries.first(where: { $0.peerId == targetId })?.displayName
        DispatchQueue.main.async {
            let existing = PreferencesManager.shared.lastSentDevice
            let fallbackName = (existing?.peerId == targetId ? existing?.displayName : nil) ?? targetId
            PreferencesManager.shared.lastSentDevice = LastSentDevice(
                peerId: targetId,
                displayName: liveName ?? fallbackName
            )
        }
    }

    func sendText(_ content: String, hash: String, toDevice targetName: String) {
        guard let peer = availablePeers.first(where: { $0.displayName == targetName }) else { return }
        sendTextToPeer(content, hash: hash, peerId: peer.peerId)
    }
    // File transfer lives in SyncFileTransfer.swift:
    // sendFileToPeer(at:peerId:completion:) / sendFile(at:toDevice:).

    func mapNotificationType(_ apiType: String) -> String? {
        switch apiType {
        case "notification/post": return SyncType.notifPost
        case "notification/dismiss": return SyncType.notifDismiss
        case "notification/clear_all": return SyncType.notifClear
        case "notification/ack": return SyncType.notifAck
        case "notification/config": return SyncType.notifConfig
        default: return nil
        }
    }

    // MARK: - Business dispatch

    func handleFrame(_ data: Data, from remotePeerId: String, host: String, ticket: SyncInboundBudget.Ticket) {
        var dispatchedToMain = false
        defer { if !dispatchedToMain { inboundBudget.release(ticket) } }
        guard let env = decodeEnvelope(data), env.v == SyncEnvelope.version else {
            diagnostics.noteError(peerId: remotePeerId, "badEnvelope")
            return
        }
        if env.type != SyncType.ping && env.type != SyncType.pong { diagnostics.noteReceived(peerId: remotePeerId) }
        switch env.type {
        case "screen.query":
            sendScreenState(to: remotePeerId)
        case "screen.command":
            handleScreenCommand(env, from: remotePeerId)
        case SyncType.ping:
            let pong = SyncEnvelope.make(type: SyncType.pong, peerId: peerId)
            if let data = encodeFrame(pong), let fd = sessions[remotePeerId]?.fd, !sendSessionFrame(fd, data) { appLog("pong send failed to \(remotePeerId.prefix(8))", level: .warning) }
        case SyncType.pong:
            if var session = sessions[remotePeerId] { session.lastPong = Date(); sessions[remotePeerId] = session }
        case SyncType.ack, SyncType.notifAck:
            guard let hash = env.hash else { return }; handleAck(hash: hash, from: remotePeerId)
        case SyncType.history, SyncType.historyDirect:
            // Inbound accept is unilateral: sender's allow-list gates who they push to;
            // receiver does not require reciprocal authorization (same as notifications).
            guard let text = decryptPayload(env, from: remotePeerId) else { return }
            dispatchedToMain = true
            dispatchInboundStore(type: env.type, text: text, hash: env.hash,
                                 from: remotePeerId, ticket: ticket)
        case SyncType.historyFetch:
            // Responding = sending our history: only to clipboard-authorized peers.
            guard clipboardAuthIds().contains(remotePeerId) else {
                appLog("history.fetch from \(remotePeerId.prefix(8)) ignored (not a clipboard sync target)", level: .warning)
                return
            }
            respondToHistoryFetch(from: remotePeerId)
        case SyncType.notifPost, SyncType.notifDismiss:
            guard let text = decryptPayload(env, from: remotePeerId) else { return }
            dispatchedToMain = true
            dispatchInboundStore(type: env.type, text: text, hash: env.hash,
                                 from: remotePeerId, ticket: ticket)
        case SyncType.notifClear:
            dispatchedToMain = true
            dispatchInboundStore(type: env.type, text: nil, hash: env.hash,
                                 from: remotePeerId, ticket: ticket)
        case SyncType.notifConfig: appLog("Ignored remote notification config", level: .warning)
        case SyncType.fileMeta:
            handleFileMeta(env, from: remotePeerId)
        case SyncType.fileChunk:
            handleFileChunk(env, from: remotePeerId)
        case SyncType.fileAck:
            handleFileAck(env, from: remotePeerId)
        case SyncType.hello, SyncType.welcome:
            if let name = env.name, let rawPort = env.port, let validPort = UInt16(exactly: rawPort) {
                recordPeer(peerId: remotePeerId, name: String(name.prefix(128)), host: host, port: validPort)
            }
        default: break
        }
    }

    /// Decrypts a business payload; a failure here with a verified handshake
    /// means corrupted data or a peer that changed secrets mid-session.
    func decryptPayload(_ env: SyncEnvelope, from remotePeerId: String) -> String? {
        guard let payload = env.payload else { return nil }
        guard let text = decrypt(payload) else {
            appLog("Decrypt failed for \(env.type) from \(remotePeerId.prefix(8))", level: .warning)
            diagnostics.noteError(peerId: remotePeerId, "decryptFailed")
            return nil
        }
        return text
    }

    func respondToHistoryFetch(from remotePeerId: String) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            if let last = self.lastHistoryFetchResponse[remotePeerId],
               Date().timeIntervalSince(last) < Self.historyFetchThrottle {
                appLog("history.fetch from \(remotePeerId.prefix(8)) ignored (throttled)")
                return
            }
            self.lastHistoryFetchResponse[remotePeerId] = Date()
            self.sessions[remotePeerId]?.historyReplayRows = HistoryRepository.shared.recentTextRowids(limit: 200)
            self.pumpHistoryReplay(for: remotePeerId)
        }
    }

    /// Keep row ids only. Resolve/encode one replay frame when the FIFO drains,
    /// rather than retaining up to 200 full (possibly externalized) texts.
    func pumpHistoryReplay(for peerId: String) {
        guard var session = sessions[peerId], let writer = session.writer else { return }
        while !session.historyReplayRows.isEmpty {
            let rowid = session.historyReplayRows.removeFirst()
            sessions[peerId]?.historyReplayRows = session.historyReplayRows
            guard let entry = HistoryRepository.shared.fetchByRowid(rowid),
                  let text = entry.resolvedText, let payload = encrypt(text),
                  let frame = encodeFrame(SyncEnvelope.make(type: SyncType.history,
                      peerId: self.peerId, name: displayName, port: Int(syncPort),
                      hash: entry.contentHash ?? "", payload: payload)) else { continue }
            if !writer.enqueue(frame) {
                sessions[peerId]?.historyReplayRows.insert(rowid, at: 0)
            }
            return
        }
    }

    // MARK: - Keepalive / path

    func startPingTimer() {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: syncQueue)
        timer.schedule(deadline: .now() + Self.pingInterval, repeating: Self.pingInterval)
        timer.setEventHandler { [weak self] in self?.sendPings() }
        pingTimer = timer; timer.resume()
    }
    func sendPings() {
        guard let data = encodeFrame(SyncEnvelope.make(type: SyncType.ping, peerId: peerId)) else { return }
        let cutoff = Date().addingTimeInterval(-Self.pingInterval * 3)
        for id in Array(sessions.keys) {
            guard let session = sessions[id], !session.readSuspended else { continue }
            if session.lastPong < cutoff { closeSession(peerId: id, scheduleReconnect: true, keepaliveDriven: true, reason: "keepaliveTimeout"); continue }
            if !sendSessionFrame(session.fd, data) { appLog("ping send failed to \(id.prefix(8))", level: .warning) }
            retryStalePendingHistory(for: id)
        }
    }
    func startPathMonitoring() {
        stopPathMonitoring()
        let monitor = NWPathMonitor(); pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor else { return }
            guard self.pathMonitor === monitor else { return }
            let signature = "\(path.status)|" + path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map { "\($0.name):\($0.index)" }.sorted().joined(separator:",")
            let changed = self.lastPathSignature != nil && self.lastPathSignature != signature
            self.lastPathSignature = signature
            if path.status == .satisfied && changed {
                appLog("Network path changed; probing sessions and reconnecting relay")
                self.probeNetworkSessions(trigger: "pathChanged")
                self.restartRelayConfiguration()
                self.scheduleDiscovery(immediate: true, scanFullSubnet: false)
            }
        }
        monitor.start(queue: syncQueue)
    }
    func stopPathMonitoring() {
        pathMonitor?.cancel(); pathMonitor = nil; lastPathSignature = nil
        networkProbe?.cancel(); networkProbe = nil
    }
    /// Relay re-announces a peer after every `refreshPeers()`, so peer-available
    /// probes must be throttled or probe → refresh → peer.up re-arms forever.
    static let relayPeerProbeCooldown: TimeInterval = 30
    /// Relay tunnels (5G, remote relay, backlog flush) need more than LAN's 3s.
    static let relayProbeDelay: TimeInterval = 8

    /// One bounded check per network event/Scan burst; any fresh pong or inbound
    /// byte keeps a session (a busy backlog flush may queue the pong behind data).
    func probeNetworkSessions(delay: TimeInterval = 3, trigger: String = "unspecified") {
        guard networkProbe == nil else { return }
        let fromRelayPeer = trigger == "relayPeerAvailable"
        let now = Date()
        if fromRelayPeer {
            if let last = lastRelayPeerProbe, now.timeIntervalSince(last) < Self.relayPeerProbeCooldown { return }
            lastRelayPeerProbe = now
        }
        let generation = currentGeneration
        let captured = sessions
        let delay = captured.values.contains { $0.host.hasPrefix("relay:") } ? max(delay, Self.relayProbeDelay) : delay
        let summary = captured.map { id, s in
            "\(id.prefix(8))@\(s.host.hasPrefix("relay:") ? "relay" : s.host) age=\(String(format: "%.1f", now.timeIntervalSince(s.createdAt)))s pong=\(String(format: "%.1f", now.timeIntervalSince(s.lastPong)))s"
        }.sorted().joined(separator: ", ")
        appLog("Probe start (trigger=\(trigger), delay=\(Int(delay))s): [\(summary)]")
        sendPings()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }; self.networkProbe = nil
            guard generation == self.currentGeneration else { return }
            for (id, old) in captured {
                guard let current = self.sessions[id], !old.readSuspended, !current.readSuspended,
                    current.fd == old.fd, current.readSource === old.readSource,
                    current.lastPong <= old.lastPong, current.lastInbound <= old.lastInbound else { continue }
                let at = Date()
                self.closeSession(peerId: id, scheduleReconnect: true,
                    reason: "probeNoResponse(trigger=\(trigger), lastPong=\(String(format: "%.1f", at.timeIntervalSince(current.lastPong)))s, lastInbound=\(String(format: "%.1f", at.timeIntervalSince(current.lastInbound)))s)")
            }
            // Refreshing here would re-announce peers and re-trigger this probe.
            if !fromRelayPeer { self.relayClient?.refreshPeers() }
        }
        networkProbe = work
        syncQueue.asyncAfter(deadline:.now()+delay,execute:work)
    }

    func notifyPeersChanged() {
        let peers = availablePeers, names = peers.map(\.displayName)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onDevicesChanged?(names); self.onPeersChanged?(peers)
            NotificationCenter.default.post(name: .syncAvailableDevicesDidChange, object: self, userInfo: ["devices": names, "peers": peers])
        }
    }
}

extension Notification.Name {
    static let syncAvailableDevicesDidChange = Notification.Name("SyncAvailableDevicesDidChange")
}
