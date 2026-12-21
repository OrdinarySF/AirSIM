@MainActor final class FullUpgradeIntegrationTests: XCTestCase {
    func testFixture() async throws {
        let marker = "preview-galaxy"
        let relay = "https://127.0.0.1:1"
        let defaults = UserDefaults.standard
        let number = "00000991133"
        let line = "test-line"
        let clientID = "00000000-0000-4000-8000-000000000005"
        let attemptID = UUID(uuidString:"00000000-0000-4000-8000-000000000006")!
        let key = SMSAttempts.key(number,marker)
        let identity = try XCTUnwrap(VoIPPushController.registrationDeviceID())
        let secret = try VoWLANCredential(secret:Data(repeating:2,count:32))
        let sms = E2EKeyRecord(key:Data(repeating:4,count:32),deviceID:identity)
        let time = Date(timeIntervalSince1970:1700000000)
        let message = SMSMessage(sender:number,content:marker,code:nil,timestamp:time,
                 deliveryID:"test-upgrade",direction:.incoming,sourceAgentID:marker,simSlot:"SIM 2")
        let call = CallRecord(id:"old-call",index:1,direction:"incoming",state:"ended",number:number,
                 startedAt:time,updatedAt:time,endedAt:time,missed:true,sourceAgentID:marker)
        let history = LocalHistoryStore()
        var voice = VoiceBinding(deviceID:identity,agentID:marker,relay:relay,root:SymmetricKey(data:Data(repeating:7,count:32)))
        voice.verified = true
        let version = Bundle.main.infoDictionary!["CFBundleVersion"] as? String
        if version == "219" {
            defaults.set(clientID,forKey:"airsim.local-pairing-client-id.v1")
            defaults.set(relay,forKey:"airsim.push-relay-url")
            defaults.set(identity,forKey:"airsim.push-device-id")
            defaults.set(false,forKey:CloudSignalingPreference.key)
            XCTAssertTrue(defaults.synchronize())
            try VoWLANCredentialStore.save(secret,agentID:marker)
            try VoiceKeyStore.replace(marker,with:voice)
            try KeychainE2EKeyStore.shared.save(sms,agentID:marker)
            for item in AirSIMWidgetSnapshot.preview().devices {
                PairedAndroidDeviceStore.remember(.init(id:item.id,deviceName:item.name,agentKind:"standalone"))
            }
            XCTAssertTrue(history.saveMessages([message]))
            XCTAssertTrue(history.saveCallHistory([call]))
            try SMSAttempts.save(.init(id:attemptID,date:Date(),agent:marker,line:line),key:key)
            XCTAssertTrue(AirSIMWidgetStore().save(.preview()))
        } else {
            XCTAssertEqual(version,"220")
            XCTAssertNil(defaults.string(forKey:"airsim.local-pairing-client-id.v1"))
            XCTAssertNil(defaults.string(forKey:"airsim.push-device-id"))
        }
        XCTAssertTrue(try VoiceKeyStore.current(marker).verified)
        XCTAssertTrue(try VoiceKeyStore.current(marker).fingerprint == voice.fingerprint)
        XCTAssertTrue(VoWLANCredentialStore.load(agentID:marker)==secret)
        XCTAssertTrue(try KeychainE2EKeyStore.shared.record(agentID:marker)==sms)
        XCTAssertTrue(PairedAndroidDeviceStore.records().contains(where:{$0.id==marker}))
        XCTAssertTrue(PairingClientIdentity.value()==clientID)
        XCTAssertTrue(history.messageSnapshot()==[message] && history.callHistorySnapshot()==[call])
        let pending=try XCTUnwrap(SMSAttempts.pending(key))
        XCTAssertTrue(!pending.confirmed && pending.id==attemptID && pending.line==line && pending.agent==marker)
        let file = try XCTUnwrap(AirSIMWidgetStore().fileURL)
        let raw = try Data(contentsOf:file)
        print("test-snapshot count",AirSIMWidgetStore().load().devices.count,"encrypted",raw.starts(with:Data("ASL1.".utf8)))
        XCTAssertTrue(AirSIMWidgetStore().load().devices.count==2)
        XCTAssertEqual(Set(AirSIMWidgetStore().load().devices.map { $0.id }),Set(["preview-galaxy","preview-redmi"]))
        if version=="220" {
            XCTAssertTrue(raw.starts(with:Data("ASL1.".utf8)))
            XCTAssertTrue(AirSIMWidgetStore().load().messages?.allSatisfy { $0.contentPreview == nil } ?? true)
            let first = UserDefaults.standard.bool(forKey:"fixture.wasRunning")
            XCTAssertEqual(VoiceKeyStore.reserveRing("fixture-ring"),!first)
            defaults.set(true,forKey:"fixture.wasRunning")
            XCTAssertTrue(defaults.synchronize())
        }
        try await Task.sleep(nanoseconds:500_000_000)
    }
}
