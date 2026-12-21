import Foundation
import Network
import CryptoKit

struct SamsungManualPairingAddress: Equatable, Sendable {
    let host: String
    let port: UInt16
    let usesTLS: Bool
    let remoteControlPort: UInt16?
    let remotePCMPort: UInt16?
    init(host: String, port: String, usesTLS: Bool = false,
         controlPort: String? = nil, pcmPort: String? = nil) throws {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (usesTLS ? RemoteDirectHost.isValid(host) : VoWLANEndpoint.permitsDirectIPv4(host)), !portText.isEmpty,
              portText.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(portText), port > 0 else { throw SamsungPairingClientError.invalidAddress }
        self.host = host
        self.port = port
        self.usesTLS = usesTLS
        if usesTLS {
            let route = try RemoteDirectConfiguration.route(agentID: "pairing", host: host,
                controlPort: controlPort ?? "", pcmPort: pcmPort ?? "")
            remoteControlPort = route.controlPort
            remotePCMPort = route.pcmPort
        } else {
            remoteControlPort = nil
            remotePCMPort = nil
        }
    }
    var endpoint: NWEndpoint { .hostPort(host: .init(host), port: .init(rawValue: port)!) }
}

enum SamsungDirectRouteProof {
    static func verify(_ proof: String, secret: Data, sessionID: String, clientKey: String,
                       agentID: String, controlPort: UInt16, pcmPort: UInt16) -> Bool {
        guard secret.count >= 32, let mac = Data(base64URL: proof) else { return false }
        let canonical = "AIRSIM-DIRECT1\n\(sessionID)\n\(clientKey)\n\(agentID)\n\(controlPort)\n\(pcmPort)"
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data(canonical.utf8),
                                                     using: SymmetricKey(data: secret))
    }
}

struct SamsungPairingService: Identifiable {
    let endpoint: NWEndpoint
    let sessionID: String
    let serverPublicKey: Data
    let expiresAt: Date
    var proof: Data = Data()
    var supportsE2ESMS = false
    var supportsPairingClientID = false

    var id: String { sessionID }
    var displayName: String {
        if case let .service(name, _, _, _) = endpoint { return name }
        return "Android Phone Bridge"
    }
}

protocol SamsungPairingBrowsing: AnyObject {
    var stateUpdateHandler: (@Sendable (NWBrowser.State) -> Void)? { get set }
    var browseResultsChangedHandler: (@Sendable (Set<NWBrowser.Result>, Set<NWBrowser.Result.Change>) -> Void)? { get set }
    func start(queue: DispatchQueue)
    func cancel()
}

extension NWBrowser: SamsungPairingBrowsing {}

@MainActor
final class SamsungPairingBrowser: ObservableObject {
    @Published private(set) var services: [SamsungPairingService] = []
    @Published private(set) var stateText = "正在扫描 VoWLAN 局域网…"

    private let queue = DispatchQueue(label: "com.airsim.samsung-pair.browser")
    private var browser: SamsungPairingBrowsing?
    private let makeBrowser: (NWParameters) -> SamsungPairingBrowsing
    private var scanID: UUID?

    init(makeBrowser: @escaping (NWParameters) -> SamsungPairingBrowsing = {
        NWBrowser(for: .bonjourWithTXTRecord(type: "_airsim-pair._tcp", domain: nil), using: $0)
    }) {
        self.makeBrowser = makeBrowser
    }

