import Foundation

extension SyncManager {
    func clipboardAuthIds() -> Set<String> { Set(PreferencesManager.shared.clipboardSyncPeerIds) }
    func notificationAuthIds() -> Set<String> { Set(PreferencesManager.shared.notificationSyncPeerIds) }

    func authIds(for env: SyncEnvelope) -> Set<String> {
        switch env.type {
        case SyncType.history: return clipboardAuthIds()
        case SyncType.notifPost, SyncType.notifDismiss, SyncType.notifClear, SyncType.notifConfig: return notificationAuthIds()
        default: return Set(PreferencesManager.shared.authorizedPeerIds)
        }
    }

    func isQueueableSyncType(_ type: String) -> Bool {
        type == SyncType.history || type == SyncType.historyDirect || type == SyncType.notifPost
    }

    func fanoutReliable(_ env: SyncEnvelope, requireAuth: Bool, allowWithoutClipboardSync: Bool = false) {
        if !allowWithoutClipboardSync && !PreferencesManager.shared.isSyncEnabled { return }
        guard let data = encodeFrame(env) else { return }
        let auth = authIds(for: env)
        peersLock.lock(); let discovered = Set(discoveredPeers.keys); peersLock.unlock()
        let targets = requireAuth ? Array(auth) : Array(discovered)
        guard !targets.isEmpty else {
            if env.type == SyncType.history {
                appLog("history frame not delivered: no authorized clipboard sync target — enable clipboard sync for the target device in Settings", level: .warning)
            }
            scheduleDiscovery(immediate: false, scanFullSubnet: false)
            return
        }
        let queueable = isQueueableSyncType(env.type)
        syncQueue.async { [weak self] in
            guard let self else { return }
            var needsDiscovery = false
            for id in targets {
                let hasSession = self.sessions[id] != nil, isDiscovered = discovered.contains(id)
                if hasSession || isDiscovered {
                    let delivered = self.deliver(data: data, type: env.type, peerId: id, hash: env.hash, reliable: true)
                    appLog("fanout \(env.type) to \(id.prefix(8)): \(hasSession ? "session" : "discovered") deliver=\(delivered)")
                    if queueable && delivered { self.enqueuePending(data: data, type: env.type, peerId: id, hash: env.hash) }
                } else if queueable {
                    self.enqueuePending(data: data, type: env.type, peerId: id, hash: env.hash)
                    appLog("fanout \(env.type) to \(id.prefix(8)): queued (peer not reachable)")
                    needsDiscovery = true
                }
            }
            if needsDiscovery { self.scheduleDiscovery(immediate: false, scanFullSubnet: false) }
        }
    }

    func sendEnvelope(_ env: SyncEnvelope, to targetId: String, reliable: Bool, dialReason: String = "deliver", completion: ((Bool) -> Void)? = nil) {
        guard let data = encodeFrame(env) else { completion?(false); return }
        syncQueue.async { [weak self] in
            guard let self else { if let completion { DispatchQueue.main.async { completion(false) } }; return }
            if let writer = self.sessions[targetId]?.writer {
                // Preserve the completion contract: success means the frame
                // reached the socket, not merely admission to the FIFO.
                if reliable { self.enqueuePending(data: data, type: env.type, peerId: targetId, hash: env.hash) }
                let accepted = writer.enqueue(data) { ok in
                    if let completion { DispatchQueue.main.async { completion(ok) } }
                }
                if accepted, reliable, self.isQueueableSyncType(env.type), let hash = env.hash {
                    self.inFlightHashes[targetId, default: []].insert(hash)
                }
                if accepted { self.diagnostics.noteSent(peerId: targetId) }
                return
            }
            let delivered = self.deliver(data: data, type: env.type, peerId: targetId, hash: env.hash, reliable: reliable, dialReason: dialReason)
            if let completion { DispatchQueue.main.async { completion(delivered) } }
        }
    }

