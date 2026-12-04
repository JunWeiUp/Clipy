import Foundation
import Security
import Combine

// Access keys are per deployment, never embedded in builds or synced to peers.
enum SyncRelaySettings {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "syncRelayEnabled") }
    static var url: String { UserDefaults.standard.string(forKey: "syncRelayURL") ?? "" }
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.clipy.sync-relay", kSecAttrAccount as String: "default"]
    }
    static func token() -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    private static func passwordQuery(url: String) -> [String:Any] {
        var q = query
        q[kSecAttrAccount as String] = "access-password:" + url
        return q
    }
    /// Scoped to the exact endpoint; invitation credentials are imported separately.
    static func saveInvitationPassword(_ value: String, url: String) throws {
        guard SyncRelayClient.validURL(url) else { throw NSError(domain: "SyncRelay", code: 4) }
        try SyncRelayAccessPolicy.validate(value)
        try storePassword(value, url: url)
    }
    /// Unenrolled devices may adopt the relay URL from a verified invitation.
    static func adoptInvitationURL(_ url: String) throws {
        guard SyncRelayClient.validURL(url) else { throw NSError(domain: "SyncRelay", code: 4) }
        UserDefaults.standard.set(url, forKey: "syncRelayURL")
    }
    static func accessPassword(url: String? = nil) throws -> String? {
        var q = passwordQuery(url: url ?? Self.url)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let text = String(data: data, encoding: .utf8) else { throw NSError(domain: "SyncRelay", code: Int(status)) }
        try SyncRelayAccessPolicy.validate(text)
        return text
    }
    private static func storePassword(_ value: String, url: String) throws {
        let q = passwordQuery(url: url)
        if value.isEmpty {
            let status = SecItemDelete(q as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw NSError(domain: "SyncRelay", code: Int(status)) }
            return
        }
        try SyncRelayAccessPolicy.validate(value)
        let attributes = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = q; item[kSecValueData as String] = Data(value.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: "SyncRelay", code: Int(status)) }
    }
    static func clearEnrollment() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NSError(domain:"SyncRelay",code:Int(status)) }
        UserDefaults.standard.set(false,forKey:"syncRelayEnabled")
        UserDefaults.standard.set(UUID().uuidString,forKey:"syncRelayDeviceId")
    }
    static var deviceID: String {
        UserDefaults.standard.string(forKey: "syncRelayDeviceId")
            ?? SyncRelayClient.Access.parse(token())?.device
            ?? PreferencesManager.shared.syncPeerId
    }
    static func validDeviceID(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9_-]{1,80}$", options: .regularExpression) != nil
    }
    static func preparedConfiguration(existing: String, deviceID: String, accessKey: String, enrollment: String) throws -> String {
        guard validDeviceID(deviceID), enrollment.utf8.count <= 65536 else { throw NSError(domain: "SyncRelay", code: 3) }
        let source = enrollment.isEmpty ? existing : enrollment
        if source.isEmpty {
            guard accessKey.isEmpty else { throw NSError(domain: "SyncRelay", code: 4) }
            return ""
        }
        guard var object = try JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any],
              enrollment.isEmpty || object["device"] as? String == deviceID else { throw NSError(domain: "SyncRelay", code: 3) }
        let containedPassword = object.removeValue(forKey: "password") != nil
        if enrollment.isEmpty, accessKey.isEmpty, object["device"] as? String == deviceID, !containedPassword { return existing }
        object["device"] = deviceID
        if !accessKey.isEmpty { object["token"] = accessKey }
        let result = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        guard SyncRelayClient.Access.parse(result) != nil else { throw NSError(domain: "SyncRelay", code: 3) }
        return result
    }
    static func sameOrigin(_ a: String, _ b: String) -> Bool {
        guard let ua = URL(string: a), let ub = URL(string: b),
              let ha = ua.host?.lowercased(), let hb = ub.host?.lowercased() else { return false }
        return ua.scheme == ub.scheme && ha == hb && (ua.port ?? 443) == (ub.port ?? 443)
    }
    static func effectiveAccessPassword(for url: String) throws -> String? {
        if let exact = try accessPassword(url: url) { return exact }
        let prev = Self.url
        if !prev.isEmpty, sameOrigin(prev, url) {
            return try accessPassword(url: prev)
        }
        return nil
    }
    @discardableResult
    static func save(enabled: Bool, url: String, token: String, deviceID: String? = nil, accessKey: String = "", accessPassword: String? = nil) throws -> Bool {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = (deviceID ?? SyncRelayClient.Access.parse(token)?.device ?? Self.deviceID).trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = Self.token()
        let updated = try preparedConfiguration(existing: existing, deviceID: device,
            accessKey: accessKey.trimmingCharacters(in: .whitespacesAndNewlines),
            enrollment: token.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !enabled || (SyncRelayClient.validURL(url) && SyncRelayClient.Access.parse(updated) != nil) else { throw NSError(domain: "SyncRelay", code: 4) }
        let savedPassword = try Self.accessPassword(url: url)
        let carriedPassword = savedPassword == nil ? try Self.effectiveAccessPassword(for: url) : nil
        let newPassword = accessPassword ?? savedPassword ?? carriedPassword
        if let accessPassword, !accessPassword.isEmpty { try SyncRelayAccessPolicy.validate(accessPassword) }
        if enabled { try SyncRelayAccessPolicy.validate(newPassword ?? "") }
        guard accessPassword == nil || SyncRelayClient.validURL(url) else { throw NSError(domain: "SyncRelay", code: 4) }
        let passwordToStore = accessPassword ?? carriedPassword
        let passwordChanged = passwordToStore != nil && passwordToStore != savedPassword
        guard updated != existing || enabled != Self.enabled || url != Self.url || device != Self.deviceID || passwordChanged else { return false }
        if let passwordToStore, passwordChanged { try storePassword(passwordToStore, url: url) }
        if updated != existing {
            let attributes = [kSecValueData as String: Data(updated.utf8)]
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var item = query
                item[kSecValueData as String] = Data(updated.utf8)
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(item as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw NSError(domain: "SyncRelay", code: Int(status)) }
        }
        UserDefaults.standard.set(device, forKey: "syncRelayDeviceId")
        UserDefaults.standard.set(url, forKey: "syncRelayURL")
        UserDefaults.standard.set(enabled, forKey: "syncRelayEnabled")
        return true
    }
}