    func start() {
        guard browser == nil else { return }
        let scanID = UUID()
        self.scanID = scanID
        services = []
        stateText = "正在扫描 VoWLAN 局域网…"
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let active = makeBrowser(parameters)
        active.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.scanID == scanID else { return }
                switch state {
                case .ready: self.stateText = "正在等待安卓配对广播…"
                case .waiting: self.stateText = "请确认 iPhone 与安卓处于同一 Wi-Fi 或安卓热点"
                case .failed(let error):
                    self.stop()
                    self.stateText = "局域网扫描失败：\(error.localizedDescription)。请检查本地网络权限后重新扫描。"
                case .cancelled: self.stop()
                default: break
                }
            }
        }
        active.browseResultsChangedHandler = { [weak self] results, _ in
            let parsed = results.compactMap(Self.parse)
                .filter { $0.expiresAt > Date() }
                .sorted { $0.expiresAt < $1.expiresAt }
            Task { @MainActor in
                guard let self, self.scanID == scanID else { return }
                self.services = parsed
                self.stateText = parsed.isEmpty
                    ? "正在等待安卓配对广播…"
                    : "已发现 \(parsed.count) 台待配对设备"
            }
        }
        browser = active
        active.start(queue: queue)
    }

    func stop() {
        // Invalidate before cancel: Network.framework can deliver callbacks after cancellation.
        scanID = nil
        browser?.cancel()
        browser = nil
        services = []
        stateText = "扫描已停止"
    }

    func restart() {
        stop()
        start()
    }

    private nonisolated static func parse(_ result: NWBrowser.Result) -> SamsungPairingService? {
        guard case let .bonjour(record) = result.metadata else { return nil }
        return service(endpoint: result.endpoint, record: record)
    }

    nonisolated static func service(endpoint: NWEndpoint, record: NWTXTRecord) -> SamsungPairingService? {
        guard record["v"] == "2",
              let proofText = record["proof"], let proof = Data(base64URL: proofText), proof.count == 32,
              let sessionID = record["session"],
              let keyText = record["key"],
              let serverPublicKey = Data(base64URL: keyText),
              serverPublicKey.count == 32,
              let expiresText = record["expires"],
              let expiresMillis = Int64(expiresText) else { return nil }
        return SamsungPairingService(
            endpoint: endpoint,
            sessionID: sessionID,
            serverPublicKey: serverPublicKey,
            expiresAt: Date(timeIntervalSince1970: Double(expiresMillis) / 1_000),
            proof: proof, supportsE2ESMS: true, supportsPairingClientID: true
        )
    }
}

@MainActor
final class SamsungPairingRegistrationGate {
    private var activeAgentWrites = 0
    private var pairing = false

    func beginAgentWrite() -> Bool {
        guard !pairing else { return false }
        activeAgentWrites += 1
        return true
    }

    func endAgentWrite() { activeAgentWrites -= 1 }

    func withPairing<T>(_ operation: () async throws -> T) async throws -> T {
        guard !pairing else { throw SamsungPairingClientError.pairingBusy }
        pairing = true
        defer { pairing = false }
        // Wait only for local Agent writes, never for an unrelated Relay request.
        while activeAgentWrites > 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        try Task.checkCancellation()
        return try await operation()
    }
}

enum SamsungPairingRegistrationPolicy {
    static func registration(
        localOnly: Bool,
        vowlanSecret: String,
        notificationForwarding: NotificationForwardingConfig? = nil,
        cloudRegistration: () -> AgentPushRegistration?
    ) throws -> AgentPushRegistration {
        if localOnly {
            return .local(
                vowlanSecret: vowlanSecret,
                notificationForwarding: notificationForwarding
            )
        }
        guard var registration = cloudRegistration(), !registration.localMode else {
            throw SamsungPairingClientError.registrationUnavailable
        }
        registration.vowlanSecret = vowlanSecret
        return registration
    }
}

/// Installation-scoped, unrelated to push identity. Only sent inside a sealed
/// claim when Android can consume the field before forwarding the registration.
enum PairingClientIdentity {
    static func value(defaults: UserDefaults = .standard) -> String {
        let key = "airsim.local-pairing-client-id.v1"
        guard defaults.local.available else { return "" }
        if let stored = defaults.local.string(forKey: key) { return UUID(uuidString: stored) == nil ? "" : stored }
        let id = UUID().uuidString.lowercased()
        guard defaults.local.set(id, forKey: key) else { return "" }
        return id
    }
}