    @discardableResult func deliver(data: Data, type: String, peerId: String, hash: String?, reliable: Bool, dialReason: String = "deliver") -> Bool {
        appLog("deliver type=\(type) peer=\(peerId.prefix(8)) session=\(sessions[peerId] != nil)")
        if let session = sessions[peerId], sendSessionFrame(session.fd, data) {
            // Mark in-flight immediately so a subsequent enqueuePending + onDrained
            // flushPending does not send the same frame a second time before ACK arrives.
            if reliable, isQueueableSyncType(type), let hash, !hash.isEmpty {
                inFlightHashes[peerId, default: []].insert(hash)
            }
            diagnostics.noteSent(peerId: peerId)
            return true
        }
        if reliable { enqueuePending(data: data, type: type, peerId: peerId, hash: hash) }
        relayClient?.refreshPeers(userInitiated: false)
        let reason = (type == SyncType.historyDirect) ? "direct" : dialReason
        if let peer = peerSnapshot(peerId) {
            if peer.host.hasPrefix("relay:") {
                relayClient?.open(peer: peerId, force: type == SyncType.historyDirect) { [weak self] fd in
                    guard let self else { Darwin.close(fd); return }
                    self.scanQueue.async {
                        self.performHandshake(fd: fd, host: "relay:\(peerId)", port: peer.port,
                            inbound: self.peerId > peerId, expectedPeerId: peerId,
                            expectedGeneration: self.currentGeneration)
                    }
                }
            } else {
                dial(host: peer.host, port: peer.port, reason: reason, peerId: peerId)
            }
        } else if let cached = cachedEndpoint(for: peerId) {
            dial(host: cached.host, port: cached.port, reason: reason, peerId: peerId)
        } else {
            scheduleDiscovery(immediate: false, scanFullSubnet: false)
        }
        scheduleReconnect(peerId: peerId)
        return false
    }

    func enqueuePending(data: Data, type: String, peerId: String, hash: String?) {
        guard let hash, !hash.isEmpty else { return }
        PendingSyncRepository.shared.enqueue(peerId: peerId, hash: hash, type: type, data: data, ttl: Self.pendingQueueTTL, maxPerPeer: Self.pendingQueueMax)
    }

    func flushPending(for peerId: String) {
        let allowClipboard = clipboardAuthIds().contains(peerId), allowNotification = notificationAuthIds().contains(peerId)
        guard let session = sessions[peerId] else { return }
        let due = PendingSyncRepository.shared.fetchDue(forPeer: peerId, ttl: Self.pendingQueueTTL,
            excluding: inFlightHashes[peerId] ?? [], isAllowed: { type in
            switch type {
            case SyncType.history: return allowClipboard
            case SyncType.historyDirect: return true // device-list send: no auth
            case SyncType.notifPost, SyncType.notifDismiss, SyncType.notifClear, SyncType.notifConfig: return allowNotification
            default: return true
            }
        })
        guard !due.isEmpty else { return }
        let dropped = due.filter { isQueueableSyncType($0.type) && (inFlightHashes[peerId]?.contains($0.hash) ?? false) }.count
        appLog("Flushing \(due.count) pending frame(s) to \(peerId)\(dropped > 0 ? " (skipped \(dropped) in-flight)" : "")")
        for frame in due {
            let needsAck = isQueueableSyncType(frame.type)
            if needsAck, inFlightHashes[peerId]?.contains(frame.hash) ?? false { continue }
            if sendSessionFrame(session.fd, frame.data) {
                diagnostics.noteSent(peerId: peerId)
                if needsAck { if inFlightHashes[peerId] == nil { inFlightHashes[peerId] = [] }; inFlightHashes[peerId]?.insert(frame.hash) }
                else { PendingSyncRepository.shared.remove(peerId: peerId, hash: frame.hash) }
            } else { break } // FIFO full: the drain callback retries from disk.
        }
    }

    /// True when peer has a queued device-list direct send (reconnect may dial without auth).
    func hasDirectPending(for peerId: String) -> Bool {
        PendingSyncRepository.shared.fetchDue(forPeer: peerId, ttl: Self.pendingQueueTTL, includeData: false)
            .contains { $0.type == SyncType.historyDirect }
    }

    func refreshPendingDelivery(for peerId: String) {
        if ClipyProcessRole.isUIWorker {
            UserDefaults.standard.synchronize()
            UIWorkerClient.shared.sendOneWay(.syncRefreshPendingDelivery(peerId: peerId))
            return
        }
        syncQueue.async { [weak self] in self?.flushPending(for: peerId) }
    }

