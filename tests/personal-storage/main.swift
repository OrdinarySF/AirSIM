import Foundation
import Security
import CryptoKit

enum AppInformation { static let version = "fixture" }
enum LocalCallAudioRollbackReason: String { case fixture }

let step = CommandLine.arguments.last!
let mark = "AIRSIM-SYNTHETIC-MARKER-908241"
let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                       appropriateFor: nil, create: true)
let history = root.appendingPathComponent("AirSIM", isDirectory: true)
let name = "airsim.sms-sim-slots." + mark
let phone = UserDefaults.standard
let messages = history.appendingPathComponent("messages.json")
let calls = history.appendingPathComponent("call-history.json")
let contacts = history.appendingPathComponent("contacts.json")
let attention = history.appendingPathComponent("history-attention.json")
let pending = root.appendingPathComponent("sms-attempts-v1")
let original = try JSONEncoder().encode([mark, "未知字段", "🗝️"])
let widget = AirSIMWidgetStore()
let keyStore = KeychainE2EKeyStore.shared
let previous = E2EKeyRecord(key: Data(0..<32), deviceID: mark)
let current = E2EKeyRecord(key: Data(repeating: 77, count: 32), deviceID: mark)
let attemptID = UUID(uuidString: "00000000-0000-4000-8000-000000000008")!
let epoch = Date(timeIntervalSince1970: 1_700_000_000)
let message = SMSMessage(sender: "fixture-sender", content: mark, code: nil, timestamp: epoch,
                         deliveryID: "first", direction: .incoming, sourceAgentID: mark, simSlot: "SIM 2")
let deleted = SMSMessage(sender: "fixture-sender", content: "removed", code: nil, timestamp: epoch,
                         deliveryID: "deleted", direction: .incoming, sourceAgentID: mark)
let call = CallRecord(id: "call-1", index: 1, direction: "incoming", state: "ended", number: mark,
                      startedAt: epoch, updatedAt: epoch, endedAt: epoch, missed: true, sourceAgentID: mark)
