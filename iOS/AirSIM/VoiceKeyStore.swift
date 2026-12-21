import Foundation
import Security

/// Main actor serializes replacement, fingerprint confirmation and removal. No SMS access group.
@MainActor
enum VoiceKeyStore {
    // A Keychain item may outlive an app uninstall. Never revive a previously trusted
    // binding when the installation identity or configured Relay has changed.
    private struct Record: Codable {
        let installation: String
        let binding: VoiceBinding
    }

    private static func query(_ agentID: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "AirSIM.Voice.v1",
            kSecAttrSynchronizable as String: false
        ]
        if let agentID { query[kSecAttrAccount as String] = agentID }
        return query
    }

    /// Keep the short replay window across app termination. This app-only item
    /// is accessible under the same lock policy as the already verified binding.
    static func reserveRing(_ id: String, now: Date = Date()) -> Bool {
        var item = query("recent")
        item[kSecAttrService as String] = "AirSIM.Cloud.Rings.v1"
        var lookup = item
        lookup[kSecReturnData as String] = true
        var existing: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &existing)
        guard status == errSecItemNotFound || (status == errSecSuccess && existing is Data),
              let data = updatedRings(existing as? Data, claiming: id, now: now) else { return false }
        if status == errSecSuccess {
            return SecItemUpdate(item as CFDictionary, [kSecValueData as String:data] as CFDictionary) == errSecSuccess
        }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = data
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func updatedRings(_ existing: Data?, claiming id: String, now: Date = Date()) -> Data? {
        var recent = [String:Double]()
        if let existing {
            guard let stored = try? JSONDecoder().decode([String:Double].self, from: existing) else { return nil }
            recent = stored.filter { now.timeIntervalSince1970 - $0.value < 240 }
        }
        guard recent[id] == nil, recent.count < 256 else { return nil }
        recent[id] = now.timeIntervalSince1970
        return try? JSONEncoder().encode(recent)
    }

    static func remove(_ agentID: String? = nil) throws {
        let result = SecItemDelete(query(agentID) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw VoiceError.locked }
    }

    static func replace(_ agentID: String, with binding: VoiceBinding?) throws {
        guard let binding else { return try remove(agentID) }
        let installation = PairingClientIdentity.value()
        guard !installation.isEmpty else { throw VoiceError.locked }
        var item = query(agentID)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let record = Record(installation: installation, binding: binding)
        let data = try JSONEncoder().encode(record)
        let status = SecItemUpdate(query(agentID) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw VoiceError.locked }
        item[kSecValueData as String] = data
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw VoiceError.locked }
    }

    static func read(_ agentID: String, deviceID: String, relay: String) throws -> VoiceBinding {
        var item = query(agentID)
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { throw VoiceError.pairing }
        guard status == errSecSuccess, let data = result as? Data else { throw VoiceError.locked }
        guard let record = try? JSONDecoder().decode(Record.self, from: data),
              !record.installation.isEmpty, record.installation == PairingClientIdentity.value() else { throw VoiceError.pairing }
        let binding = record.binding
        guard binding.agentID == agentID, binding.deviceID == deviceID, binding.relay == relay,
              PairedAndroidDeviceStore.permits(agentID) else { throw VoiceError.pairing }
        return binding
    }

    static func current(_ agentID: String?) throws -> VoiceBinding {
        guard let agentID, !agentID.isEmpty else { throw VoiceError.pairing }
        guard let device = VoIPPushController.registrationDeviceID() else { throw VoiceError.locked }
        return try read(agentID, deviceID: device, relay: VoIPPushController.shared.configuredRelayURL())
    }

    static func confirm(_ agentID: String, fingerprint: String) throws {
        var binding = try current(agentID)
        guard binding.fingerprint == fingerprint else { throw VoiceError.pairing }
        binding.verified = true
        try replace(agentID, with: binding)
    }
}