    func handleAck(hash: String, from remotePeerId: String) {
        guard !hash.isEmpty, !remotePeerId.isEmpty else { return }
        let removed = PendingSyncRepository.shared.remove(peerId: remotePeerId, hash: hash)
        // history.fetch replay is not enqueued — ACKs for those are no-ops; only
        // log when a real outbound pending row was cleared.
        if removed {
            appLog("ACK from \(remotePeerId.prefix(8)) cleared pending for hash \(hash.prefix(8))")
        }
        inFlightHashes[remotePeerId]?.remove(hash)
        staleRetryState.removeValue(forKey: "\(remotePeerId)|\(hash)")
        diagnostics.noteAck(peerId: remotePeerId)
    }

    func replyAck(to peerId: String, hash: String?) {
        guard let hash, !hash.isEmpty else { return }
        let env = SyncEnvelope.make(type: SyncType.ack, peerId: self.peerId, hash: hash)
        guard let data = encodeFrame(env), let fd = sessions[peerId]?.fd, !sendSessionFrame(fd, data) else { return }
        appLog("ack send failed to \(peerId.prefix(8))", level: .warning)
    }

    func scheduleReconnect(peerId: String) {
        guard PreferencesManager.shared.isSyncEnabled, pendingReconnects[peerId] == nil else { return }
        let now = Date()
        if let last = lastReconnectAttempt[peerId], now.timeIntervalSince(last) < Self.minReconnectInterval { return }
        lastReconnectAttempt[peerId] = now
        let delay = reconnectBackoffs[peerId] ?? 1
        reconnectBackoffs[peerId] = min(delay * 2, Self.maxReconnectBackoff)
        appLog("Reconnect scheduled for \(peerId.prefix(8)) in \(Int(delay))s (next backoff \(Int(min(delay * 2, Self.maxReconnectBackoff)))s)")
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReconnects.removeValue(forKey: peerId)
            guard self.sessions[peerId] == nil else { return }
            let reason = self.hasDirectPending(for: peerId) ? "direct" : "reconnect"
            if let peer = self.peerSnapshot(peerId) {
                self.dial(host: peer.host, port: peer.port, reason: reason, peerId: peerId)
            } else if let cached = self.cachedEndpoint(for: peerId) {
                self.dial(host: cached.host, port: cached.port, reason: reason, peerId: peerId)
            } else {
                self.scheduleDiscovery(immediate: false, scanFullSubnet: false)
            }
        }
        pendingReconnects[peerId] = work
        syncQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func retryStalePendingHistory(for peerId: String) {
        guard PendingSyncRepository.shared.hasPending(forPeer: peerId, ttl: Self.pendingQueueTTL) else { return }
        let due = PendingSyncRepository.shared.fetchDue(forPeer: peerId, ttl: Self.pendingQueueTTL, includeData: false)
        let now = Date()
        let cutoff = now.addingTimeInterval(-Self.pendingAckRetryAge)
        var stale: [PendingSyncRepository.PendingFrame] = []
        for frame in due {
            guard (frame.type == SyncType.history || frame.type == SyncType.historyDirect),
                  frame.enqueueAt <= cutoff else { continue }
            let key = "\(peerId)|\(frame.hash)"
            if let prev = staleRetryState[key] {
                if prev.count >= Self.maxStaleRetries { continue }
                let backoff = min(Self.pendingAckRetryAge * pow(2.0, Double(prev.count)), Self.maxStaleRetryInterval)
                if now.timeIntervalSince(prev.lastAt) < backoff { continue }
                staleRetryState[key] = (count: prev.count + 1, lastAt: now)
            } else {
                staleRetryState[key] = (count: 1, lastAt: now)
            }
            stale.append(frame)
        }
        guard !stale.isEmpty else { return }
        for frame in stale { inFlightHashes[peerId]?.remove(frame.hash) }
        appLog("Retrying \(stale.count) stale pending history frame(s) to \(peerId.prefix(8)) (no ACK ≥\(Int(Self.pendingAckRetryAge))s)")
        flushPending(for: peerId)
    }
}
