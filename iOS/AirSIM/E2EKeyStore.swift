import Foundation
import Security

/// The E2E SMS key for one Android agent, with the iPhone `device_id` that Android binds into the
/// AAD. Stored as JSON in the keychain, so the coding keys must stay stable across updates.
struct E2EKeyRecord: Codable, Equatable, Sendable {
    let key: Data
    let deviceID: String

    enum CodingKeys: String, CodingKey {
        case key
        case deviceID = "device_id"
    }
}

enum E2EKeyStoreError: Error, Equatable {
    /// The keychain cannot be read until the first unlock after a restart.
    case locked
    /// A corrupt record or another keychain error; never a signal to accept plaintext.
    case unavailable
    /// This build has no usable shared entitlement and cannot have negotiated a key.
    case unconfigured
}

protocol E2EKeyStoring: Sendable {
    func record(agentID: String) throws -> E2EKeyRecord?
    func decryptionRecords(agentID: String) throws -> [E2EKeyRecord]
    func save(_ record: E2EKeyRecord, agentID: String) throws
    func remove(agentID: String)
    func removeAll()
    /// Whether a key saved now can also be read by the Notification Service Extension.
    func canStore() -> Bool
}

extension E2EKeyStoring {
    func decryptionRecords(agentID: String) throws -> [E2EKeyRecord] {
        try record(agentID: agentID).map { [$0] } ?? []
    }
}

/// Only previously authenticated pairing keys, for delayed encrypted pushes.
struct E2EKeyHistory: Codable {
    struct Entry: Codable {
        let record: E2EKeyRecord
        let retiredAt: Date
    }
    var entries: [Entry] = []
    static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    mutating func retire(_ record: E2EKeyRecord, now: Date = Date()) {
        entries.removeAll { $0.record == record || now.timeIntervalSince($0.retiredAt) > Self.lifetime }
        entries.insert(Entry(record: record, retiredAt: now), at: 0)
        entries = Array(entries.prefix(3))
    }
    func records(now: Date = Date()) -> [E2EKeyRecord] {
        entries.filter { now.timeIntervalSince($0.retiredAt) <= Self.lifetime }.map(\.record)
    }
}

/// Keeps keys in the keychain group shared with the Notification Service Extension: readable
/// after the first unlock, never synced and never restored to another device.
struct KeychainE2EKeyStore: E2EKeyStoring {
    static let shared = KeychainE2EKeyStore()
    private static let service = "airsim.e2e-sms"
    private static let historyService = "airsim.e2e-sms.history"

    /// Expands from `$(AppIdentifierPrefix)airsim.e2e-sms` in Info.plist.
    let accessGroup: String?

    init(accessGroup: String? = Bundle.main.object(forInfoDictionaryKey: "AirSIME2EKeychainGroup") as? String) {
        self.accessGroup = accessGroup?.isEmpty == false ? accessGroup : nil
    }

    func activeAgents() throws -> [String] {
        var query = try baseQuery(account: "lookup")
        query.removeValue(forKey: kSecAttrAccount as String)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var items: CFTypeRef?
        try Self.check(SecItemCopyMatching(query as CFDictionary, &items))
        guard let records = items as? [[String: Any]], records.count <= 128 else { throw E2EKeyStoreError.unavailable }
        return records.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    func record(agentID: String) throws -> E2EKeyRecord? {
        var query = try baseQuery(account: agentID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = item as? Data,
              let record = try? JSONDecoder().decode(E2EKeyRecord.self, from: data) else {
            throw E2EKeyStoreError.unavailable
        }
        return record
    }

    func save(_ record: E2EKeyRecord, agentID: String) throws {
        let previous: E2EKeyRecord?
        do { previous = try self.record(agentID: agentID) }
        catch E2EKeyStoreError.unavailable {
            // A newly authenticated pairing can replace a corrupt old record.
            // Locked/unentitled keychains still fail, never masquerade as empty.
            previous = nil
        }
        if let previous, previous != record {
            var history = try readHistory(agentID: agentID)
            history.retire(previous)
            var query = try baseQuery(account: agentID)
            query[kSecAttrService as String] = Self.historyService
            try write(JSONEncoder().encode(history), query: query)
        }
        try write(JSONEncoder().encode(record), query: baseQuery(account: agentID))
    }

    func decryptionRecords(agentID: String) throws -> [E2EKeyRecord] {
        guard let current = try record(agentID: agentID) else { return [] }
        // An unreadable optional history never blocks the valid current key.
        let older = (try? readHistory(agentID: agentID).records()) ?? []
        return [current] + older.filter { $0 != current }
    }

    private func readHistory(agentID: String) throws -> E2EKeyHistory {
        var query = try baseQuery(account: agentID)
        query[kSecAttrService as String] = Self.historyService
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return E2EKeyHistory() }
        try Self.check(status)
        guard let data = item as? Data else { throw E2EKeyStoreError.unavailable }
        return try JSONDecoder().decode(E2EKeyHistory.self, from: data)
    }

    func remove(agentID: String) {
        guard let query = try? baseQuery(account: agentID) else { return }
        SecItemDelete(query as CFDictionary)
        var history = query
        history[kSecAttrService as String] = Self.historyService
        SecItemDelete(history as CFDictionary)
    }

    func removeAll() {
        guard let accessGroup else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: false,
        ]
        SecItemDelete(query as CFDictionary)
        var history = query
        history[kSecAttrService as String] = Self.historyService
        SecItemDelete(history as CFDictionary)
    }

