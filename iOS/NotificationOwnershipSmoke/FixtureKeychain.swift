import Foundation
import Security

// Only linked by the desktop notification smoke test. Never use the Mac's Keychain.
enum FixtureKeychain {
    static var items: [String: [String: Data]] = [:]
    static var locked = false
    static var readError: OSStatus?
    static var addError: OSStatus?
    static var updateError: OSStatus?
    static var concurrentChoice: Data?
    static var choice: Data? {
        get { items["AirSIM.SMSPreview.v1"]?["enabled"] }
        set { items["AirSIM.SMSPreview.v1", default: [:]]["enabled"] = newValue }
    }

    private static func key(_ request: CFDictionary) -> (String, String) {
        let fields = request as! [String: Any]
        precondition(fields[kSecAttrAccessGroup as String] as? String == "fixture")
        precondition(fields[kSecAttrSynchronizable as String] as? Bool == false)
        return (fields[kSecAttrService as String] as! String, fields[kSecAttrAccount as String] as? String ?? "")
    }

    static func copy(_ request: CFDictionary, _ value: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        if locked { return errSecInteractionNotAllowed }
        let (service, account) = key(request)
        if account == "enabled", let readError { return readError }
        guard let records = items[service] else { return errSecItemNotFound }
        if account.isEmpty {
            value?.pointee = records.keys.map { [kSecAttrAccount as String: $0] } as NSArray
        } else {
            guard let bytes = records[account] else { return errSecItemNotFound }
            value?.pointee = bytes as NSData
        }
        return errSecSuccess
    }

    static func add(_ request: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        if locked { return errSecInteractionNotAllowed }
        let (service, account) = key(request)
        if account == "enabled" {
            if let addError { return addError }
            if let concurrentChoice { choice = concurrentChoice; self.concurrentChoice = nil }
        }
        guard items[service]?[account] == nil else { return errSecDuplicateItem }
        let fields = request as! [String: Any]
        precondition(fields[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        items[service, default: [:]][account] = fields[kSecValueData as String] as? Data
        return errSecSuccess
    }

    static func update(_ request: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        if locked { return errSecInteractionNotAllowed }
        if let updateError { return updateError }
        let (service, account) = key(request)
        guard items[service]?[account] != nil else { return errSecItemNotFound }
        items[service]?[account] = (attributes as! [String: Any])[kSecValueData as String] as? Data
        return errSecSuccess
    }

    @discardableResult static func delete(_ request: CFDictionary) -> OSStatus {
        if locked { return errSecInteractionNotAllowed }
        let (service, account) = key(request)
        return items[service]?.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
    }
}