func require(_ result: @autoclosure () throws -> Bool, line: Int = #line) throws {
    if try !result() { throw NSError(domain: "storage.fixture", code: line) }
}
func rejects(_ body: () throws -> Void) throws {
    do { try body() } catch { return }
    throw NSError(domain: "storage.fixture", code: 99)
}
func scan(_ url: URL) throws {
    let data = try Data(contentsOf: url)
    try require(data.starts(with: Data("ASL1.".utf8)))
    try require(data.range(of: Data(mark.utf8)) == nil)
    try require(url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    try require(attributes[.posixPermissions] as? Int == 0o600)
}
@MainActor func checkRecords() throws {
    let store = LocalHistoryStore()
    try require(store.messageSnapshot() == [message])
    try require(store.callHistorySnapshot() == [call])
    try require(store.unreadMessageIDs(in: [message]).isEmpty)
    try require(store.unseenMissedCallIDs(in: [call]).isEmpty)
    let people = ContactCacheStore()
    try require(people.load().first?.name == mark && people.load().first?.photoData == original)
    let request = try SMSAttempts.pending(SMSAttempts.key(message.sender, mark))
    try require(request?.id == attemptID && request?.confirmed == false && request?.agent == mark)
    try require(request?.line == "line-2" && request?.envelope == nil)
    try require(keyStore.record(agentID: mark) == previous)
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "airsim.e2e-sms", kSecAttrAccount as String: mark,
        kSecAttrAccessGroup as String: keyStore.accessGroup!, kSecReturnAttributes as String: true]
    var attributes: CFTypeRef?
    try require(SecItemCopyMatching(query as CFDictionary, &attributes) == errSecSuccess)
    let accessibility = (attributes as? [String: Any])?[kSecAttrAccessible as String] as? String
    try require(accessibility == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
}
@MainActor func checkLegacyDefaults() throws {
    try require(phone.synchronize())
    let domain = phone.persistentDomain(forName: Bundle.main.bundleIdentifier!)
    try require(phone.data(forKey: name) == original)
    try require(phone.string(forKey: "airsim.voip-push-token") == mark)
    try require(domain?[name] as? Data == original)
    try require(domain?["airsim.voip-push-token"] as? String == mark)
}

#if LEGACY
@MainActor func run() async throws {
    if step == "reopen" {
        try checkLegacyDefaults()
        try checkRecords()
        return
    }
    try require(step == "seed")
    try require(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "219")
    // Use a single synthetic domain update. This short-lived command-line host
    // has no UIKit termination callback to flush pending defaults writes.
    let bundle = Bundle.main.bundleIdentifier!
    var state = phone.persistentDomain(forName: bundle) ?? [:]
    state[name] = original
    state["airsim.voip-push-token"] = mark
    phone.setPersistentDomain(state, forName: bundle)
    try checkLegacyDefaults()
    let store = LocalHistoryStore()
    try require(store.saveMessages([message, deleted]))
    try require(store.markMessagesRead([message]))
    try require(store.deleteMessages(ids: [deleted.id], from: [deleted]))
    try require(store.saveCallHistory([call]))
    try require(store.markMissedCallsSeen([call]))
    let contact = ContactStore.Contact(id: mark, name: mark, phones: [mark], emails: [mark], photoData: original)
    try require(ContactCacheStore().save([contact]))
    var sample = AirSIMWidgetSnapshot.preview()
    sample.messages?[0].contentPreview = mark
    try require(widget.save(sample) && widget.load() == sample)
    try keyStore.save(previous, agentID: mark)
    try SMSAttempts.save(.init(id: attemptID, date: Date(), agent: mark, line: "line-2"),
                         key: SMSAttempts.key(message.sender, mark))
    try checkRecords()
    // Do not install the next binary until the old on-disk copy is complete.
    let preferences = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Preferences").appendingPathComponent(bundle + ".plist")
    for _ in 0..<80 {
        if let raw = try? Data(contentsOf: preferences),
           let disk = try? PropertyListSerialization.propertyList(from: raw, format: nil) as? [String: Any],
           disk[name] as? Data == original, disk["airsim.voip-push-token"] as? String == mark { break }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    for url in [messages, contacts, calls, pending, widget.fileURL!] {
        try require(Data(contentsOf: url).range(of: Data(mark.utf8)) != nil)
    }
}
#else
@MainActor func checkWidget() throws {
    guard let shared = widget.fileURL else { throw NSError(domain: "fixture.group", code: 1) }
    let value = widget.load()
    try require(value.devices.count == 2 && value.messages?.count == 1 && value.messages?[0].contentPreview == nil)
    try scan(shared)
}
@MainActor func checkNotification() throws {
    try require(widget.fileURL == nil)
    let records = try keyStore.decryptionRecords(agentID: mark)
    switch step {
    case "notification", "previewOn": try require(records == [previous])
    case "rotated": try require(records == [current, previous])
    case "revoked": try require(records.isEmpty)
    default: throw NSError(domain: "fixture.reader", code: 1)
    }
    // A delayed, authenticated envelope using the original 219 shared key.
    let key = SymmetricKey(data: previous.key)
    let aad = Data("AirSIM-E2E/v1|incoming_sms|\(mark)|\(mark)|first".utf8)
    let json = try JSONSerialization.data(withJSONObject: ["sender": "fixture-sender", "content": mark,
        "timestamp": "2026-01-01T00:00:00Z", "truncated": false])
    let box = try AES.GCM.seal(json, using: E2ESMS.subkey(key, purpose: "sms-in"), authenticating: aad)
    let envelope: [String: Any] = ["v": 1, "kid": E2ESMS.kid(of: key),
        "n": E2ESMS.base64URL(Data(box.nonce)), "ct": E2ESMS.base64URL(box.ciphertext + box.tag)]
    let outcome = E2ESMSPush.open(["event": "incoming_sms", "delivery_id": "first",
        "agent_id": mark, "e2e": envelope], store: keyStore)
    if step == "revoked" { try require(outcome == .undecryptable) }
    else if case let .decrypted(plain) = outcome { try require(plain.content == mark) }
    else { throw NSError(domain: "fixture.notification", code: 1) }
}

@MainActor func checkCorruption() throws {
    let store = LocalHistoryStore()
    let second = try Data(contentsOf: messages)
    let old = try Data(contentsOf: attention)
    try second.write(to: attention)
    try rejects { _ = try PersonalFile(attention).read() }
    try old.write(to: attention)
    try PersonalFile(attention).write(PersonalFile(attention).read())
    var corrupt = second
    corrupt[60] ^= 1
    try corrupt.write(to: messages)
    try require(store.messageSnapshot() == nil)
    try require(!store.saveMessages([deleted]))
    try require(Data(contentsOf: messages) == corrupt)
    try original.write(to: messages)
    try rejects { _ = try PersonalFile(messages).read() }
    try second.write(to: messages)
    try PersonalFile(messages).write(PersonalFile(messages).read())
    try require(Data(contentsOf: messages) != second)
    let key = SMSAttempts.key(message.sender, mark)
    let journal = try Data(contentsOf: pending)
    var broken = journal
    broken[60] ^= 1
    try broken.write(to: pending)
    try rejects { _ = try SMSAttempts.pending(key) }
    try rejects { try SMSAttempts.save(nil, key: key) }
    try require(Data(contentsOf: pending) == broken)
    try journal.write(to: pending)
    try PersonalFile(pending).write(PersonalFile(pending).read())
    try checkRecords()
}

@MainActor func run() async throws {
    try require(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "221")
    let previewItem: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "AirSIM.SMSPreview.v1", kSecAttrAccount as String: "enabled",
        kSecAttrAccessGroup as String: keyStore.accessGroup ?? "",
        kSecAttrSynchronizable as String: false
    ]
    switch step {
    case "widget":
        try require(keyStore.accessGroup == nil)
        try require(!SMSPreviewPreference.enabled && !SMSPreviewPreference.set(true))
        try checkWidget()
    case "notification", "rotated", "revoked":
        try require(!SMSPreviewPreference.enabled)
        try checkNotification()
    case "previewOn":
        try require(SMSPreviewPreference.enabled)
        try checkNotification()
    case "previewEnable":
        try require(SMSPreviewPreference.set(true) && SMSPreviewPreference.enabled)
    case "previewDenied":
        try require(keyStore.accessGroup != nil)
        try require(SMSPreviewPreference.current == nil && !SMSPreviewPreference.set(true))
    case "previewInterrupted":
        var pending = previewItem
        pending[kSecAttrAccount as String] = "pending"
        pending[kSecValueData as String] = Data([0])
        pending[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        try require(SecItemAdd(pending as CFDictionary, nil) == errSecSuccess)
        try require(SMSPreviewPreference.current == nil)
    case "previewOff":
        try require(SMSPreviewPreference.set(false) && !SMSPreviewPreference.enabled)
    case "previewLegacy":
        // Recreate 220's ON item and its deletion on OFF, using the shared group.
        try require(SecItemDelete(previewItem as CFDictionary) == errSecSuccess)
        var legacy = previewItem
        legacy[kSecValueData as String] = Data([1])
        legacy[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        try require(SecItemAdd(legacy as CFDictionary, nil) == errSecSuccess)
    case "previewDeleted":
        try require(SecItemDelete(previewItem as CFDictionary) == errSecSuccess)
    case "previewCorrupt":
        try require(SecItemUpdate(previewItem as CFDictionary,
            [kSecValueData as String: Data([1, 0])] as CFDictionary) == errSecSuccess)
        try require(!SMSPreviewPreference.enabled)
    case "interrupt":
        try checkLegacyDefaults()
        let before = try Data(contentsOf: messages)
        try require(before.range(of: Data(mark.utf8)) != nil)
        let obstacle = messages.appendingPathExtension("sealed-new")
        try FileManager.default.createDirectory(at: obstacle, withIntermediateDirectories: false)
        try rejects { _ = try PersonalFile(messages).read() }
        try require(Data(contentsOf: messages) == before)
        try require(keyStore.record(agentID: mark) == previous)
        try FileManager.default.removeItem(at: obstacle)
    case "verify", "migrate":
        if step == "migrate" { try checkLegacyDefaults() }
        try require(phone.local.available)
        let plist = try PersonalFile(root.appendingPathComponent("preferences.local")).read()
        let payload = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        let values = payload?["values"] as? [String: Any]
        try require(payload?["importing"] as? Bool == false)
        try require(values?[name] as? Data == original)
        try require(values?["airsim.voip-push-token"] as? String == mark)
        try require(phone.local.data(forKey: name) == original)
        try require(phone.local.string(forKey: "airsim.voip-push-token") == mark)
        try require(phone.object(forKey: name) == nil && phone.object(forKey: "airsim.voip-push-token") == nil)
        try checkRecords()
        let result = LocalHistoryStore().ingestMessages([message, deleted])
        try require(result?.messages == [message] && result?.newMessages.isEmpty == true)
        try require(result?.acceptedMessageIDs == [message.id, deleted.id])
        try checkWidget()
        for url in [messages, calls, contacts, attention, pending, root.appendingPathComponent("preferences.local")] {
            try scan(url)
        }
        try checkCorruption()
        let trace = root.appendingPathComponent("local-timeline-v1.json")
        let recorder = AgentVerboseTraceRecorder(initiallyEnabled: true, maxEntries: 8, persistenceURL: trace)
        await recorder.recordEvent(source: mark, category: mark, phase: mark, title: mark, detail: mark,
                                   fields: ["trace_id":mark, "call_id":mark, "error":mark])
        await recorder.recordFailure(category: mark, phase: mark, error: NSError(domain: mark, code: 777))
        let text = await recorder.exportText(agentEvents: [.init(sequence: 1, timestamp: mark, category: mark,
            direction: mark, summary: mark, payload: mark, fields: [mark: mark])])
        try require(!text.contains(mark))
        try scan(trace)
        try require(SMSPreviewPreference.enabled == (step == "migrate"))
        try require(SMSPreviewPreference.set(true) && SMSPreviewPreference.enabled)
        try require(SMSPreviewPreference.set(false) && !SMSPreviewPreference.enabled)
    case "rotate":
        try keyStore.save(current, agentID: mark)
        try require(keyStore.decryptionRecords(agentID: mark) == [current, previous])
    case "revoke":
        keyStore.remove(agentID: mark)
        try require(keyStore.decryptionRecords(agentID: mark).isEmpty)
        try require(LocalHistoryStore().messageSnapshot() == [message])
    case "keyloss":
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "AirSIM.Local.v1",
            kSecAttrAccount as String: Bundle.main.bundleIdentifier! + "/messages.json"]
        try require(SecItemDelete(query as CFDictionary) == errSecSuccess)
        let original = try Data(contentsOf: messages)
        try rejects { _ = try PersonalFile(messages).read() }
        try rejects { try PersonalFile(messages).write(Data()) }
        try require(Data(contentsOf: messages) == original)
        try require(SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound)
        try require(SMSAttempts.pending(SMSAttempts.key(message.sender, mark))?.id == attemptID)
    default: throw NSError(domain: "fixture", code: 1)
    }
}
#endif
try await Task.sleep(nanoseconds: 800_000_000)
do {
    try await run()
    print("storage \(step) passed")
} catch {
    print("storage failed \(step) \((error as NSError).domain) \((error as NSError).code)")
    exit(2)
}