    func canStore() -> Bool {
        guard let query = try? baseQuery(account: "probe-\(UUID().uuidString)") else { return false }
        defer { SecItemDelete(query as CFDictionary) }
        return (try? write(Data("probe".utf8), query: query)) != nil
    }

    private func baseQuery(account: String) throws -> [String: Any] {
        guard let accessGroup else { throw E2EKeyStoreError.unconfigured }
        guard !account.isEmpty else { throw E2EKeyStoreError.unavailable }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private func write(_ payload: Data, query: [String: Any]) throws {
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: payload] as CFDictionary)
        guard status == errSecItemNotFound else { return try Self.check(status) }
        var item = query
        item[kSecValueData as String] = payload
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        try Self.check(SecItemAdd(item as CFDictionary, nil))
    }

    private static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecInteractionNotAllowed: throw E2EKeyStoreError.locked
        case errSecMissingEntitlement: throw E2EKeyStoreError.unconfigured
        default: throw E2EKeyStoreError.unavailable
        }
    }
}

/// Shared by the app and the notification service. Build 220 deleted the
/// choice on OFF, so that case is indistinguishable from a fresh install.
enum SMSPreviewPreference {
    private static let lock = NSLock()
    private static var saveFailed = false

    private static func query(_ account: String) -> [String: Any]? {
        guard let group = KeychainE2EKeyStore.shared.accessGroup,
              !group.isEmpty, !group.contains("$(") else { return nil }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "AirSIM.SMSPreview.v1", kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: group, kSecAttrSynchronizable as String: false]
    }

    private static func add(_ value: Bool, to query: [String: Any]) -> OSStatus {
        var item = query
        item[kSecValueData as String] = Data([value ? 1 : 0])
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil)
    }

    private static func read(_ query: [String: Any], initialize: Bool) -> Bool? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound && initialize {
            // A lookup can also miss an inaccessible group. Require an atomic
            // insert and read-back. A concurrent writer's choice always wins.
            let added = add(true, to: query)
            guard added == errSecSuccess || added == errSecDuplicateItem else { return nil }
            return read(query, initialize: false)
        }
        guard status == errSecSuccess, let bytes = value as? Data,
              bytes.count == 1, let byte = bytes.first, byte <= 1 else { return nil }
        return byte == 1
    }

    /// nil means unavailable, including a failed or interrupted save.
    static var current: Bool? {
        lock.lock()
        defer { lock.unlock() }
        guard !saveFailed, let choice = query("enabled"), let pending = query("pending"),
              SecItemCopyMatching(pending as CFDictionary, nil) == errSecItemNotFound,
              let value = read(choice, initialize: true) else { return nil }
        // The other process may have started a write while we were reading.
        if value && SecItemCopyMatching(pending as CFDictionary, nil) != errSecItemNotFound { return nil }
        return value
    }

    static var enabled: Bool { current == true }

    static func set(_ value: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        // Until the choice has been verified, hide in this process even if
        // the Keychain cannot be written at all. The shared marker also hides
        // in the extension and across a restart after an interrupted update.
        saveFailed = true
        guard let choice = query("enabled"), let pending = query("pending") else { return false }
        let started = add(false, to: pending)
        guard started == errSecSuccess || started == errSecDuplicateItem else { return false }
        let attributes = [kSecValueData as String: Data([value ? 1 : 0])]
        var status = SecItemUpdate(choice as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = add(value, to: choice)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(choice as CFDictionary, attributes as CFDictionary)
            }
        }
        guard status == errSecSuccess, read(choice, initialize: false) == value,
              SecItemDelete(pending as CFDictionary) == errSecSuccess else { return false }
        saveFailed = false
        return true
    }
}
