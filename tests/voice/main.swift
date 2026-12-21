// Synthetic input only. Compiled with the same production source as the iPhone app.
import Foundation
import CryptoKit

typealias JSON = [String: Any]

func string(_ input: JSON, _ name: String) throws -> String {
    guard let text = input[name] as? String else { throw VoiceError.invalid }
    return text
}

func decode(_ input: JSON, _ name: String) throws -> Data {
    let text = try string(input, name).replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    guard let data = Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4)) else {
        throw VoiceError.invalid
    }
    return data
}

func parse(_ data: Data) throws -> JSON {
    guard let object = try JSONSerialization.jsonObject(with: data) as? JSON else { throw VoiceError.invalid }
    return object
}

func context(_ input: JSON) throws -> VoiceSession.Call {
    guard let uuid = UUID(uuidString: try string(input, "call_uuid")),
          let generation = input["generation"] as? UInt64 else { throw VoiceError.invalid }
    return try .init(id: string(input, "call_id"), uuid: uuid, generation: generation,
                     outgoing: string(input, "direction") == "outgoing")
}

func require(_ ok: Bool) throws {
    if !ok { throw VoiceError.invalid }
}

func reject<T>(_ operation: () throws -> T) throws {
    do { _ = try operation() } catch { return }
    throw VoiceError.invalid
}

func vectors(_ input: JSON) throws {
    let client = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(0..<32))
    let server = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: decode(input, "android_pub"))
    var binding = try VoiceBinding.pair(shared: client.sharedSecretFromKeyAgreement(with: server),
        sessionID: string(input, "session_id"), client: client.publicKey.rawRepresentation,
        server: server.rawRepresentation, deviceID: string(input, "device_id"),
        agentID: string(input, "agent_id"), relay: "https://synthetic.invalid")
    let call = try context(input)
    let random = try SymmetricKey(data: decode(input, "voice_i"))
    try require(binding.fingerprint == string(input, "fingerprint"))
    try reject { try VoiceSession(binding: binding, call: call) }
    binding.verified = true
    let dial = try binding.dialMAC(command: UUID(uuidString: string(input, "command_id"))!,
        number: "+0 (00)-123", account: string(input, "sim_account"), time: 1700000000)
    try require(dial == string(input, "voice_dial"))
    let session = try VoiceSession(binding: binding, call: call, random: random)
    let pcm = try decode(input, "pcm"), up = try decode(input, "up0"), down = try decode(input, "down0")
    let i = try string(input, "voice_i"), a = try string(input, "voice_a"), mac = try string(input, "challenge")
    try reject { try session.seal(pcm) }
    try reject { try session.open(down) }
    try reject { try session.acknowledge(string(input, "ack")) }
    try reject { try session.answer(echo: i, server: a, mac: a) }
    try require(session.answer(echo: i, server: a, mac: mac) == string(input, "answer"))
    try reject { try session.seal(pcm) }
    try reject { try session.acknowledge(mac) }
    try session.acknowledge(string(input, "ack"))
    try reject { try session.checkActive(mac) }
    try reject { try session.seal(Data(count: 319)) }
    try require(session.seal(pcm) == up)
    for index in [0, 4, 12, 13, 348] {
        var changed = down
        changed[index] ^= 1
        try reject { try session.open(changed) }
    }
    for bad in [up, pcm, Data(count: 340), Data(count: 640), down.dropLast(), down + Data([0])] {
        try reject { try session.open(bad) }
    }
    try require(session.open(down) == pcm)
    try session.acknowledge(string(input, "ack"))
    try require(session.seal(pcm) != up)
    try reject { try session.open(down) }
    try require(session.open(decode(input, "down1")) == pcm)
    let other = VoiceSession.Call(id: call.id, uuid: call.uuid, generation: 2, outgoing: true)
    let wrongCall = try VoiceSession(binding: binding, call: other, random: random)
    try reject { try wrongCall.answer(echo: i, server: a, mac: mac) }
    let fresh = try VoiceSession(binding: binding, call: call)
    try reject { try fresh.answer(echo: i, server: a, mac: mac) }
    var wrong = VoiceBinding(deviceID: binding.deviceID, agentID: binding.agentID,
                             relay: binding.relay, root: SymmetricKey(size: .bits256))
    wrong.verified = true
    let wrongKey = try VoiceSession(binding: wrong, call: call, random: random)
    try reject { try wrongKey.answer(echo: i, server: a, mac: mac) }
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<5000 { _ = try session.seal(pcm) }
    let ms = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    print("Swift ASV1 vectors and rejection tests passed. 5000 seals in \(ms) ms")
}

struct Driver {
    var session: VoiceSession?
    var binding: VoiceBinding?

    mutating func process(_ request: JSON) throws -> JSON {
        if request["root"] != nil {
            var key = try VoiceBinding(deviceID: string(request, "device_id"), agentID: string(request, "agent_id"),
                relay: "https://synthetic.invalid", root: SymmetricKey(data: decode(request, "root")))
            key.verified = true
            binding = key
            session = try VoiceSession(binding: key, call: context(request))
            return ["status": "ready"]
        }
        guard let session, let binding else { throw VoiceError.invalid }
        if let dial = request["dial"] as? JSON {
            let time = UInt64(Date().timeIntervalSince1970)
            let mac = try binding.dialMAC(command: UUID(uuidString: string(dial, "command_id"))!,
                number: string(dial, "number"), account: dial["sim_account"] as? String, time: time)
            return ["voice_time": time, "voice_dial": mac]
        }
        if request["seal"] != nil { return ["wire": try session.seal(decode(request, "seal")).voiceEncoded] }
        if request["open"] != nil { return ["pcm": try session.open(decode(request, "open")).voiceEncoded] }
        func envelope(_ action: String) -> CloudCallControlEnvelope {
            .init(action: action, callID: session.call.id, callUUID: session.call.uuid.uuidString.lowercased(),
                  generation: session.call.generation, commandID: UUID().uuidString.lowercased(), traceID: "synthetic")
        }
        switch try string(request, "status") {
        case "hello": return try parse(JSONEncoder().encode(session.hello(envelope("voice_hello"))))
        case "voice_challenge": return try parse(JSONEncoder().encode(session.prove(envelope("answer"), fields: request)))
        case "answer_ok": try session.acknowledge(request["voice_mac"] as? String)
        case "active": try session.checkActive(request["voice_mac"] as? String)
        default: throw VoiceError.invalid
        }
        return ["status": "verified"]
    }
}

if CommandLine.arguments.count == 2 {
    try vectors(parse(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))))
} else {
    var driver = Driver()
    while let line = readLine() {
        let response = (try? driver.process(parse(Data(line.utf8)))) ?? ["status": "voice_error"]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: response) + Data([10]))
    }
}
