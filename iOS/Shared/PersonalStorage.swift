import CryptoKit
import Darwin
import Foundation
import Security

/// The main app, widget and SMS extension do not share a master key. Only the
/// replaceable widget snapshot uses the widget App Group as a Keychain group.
struct PersonalFile {
    enum Failure: Error { case unavailable, conflict, absent }
    private let url: URL
    private let group: String?
    private let scope: String
    private static let header = Data("ASL1.".utf8)

    init(_ url: URL, widget: Bool = false) throws {
        self.url = url
        let identifier = Bundle.main.bundleIdentifier ?? "AirSIM.test"
        if widget {
            guard let name = Bundle.main.object(forInfoDictionaryKey: "AirSIMWidgetAppGroup") as? String,
                  name.hasPrefix("group."), !name.contains("$(") else { throw Failure.unavailable }
            group = name
        } else { group = nil }
        // The app's sandbox path can change on upgrade. Use only the fixed purpose name.
        var account = (group ?? identifier) + "/" + url.lastPathComponent
#if DEBUG || os(macOS)
        if url.path.hasPrefix(FileManager.default.temporaryDirectory.path) {
            account += "/" + Data(SHA256.hash(data: Data(url.path.utf8))).base64EncodedString()
        }
#endif
        scope = account
    }

    // A committed Keychain record never accepts a plaintext downgrade or a
    // missing file. A pending record resumes a crash during the first conversion.
    private struct Key {
        let material: Data
        let committed: Bool
        var encoded: Data { Data([1, committed ? 1 : 0]) + material }
        init(material: Data, committed: Bool) { self.material = material; self.committed = committed }
        init(_ data: Data) throws {
            guard data.count == 34, data[0] == 1, data[1] <= 1 else { throw Failure.unavailable }
            material = Data(data.suffix(32))
            committed = data[1] == 1
        }
    }

#if os(macOS)
    // Standalone desktop smoke tests never access a developer's login Keychain.
    private static var fixtures = [String: Data]()
    private static let fixtureLock = NSLock()
    private func loadKey() throws -> Key? {
        Self.fixtureLock.lock(); defer { Self.fixtureLock.unlock() }
        return try Self.fixtures[scope].map(Key.init)
    }
    private func storeKey(_ key: Key) throws {
        Self.fixtureLock.lock(); defer { Self.fixtureLock.unlock() }
        Self.fixtures[scope] = key.encoded
    }
#else
    private var query: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "AirSIM.Local.v1",
            kSecAttrAccount as String: scope,
            kSecAttrSynchronizable as String: false
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        return query
    }
    private func loadKey() throws -> Key? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure.unavailable }
        return try Key(data)
    }
    private func storeKey(_ key: Key) throws {
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: key.encoded
        ]
        if key.committed {
            guard SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess
            else { throw Failure.unavailable }
        } else {
            let item = query.merging(attributes) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
        }
        guard try loadKey()?.encoded == key.encoded else { throw Failure.unavailable }
    }
#endif

    private var aad: Data { Data("AirSIM/Local/iOS/v1\0\(scope)".utf8) }
    private func derived(_ key: Key, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key.material),
                               salt: salt, info: aad, outputByteCount: 32)
    }
    private func open(_ data: Data, using key: Key) throws -> Data {
        guard data.starts(with: Self.header),
              let wire = Data(base64Encoded: data.dropFirst(Self.header.count)), wire.count >= 60
        else { throw Failure.unavailable }
        let box = try AES.GCM.SealedBox(combined: wire.dropFirst(32))
        return try AES.GCM.open(box, using: derived(key, salt: wire.prefix(32)), authenticating: aad)
    }

    private func publish(_ bytes: Data, key: Key) throws {
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let box = try AES.GCM.seal(bytes, using: derived(key, salt: salt), authenticating: aad)
        guard let combined = box.combined else { throw Failure.unavailable }
        let data = Self.header + (salt + combined).base64EncodedData()
        var temp = url.appendingPathExtension("sealed-new")
        var options: Data.WritingOptions = []
#if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
#endif
        try data.write(to: temp, options: options)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try temp.setResourceValues(values)
        let handle = try FileHandle(forWritingTo: temp)
        try handle.synchronize()
        try handle.close()
        guard try open(Data(contentsOf: temp), using: key) == bytes,
              rename(temp.path, url.path) == 0 else { throw Failure.unavailable }
        let fd = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        guard fsync(fd) == 0, try open(Data(contentsOf: url), using: key) == bytes
        else { throw Failure.unavailable }
    }

    /// Also fences the widget extension. ENOENT is only valid for never-created data.
    private func transaction(_ replacement: Data?) throws -> Data {
        let fd = Darwin.open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Failure.unavailable }
        let key = try loadKey()
        let raw: Data?
        do { raw = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { raw = nil }
        if key?.committed == true && raw == nil { throw Failure.unavailable }
        if raw == nil && replacement == nil { throw Failure.absent }

        let existing: Data?
        if let raw, raw.starts(with: Self.header) {
            guard let key else { throw Failure.unavailable }
            existing = try open(raw, using: key)
        } else if let raw {
            guard key?.committed != true, url.lastPathComponent != "preferences.local" else { throw Failure.conflict }
            // Only the previous JSON formats may enter the one-time conversion.
            _ = try JSONSerialization.jsonObject(with: raw)
            existing = raw
        } else { existing = nil }

        let active: Key
        if let key { active = key }
        else {
            active = Key(material: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }, committed: false)
            try storeKey(active)
        }
        guard let bytes = replacement ?? existing else { throw Failure.unavailable }
        if !active.committed || replacement != nil { try publish(bytes, key: active) }
        if !active.committed { try storeKey(Key(material: active.material, committed: true)) }
        return bytes
    }

    func read() throws -> Data {
        do { return try transaction(nil) }
        catch Failure.absent { throw CocoaError(.fileReadNoSuchFile) }
        catch { throw Failure.unavailable }
    }

    func write(_ bytes: Data) throws { _ = try transaction(bytes) }
}