extension SyncManager {
    func restartRelayConfiguration() {
        if ClipyProcessRole.isUIWorker {
            UserDefaults.standard.synchronize()
            UIWorkerClient.shared.sendOneWay(.syncRestartRelay)
            return
        }
        syncQueue.async { [self] in
            bumpRelayGeneration()
            relayClient?.stop(); relayClient = nil
            relayConnecting.removeAll()
            for (id, session) in sessions where session.host.hasPrefix("relay:") {
                closeSession(peerId: id, scheduleReconnect: false, reason: "relayRestart")
            }
            SyncRelayConnectionState.shared.update(SyncRelaySettings.enabled ? .connecting : .disabled)
            startRelay()
        }
    }

    func refreshRelayPeers() {
        if ClipyProcessRole.isUIWorker {
            workerRefreshRelayPeers()
            return
        }
        syncQueue.async { [self] in relayClient?.refreshPeers() }
    }

    /// Called on syncQueue; stopped with the ordinary synchronization lifetime.
    func startRelay() {
        guard relayClient == nil, SyncRelaySettings.enabled,
              SyncRelayClient.validURL(SyncRelaySettings.url),
              let url = URL(string: SyncRelaySettings.url) else { return }
        let token = SyncRelaySettings.token()
        guard token.utf8.count >= 32 else { return }
        let generation = currentGeneration
        let relayGeneration = currentRelayGeneration
        let secret: String?
        do {
            secret = try SyncRelaySettings.accessPassword(url: url.absoluteString)
            try SyncRelayAccessPolicy.validate(secret ?? "")
        } catch { SyncRelayConnectionState.shared.update(.authenticationRequired); return }
        let client = SyncRelayClient(url: url, token: token, id: peerId, name: displayName,
            port: syncPort, addresses: Self.localIPv4Addresses(), accessPassword: secret) { [weak self] peers in
            guard let self else { return }
            self.syncQueue.async { [self] in
                guard generation == self.currentGeneration && relayGeneration == self.currentRelayGeneration else { return }
                for peer in peers where self.sessions[peer.id] == nil && !self.relayConnecting.contains(peer.id) {
                    self.relayConnecting.insert(peer.id)
                    self.scanQueue.async {
                        // A small LAN probe precedes each relay fallback; never scan the Internet.
                        for host in peer.addresses.prefix(2) {
                            let octets = host.split(separator: ".").compactMap { Int($0) }
                            guard octets.count == 4, Self.isLanIPv4(a: octets[0], b: octets[1]) else { continue }
                            guard generation == self.currentGeneration && relayGeneration == self.currentRelayGeneration else { return }
                            if self.syncQueue.sync(execute: { self.sessions[peer.id] != nil }) { break }
                            self.dialOnScanQueue(host: host, port: peer.port, reason: "direct", peerId: peer.id, timeout: 0.8, stats: nil)
                        }
                        self.syncQueue.async { [self] in
                            guard generation == self.currentGeneration && relayGeneration == self.currentRelayGeneration else { return }
                            self.relayConnecting.remove(peer.id)
                            guard self.sessions[peer.id] == nil else { return }
                            self.relayClient?.open(peer: peer.id) { [weak self] fd in
                                guard let self else { Darwin.close(fd); return }
                                self.scanQueue.async {
                                    self.performHandshake(fd: fd, host: "relay:\(peer.id)", port: peer.port,
                                        inbound: self.peerId > peer.id, expectedPeerId: peer.id,
                                        expectedGeneration: generation)
                                }
                            }
                        }
                    }
                }
            }
        }
        client.onPeerAvailable = { [weak self] in
            self?.syncQueue.async { [weak self] in
                guard let self, generation == self.currentGeneration, relayGeneration == self.currentRelayGeneration else { return }
                self.probeNetworkSessions(trigger: "relayPeerAvailable")
            }
        }
        client.onSocket = { [weak self] peer, fd in
            guard let self else { Darwin.close(fd); return }
            self.scanQueue.async {
                self.performHandshake(fd: fd, host: "relay:\(peer.id)", port: peer.port,
                    inbound: self.peerId > peer.id, expectedPeerId: peer.id,
                    expectedGeneration: generation)
            }
        }
        relayClient = client; client.start()
    }
}