enum SamsungPairingClient {
    typealias Transport = @Sendable (NWEndpoint, Data, String, String, TimeInterval) async throws -> Data
    static let networkTransport: Transport = { endpoint, body, method, path, timeout in
        try await exchange(endpoint: endpoint, body: body, method: method, path: path, timeout: timeout)
    }
    static let tlsNetworkTransport: Transport = { endpoint, body, method, path, timeout in
        guard case let .hostPort(host, port) = endpoint,
              RemoteDirectHost.isValid("\(host)"),
              let url = URL(string: "https://\(host):\(port.rawValue)\(path)") else {
            throw SamsungPairingClientError.invalidAddress
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Network.framework performs system trust/hostname validation. This
        // transport neither follows redirects nor retries a TLS failure in HTTP.
        let response = try await WiredHTTPTransport().send(request)
        guard response.body.count <= 65_536 else { throw SamsungPairingClientError.responseTooLarge }
        switch response.statusCode {
        case 200: return response.body
        case 403: throw SamsungPairingClientError.networkNotAllowed
        case 409: throw SamsungPairingClientError.callInProgress
        case 410: throw SamsungPairingClientError.expired
        case 404 where path == "/pair/v2/info": throw SamsungPairingClientError.manualUnsupported
        default: throw SamsungPairingClientError.rejected
        }
    }
    private struct SessionInfo: Decodable {
        let product: String
        let version: Int
        let sessionID: String
        let serverPublicKey: String
        let expiresAt: Double
        let serverProof: String
        enum CodingKeys: String, CodingKey {
            case product, version
            case sessionID = "session_id", serverPublicKey = "server_public_key", expiresAt = "expires_at"
            case serverProof = "server_proof"
        }
    }

    /// The claim's plaintext: the registration exactly as encoded elsewhere, plus `e2e_key`. The key
    /// never becomes part of the registration, which is also sent unsealed after pairing.
    private struct SealedRegistration: Encodable {
        let registration: AgentPushRegistration
        let e2eKey: SymmetricKey?
        let pairingClientID: String
        let direct: Bool
        enum CodingKeys: String, CodingKey {
            case e2eKey = "e2e_key"
            case pairingClientID = "pairing_client_id"
            case direct = "want_direct_route"
        }

        func encode(to encoder: Encoder) throws {
            var personal = registration
            personal.notificationForwarding = nil
            try personal.encode(to: encoder)
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(pairingClientID, forKey: .pairingClientID)
            try values.encode(direct, forKey: .direct)
            try values.encodeIfPresent(e2eKey.map { key in E2ESMS.base64URL(key.withUnsafeBytes { Data($0) }) },
                                       forKey: .e2eKey)
        }
    }
    private struct Claim: Encodable {
        let version = 2
        let sessionID: String
        let clientPublicKey: String
        let sealedRegistration: String

        enum CodingKeys: String, CodingKey {
            case version
            case sessionID = "session_id"
            case clientPublicKey = "client_public_key"
            case sealedRegistration = "sealed_registration"
        }
    }

    fileprivate struct Response: Decodable {
        let configured: Bool
        let serverTime: Double
        let deviceName: String?
        let agentID: String?
        let controlPort: UInt16?
        let pcmPort: UInt16?
        let routeProof: String?
        let registrationProof: String?
        let voiceVersion: Int?
        var voiceBinding: VoiceBinding?
        enum CodingKeys: String, CodingKey {
            case configured
            case serverTime = "server_time"
            case deviceName = "device_name"
            case agentID = "agent_id"
            case controlPort = "control_port", pcmPort = "pcm_port", routeProof = "route_proof"
            case registrationProof = "registration_proof"
            case voiceVersion = "voice_version"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            serverTime = try fields.decode(Double.self, forKey: .serverTime)
            configured = try fields.decode(Bool.self, forKey: .configured)
            agentID = try fields.decodeIfPresent(String.self, forKey: .agentID)
            voiceVersion = try? fields.decode(Int.self, forKey: .voiceVersion)
            registrationProof = try fields.decodeIfPresent(String.self, forKey: .registrationProof)
            // Optional presentation and gateway data cannot invalidate an independent receipt.
            deviceName = try? fields.decode(String.self, forKey: .deviceName)
            controlPort = try? fields.decode(UInt16.self, forKey: .controlPort)
            pcmPort = try? fields.decode(UInt16.self, forKey: .pcmPort)
            routeProof = try? fields.decode(String.self, forKey: .routeProof)
        }
    }

    struct PairedDeviceResult {
        let agentID: String
        let deviceNameHint: String?
        let registrationConfirmed: Bool
        let voiceBinding: VoiceBinding?
        let e2eKey: SymmetricKey?
        let route: VoWLANManualRoute?
        let clockOffset: TimeInterval

        fileprivate init(response: Response, e2eKey: SymmetricKey?,
                         route: VoWLANManualRoute? = nil, clockOffset: TimeInterval = 0) throws {
            guard let agentID = response.agentID, !agentID.isEmpty else {
                throw SamsungPairingClientError.directGatewayUnavailable
            }
            self.agentID = agentID
            // claim() has already checked the proof against the exact encrypted registration.
            registrationConfirmed = response.registrationProof != nil
            voiceBinding = response.voiceBinding
            self.e2eKey = e2eKey
            self.route = route
            self.clockOffset = clockOffset
            // Presentation hint only. Never use it as identity, a route, or a verified alias.
            deviceNameHint = response.deviceName.map {
                String($0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(64))
            }
        }
    }

    static func pairDevice(service: SamsungPairingService, code: String, registration: AgentPushRegistration,
                           offerE2E: Bool = false, transport: Transport = networkTransport) async throws -> PairedDeviceResult {
        let e2eKey = offerE2E && service.supportsE2ESMS ? E2ESMS.newKey() : nil
        let (response, _) = try await claim(service: service, code: code, registration: registration,
                                            e2eKey: e2eKey, direct: false, transport: transport)
        return try PairedDeviceResult(response: response, e2eKey: e2eKey,
            clockOffset: response.serverTime / 1_000 - Date().timeIntervalSince1970)
    }

    static func pairManually(address: SamsungManualPairingAddress, code: String,
                             registration: AgentPushRegistration, offerE2E: Bool = false,
                             transport: Transport? = nil) async throws -> PairedDeviceResult {
        let transport = transport ?? (address.usesTLS ? tlsNetworkTransport : networkTransport)
        let data = try await transport(address.endpoint, Data(), "GET", "/pair/v2/info", 8)
        let info: SessionInfo
        do { info = try JSONDecoder().decode(SessionInfo.self, from: data) }
        catch { throw SamsungPairingClientError.manualUnsupported }
        guard info.product == "airsim-pair", info.version == 2, !info.sessionID.isEmpty,
              let proof = Data(base64URL: info.serverProof), proof.count == 32,
              info.sessionID.count <= 128, let publicKey = Data(base64URL: info.serverPublicKey), publicKey.count == 32,
              info.expiresAt.isFinite else { throw SamsungPairingClientError.manualUnsupported }
        let service = SamsungPairingService(endpoint: address.endpoint, sessionID: info.sessionID,
            serverPublicKey: publicKey, expiresAt: Date(timeIntervalSince1970: info.expiresAt / 1_000),
            proof: proof, supportsE2ESMS: true, supportsPairingClientID: true)
        let e2eKey = offerE2E && service.supportsE2ESMS ? E2ESMS.newKey() : nil
        let (response, clientKey) = try await claim(service: service, code: code, registration: registration,
                                                    e2eKey: e2eKey, direct: true, transport: transport)
        let clockOffset = response.serverTime / 1_000 - Date().timeIntervalSince1970
        // A signed registration can succeed while PCM is starting. Never install
        // unverified ports, including a user-supplied external TLS mapping.
        func withoutRoute() throws -> PairedDeviceResult {
            guard response.registrationProof != nil else { throw SamsungPairingClientError.directGatewayUnavailable }
            return try PairedDeviceResult(response: response, e2eKey: e2eKey, clockOffset: clockOffset)
        }
        guard let agentID = response.agentID, !agentID.isEmpty,
              let controlPort = response.controlPort, let pcmPort = response.pcmPort,
              let proof = response.routeProof, let encodedSecret = registration.vowlanSecret,
              let secret = Data(base64URL: encodedSecret),
              SamsungDirectRouteProof.verify(proof, secret: secret, sessionID: service.sessionID,
                clientKey: clientKey, agentID: agentID, controlPort: controlPort, pcmPort: pcmPort) else {
            return try withoutRoute()
        }
        // Verify the Android's signed *internal* ports above, then use the
        // explicit external port mapping supplied by the gateway owner. Never
        // persist Android's private ports as public endpoints by accident.
        let route = VoWLANManualRoute(agentID: agentID, host: address.host,
            controlPort: address.remoteControlPort ?? controlPort,
            pcmPort: address.remotePCMPort ?? pcmPort, tls: address.usesTLS ? true : nil)
        guard route.endpoint != nil else { return try withoutRoute() }
        return try PairedDeviceResult(response: response, e2eKey: e2eKey, route: route, clockOffset: clockOffset)
    }

    private static func claim(service: SamsungPairingService, code: String,
                              registration: AgentPushRegistration, e2eKey: SymmetricKey?, direct: Bool,
                              transport: Transport = networkTransport) async throws -> (Response, String) {
        guard PersonalPairing.valid(code) else { throw SamsungPairingClientError.invalidCode }
        guard service.expiresAt > Date() else { throw SamsungPairingClientError.expired }
        guard let expires = Int64(exactly: (service.expiresAt.timeIntervalSince1970 * 1000).rounded()),
              PersonalPairing.verify(service.proof, code: code, session: service.sessionID,
                                    server: service.serverPublicKey, expires: expires) else {
            throw SamsungPairingClientError.rejected
        }
        let client = PairingClientIdentity.value()
        guard !client.isEmpty else { throw SamsungPairingClientError.registrationUnavailable }
        let registrationData = try JSONEncoder().encode(SealedRegistration(
            registration: registration, e2eKey: e2eKey, pairingClientID: client, direct: direct))
        let (sealed, receiptKey) = try PersonalPairing.seal(registrationData, code: code,
            session: service.sessionID, server: service.serverPublicKey)
        let body = try JSONEncoder().encode(Claim(sessionID: service.sessionID,
            clientPublicKey: sealed.clientPublicKey.base64URL, sealedRegistration: sealed.combined.base64URL))
        let wire = try await transport(service.endpoint, body, "POST", "/pair/v2/claim", 25)
        guard let envelope = try? JSONDecoder().decode([String: String].self, from: wire),
              let encoded = envelope["sealed_receipt"], let data = Data(base64URL: encoded),
              let box = try? AES.GCM.SealedBox(combined: data),
              let clear = try? AES.GCM.open(box, using: receiptKey, authenticating: Data(service.sessionID.utf8)),
              let status = (try? JSONSerialization.jsonObject(with: clear) as? [String: Any])?["status"] as? Int
        else { throw SamsungPairingClientError.rejected }
        if status == 409 { throw SamsungPairingClientError.callInProgress }
        var response = try JSONDecoder().decode(Response.self, from: clear)
        guard status == 200, response.configured, response.registrationProof != nil else {
            throw SamsungPairingClientError.rejected
        }
        if let proof = response.registrationProof {
            guard let agentID = response.agentID, let encodedSecret = registration.vowlanSecret,
                  let secret = Data(base64URL: encodedSecret),
                  E2EPairingAcknowledgement.verify(proof, secret: secret, sessionID: service.sessionID,
                    clientKey: sealed.clientPublicKey.base64URL, agentID: agentID, registration: registrationData) else {
                throw SamsungPairingClientError.rejected
            }
            if !registration.localMode, response.voiceVersion == 1 {
                response.voiceBinding = VoiceBinding.pair(shared: sealed.shared, sessionID: service.sessionID,
                    client: sealed.clientPublicKey, server: service.serverPublicKey,
                    deviceID: registration.deviceID, agentID: agentID, relay: registration.relayURL)
            }
        }
        return (response, sealed.clientPublicKey.base64URL)
    }

    private static func exchange(endpoint: NWEndpoint, body: Data, method: String = "POST",
                                  path: String = "/pair/v2/claim", timeout: TimeInterval = 25) async throws -> Data {
        let cancellation = PairingExchangeCancellation()
        return try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: .tcp)
            let state = PairingExchangeState(connection: connection, continuation: continuation)
            guard cancellation.install(state) else { return }
            connection.stateUpdateHandler = { newState in
                switch newState {
                case .ready: state.send(body: body, method: method, path: path)
                case .failed(let error): state.finish(.failure(error))
                case .cancelled: state.finish(.failure(SamsungPairingClientError.connectionClosed))
                default: break
                }
            }
            connection.start(queue: DispatchQueue(label: "com.airsim.samsung-pair.claim"))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak state] in
                state?.finish(.failure(SamsungPairingClientError.timedOut))
            }
          }
        } onCancel: { cancellation.cancel() }
    }
}

