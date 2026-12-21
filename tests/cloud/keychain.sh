#!/bin/bash
# Use only a freshly created, temporary simulator and synthetic identity.
set -euo pipefail
cd "$(dirname "$0")/../.."
base=$(git rev-parse --verify --end-of-options "${AIRSIM_LEGACY_REVISION:?Set AIRSIM_LEGACY_REVISION to a locally available migration fixture revision}^{commit}")
tmp=$(mktemp -d)
sim=$(xcrun simctl create "Private-Ring-$(uuidgen)" 'iPhone Duo' com.apple.CoreSimulator.SimRuntime.iOS-27-1)
trap 'xcrun simctl shutdown "$sim" || true; xcrun simctl delete "$sim"; rm -rf "$tmp"' EXIT
id=com.airsim.fixture.rings
app="$tmp/Rings.app"
mkdir -p "$app"
xcrun simctl boot "$sim"
cat >"$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Rings</string><key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundlePackageType</key><string>APPL</string><key>CFBundleName</key><string>Rings</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
<key>CFBundleVersion</key><string>219</string><key>CFBundleShortVersionString</key><string>1.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer></array>
<key>MinimumOSVersion</key><string>17.0</string>
<key>AirSIME2EKeychainGroup</key><string>TEST123456.$id.sms</string>
</dict></plist>
PLIST
cat >"$tmp/entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>application-identifier</key><string>TEST123456.$id</string>
<key>keychain-access-groups</key><array><string>TEST123456.$id</string><string>TEST123456.$id.sms</string></array>
</dict></plist>
PLIST
for name in VoiceKeyStore VoiceCrypto E2EKeyStore; do git show "$base:iOS/AirSIM/$name.swift" > "$tmp/$name.swift"; done
cat > "$tmp/main.swift" <<'SWIFT'
import CryptoKit
import Foundation
import Security
enum PairingClientIdentity {
    static func value() -> String {
#if OLD
        return UserDefaults.standard.string(forKey:"airsim.local-pairing-client-id.v1") ?? ""
#else
        return UserDefaults.standard.local.string(forKey:"airsim.local-pairing-client-id.v1") ?? ""
#endif
    }
}
enum PairedAndroidDeviceStore { static func permits(_ id: String) -> Bool { id == "fixture-agent" } }
@MainActor final class VoIPPushController {
    static let shared = VoIPPushController()
    static func registrationDeviceID() -> String? { "fixture-device" }
    func configuredRelayURL() -> String { "https://relay.invalid" }
}
func check(_ success: Bool, line: Int = #line) throws { if !success { throw NSError(domain:"fixture",code:line) } }
@MainActor func exercise() throws {
    let agent = "fixture-agent", marker = "fixture-ring"
    let sms = KeychainE2EKeyStore.shared
    let record = E2EKeyRecord(key:Data(repeating:3,count:32),deviceID:"fixture-device")
    var pair = VoiceBinding(deviceID:"fixture-device",agentID:agent,relay:"https://relay.invalid",
                            root:SymmetricKey(data:Data(repeating:8,count:32)))
    pair.verified = true
#if OLD
    UserDefaults.standard.set(UUID().uuidString,forKey:"airsim.local-pairing-client-id.v1")
    try check(UserDefaults.standard.synchronize())
    try VoiceKeyStore.replace(agent,with:pair)
    try sms.save(record,agentID:agent)
#else
    let restored = try VoiceKeyStore.current(agent)
    try check(restored.verified && restored.fingerprint == pair.fingerprint)
    try check(UserDefaults.standard.object(forKey:"airsim.local-pairing-client-id.v1")==nil)
    try check(try sms.record(agentID:agent)==record && sms.activeAgents().contains(agent))
    let now = Date(timeIntervalSince1970:1_800_000_000)
    let seed = CommandLine.arguments.last == "first"
    try check(VoiceKeyStore.reserveRing(marker,now:now) == seed)
    try check(!VoiceKeyStore.reserveRing(marker,now:now.addingTimeInterval(90)))
    let query: [String:Any] = [kSecClass as String:kSecClassGenericPassword,
        kSecAttrService as String:"AirSIM.Cloud.Rings.v1",
        kSecAttrAccount as String:"recent", kSecReturnAttributes as String:true]
    var attrs: CFTypeRef?
    try check(SecItemCopyMatching(query as CFDictionary,&attrs)==errSecSuccess)
    let values = attrs as? [String:Any]
    try check(values?[kSecAttrAccessible as String] as? String == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
    try check(values?[kSecAttrAccessGroup as String] as? String != sms.accessGroup)
    if CommandLine.arguments.last == "afterReboot" {
        try check(VoiceKeyStore.reserveRing(marker,now:now.addingTimeInterval(241)))
        try VoiceKeyStore.remove(agent)
        try check((try? VoiceKeyStore.current(agent)) == nil)
        sms.remove(agentID:agent)
        try check(try sms.decryptionRecords(agentID:agent).isEmpty)
    }
#endif
}
try await Task.sleep(nanoseconds:500_000_000)
do { try await MainActor.run { try exercise() }; print("keychain fixture passed") }
catch { print("keychain fixture failed \((error as NSError).domain) \((error as NSError).code)"); exit(1) }
SWIFT
build() {
    xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
      -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$tmp/entitlements" \
      -target arm64-apple-ios17.0-simulator "$@" "$tmp/main.swift" -o "$app/Rings"
    codesign --force -s - "$app"
    xcrun simctl install "$sim" "$app"
}
exercise() {
    xcrun simctl launch --terminate-running-process --console "$sim" "$id" "$1" > "$tmp/log" 2>&1 || { tail -8 "$tmp/log"; exit 1; }
    grep 'keychain fixture passed' "$tmp/log" || { tail -8 "$tmp/log"; exit 1; }
    echo "PASS $1"
}
xcrun simctl bootstatus "$sim" -b > "$tmp/boot"
build -D OLD "$tmp"/{VoiceKeyStore,VoiceCrypto,E2EKeyStore}.swift
exercise seed219
plutil -replace CFBundleVersion -string 220 "$app/Info.plist"
build iOS/Shared/PersonalStorage.swift iOS/AirSIM/{VoiceKeyStore,VoiceCrypto,CloudBox,E2EKeyStore}.swift
exercise first
exercise afterTermination
xcrun simctl shutdown "$sim"
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b > "$tmp/boot"
exercise afterReboot
