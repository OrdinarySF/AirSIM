import CryptoKit
import Foundation

// Desktop test substitutes no transport and never accesses an actual keychain.
struct AgentPushRegistration { let relayURL = "https://relay.invalid", deviceSecret = "synthetic-secret", deviceID = "fixture-device" }
typealias Registration = AgentPushRegistration
struct CloudCallControlCredentials { let relayURL: String, deviceSecret: String, deviceID: String }
enum CloudCommandError: Error { case invalidResponse, timeout }
enum RelayEndpoint { static func url(base:String,path:String) -> URL? { nil } }
enum CloudAgentRouting { static func resultDelay(attempt:Int) -> TimeInterval { 0 } }
enum PairedAndroidDeviceStore { static func records() -> [(id: String,unused:Int)] { [] } }
enum VoiceKeyStore {
    static func reserveRing(_ id: String) -> Bool { fatalError("unexpected disk access") }
    static func current(_ id: String) throws -> VoiceBinding { throw VoiceError.locked } }
struct Inbox: E2EKeyStoring {
    var locked = false
    func record(agentID: String) throws -> E2EKeyRecord? {
        if locked { throw E2EKeyStoreError.locked }
        return E2EKeyRecord(key:Data(repeating:5,count:32),deviceID:"fixture-device")
    }
    func save(_ record: E2EKeyRecord, agentID: String) throws {}
    func remove(agentID: String) {}
    func removeAll() {}
    func canStore() -> Bool { false }
}

let input = try JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as! [String:Any]
let id = input["id"] as? String ?? ""
var key = VoiceBinding(deviceID:"fixture-device",agentID:"fixture-agent",relay:"https://relay.invalid",
                       root:SymmetricKey(data:Data(repeating:0,count:32)))
key.verified = true
let channel = try key.cloud()
let endpoint = PrivateCloud(Registration())
var result = [String:Any]()
switch CommandLine.arguments[1] {
case "command":
    let cmd = try PrivateCloud.Command(key,id:id,value:input["value"] as? [String:Any])
    result = ["route":cmd.route,"command_id":id,"box":cmd.box!]
case "receipt":
    let cmd = try PrivateCloud.Command(key,id:id)
    let received = try cmd.open(JSONSerialization.data(withJSONObject:input["value"]!),key:key)!
    result = try JSONSerialization.jsonObject(with:received) as! [String:Any]
    precondition(result["request"] as? String == CloudBox.digest(input["box"] as! String))
case "control":
    result = ["box":try channel.seal("control",id,input["value"] as! [String:Any])]
case "signal":
    result = try channel.open("signal",id,input["box"] as! String,age:30)
case "snapshot":
    result = try JSONSerialization.jsonObject(with:endpoint.snapshots(JSONSerialization.data(withJSONObject:input),
                                                                      bindings:[key])) as! [String:Any]
case "credential": result = ["credential":RelayProof.agentCredential("synthetic-secret")]
case "proof":
    result = ["value":try RelayProof(secret:"synthetic-secret",method:input["method"] as! String,
                         path: input["path"] as! String,body:Data((input["body"] as! String).utf8)).authorization]
case "ring","notice":
    result = try MainActor.assumeIsolated { try PrivateCloud.notification(input,ringing:CommandLine.arguments[1]=="ring",keys:[key],remember:false) }
case "inbox":
    precondition(CloudInbox.open(input,agents:["fixture-agent"],store:Inbox(locked:true)) == nil)
    precondition(CloudInbox.open(input,agents:["other-agent"],store:Inbox()) == nil)
    var bad = input; bad["ct"] = "altered"
    precondition(CloudInbox.open(bad,agents:["fixture-agent"],store:Inbox()) == nil)
    let info = CloudInbox.open(input,agents:["fixture-agent"],store:Inbox())!
    result = info as! [String:Any]
case "negative":
    let value = try channel.seal("ring",id,["event":"incoming_call"])
    let wrong = try CloudBox(root:SymmetricKey(size:.bits256),device:"fixture-device",agent:"fixture-agent")
    precondition((try? wrong.open("ring",id,value,age:30)) == nil)
    precondition((try? channel.open("notice",id,value,age:30)) == nil)
    precondition((try? channel.open("ring","other",value,age:30)) == nil)
    precondition((try? channel.open("ring",id,value,age:30,now:Int64(Date().timeIntervalSince1970)+100)) == nil)
    let wire = ["id":id,"box":value]
    MainActor.assumeIsolated { precondition((try? PrivateCloud.notification(wire,ringing:true,keys:[])) == nil) }
    let cmd = try PrivateCloud.Command(key,id:id,value:["type":"dtmf"])
    let forged = try channel.seal("receipt",id,["command_id":id,"request":"forged"])
    let raw = try JSONSerialization.data(withJSONObject:["command_id":id,"result":["box":forged]] as [String:Any])
    precondition((try? cmd.open(raw,key:key)) == nil)
default: fatalError()
}
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:result))