private final class PairingExchangeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var state: PairingExchangeState?
    private var cancelled = false
    func install(_ state: PairingExchangeState) -> Bool {
        lock.lock()
        let wasCancelled = cancelled
        if !wasCancelled { self.state = state }
        lock.unlock()
        if wasCancelled { state.finish(.failure(CancellationError())) }
        return !wasCancelled
    }
    func cancel() {
        lock.lock()
        cancelled = true
        let active = state
        lock.unlock()
        active?.finish(.failure(CancellationError()))
    }
}

@MainActor
enum SamsungPairingCompletionCoordinator {
    static func complete(
        performPairing: () async throws -> String,
        refreshVoWLAN: () async -> Void
    ) async rethrows -> String {
        let message = try await performPairing()
        await refreshVoWLAN()
        return message
    }
}

private final class PairingExchangeState: @unchecked Sendable {
    private let connection: NWConnection
    private let continuation: CheckedContinuation<Data, Error>
    private var received = Data()
    private var finished = false
    private let lock = NSLock()
    private var metadata = false

    init(connection: NWConnection, continuation: CheckedContinuation<Data, Error>) {
        self.connection = connection
        self.continuation = continuation
    }

    func send(body: Data, method: String, path: String) {
        metadata = method == "GET" && path == "/pair/v2/info"
        var request = Data("\(method) \(path) HTTP/1.1\r\nHost: airsim-pair.local\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        request.append(body)
        connection.send(content: request, completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(.failure(error)); return }
            self?.receive()
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if let content { self.received.append(content) }
            if let error { self.finish(.failure(error)); return }
            if self.received.count > 65_536 { self.finish(.failure(SamsungPairingClientError.responseTooLarge)); return }
            if isComplete { self.finish(self.parseResponse()); return }
            self.receive()
        }
    }