extension UserDefaults {
    var local: PersonalValues { PersonalValues(defaults: self) }
}

/// Only the application uses this state. Injected suites remain isolated for UI fixtures.
/// No raw preferences are consulted after the first successful import.
struct PersonalValues {
    let defaults: UserDefaults
    private static let lock = NSRecursiveLock()
    private static var cache: [String: Any]?
    private static var failed = false
    private static let names: Set<String> = [
        "AirSIM.manualDirectRoutes.v1", "airsim.private-prefixes", "airsim.push-relay-url",
        "airsim.push-device-id", "airsim.voip-push-token", "airsim.alert-push-token",
        "airsim.watch-voip-push-token", "airsim.watch-bundle-id", "airsim.live-activity-push-to-start-token",
        "airsim.vowlan.pairing-records.v1", "airsim.vowlan.excluded-endpoints.v1",
        "airsim.local-pairing-client-id.v1", "airsim.bound-android-agent-id",
        "airsim.cloud.target-agent-id", "airsim.paired-android-devices.v1", "airsim.forgotten-android-devices.v1",
        "airsim.android-device-peripherals.v1", "airsim.sms-pairing-revision.v1", "airsim.voble.peripheral-id",
        "airsim.voble.call-generation", "airsim.pending-other-android-call", "airsim.pending-sms-sender",
        "airsim.watch.end-references.v1", "airsim.watch.sms-dispatch.v1", "airsim.missed-notification.ids.v1",
        "airsim.sms.notification-ledger.v1", "airsim.last-auto-copied-sms-code", "airsim.notification-forwarding",
        "airsim.feedback-description", "airsim.feedback-remark", "airsim.live-activity-agent-order",
        "airsim.live-activity-pinned-agents", "airsim.personal.plaintext-sms-relay"
    ]
    private static let prefixes = ["airsim.sim-account.", "airsim.sms-sim-account.", "airsim.sms-conversation-lines.",
                                   "airsim.sms-sim-slots.", "airsim.pairing.sms-write-failed."]
    private static func sensitive(_ key: String) -> Bool {
        names.contains(key) || prefixes.contains(where: { key.hasPrefix($0) })
    }

    private static func file() throws -> PersonalFile {
        try PersonalFile(FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
            .appendingPathComponent("preferences.local"))
    }
    private static func save(_ values: [String: Any], importing: Bool = false) throws {
        let payload: [String: Any] = ["values": values, "importing": importing]
        try file().write(PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0))
    }
    private static func load() throws -> [String: Any] {
        if failed { throw PersonalFile.Failure.unavailable }
        if let cache { return cache }
        guard let id = Bundle.main.bundleIdentifier else { throw PersonalFile.Failure.unavailable }
        let defaults = UserDefaults.standard
        guard defaults.synchronize() else { throw PersonalFile.Failure.unavailable }
        let old = (defaults.persistentDomain(forName: id) ?? [:]).filter { sensitive($0.key) }
        let values: [String: Any]
        let importing: Bool
        do {
            let data = try file().read()
            guard let payload = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let stored = payload["values"] as? [String: Any], let pending = payload["importing"] as? Bool
            else { throw PersonalFile.Failure.unavailable }
            values = stored
            importing = pending
        } catch CocoaError.fileReadNoSuchFile {
            values = old
            importing = true
            try save(values, importing: true)
        }
        if let client = values["airsim.local-pairing-client-id.v1"] {
            guard let id = client as? String, UUID(uuidString: id) != nil else { throw PersonalFile.Failure.conflict }
        }
        if !old.isEmpty {
            guard importing, old.allSatisfy({ key, value in (values[key] as? NSObject)?.isEqual(value) == true })
            else { throw PersonalFile.Failure.conflict }
            for key in old.keys { defaults.removeObject(forKey: key) }
            guard defaults.synchronize() else { throw PersonalFile.Failure.unavailable }
        }
        if importing { try save(values) }
        cache = values
        return values
    }

    var available: Bool {
        guard defaults === UserDefaults.standard else { return true }
        Self.lock.lock(); defer { Self.lock.unlock() }
        return (try? Self.load()) != nil
    }
    func object(forKey key: String) -> Any? {
        guard defaults === UserDefaults.standard else { return defaults.object(forKey: key) }
        Self.lock.lock(); defer { Self.lock.unlock() }
        return try? Self.load()[key]
    }
    func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    func string(forKey key: String) -> String? { object(forKey: key) as? String }
    func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    @discardableResult
    func set(_ value: Any?, forKey key: String) -> Bool {
        // Failed optional encoding is never an instruction to delete an existing entry.
        guard let value else { return false }
        return commit(value, forKey: key)
    }
    private func commit(_ value: Any?, forKey key: String) -> Bool {
        guard defaults === UserDefaults.standard else { defaults.set(value, forKey: key); return true }
        Self.lock.lock(); defer { Self.lock.unlock() }
        do {
            var values = try Self.load()
            if let value, (values[key] as? NSObject)?.isEqual(value) == true { return true }
            if value == nil && values[key] == nil { return true }
            values[key] = value
            try Self.save(values)
            Self.cache = values
            return true
        } catch {
            if Self.cache != nil { Self.failed = true }
            return false
        }
    }
    func removeObject(forKey key: String) { _ = commit(nil, forKey: key) }
}
