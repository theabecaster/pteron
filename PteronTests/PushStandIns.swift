import CryptoKit
import Foundation
import RexKit
@testable import Pteron

/// The push gateway, as far as the phone's routes go: it keeps devices and secrets as the real
/// one does (Gateway/README.md), counts every request it gets and every row it writes, and can
/// be made to lose an answer, refuse, or be down.
@MainActor
final class GatewayStandIn {
    struct Device {
        var ownerKey: String
        var token: String
        var environment: String
        /// Apple said the token is dead.
        var dead = false
        /// Push secrets by their id.
        var secrets: [String: String] = [:]
        /// The `presence` flag of each secret, by its id: the phone's own computer or not.
        var presence: [String: Bool] = [:]
    }

    /// What to do with the next request in place of answering it.
    enum Turn {
        /// Answer as usual.
        case answer
        /// Do what was asked, and lose the answer on its way back.
        case loseAnswer
        /// Refuse with this status, with `Retry-After` and the gateway's word for why when
        /// given. Nothing is done.
        case refuse(Int, retryAfter: Int? = nil, error: String? = nil)
    }

    struct Seen: Equatable {
        var method: String
        var path: String
        var bearer: String?
        var body: [String: String]
        /// The request's `presence`, when it carried one as a JSON boolean.
        var presence: Bool?
        var at: Date

        var line: String { "\(method) \(path)" }
    }

    static let address = "https://push.example"
    static let unauthorized = #"{"error":"unauthorized","message":"Unknown device or key."}"#

    var devices: [String: Device] = [:]
    var seen: [Seen] = []
    /// Rows written: a device made, a token changed, a secret stored, replaced or deleted.
    var writes = 0
    /// Devices made.
    var made = 0
    var turns: [Turn] = []
    /// Every request is refused with 503.
    var down = false
    /// The gateway reads a secret's `presence` flag. Off: one from before the flag, which
    /// ignores the field.
    var knowsPresence = true
    var now: () -> Date = { Date() }
    /// A request this says yes to is on its way until `release`: the gateway has not seen it,
    /// and requests sent after it get there first.
    var hold: ((URLRequest) -> Bool)?
    private var held: [CheckedContinuation<Void, Never>] = []

    var lines: [String] { seen.map(\.line) }

    /// Requests that are on their way.
    var holding: Int { held.count }

    /// Every held request reaches the gateway now, and nothing more is held.
    func release() {
        hold = nil
        let all = held
        held = []
        for request in all { request.resume() }
    }

    private func travel(_ request: URLRequest) async {
        guard hold?(request) == true else { return }
        await withCheckedContinuation { held.append($0) }
    }

    func gateway() -> PushGateway {
        PushGateway(address: Self.address) { [self] request in
            await self.travel(request)
            let (status, body, headers, lost) = await MainActor.run { self.take(request) }
            if lost { throw URLError(.networkConnectionLost) }
            let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (Data(body.utf8), http)
        }!
    }