    private func parseResponse() -> Result<Data, Error> {
        Result { try SamsungPairingHTTPResponse.decode(received, metadata: metadata) }
    }

    func finish(_ result: Result<Data, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(with: result)
    }
}

enum SamsungPairingHTTPResponse {
    static func decode(_ received: Data, metadata: Bool) throws -> Data {
        guard received.count <= 65_536,
              let range = received.range(of: Data("\r\n\r\n".utf8)), range.lowerBound <= 8_192,
              let header = String(data: received[..<range.lowerBound], encoding: .utf8) else {
            throw SamsungPairingClientError.rejected
        }
        let lines = header.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ")
        guard status.count >= 2, status[0] == "HTTP/1.1" || status[0] == "HTTP/1.0" else {
            throw SamsungPairingClientError.rejected
        }
        guard status[1] == "200" else {
            if status[1] == "403" { throw SamsungPairingClientError.networkNotAllowed }
            if status[1] == "409" { throw SamsungPairingClientError.callInProgress }
            if status[1] == "410" { throw SamsungPairingClientError.expired }
            if status[1] == "404", metadata { throw SamsungPairingClientError.manualUnsupported }
            throw SamsungPairingClientError.rejected
        }
        let lengths = lines.dropFirst().filter { $0.lowercased().hasPrefix("content-length:") }
        let body = Data(received[range.upperBound...])
        guard lengths.count == 1,
              let length = Int(lengths[0].dropFirst(15).trimmingCharacters(in: .whitespaces)),
              length == body.count,
              !lines.dropFirst().contains(where: { $0.lowercased().hasPrefix("transfer-encoding:") }) else {
            throw SamsungPairingClientError.rejected
        }
        return body
    }
}

