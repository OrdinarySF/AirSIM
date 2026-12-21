import CryptoKit
import Foundation

/// Request proofs authenticate routing operations to the existing private volume.
/// The relay has this verifier, so proofs never authorize telephony or message content.
struct RelayProof {
    let verifier: SymmetricKey
    let stamp: String
    let signature: String

    static func roleKey(_ role: String, secret: String) -> Data {
        let base = SymmetricKey(data: SHA256.hash(data: Data(secret.utf8)))
        return Data(HMAC<SHA256>.authenticationCode(for: Data("AirSIM/Role/v1\n\(role)".utf8), using: base))
    }

    static func agentCredential(_ secret: String) -> String {
        "ar1." + CloudBox.encode(roleKey("agent", secret: secret))
    }

    init(secret: String, method: String, path: String, body: Data) throws {
        guard !secret.isEmpty else { throw VoiceError.locked }
        verifier = SymmetricKey(data: Self.roleKey("iphone", secret: secret))
        stamp = "\(Int(Date().timeIntervalSince1970)).\(UUID().uuidString.lowercased())"
        let input = Data("AirSIM/Request/v1\n\(method)\n\(path)\n\(stamp)\n".utf8) + body
        signature = CloudBox.encode(Data(HMAC<SHA256>.authenticationCode(for: input, using: verifier)))
    }

    var authorization: String { "Bearer \(stamp).\(signature)" }

    func verify(_ response: HTTPURLResponse, _ data: Data) throws {
        let mac = try Data(voiceValue: response.value(forHTTPHeaderField: "X-AirSIM-Proof"))
        let input = Data("AirSIM/Response/v1\n\(signature)\n\(response.statusCode)\n".utf8) + data
        guard HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: input, using: verifier) else {
            throw VoiceError.invalid
        }
    }
}

struct PrivateCloud {
    let relay: String
    let secret: String
    let device: String

    init(_ registration: AgentPushRegistration) {
        relay = registration.relayURL
        secret = registration.deviceSecret
        device = registration.deviceID
    }

    init(_ credentials: CloudCallControlCredentials) {
        relay = credentials.relayURL
        secret = credentials.deviceSecret
        device = credentials.deviceID
    }