/// Only a small status value is retained. No credentials, responses or roster are cached here.
final class SyncRelayConnectionState: ObservableObject {
    enum Status { case disabled, connecting, connected, authenticationRequired, unavailable }
    static let shared = SyncRelayConnectionState()
    @Published private(set) var status: Status = .disabled
    @Published private(set) var onlineDevices: Set<String> = []
    @Published private(set) var peerNames: [String: String] = [:]
    @Published private(set) var presenceKnown: Bool = false
    private var owner: UUID?
    func begin(_ id: UUID) {
        DispatchQueue.main.async {
            self.owner = id
            self.status = .connecting
            self.onlineDevices = []
            self.peerNames = [:]
            self.presenceKnown = false
        }
    }
    func update(_ value: Status, owner id: UUID? = nil) {
        DispatchQueue.main.async {
            guard id == nil || self.owner == id else { return }
            self.status = value
            if value != .connected {
                self.onlineDevices = []
                self.peerNames = [:]
                self.presenceKnown = false
            }
        }
    }
    func updatePresence(online: Set<String>, names: [String: String], owner id: UUID) {
        DispatchQueue.main.async {
            guard self.owner == id else { return }
            self.onlineDevices = online
            self.peerNames = names
            self.presenceKnown = true
        }
    }
    func disconnected(_ id: UUID) {
        DispatchQueue.main.async {
            guard self.owner == id, self.status != .authenticationRequired else { return }
            self.status = .unavailable
            self.onlineDevices = []
            self.peerNames = [:]
            self.presenceKnown = false
        }
    }
    func end(_ id: UUID) {
        DispatchQueue.main.async {
            guard self.owner == id else { return }
            self.owner = nil
            self.status = .disabled
            self.onlineDevices = []
            self.peerNames = [:]
            self.presenceKnown = false
        }
    }
    func applyWorkerFields(status: Status, onlineDevices: Set<String>, peerNames: [String: String], presenceKnown: Bool) {
        self.status = status
        self.onlineDevices = onlineDevices
        self.peerNames = peerNames
        self.presenceKnown = presenceKnown
    }
}