    /// The device id that belongs to an owner key, worked out here a second time.
    static func deviceID(for ownerKey: String) -> String {
        let hash = Data(SHA256.hash(data: Data(("rexduo-device-v1\n" + ownerKey).utf8))).base64EncodedString()
        return String(hash.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").prefix(22))
    }

    private func take(_ request: URLRequest) -> (Int, String, [String: String], Bool) {
        let method = request.httpMethod ?? ""
        let path = request.url?.path ?? ""
        let bearer = request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
        let json = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        let body = json.compactMapValues { $0 as? String }
        // Only a JSON boolean is a flag, as at the gateway.
        let presence = (json["presence"] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil }
        seen.append(Seen(method: method, path: path, bearer: bearer, body: body, presence: presence, at: now()))
        if down { return (503, "{}", [:], false) }
        var lost = false
        if !turns.isEmpty {
            switch turns.removeFirst() {
            case .answer: break
            case .loseAnswer: lost = true
            case .refuse(let status, let retryAfter, let error):
                let body = error.map { #"{"error":"\#($0)"}"# } ?? (status == 401 ? Self.unauthorized : "{}")
                return (status, body, retryAfter.map { ["Retry-After": String($0)] } ?? [:], false)
            }
        }
        let (status, text) = answer(method, path.split(separator: "/").map(String.init), bearer ?? "", body, presence)
        return (status, text, [:], lost)
    }

    private func answer(_ method: String, _ parts: [String], _ key: String, _ body: [String: String], _ presence: Bool?) -> (Int, String) {
        guard parts.count >= 3, parts[0] == "v1", parts[1] == "devices" else { return (404, "{}") }
        let id = parts[2]
        if parts.count == 3, method == "PUT" {
            guard let token = body["apns_token"], let environment = body["environment"] else { return (400, "{}") }
            if id.count == 22, id != Self.deviceID(for: key) { return (400, #"{"error":"invalid_request"}"#) }
            guard var device = devices[id] else {
                // Only an id the phone chose makes a device.
                guard id.count == 22, key.count == 43 else { return (401, Self.unauthorized) }
                devices[id] = Device(ownerKey: key, token: token, environment: environment)
                writes += 1
                made += 1
                return (201, #"{"device_id":"\#(id)"}"#)
            }
            guard device.ownerKey == key else { return (401, Self.unauthorized) }
            if device.token == token, device.environment == environment, !device.dead { return (200, "{}") }
            device.token = token
            device.environment = environment
            device.dead = false
            devices[id] = device
            writes += 1
            return (200, "{}")
        }
        guard parts.count == 5, parts[3] == "secrets", var device = devices[id], device.ownerKey == key else {
            return (401, Self.unauthorized)
        }
        let secretID = parts[4]
        switch method {
        case "PUT":
            guard let secret = body["push_secret"], secret.count == 43, secretID.count == 16, body["label"]?.isEmpty == false else {
                return (400, #"{"error":"invalid_request"}"#)
            }
            // The same secret with the flag as stored, or with no flag, which keeps the stored one.
            if device.secrets[secretID] == secret {
                guard knowsPresence, let presence, presence != (device.presence[secretID] ?? false) else {
                    return (200, #"{"secret_id":"\#(secretID)"}"#)
                }
                device.presence[secretID] = presence
                devices[id] = device
                writes += 1
                return (200, #"{"secret_id":"\#(secretID)"}"#)
            }
            let elsewhere = devices.contains { other, d in d.secrets.contains { $0.value == secret && !(other == id && $0.key == secretID) } }
            if elsewhere { return (409, #"{"error":"conflict"}"#) }
            let replaced = device.secrets[secretID] != nil
            device.secrets[secretID] = secret
            if knowsPresence, let presence { device.presence[secretID] = presence }
            devices[id] = device
            writes += 1
            return (replaced ? 200 : 201, #"{"secret_id":"\#(secretID)"}"#)
        case "DELETE":
            if device.secrets.removeValue(forKey: secretID) != nil { writes += 1 }
            device.presence[secretID] = nil
            devices[id] = device
            return (204, "")
        default:
            return (405, "{}")
        }
    }
}

/// Beacon on each computer, as the app reaches it through Rex: it proves its key,
/// takes a secret, pauses and resumes, and records every action it was asked for.
@MainActor
final class HelperStandIn: HelperChannel {
    @MainActor
    final class Computer {
        var name: String
        /// It was added with SSH, and what each registration told its helper to call it.
        var isOverSSH = false
        /// For one that is in the app more than once: who its helper holds the phone for, and those that
        /// may take it over as Beacon's own user does. Nil: it isn't asked.
        var holder: UUID?
        var takesOver: Set<UUID>?
        /// Those that come the same way: one person to Beacon.
        var alike: Set<UUID> = []
        func isHeld(for computer: UUID) -> Bool { holder == computer || holder.map { alike.isSuperset(of: [$0, computer]) } == true }
        var knownAs: [String?] = []
        /// Counts connections. Nil while the computer cannot be reached.
        var serial: Int? = 1
        /// A helper is connected there.
        var installed = true
        var relay = "relay-1"
        var key = Curve25519.Signing.PrivateKey()
        /// The secret the helper holds for the phone.
        var secret: String?
        /// The setup code typed into this helper's install, which it answers a `setup_challenge`
        /// with (`SetupProof`). Nil: it holds none.
        var setupCode: String?
        var paused = false
        /// The helper knows `set_push_paused`.
        var pauses = true
        /// Whether names and words are left out for the phone. Nil: a helper from before
        /// `set_push_private`, which ignores the field and refuses the action.
        var hidesText: Bool?
        /// How many of the next `set_push_private` can't be saved.
        var savesFail = 0
        /// Secrets the helper has seen the gateway refuse. It never takes one again.
        var dropped: Set<String> = []
        /// Every action asked for, in order; `set_push_paused` with the value it carried.
        var calls: [String] = []
        /// What each `push_presence` said: the app is in front, or not.
        var presence: [Bool] = []
        /// The presence key the helper holds, and the one each registration carried, in order.
        var presenceKey: String?
        var presenceKeys: [String?] = []
        /// How long the helper takes to answer, so that a switch can move while it does.
        var latency: UInt64 = 0
        /// The helper's version, as its status says it.
        var version = "0.3.1"
        /// The helper's answer to a registration carries its version.
        var registrationSaysVersion = true
        /// The helper answers `helper_status`.
        var answersStatus = true
        /// More of what the helper's status says: `can_update`, `updating`, and its own view of
        /// which version is the latest.
        var statusSays: JSONObject = [:]
        /// Runs between a status being made and its answer: it holds the answer on its way.
        var beforeStatus: (@MainActor () async -> Void)?
        /// How often the computer's client list was read.
        var lists = 0
        /// How the helper answers `set_keep_awake`. Nil: it doesn't know the action.
        var keepAwake: (@MainActor (Bool) -> Result<JSONObject, HelperFailure>)?
        /// What the helper does when asked to update itself.
        var update = Update.unknown
        /// The code from this computer that the helper holds, and the phone's key it was given with
        /// one (`allow_agents`): who may read answers.
        var allowCode: String?
        /// What it can let a phone do, what it let this one, and its sentence for each agent's settings
        /// that it couldn't change.
        var knows: Set<String> = ["answers"]
        var allowed: [String] = []
        var hooksLeft: [String: String] = [:]
        /// Its open requests, oldest first, and how it answers the next answers (`sent` when there is none left).
        var requests: [JSONObject] = []
        var choiceTurns: [Result<JSONObject, HelperFailure>] = []
        /// Every `choices` and `choice_answer`, as it was asked.
        var choicesAsked: [JSONObject] = []
        var choiceAnswers: [JSONObject] = []
        var answerKey: Curve25519.Signing.PublicKey?
        /// The next `revoke_agents` can't be saved.
        var revokeFails = false
        /// How it answers the messages for its computer's root program. Nil: it doesn't know them.
        var root: (@MainActor (_ action: String, JSONObject) async -> Result<JSONObject, HelperFailure>)?
        /// Every `allow_agents` and `last_answer`, as it was asked.
        var allowsAsked: [JSONObject] = []
        var answersAsked: [JSONObject] = []

        enum Update {
            /// The helper does not know the action.
            case unknown
            /// It answers that it started, and from then on reports this version; nil when the
            /// update never gets there.
            case starts(reaching: String?)
            /// Its own check finds nothing newer: it answers that nothing started.
            case nothingToDo
            /// It refuses, as within its pause between two updates.
            case refuses
        }

        init(name: String) { self.name = name }

        var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

        func count(_ action: String) -> Int { calls.filter { $0 == action }.count }

        /// The values pause and resume carried, in order.
        var pauseCalls: [String] { calls.filter { $0.hasPrefix("set_push_paused") } }

        /// The helper was installed again: it keeps nothing, and has a new key unless it kept its files.
        func reinstall(keepingKey: Bool) {
            secret = nil
            paused = false
            if !keepingKey { key = Curve25519.Signing.PrivateKey() }
        }
    }

    static let app = "app-client-1"

    private(set) var order: [UUID] = []
    private var all: [UUID: Computer] = [:]

    @discardableResult
    func add(_ id: UUID, name: String) -> Computer {
        let computer = Computer(name: name)
        order.append(id)
        all[id] = computer
        return computer
    }

    subscript(_ id: UUID) -> Computer { all[id]! }

    /// The computer leaves the app's list. Its helper goes on as it is.
    @discardableResult
    func remove(_ id: UUID) -> Computer {
        order.removeAll { $0 == id }
        return all.removeValue(forKey: id)!
    }

    /// A computer that was in the app before is listed again, under the id it gets now.
    func add(_ id: UUID, computer: Computer) {
        order.append(id)
        all[id] = computer
    }

    var computers: [UUID] { order }

    func connection(_ computer: UUID) -> Int? { all[computer]?.serial }

    func clientID(_ computer: UUID) -> String? { Self.app }

    func name(_ computer: UUID) -> String { all[computer]?.name ?? "" }

    func isOverSSH(_ computer: UUID) -> Bool { all[computer].map { $0.isOverSSH || $0.takesOver?.contains(computer) == true } ?? false }

    func clients(_ computer: UUID) async -> [JSONObject]? {
        guard let c = all[computer], c.serial != nil else { return nil }
        c.lists += 1
        guard c.installed else { return [] }
        return [["client_id": c.relay, "connection_state": "connected", "info": ["name": RelayLookup.clientName],
                 "principal": ["kind": "peer"]]]
    }

    func perform(_ computer: UUID, relay: String, action: String, args: JSONObject, timeout: Int) async -> Result<JSONObject, HelperFailure> {
        guard let c = all[computer], c.serial != nil, c.installed, relay == c.relay else {
            return .failure(HelperFailure(code: "", message: "not connected", neverSent: true))
        }
        func refuse(_ code: String) -> Result<JSONObject, HelperFailure> { .failure(HelperFailure(code: code, message: code)) }
        if c.latency > 0 { try? await Task.sleep(nanoseconds: c.latency) }
        switch action {
        case "helper_identity":
            c.calls.append(action)
            let message = HelperIdentity.message(challenge: args.str("challenge") ?? "", helper: relay, requester: Self.app,
                                                 device: args.str("device_id") ?? "")
            guard let signature = try? c.key.signature(for: message) else { return refuse("failed") }
            var reply: JSONObject = ["public_key": c.publicKey, "signature": signature.base64EncodedString(), "client_id": relay]
            if let code = c.setupCode, let challenge = args.str("setup_challenge"), let key = SetupProof.bytes(hex: code) {
                let mac = HMAC<SHA256>.authenticationCode(for: SetupProof.message(challenge: challenge, helper: relay, requester: Self.app),
                                                          using: SymmetricKey(data: key))
                reply["setup_proof"] = Data(mac).base64EncodedString()
            }
            return .success(reply)
        case "helper_status":
            c.calls.append(action)
            guard c.answersStatus else { return refuse("timeout") }
            var status: JSONObject = ["version": c.version, "registered": c.secret != nil, "paused": c.paused]
            if let hides = c.hidesText { status["private"] = hides }
            status.merge(c.statusSays) { $1 }
            if var agents = status.obj("agents") {
                agents["allowed"] = c.answerKey == nil ? [String]() : c.allowed
                status["agents"] = agents
            }
            await c.beforeStatus?()
            return .success(status)
        case "update_helper":
            c.calls.append(action)
            switch c.update {
            case .unknown: return refuse("not_supported")
            case .refuses: return refuse("update_cooldown")
            case .nothingToDo: return .success(["started": false, "version": c.version])
            case .starts(let reaching):
                if let reaching { c.version = reaching }
                return .success(["started": true, "version": reaching ?? c.version])
            }
        case "register_push":
            c.calls.append(action)
            guard let secret = args.str("push_secret"), !secret.isEmpty else { return refuse("bad_request") }
            if c.dropped.contains(secret) { return refuse("secret_dropped") }
            if let own = c.takesOver, c.holder != nil, !c.isHeld(for: computer), !own.contains(computer) { return refuse("not_your_device") }
            c.holder = computer
            // Left out, a registration with the secret the helper holds keeps its pause.
            c.paused = args.bool("paused") ?? (c.paused && c.secret == secret)
            c.secret = secret
            if c.hidesText != nil, let hides = args.bool("private") { c.hidesText = hides }
            // A registration without the key takes away one the helper held.
            c.presenceKey = args.str("presence_key")
            c.presenceKeys.append(c.presenceKey)
            c.knownAs.append(args.str("known_as"))
            var reply: JSONObject = ["registered": true, "push_enabled": true]
            if c.registrationSaysVersion { reply["helper_version"] = c.version }
            return .success(reply)
        case "set_push_paused":
            let value = args.bool("paused") ?? false
            c.calls.append("set_push_paused \(value)")
            guard c.pauses else { return refuse("not_supported") }
            guard c.secret != nil else { return refuse("not_registered") }
            c.paused = value
            return .success(["paused": value, "registered": true])
        case "set_keep_awake":
            let on = args.bool("on") ?? false
            c.calls.append("set_keep_awake \(on)")
            return c.keepAwake?(on) ?? refuse("not_supported")
        case "set_push_private":
            let value = args.bool("private") ?? false
            c.calls.append("set_push_private \(value)")
            guard c.hidesText != nil else { return refuse("not_supported") }
            guard c.secret != nil else { return refuse("not_registered") }
            if c.savesFail > 0 {
                c.savesFail -= 1
                c.hidesText = true
                return refuse("not_saved")
            }
            c.hidesText = value
            return .success(["private": value, "registered": true])
        case "unregister_push":
            c.calls.append(action)
            if let own = c.takesOver, !c.isHeld(for: computer), !own.contains(computer) { return .success(["removed": false]) }
            c.holder = nil
            // Like Beacon, which takes its hooks out for a phone it has, and has it no more afterwards.
            let left = c.secret == nil ? [:] : c.hooksLeft
            c.secret = nil
            c.paused = false
            return .success(left.isEmpty ? [:] : ["hooks_left": left])
        case "push_presence":
            c.calls.append(action)
            c.presence.append(args.bool("active") ?? false)
            return .success(["registered": c.secret != nil && (c.takesOver == nil || c.isHeld(for: computer))])
        case "send_test":
            c.calls.append(action)
            guard c.secret != nil else { return refuse("not_registered") }
            return c.paused ? refuse("paused") : .success(["sent": true])
        case "allow_agents":
            c.calls.append(action)
            // The lines of Relay/README.md, step 12, written out here a second time.
            c.allowsAsked.append(args)
            guard c.secret != nil else { return refuse("not_registered") }
            guard let code = c.allowCode, let secret = SetupProof.bytes(hex: code), let key = args.str("key"),
                  let raw = Data(base64Encoded: key) else { return refuse("not_allowed") }
            guard let names = args["allow"] as? [String], !names.isEmpty, c.knows.isSuperset(of: names) else { return refuse("bad_request") }
            c.allowCode = nil
            let lines = Data("rexduo-agents-allow-v1\n\(names.joined(separator: ","))\n\(key)\nabcd1234\n\(relay)\n\(Self.app)".utf8)
            let mac = Data(HMAC<SHA256>.authenticationCode(for: lines, using: SymmetricKey(data: secret))).base64EncodedString()
            guard args.str("seal") == mac else { return refuse("not_allowed") }
            c.answerKey = try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
            c.allowed = names
            var reply: JSONObject = ["allowed": names]
            if !c.hooksLeft.isEmpty { reply["hooks_left"] = c.hooksLeft }
            return .success(reply)
        case "revoke_agents":
            c.calls.append(action)
            guard c.secret != nil else { return refuse("not_registered") }
            if c.revokeFails { return refuse("not_saved") }
            c.answerKey = nil
            c.allowed = []
            var reply: JSONObject = ["allowed": [String]()]
            if !c.hooksLeft.isEmpty { reply["hooks_left"] = c.hooksLeft }
            return .success(reply)
        case "choices", "choice_answer":
            c.calls.append(action)
            // The lines of Relay/README.md, step 13, written out here a second time.
            func signed(_ lines: [String]) -> Bool {
                guard c.allowed.contains("choices"), let signature = args.str("signature").flatMap({ Data(base64Encoded: $0) }) else { return false }
                return c.answerKey?.isValidSignature(signature, for: Data(lines.joined(separator: "\n").utf8)) == true
            }
            if action == "choices" {
                c.choicesAsked.append(args)
                guard c.secret != nil else { return refuse("not_registered") }
                let ask = args.str("ask"), session = args.str("session") ?? "", block = args.str("block") ?? ""
                guard signed(["rexduo-agents-choices-v1", relay, Self.app] + (ask.map { ["ask:" + $0] } ?? ["pane:" + session, block])) else { return refuse("not_allowed") }
                return .success(["choices": c.requests.filter { o in
                    ask.map { o.str("id") == $0 } ?? (o.str("session") == session && o.str("block") == block)
                }])
            }
            c.choiceAnswers.append(args)
            guard c.secret != nil else { return refuse("not_registered") }
            let hash = SHA256.hash(data: Data((args.str("answer") ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
            guard signed(["rexduo-agents-choice-answer-v1", relay, Self.app, args.str("id") ?? "", args.str("action_id") ?? "", hash]) else { return refuse("not_allowed") }
            guard c.choiceTurns.isEmpty else { return c.choiceTurns.removeFirst() }
            guard let at = c.requests.firstIndex(where: { $0.str("id") == args.str("id") }) else { return .success(["result": "ended"]) }
            c.requests.remove(at: at)
            return .success(["result": "sent"])
        case "root_ask", "root_answer", "root_pair":
            c.calls.append(action)
            guard let root = c.root else { return refuse("not_supported") }
            guard c.secret != nil else { return refuse("not_registered") }
            return await root(action, args)
        case "last_answer":
            c.calls.append(action)
            c.answersAsked.append(args)
            guard c.secret != nil else { return refuse("not_registered") }
            let record = args.str("record") ?? ""
            let lines = ["rexduo-agents-answer-v1", relay, Self.app, args.str("session") ?? "", args.str("block") ?? "",
                         record.isEmpty ? "root" : "id:" + record, args.str("at") ?? ""].joined(separator: "\n")
            guard let signature = args.str("signature").flatMap({ Data(base64Encoded: $0) }),
                  c.answerKey?.isValidSignature(signature, for: Data(lines.utf8)) == true else { return refuse("not_allowed") }
            return .success(["text": "Done.", "cut": false])
        default:
            c.calls.append(action)
            return refuse("not_supported")
        }
    }
}

/// Time the tests move by hand. `sleep` either returns at once and moves the clock on by the
/// time asked for, or holds the sleeper until `advance` reaches its time.
@MainActor
final class TestClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    /// Sleepers return at once. Off: they wait for `advance`.
    var passes = true
    /// Every wait that was asked for, in order.
    private(set) var sleeps: [TimeInterval] = []
    private var waiting: [(until: Date, wake: CheckedContinuation<Void, Never>)] = []
    /// Sleepers that were let go and don't run yet.
    private var waking = 0

    func sleep(_ seconds: TimeInterval) async {
        sleeps.append(seconds)
        if passes {
            now = now.addingTimeInterval(seconds)
            await Task.yield()
            return
        }
        let until = now.addingTimeInterval(seconds)
        await withCheckedContinuation { waiting.append((until, $0)) }
        waking -= 1
    }

    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        let due = waiting.filter { $0.until <= now }
        waiting.removeAll { $0.until <= now }
        waking += due.count
        for sleeper in due { sleeper.wake.resume() }
    }

    /// Lets every sleeper go, at the end of a test.
    func release() {
        let all = waiting
        waiting = []
        waking += all.count
        for sleeper in all { sleeper.wake.resume() }
    }

    /// Every sleeper that was let go has done what it does on the main actor before it waits for
    /// something else, and a task it or the test began there has reached its own sleep. For
    /// sleepers of the main actor (`sleep` is handed over as a `@MainActor` closure).
    func settled() async {
        await eventually { waking == 0 }
        await mainTurn()
    }
}

/// A registration store that counts its writes and can be made to refuse them.
final class CountingStore: RegistrationStore {
    struct Refused: Error {}
    var value: GatewayRegistration?
    var saves = 0
    var loads = 0
    var failsLoad = false, failsSave = false

    init(_ value: GatewayRegistration? = nil) { self.value = value }

    func load() throws -> GatewayRegistration? {
        loads += 1
        if failsLoad { throw Refused() }
        return value
    }

    func save(_ registration: GatewayRegistration) throws {
        if failsSave { throw Refused() }
        saves += 1
        value = registration
    }

    func clear() throws {
        saves += 1
        value = nil
    }
}

/// A phone with stand-ins for everything sign-up touches.
@MainActor
final class PushWorld {
    static let token = String(repeating: "ab", count: 32)

    let clock = TestClock()
    let gateway = GatewayStandIn()
    let helpers = HelperStandIn()
    let store = CountingStore()
    let defaults: UserDefaults
    let prefs: Prefs
    /// What the person wants, per computer. A computer that is not here is on.
    var intents: [UUID: PushIntent] = [:]
    var token = PushWorld.token

    init() {
        let name = "PteronTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        prefs = Prefs(defaults: defaults)
        gateway.now = { [clock] in clock.now }
    }

    var parts: PushRegistrar.Parts {
        PushRegistrar.Parts(gateway: gateway.gateway(), store: store, channel: helpers, now: { [clock] in clock.now },
                            sleep: { [clock] in await clock.sleep($0) },
                            random: PushRandom(bytes: PushRandom.system.bytes, fraction: { 0 }))
    }

    /// A reconciler over this world's store, gateway and helpers. A second one is the app
    /// started again.
    func reconciler(deviceID: String = "abcd1234") -> PushReconciler {
        let parts = parts
        let r = PushReconciler(gateway: parts.gateway, store: store, channel: helpers, prefs: prefs,
                               phone: PushReconciler.Phone(deviceID: deviceID, environment: "sandbox", deviceName: { "Test iPhone" }),
                               now: parts.now, sleep: parts.sleep, random: parts.random)
        // A try that waits can outlive the test that made this world.
        r.intent = { [weak self] id in
            guard let self else { return .leaveAlone }
            return self.intents[id] ?? .on(token: self.token)
        }
        return r
    }

    /// Long enough for anything that was going to happen by itself to have happened.
    func quiet() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 40_000_000)
    }
}