    func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 8) async throws -> Data {
        guard let url = RelayEndpoint.url(base: relay, path: path), url.path == path,
              url.user == nil, url.password == nil else { throw CloudCommandError.invalidResponse }
        let data = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        let proof = try RelayProof(secret: secret, method: "POST", path: path, body: data)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(proof.authorization, forHTTPHeaderField: "Authorization")
        let (bytes, result) = try await RelayEgressGate.shared.send(request)
        guard let http = result as? HTTPURLResponse, bytes.count <= 1048576,
              (200..<300).contains(http.statusCode) else { throw CloudCommandError.invalidResponse }
        try proof.verify(http, bytes)
        return bytes
    }

    struct Command {
        let id: String
        let route: String
        let box: String?
        init(_ key: VoiceBinding, id: String, value: [String: Any]? = nil) throws {
            let cipher = try key.cloud()
            self.id = id
            route = cipher.alias("route")
            box = try value.map { try cipher.seal("command", id, $0) }
        }

        func open(_ data: Data, key: VoiceBinding) throws -> Data? {
            let cipher = try key.cloud()
            guard cipher.alias("route") == route,
                  let wire = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  wire["command_id"] as? String == id else { throw VoiceError.invalid }
            if ["pending","delivered"].contains(wire["status"] as? String ?? "") { return nil }
            guard let result = wire["result"] as? [String: Any], let sealed = result["box"] as? String else {
                throw VoiceError.invalid
            }
            let value = try cipher.open("receipt", id, sealed, age: 660)
            guard value["command_id"] as? String == id,
                  box == nil || value["request"] as? String == box.map(CloudBox.digest) else { throw VoiceError.invalid }
            // Query-only SMS recovery authenticates the original inner request digest separately.
            return try JSONSerialization.data(withJSONObject: value)
        }
    }

    func enqueue(_ command: Command) async throws {
        guard let box = command.box else { throw VoiceError.invalid }
        let data = try await post("/v2/commands/enqueue",
                                  ["route":command.route, "command_id":command.id, "box":box])
        guard let ack = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              ack["accepted"] as? Bool == true, ack["command_id"] as? String == command.id else {
            throw CloudCommandError.invalidResponse
        }
    }

    @MainActor
    func result<T: Decodable>(_ command: Command, timeout: TimeInterval, key: () throws -> VoiceBinding,
                              as type: T.Type) async throws -> T {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var attempt = 0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard try key().cloud().alias("route") == command.route else { throw VoiceError.pairing }
            let data = try await post("/v2/commands/result", ["route":command.route, "command_id":command.id],
                                      timeout: min(6, timeout))
            try Task.checkCancellation()
            if let opened = try command.open(data, key: key()) {
                return try JSONDecoder().decode(type, from: opened)
            }
            try await Task.sleep(for: .seconds(CloudAgentRouting.resultDelay(attempt: attempt)))
            attempt += 1
        }
        throw CloudCommandError.timeout
    }

    @MainActor
    static func bindings() -> [VoiceBinding] {
        PairedAndroidDeviceStore.records().compactMap { try? VoiceKeyStore.current($0.id) }.filter(\.verified)
    }

    func snapshots(_ data: Data, bindings: [VoiceBinding]) throws -> Data {
        guard let records = try JSONSerialization.jsonObject(with: data) as? [String:Any],
              let snapshots = records["agents"] as? [[String: String]], snapshots.count <= 128 else {
            throw VoiceError.invalid
        }
        var agents = [[String: Any]]()
        for binding in bindings where binding.deviceID == device && binding.relay == relay {
            let channel = try binding.cloud()
            let route = channel.alias("route")
            let matches = snapshots.filter { $0["route"] == route }
            guard matches.count == 1, let sealed = matches.first?["box"],
                  var snapshot = try? channel.open("snapshot", route, sealed, age: 150),
                  snapshot["agent_id"] as? String == binding.agentID else { continue }
            snapshot["cloud_online"] = true
            agents.append(snapshot)
        }
        var result = agents.first ?? ["cloud_online":false]
        result["agents"] = agents
        result["active_agent_id"] = agents.first?["agent_id"]
        result["capabilities"] = ["agent_command_routing":1]
        return try JSONSerialization.data(withJSONObject: result)
    }

    @MainActor
    static func notification(_ payload: [AnyHashable:Any], ringing: Bool,
                             keys: [VoiceBinding]? = nil, remember: Bool = true) throws -> [String:Any] {
        guard let id = payload["id"] as? String, id.utf8.count == 43,
              let box = payload["box"] as? String, box.utf8.count <= 4096 else { throw VoiceError.invalid }
        for key in keys ?? bindings() {
            guard let cipher = try? key.cloud(),
                  var value = try? cipher.open(ringing ? "ring" : "notice", id, box, age: ringing ? 90 : 180),
                  value["agent_id"] as? String == key.agentID,
                  let uuid = value["call_uuid"] as? String, UUID(uuidString: uuid) != nil,
                  let kind = value["event"] as? String else { continue }
            if !ringing {
                guard kind == "call_owner" || kind == "call_state" else { throw VoiceError.invalid }
                if remember && ["active","ended"].contains(value["phase"] as? String ?? "") {
                    // A delayed ring after an authenticated terminal fact is stale.
                    _ = claimRing(cipher.alias("wake",uuid+"/incoming_call/"))
                }
                return value
            }
            guard kind == "incoming_call", value["virtual_call"] == nil else { throw VoiceError.invalid }
            value["media_url"] = mediaURL(key.relay, uuid: uuid)
            return value
        }
        throw VoiceError.pairing
    }

    @MainActor
    static func claimRing(_ id: String) -> Bool {
        VoiceKeyStore.reserveRing(id)
    }

    static func mediaURL(_ relay: String, uuid: String) -> String? {
        guard var parts = URLComponents(string: relay), parts.scheme == "https" else { return nil }
        parts.scheme = "wss"
        parts.path = "/v1/calls/\(uuid)/connect" // Local descriptor only. The socket uses the opaque v2 route.
        return parts.string
    }
}