enum SamsungPairingClientError: LocalizedError, Equatable {
    case invalidCode, expired, rejected, responseTooLarge, connectionClosed, registrationUnavailable, pairingBusy, callInProgress, invalidAddress
    case manualUnsupported, directGatewayUnavailable, timedOut, networkNotAllowed
    var errorDescription: String? {
        switch self {
        case .invalidCode: return "请更新两端并输入安卓屏幕上的 26 位配对码"
        case .expired: return "三星配对窗口已过期，请重新开始"
        case .rejected: return "无法验证安卓端。请更新两端并核对本次配对码"
        case .networkNotAllowed: return "安卓拒绝当前网络来源，尚未校验验证码。请更新安卓 App，并确认两端处于同一 Wi-Fi／热点或允许互访的 Tailscale 网络。"
        case .responseTooLarge: return "三星返回的数据异常"
        case .connectionClosed: return "与三星的局域网连接已断开"
        case .registrationUnavailable: return "Relay／推送配置未就绪。请先在设置完成云端配置；若只需本地连接，请打开‘本地模式配对’。"
        case .callInProgress: return "安卓手机正在通话，请在挂断后重新配对。"
        case .pairingBusy: return "另一个配对正在进行，请稍后重试"
        case .invalidAddress: return "请按所选方式填写私网 IPv4 或 HTTPS 域名，以及 1–65535 的端口；域名不含协议、路径或 IP 地址。"
        case .manualUnsupported: return "该地址未返回 AirSIM 配对信息。请更新安卓 App，并填写当前一次性配对端口，而非 ADB、Relay 或通话端口。"
        case .directGatewayUnavailable: return "配对已写入，但直连通话网关未就绪或认证失败。请检查安卓默认电话角色及 PCM 桥，再开启新的配对窗口重试。"
        case .timedOut: return "连接超时。请检查 IP、当前配对端口、局域网隔离或 Tailscale 两端连接及访问规则。"
        }
    }
}

private extension Data {
    init?(base64URL: String) {
        var value = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        self.init(base64Encoded: value)
    }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
