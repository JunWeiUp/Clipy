import Foundation

/// UI-worker proxy helpers for `SyncManager` and `SyncRelayConnectionState`.
///
/// In `--clipy-ui-child`, `SyncManager` never opens sockets or connects to the
/// relay server; instead it holds the latest peer/relay snapshot pushed by the
/// Resident Host and forwards user-initiated sync operations over IPC.
extension SyncManager {
    func applyWorkerSyncSnapshot(_ snapshot: SyncStateSnapshot) {
        var rebuilt: [String: DiscoveredPeer] = [:]
        for dto in snapshot.peers {
            rebuilt[dto.peerId] = dto.toDiscoveredPeer()
        }
        peersLock.lock()
        discoveredPeers = rebuilt
        peersLock.unlock()
        SyncRelayConnectionState.shared.applyWorkerSnapshot(snapshot.relay)
        notifyPeersChanged()
    }

    func workerDiagnosticsRows() -> [DiagnosticsRow] {
        guard let dtos = UIWorkerClient.shared.requestSync(.syncDiagnosticsRows, timeout: 5.0)?.diagnosticsRows else {
            return []
        }
        return dtos.map { $0.toDiagnosticsRow() }
    }

    func workerRefreshRelayPeers() {
        UserDefaults.standard.synchronize()
        UIWorkerClient.shared.sendOneWay(.syncRefreshRelayPeers)
    }

    func workerDialManualPeer(host: String, port: UInt16) {
        UserDefaults.standard.synchronize()
        UIWorkerClient.shared.sendOneWay(.syncDialManualPeer(host: host, port: port))
    }

    func workerSendText(_ content: String, hash: String, peerId: String, completion: ((Bool) -> Void)?) {
        UIWorkerClient.shared.beginAsyncWork()
        UIWorkerClient.shared.requestAsync(.syncSendText(content: content, hash: hash, peerId: peerId), timeout: 30.0) { resp in
            UIWorkerClient.shared.endAsyncWork()
            DispatchQueue.main.async {
                completion?(resp?.ok ?? false)
            }
        }
    }

    func workerSendFile(at url: URL, peerId: String, completion: ((Bool, Error?) -> Void)?) {
        UIWorkerClient.shared.beginAsyncWork()
        UIWorkerClient.shared.requestAsync(.syncSendFile(path: url.path, peerId: peerId), timeout: 600.0) { resp in
            UIWorkerClient.shared.endAsyncWork()
            DispatchQueue.main.async {
                let ok = resp?.ok ?? false
                let err = resp?.errorMessage.map { NSError(domain: "SyncFileTransfer", code: 1, userInfo: [NSLocalizedDescriptionKey: $0]) }
                completion?(ok, err)
            }
        }
    }
}

extension SyncRelayConnectionState {
    func applyWorkerSnapshot(_ dto: RelayStateDTO) {
        let apply = {
            self.applyWorkerFields(
                status: dto.parsedStatus,
                onlineDevices: Set(dto.onlineDevices),
                peerNames: dto.peerNames,
                presenceKnown: dto.presenceKnown
            )
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
}
