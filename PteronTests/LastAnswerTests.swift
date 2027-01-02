import CryptoKit
import Foundation
import GlanceModel
import RexKit
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// Last Answer: what is signed, when it is offered, and that an answer never outlives or misses the turn
/// it belongs to. Every answer here is made up.
@MainActor
struct LastAnswerTests {
    static let place = AnswerPlace(session: "s1", block: "b1", record: "claude", at: "2026-12-27T10:00:00.5Z", app: "claude")

    /// The app as one look sees it. A test decides when the answer comes.
    @MainActor
    final class World {
        // `@unchecked`: an immutable JSON value on its way through a continuation.
        struct Reply: @unchecked Sendable { var value: Result<JSONObject, HelperFailure>? }
        var allowed = true
        var standing = AnswerStanding.same
        var connection = 1
        var outcome = AllowOutcome.allowed(note: nil)
        var asked: [AnswerPlace] = []
        /// What happens right before the pane is looked at for the nth time.
        var onLook: [Int: () -> Void] = [:]
        private var looks = 0
        var reply: CheckedContinuation<Reply, Never>?
        var left: [String?] = []

        func look() -> LastAnswer {
            let look = LastAnswer(place: LastAnswerTests.place, agent: "Claude", detail: "desk", computer: "desk", parts: .init(
                isAllowed: { self.allowed },
                ask: { place in
                    self.asked.append(place)
                    return await withCheckedContinuation { self.reply = $0 }.value
                },
                allow: { _, _ in self.outcome }, standing: { _ in
                    self.looks += 1
                    self.onLook[self.looks]?()
                    return self.standing
                }, connection: { self.connection }))
            look.toPane = { self.left.append($0) }
            return look
        }

        func answer(_ result: Result<JSONObject, HelperFailure>?, _ look: LastAnswer) async throws {
            try #require(await eventually { self.reply != nil })
            reply?.resume(returning: Reply(value: result))
            reply = nil
            await look.work?.value
        }
        func text(_ text: String, _ look: LastAnswer) async throws { try await answer(.success(["text": text, "cut": false]), look) }
        func fail(_ code: String, _ look: LastAnswer) async throws { try await answer(.failure(HelperFailure(code: code, message: "")), look) }
    }

    // MARK: What is sent

    @Test func theProofsAreTheLinesBeaconChecks() throws {
        let code = String(repeating: "0f", count: 32)
        let seal = try #require(AgentProof.seal(code: code, names: ["answers"], key: "S0VZ", device: "a1b2c3d4", helper: "relay-1", requester: "app-1"))
        let lines = Data("rexduo-agents-allow-v1\nanswers\nS0VZ\na1b2c3d4\nrelay-1\napp-1".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: lines, using: SymmetricKey(data: Data(repeating: 0x0F, count: 32)))
        #expect(seal == Data(mac).base64EncodedString())
        #expect(AgentProof.seal(code: "0f", names: ["answers"], key: "k", device: "d", helper: "h", requester: "r") == nil)

        var place = Self.place
        #expect(String(decoding: AgentProof.question(place, helper: "relay-1", requester: "app-1"), as: UTF8.self)
            == "rexduo-agents-answer-v1\nrelay-1\napp-1\ns1\nb1\nid:claude\n2026-12-27T10:00:00.5Z")
        place.record = ""
        #expect(String(decoding: AgentProof.question(place, helper: "r", requester: "a"), as: UTF8.self).contains("\nb1\nroot\n"))
        place.record = "root"
        #expect(String(decoding: AgentProof.question(place, helper: "r", requester: "a"), as: UTF8.self).contains("\nb1\nid:root\n"))
    }

    @Test func anOlderBeaconSaysNothingOfAnswers() throws {
        #expect(AgentAccess(["version": "0.11.0"]) == nil)
        let access = try #require(AgentAccess(["agents": ["allowed": ["answers", "later"], "answers": ["claude", "pi"]] as JSONObject]))
        #expect(access == AgentAccess(readable: ["claude", "pi"], allowed: ["answers", "later"]))
        #expect(AgentAccess(["agents": ["allowed": [String](), "answers": ["claude"]] as JSONObject])?.allowed == [])
    }

    @Test func aRegistrationSavedBeforeThisStillReads() throws {
        let old = try JSONDecoder().decode(ServerPush.self, from: Data(#"{"helperKey":"k","secretID":"i","pushSecret":"s"}"#.utf8))
        #expect(old == ServerPush(helperKey: "k", secretID: "i", pushSecret: "s"))
        var new = old
        new.answerKey = "a"
        #expect(try JSONDecoder().decode(ServerPush.self, from: JSONEncoder().encode(new)) == new)
    }

    /// From the first question to the last, against a Beacon that checks the proofs itself.
    @Test func theBeaconThatWasGivenTheCodeAnswersThisPhoneAlone() async throws {
        let studio = UUID()
        let w = PushWorld()
        w.helpers.add(studio, name: "Studio")
        let beacon = w.helpers[studio]
        beacon.statusSays = ["agents": ["answers": ["claude"]] as JSONObject]
        w.defaults.set(PushWorld.token, forKey: "pushToken.last")
        w.prefs.pushEnabled = true
        let push = PushRegistrar(prefs: w.prefs, deviceID: "abcd1234", environment: "sandbox", defaults: w.defaults, parts: w.parts,
                                 system: NotificationChoiceTests.Phone().system)
        await push.refresh()
        await eventually { push.agentAccess(studio) != nil }
        #expect(push.agentAccess(studio) == AgentAccess(readable: ["claude"]))

        // Never allowed: it isn't even asked, and no key is made for it.
        guard case .failure(let f)? = await push.lastAnswer(studio, Self.place) else { return #expect(Bool(false), "answered") }
        #expect(f.code == "not_allowed" && beacon.answersAsked.isEmpty)
        #expect(w.store.value?.servers[studio.uuidString]?.answerKey == nil)

        // Another code than the computer's.
        beacon.allowCode = SetupCode.make()
        #expect(await push.allowAgents(studio, .answers, code: SetupCode.make()) == .failed)
        let code = SetupCode.make()
        beacon.allowCode = code
        #expect(await push.allowAgents(studio, .answers, code: code) == .done(note: nil))
        await w.quiet()
        #expect(push.agentAccess(studio)?.readsAnswers == true)
        let key = try #require(w.store.value?.servers[studio.uuidString]?.answerKey)
        guard case .success(let o)? = await push.lastAnswer(studio, Self.place) else { return #expect(Bool(false), "refused") }
        #expect(o.str("text") == "Done." && beacon.answersAsked.first?.str("at") == Self.place.at)

        // Taking it back: said only when it is so.
        beacon.revokeFails = true
        #expect(await push.revokeAgents(studio) == .failed)
        #expect(push.agentAccess(studio)?.readsAnswers == true)
        beacon.revokeFails = false
        #expect(await push.revokeAgents(studio) == .done(note: nil))
        await w.quiet()
        #expect(push.agentAccess(studio)?.allowed == [])
        guard case .failure? = await push.lastAnswer(studio, Self.place) else { return #expect(Bool(false), "answered") }
        // Allowed again: the same key, not a second one.
        beacon.allowCode = code
        #expect(await push.allowAgents(studio, .answers, code: code) == .done(note: nil))
        #expect(w.store.value?.servers[studio.uuidString]?.answerKey == key)
    }

    private func signedUp(_ w: PushWorld, _ id: UUID, _ phone: NotificationChoiceTests.Phone = .init()) async -> PushRegistrar {
        let push = PushRegistrar(prefs: w.prefs, deviceID: "abcd1234", environment: "sandbox", defaults: w.defaults, parts: w.parts, system: phone.system)
        await push.refresh()
        await eventually { w.helpers.computers.allSatisfy { w.helpers[$0].secret != nil && !push.reconciler.isBusy($0) } }
        await w.quiet()
        return push
    }

    private func world(_ id: UUID) -> PushWorld {
        let w = PushWorld()
        w.helpers.add(id, name: "Studio").statusSays = ["agents": ["answers": ["claude"]] as JSONObject]
        w.defaults.set(PushWorld.token, forKey: "pushToken.last")
        w.prefs.pushEnabled = true
        return w
    }

    /// Relay/fixtures/agents.json: what one side's code made, checked by the other's tests.
    private func contract() throws -> (app: JSONObject, beacon: JSONObject) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let all = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Relay/fixtures/agents.json"))) as? JSONObject)
        return (try #require(all.obj("app")), try #require(all.obj("beacon")))
    }

    @Test func whatTheAppSendsIsWhatBeaconsTestsTake() async throws {
        let app = try contract().app, studio = UUID(), w = world(studio), beacon = w.helpers[studio]
        let code = try #require(app.str("code")), raw = try #require(app.str("phone_key").flatMap { Data(base64Encoded: $0) })
        #expect(app.str("helper") == beacon.relay && app.str("requester") == HelperStandIn.app && app.str("device") == "abcd1234")
        // The code has the form of those the app makes, and is typed as it is.
        let made = SetupCode.make()
        #expect(made.count == code.count && (made + code).allSatisfy { "0123456789abcdef".contains($0) })
        #expect(SetupCode.input(code) == code + "\r")

        let push = await signedUp(w, studio)
        w.store.value?.servers[studio.uuidString]?.answerKey = raw.base64EncodedString()
        beacon.allowCode = code
        #expect(await push.allowAgents(studio, .answers, code: code) == .done(note: nil))
        #expect(beacon.allowsAsked.last.map { NSDictionary(dictionary: $0) } == app.obj("allow").map { NSDictionary(dictionary: $0) })

        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw).publicKey
        let asks = app.arr("asks")
        #expect(asks.count == 4)
        for ask in asks {
            let args = try #require(ask.obj("args")), signed = Data(try #require(ask.str("signed")).utf8)
            let place = AnswerPlace(session: args.str("session") ?? "", block: args.str("block") ?? "", record: args.str("record") ?? "",
                                    at: args.str("at") ?? "", app: "claude")
            #expect(AgentProof.question(place, helper: beacon.relay, requester: HelperStandIn.app) == signed)
            _ = await push.lastAnswer(studio, place)
            // A signature is another each time, so it is checked. The rest is the same.
            var sent = try #require(beacon.answersAsked.last), known = args
            for signature in [sent.removeValue(forKey: "signature"), known.removeValue(forKey: "signature")] {
                let bytes = try #require((signature as? String).flatMap { Data(base64Encoded: $0) })
                #expect(key.isValidSignature(bytes, for: signed))
            }
            #expect(NSDictionary(dictionary: sent) == NSDictionary(dictionary: known))
        }
    }

    @Test func whatBeaconSaysIsReadAsItIsMeant() async throws {
        let beacon = try contract().beacon
        let status = try #require(beacon.obj("status"))
        func access(_ name: String) throws -> AgentAccess? { AgentAccess(try #require(status.obj(name))) }
        #expect(try access("a phone it doesn't know") == nil)
        func readable(_ name: String) throws -> Set<String>? { try access(name)?.readable }
        #expect(try readable("not allowed") == ["claude-code", "claude", "codex", "pi"] && access("not allowed")?.allowed == [])
        for name in ["allowed", "allowed, notifications off"] { #expect(try readable(name) == ["claude-code", "claude", "codex", "pi"] && access(name)?.allowed == ["answers"]) }
        let allowed = try #require(beacon.obj("allowed")), revoked = try #require(beacon.obj("revoked"))
        #expect(AgentAccess.allowed(allowed) == ["answers"] && AgentAccess.allowed(revoked).isEmpty)

        // Whole answers, through the same envelope as in the app.
        let reply = try #require(beacon.obj("answer")?.obj("reply")), text = try #require(reply.str("text"))
        var w = World(), look = w.look()
        look.start()
        try await w.answer(HelperFailure.read(["result": reply]), look)
        #expect(look.phase == .shown(AnswerText(text), cut: false))
        #expect(AnswerText(text).raw == text, "nothing in it is taken out a second time")
        let long = try #require(beacon.obj("long")), sent = String(repeating: long.str("unit") ?? "", count: long.int("sent") ?? 0)
        w = World()
        look = w.look()
        look.start()
        try await w.answer(HelperFailure.read(["result": ["text": sent, "cut": true] as JSONObject]), look)
        #expect(look.phase == .shown(AnswerText(sent), cut: true))

        // Each refusal.
        let refusals = try #require(beacon.obj("refusals"))
        let shows: [String: LastAnswer.Phase] = ["not_allowed": .permission(problem: nil), "busy": .failed(AnswerCopy.busy),
                                                 "not_registered": .onlyInPane(AnswerCopy.forgotten("desk"))]
        #expect(refusals.arr("last_answer").count == 6)
        for refusal in refusals.arr("last_answer") {
            let code = try #require(refusal.str("code"))
            let w = World(), look = w.look()
            look.start()
            try await w.answer(HelperFailure.read(["error": refusal]), look)
            if let phase = shows[code] {
                #expect(look.phase == phase && w.left.isEmpty, "\(code)")
            } else {
                #expect(["bad_request", "not_supported", "not_available"].contains(code) && w.left == [refusals.arr("last_answer").first { $0.str("code") == "not_available" }?.str("message")], "\(code)")
            }
        }
        for action in ["allow_agents", "revoke_agents"] {
            #expect(!refusals.arr(action).isEmpty)
            for refusal in refusals.arr(action) {
                guard case .failure(let f) = HelperFailure.read(["error": refusal]) else { return #expect(Bool(false), "taken for a yes") }
                #expect(f.code == refusal.str("code"))
            }
        }
    }

    /// Notifications have nothing to do with it: with those of one computer or all of them off, or
    /// off in iOS, answers are read, and the permission can be found and taken back. Also after a launch.
    @Test(arguments: ["one", "all", "iOS"])
    func itWorksAndCanBeTakenBackWhileNotificationsAreOff(_ which: String) async throws {
        let studio = UUID(), w = world(studio), beacon = w.helpers[studio], code = SetupCode.make(), phone = NotificationChoiceTests.Phone()
        var push = await signedUp(w, studio, phone)
        beacon.allowCode = code
        #expect(await push.allowAgents(studio, .answers, code: code) == .done(note: nil))
        await w.quiet()
        switch which {
        case "one": push.setComputer(studio, on: false)
        case "all": push.setMaster(on: false)
        default:
            phone.permission = .denied
            await push.refresh()
        }
        await eventually { beacon.paused == (which != "iOS") }
        await w.quiet()
        #expect(beacon.paused == (which != "iOS"))
        let computer = ServerConnection(config: ServerConfig(id: studio, name: "Studio", url: "http://127.0.0.1:1"),
                                        prefs: w.prefs, notifier: AgentNotifier(), deviceID: "abcd1234")
        computer.platform = "darwin_arm64"
        computer.phase = .online
        for launch in [false, true] {
            if launch {
                // Nothing signs up on the new connection.
                beacon.serial = 2
                beacon.calls = []
                push = await signedUp(w, studio, phone)
                #expect(!beacon.calls.contains("register_push"))
            }
            push.servers = { [computer] }
            await eventually { push.agentAccess(studio) != nil }
            #expect(push.agentAccess(studio)?.readsAnswers == true, "launch \(launch)")
            #expect(push.status(for: studio)?.menu.contains(.agentAccess) == true)
            #expect(push.accessWithoutRows.map(\.id) == (which == "one" ? [] : [studio]))
            guard case .success? = await push.lastAnswer(studio, Self.place) else { return #expect(Bool(false), "refused") }
        }
        #expect(await push.revokeAgents(studio) == .done(note: nil))
        await w.quiet()
        #expect(push.agentAccess(studio)?.allowed == [] && push.accessWithoutRows.isEmpty && beacon.answerKey == nil)
    }

    /// As after Send Test: the phone signs up again, and what it was allowed is gone.
    @Test func aBeaconThatForgotThePhoneIsSignedUpWithAgain() async throws {
        let studio = UUID(), w = world(studio), beacon = w.helpers[studio], code = SetupCode.make()
        let push = await signedUp(w, studio)
        beacon.allowCode = code
        #expect(await push.allowAgents(studio, .answers, code: code) == .done(note: nil))
        await w.quiet()
        beacon.secret = nil
        beacon.answerKey = nil
        let before = beacon.count("register_push")
        guard case .failure(let f)? = await push.lastAnswer(studio, Self.place) else { return #expect(Bool(false), "answered") }
        #expect(f.code == "not_registered" && push.agentAccess(studio) == nil)
        await eventually { push.agentAccess(studio) != nil }
        #expect(beacon.count("register_push") == before + 1 && beacon.secret != nil)
        #expect(push.agentAccess(studio)?.allowed == [])

        let world = World(), look = world.look()
        look.start()
        try await world.fail("not_registered", look)
        #expect(look.phase == .onlyInPane(AnswerCopy.forgotten("desk")) && world.left.isEmpty)
    }

    // MARK: One look

    /// The text is read off the main thread, and laid out after that: whatever happens meanwhile, it
    /// isn't shown unless the pane is known to say the same on the same connection.
    @Test func whatHappensWhileTheTextIsMadeReadyCounts() async throws {
        for (what, change, phase): (String, (World) -> Void, LastAnswer.Phase) in [
            ("unknown", { $0.standing = .unknown }, .failed(AnswerCopy.lost("desk"))),
            ("another connection", { $0.connection = 2 }, .failed(AnswerCopy.lost("desk"))),
            ("moved on", { $0.standing = .moved }, .movedOn),
        ] {
            // Looks: before it asks, when the answer is there, and once it is read.
            var w = World(), look = w.look()
            w.onLook[3] = { [unowned w] in change(w) }
            look.start()
            try await w.text("old", look)
            #expect(look.phase == phase, "\(what)")

            // While the sheet lays it out.
            w = World()
            look = w.look()
            look.start()
            try await w.text("old", look)
            #expect(look.isStillItsTurn())
            change(w)
            #expect(!look.isStillItsTurn() && look.phase == phase, "\(what)")
        }
    }

    @Test func theSheetAsksOnceMoreBeforeTheTextIsOnTheScreen() async throws {
        let w = World(), look = w.look(), server = try pane()
        look.start()
        try await w.text("old", look)
        w.connection = 2
        let window = Hosted.window(LastAnswerSheet(model: look, server: server, prefs: server.prefs, onReply: nil, onPane: {}, onClose: {}))
        defer { window.isHidden = true }
        #expect(await eventually { look.phase == .failed(AnswerCopy.lost("desk")) })
        #expect(Hosted.views(AnswerUITextView.self, in: window).isEmpty)
    }

    /// The person sees the tab Allow runs in, from when it opens until it is done.
    @Test func theTabInWhichAllowRunsIsOnTheSheet() async throws {
        let server = try pane(), tab = AllowTab(session: "s1", block: "b1")
        var opened: (@MainActor (AllowTab) -> Void)?
        var end: CheckedContinuation<AllowOutcome, Never>?
        let look = LastAnswer(place: Self.place, agent: "Claude", detail: "desk", computer: "desk", parts: .init(
            isAllowed: { false }, ask: { _ in nil },
            allow: { _, tell in
                opened = tell
                return await withCheckedContinuation { end = $0 }
            }, standing: { _ in .same }, connection: { 1 }))
        look.start()
        let window = Hosted.window(LastAnswerSheet(model: look, server: server, prefs: server.prefs, onReply: nil, onPane: {}, onClose: {}))
        defer { window.isHidden = true }
        look.allow()
        try #require(await eventually { end != nil })
        #expect(look.phase == .allowing(tab: nil) && Hosted.views(TerminalHost.self, in: window).isEmpty)
        opened?(tab)
        #expect(look.phase == .allowing(tab: tab))
        let host = try await Hosted.eventually { Hosted.views(TerminalHost.self, in: window).first }
        #expect(host.stream.blockID == "b1" && !host.isUserInteractionEnabled && host.bounds.height > 200)
        end?.resume(returning: .allowed(note: nil))
        await look.work?.value
        #expect(look.phase == .allowed(note: nil))
        #expect(await eventually { Hosted.views(TerminalHost.self, in: window).isEmpty })
    }

    @Test func anAnswerShowsForItsOwnTurn() async throws {
        let w = World(), look = w.look()
        look.start()
        try await w.text("All **done**.", look)
        #expect(w.asked == [Self.place])
        #expect(look.phase == .shown(AnswerText("All **done**."), cut: false))
        // The connection went: what was read is still that turn's.
        w.standing = .unknown
        look.standingChanged()
        #expect(look.phase == .shown(AnswerText("All **done**."), cut: false))
        w.standing = .moved
        look.standingChanged()
        #expect(look.phase == .movedOn)
    }

    @Test func aLateAnswerIsNeverShown() async throws {
        // The agent works again, and nobody told the sheet yet.
        var w = World(), look = w.look()
        look.start()
        try #require(await eventually { w.reply != nil })
        w.standing = .moved
        try await w.text("old", look)
        #expect(look.phase == .movedOn)

        // The same, told first.
        w = World()
        look = w.look()
        look.start()
        try #require(await eventually { w.reply != nil })
        w.standing = .moved
        look.standingChanged()
        w.standing = .same
        try await w.text("old", look)
        #expect(look.phase == .movedOn)

        // Another connection by then.
        w = World()
        look = w.look()
        look.start()
        try #require(await eventually { w.reply != nil })
        w.connection = 2
        try await w.text("old", look)
        #expect(look.phase == .failed(AnswerCopy.lost("desk")))

        // The sheet closed, or the app locked.
        w = World()
        look = w.look()
        look.start()
        try #require(await eventually { w.reply != nil })
        look.close()
        try await w.text("old", look)
        #expect(look.phase == .closed && w.left.isEmpty)
        look.read()
        #expect(look.phase == .closed)
    }

    @Test func whatCantBeReadLeadsToThePane() async throws {
        for code in ["not_available", "not_supported", "bad_request"] {
            let w = World(), look = w.look()
            look.start()
            try await w.fail(code, look)
            #expect(w.left == [AnswerCopy.unavailable], "\(code)")
            #expect(w.asked.count == 1)
        }
        let w = World(), look = w.look()
        look.start()
        try await w.text(" \n ", look)
        #expect(w.left == [AnswerCopy.unavailable])
    }

    @Test func theOtherRefusalsSayWhatHelps() async throws {
        let w = World(), look = w.look()
        look.start()
        try await w.fail("busy", look)
        #expect(look.phase == .failed(AnswerCopy.busy))
        look.read()
        try await w.answer(nil, look)
        #expect(look.phase == .failed(AnswerCopy.lost("desk")))
        look.read()
        try await w.fail("not_allowed", look)
        #expect(look.phase == .permission(problem: nil) && w.left.isEmpty)
    }

    @Test func allowingAsksForNoAnswerByItself() async throws {
        let w = World(), look = w.look()
        w.allowed = false
        look.start()
        #expect(look.phase == .permission(problem: nil))
        w.outcome = .failed
        look.allow()
        await look.work?.value
        #expect(look.phase == .permission(problem: AccessCopy.notAllowed("desk")))
        w.outcome = .allowed(note: nil)
        look.allow()
        await look.work?.value
        #expect(look.phase == .allowed(note: nil) && w.asked.isEmpty)
    }

    // MARK: The pane

    private func pane(id: UUID = UUID()) throws -> ServerConnection {
        let model = AppModel(prefs: Prefs(defaults: try #require(UserDefaults(suiteName: "last-answer-\(UUID().uuidString)"))), connect: false)
        let server = ServerConnection(config: ServerConfig(id: id, name: "desk", url: "https://desk-rex.tail1234.ts.net"), prefs: model.prefs,
                                      notifier: model.notifier, deviceID: "a1b2c3d4")
        server.sessions = [SessionEntry(id: "s1", label: "s1")]
        server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "active_window_id": "w1", "windows": [
            ["window_id": "w1", "layers": [["kind": "tiled", "blocks": [["block_id": "b1", "creator_name": "com.superlogical.terminal"] as JSONObject]] as JSONObject]] as JSONObject,
        ]])]
        set(server, "done", Self.place.at)
        server.phase = .online
        server.synced = true
        server.agentsWereRead()
        return server
    }

    private func set(_ server: ServerConnection, _ state: String, _ at: String, id: String = "claude") {
        var meta = BlockMeta()
        meta.statuses = [id: ProgramStatus(["id": id, "app": "claude", "state": state, "updated_at": at])]
        server.meta["b1"] = meta
    }

    /// The row is in the pane's menu once the computer's Beacon can read this agent's answers, and
    /// is a menu's row to look at (`answer-shots`).
    @Test(arguments: [false, true])
    func theMenuHasItsRow(dark: Bool) async throws {
        let studio = UUID(), w = world(studio), server = try pane(id: studio), push = await signedUp(w, studio)
        server.push = push
        await eventually { push.agentAccess(studio) != nil }
        #expect(server.answerPlace(session: "s1", block: "b1") == Self.place)
        let menu = Menu("Pane") {
            LastAnswerMenuItem(server: server, sessionID: "s1", block: "b1") {}
            Button {} label: { Label("Rename Tab…", systemImage: "pencil") }
        }
        let window = Hosted.window(menu, size: UIScreen.main.bounds.size)
        defer { window.isHidden = true }
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        let button = try await Hosted.eventually { Hosted.views(UIButton.self, in: window).first }
        button.performPrimaryAction()
        try? await Task.sleep(for: .seconds(1))
        try Hosted.draw(window.windowScene, to: "answer-shots", "menu-row-\(dark ? "dark" : "light")")
    }

    @Test func onlyThatVeryReportStands() throws {
        let server = try pane()
        #expect(server.standing(of: Self.place) == .same)
        // No Beacon said that it can: nothing is offered.
        #expect(server.answerPlace(session: "s1", block: "b1") == nil)
        for (state, at, id) in [("working", Self.place.at, "claude"), ("done", "2026-12-27T10:05:00Z", "claude"),
                                ("error", Self.place.at, "claude"), ("done", Self.place.at, "other")] {
            set(server, "done", Self.place.at)
            #expect(server.standing(of: Self.place) == .same)
            set(server, state, at, id: id)
            #expect(server.standing(of: Self.place) == .moved, "\(state) \(at) \(id)")
        }
        set(server, "done", Self.place.at)
        var other = Self.place
        other.block = "b2"
        #expect(server.standing(of: other) == .moved)
        server.synced = false
        #expect(server.standing(of: Self.place) == .unknown)
    }

    /// The pane goes on showing the first of two reports that say the same. Beacon has the second.
    @Test func aResultSaidAgainIsAnotherReport() throws {
        let server = try pane()
        #expect(server.standing(of: Self.place) == .same)
        func hear(_ at: String) {
            server.handleBlockEvent(sessionID: "s1", ["block_id": "b1", "name": "program_status_changed",
                "payload": ["id": "claude", "record": ["id": "claude", "app": "claude", "state": "done", "updated_at": at] as JSONObject] as JSONObject])
        }
        hear("2026-12-27T10:00:07.25Z")
        #expect(server.currentMeta("b1")?.result?.at == Self.place.at, "nothing draws again")
        #expect(server.standing(of: Self.place) == .moved)
        var newest = Self.place
        newest.at = "2026-12-27T10:00:07.25Z"
        #expect(server.standing(of: newest) == .same)
        server.applyPendingMeta()
        #expect(server.standing(of: newest) == .same && server.standing(of: Self.place) == .moved)
        // A full read gives the newest report itself.
        set(server, "done", newest.at)
        #expect(server.standing(of: newest) == .same)
    }

    // MARK: Handing over the code

    /// A tab with the script in it.
    @MainActor
    final class Tab {
        var record: JSONObject?
        var echo = true
        var front: JSONObject = ["child": ["pid": 7, "path": "/bin/sh"] as JSONObject, "foreground": ["pid": 7, "path": "/bin/sh"] as JSONObject]
        var exit: Int?
        var typed: [String] = []
        var looks = 0
        var onLook: (Tab) -> Void = { _ in }

        func call(_ method: String, _ args: JSONObject) -> JSONObject {
            switch method.split(separator: ".").last {
            case "process":
                looks += 1
                onLook(self)
                var o = front
                if let exit { o["last_exit"] = ["exit_code": exit] as JSONObject }
                return o
            case "program_status": return ["records": record.map { [$0] } ?? []]
            case "input_mode": return ["echo": echo]
            case "write":
                typed.append(args.str("data") ?? "")
                exit = 0
                return [:]
            default: return [:]
            }
        }
        static let request: JSONObject = ["id": "rexduo-setup", "app": "rexduo-setup", "state": "working", "title": "code"]
    }

    private func run(_ tab: Tab, windows: Bool = false, within limit: TimeInterval = 2) async -> Int? {
        await AllowRun(code: "ab", isWindows: windows, pause: .milliseconds(5)) { tab.call($0, $1) }.exitCode(within: limit)
    }

    @Test func theCodeIsTypedOnceAndOnlyWhenAskedFor() async {
        var tab = Tab()
        #expect(await run(tab, within: 0.1) == nil)
        #expect(tab.typed.isEmpty)

        // Asked for, but the echo is still on: not before it is off.
        tab.record = Tab.request
        #expect(await run(tab, within: 0.1) == nil)
        #expect(tab.typed.isEmpty)
        tab.echo = false
        #expect(await run(tab) == 0)
        #expect(tab.typed == ["ab\r"])

        // Another program in front.
        tab = Tab()
        tab.record = Tab.request
        tab.echo = false
        tab.front["foreground"] = ["pid": 9, "path": "/usr/bin/vim"] as JSONObject
        #expect(await run(tab, within: 0.1) == nil)
        #expect(tab.typed.isEmpty)
    }

    @Test func onWindowsItGoesOnlyIntoTheBeaconThatAsked() async {
        let shell: JSONObject = ["pid": 7, "name": "powershell.exe", "path": #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#]
        let beacon: JSONObject = ["pid": 8, "name": "rex-duo-helper.exe", "path": #"C:\Users\sam\AppData\Local\Programs\\#(Brand.beaconName)\rex-duo-helper.exe"#]
        func tab(owner: Int?) -> Tab {
            let tab = Tab()
            tab.record = Tab.request
            if let owner { tab.record?["owner"] = ["pid": owner, "name": "rex-duo-helper.exe"] as JSONObject }
            tab.front = ["child": shell, "foreground": beacon, "ancestors": [shell]]
            return tab
        }
        var t = tab(owner: 8)
        #expect(await run(t, windows: true) == 0)
        #expect(t.typed == ["ab\r"])
        for owner in [nil, 9] {
            t = tab(owner: owner)
            #expect(await run(t, windows: true, within: 0.2) == nil)
            #expect(t.typed.isEmpty)
        }
    }

    @Test func theCommandsHoldNoCodeAndTheScriptIsTheRepositorys() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Relay/allow-agents.sh")
        let script = try #require(AllowCommand.script())
        if let source = try? String(contentsOf: file, encoding: .utf8) { #expect(script == source) }
        #expect(AllowCommand.unix(script: script) == ["/bin/sh", "-c", script, "rexduo-setup"])
        #expect(script.contains("allow-agents --setup-nonce-file"))
        let windows = AllowCommand.windowsText
        #expect(windows.contains(#"'Programs\\#(Brand.beaconName)\rex-duo-helper.exe'"#) && windows.contains("allow-agents --setup-nonce-console"))
        #expect(windows.utf8.allSatisfy { $0 < 0x80 })
    }

    // MARK: Settings

    @Test func settingsOffersToTakeItBackOnlyWhereItWasGiven() {
        var facts = ComputerFacts(name: "desk", version: "0.12.0")
        #expect(!ComputerStatus.make(facts).menu.contains(.agentAccess))
        facts.hasAccess = true
        #expect(ComputerStatus.make(facts).menu == [.sendTest, .showDetails, .agentAccess, .reinstall, .remove])
        facts.choice = false
        #expect(ComputerStatus.make(facts).menu == [.showDetails, .agentAccess, .remove])
        // Nothing can be asked of it then.
        facts.online = false
        #expect(ComputerStatus.make(facts).menu.isEmpty)
        #expect(NotificationCopy.agentAccess(name: "desk", failed: true).message.contains("still"))
    }
}

/// An answer as text: what of the Markdown stays, and that it can be drawn at any length.
@MainActor
struct AnswerTextTests {
    private let style = AnswerStyle(theme: ThemeStore.fallback, size: .large)

    @Test func theBlocksOfAnAnswer() {
        let a = AnswerText("""
        # Title
        One **bold** `code`
        next line

        - a
          - b
        3. c

        ```swift
        let a = 1

        let b = 2
        ```

        | A | B | C |
        |---|---|---|
        | 1 |   | 3 |

        > said
        """)
        #expect(a.blocks.map(\.kind) == [.heading(1), .paragraph, .paragraph, .paragraph, .paragraph, .code, .row(header: true), .row(header: false), .paragraph])
        #expect(a.blocks[1].text == "One bold code\nnext line")
        #expect(a.blocks[1].runs.first { $0.text == "bold" }?.bold == true && a.blocks[1].runs.first { $0.text == "code" }?.code == true)
        #expect(a.blocks[2...4].map(\.marker) == ["•", "•", "3."])
        #expect(a.blocks[2...4].map(\.depth) == [1, 2, 1])
        #expect(a.blocks[5].text == "let a = 1\n\nlet b = 2")
        #expect(a.blocks[6].text == "A | B | C")
        #expect(a.blocks[7].text.filter { $0 == "|" }.count == 2 && a.blocks[7].text.hasSuffix("3"))
        #expect(a.blocks[8].quoted)
    }

    @Test func onlyWebAddressesAreLinksAndAnImageIsOnlyNamed() {
        let a = AnswerText("[a](https://example.com/x) [b](javascript:alert(1)) [c](file:///etc/hosts) [d](src/a.swift) ![pic](https://example.com/i.png) [e](tel:123)")
        #expect(a.blocks.flatMap(\.runs).compactMap(\.link).map(\.absoluteString) == ["https://example.com/x", "https://example.com/i.png"])
        #expect(a.blocks[0].text.contains("Image: pic"))
        #expect(a.blocks[0].text.contains("b") && a.blocks[0].text.contains("d"))
        #expect(AnswerLink(URL(string: "https://example.com/x")!).host == "example.com")
        #expect(AnswerLink(URL(string: "http://localhost:5173/")!).host == nil)
        // The host shown is the one the browser goes to, not a name in front of it.
        #expect(AnswerLink(URL(string: "https://bank.example@evil.example/")!).host == "evil.example")
    }

    @Test func whatHidesOrTurnsTextIsTakenOut() {
        #expect(AnswerText.clean("a\u{1B}[31mb\u{202E}c\u{2066}d\r\ne\rf\tg\u{0}") == "a[31mbcd\ne\nf\tg")
        #expect(AnswerText("<b>hi</b> <!-- note -->").blocks[0].text.contains("<b>hi</b>"))
        // Markdown that says nothing is shown as it came.
        #expect(AnswerText("> > >").blocks.map(\.text) == ["> > >"])
    }

    @Test func aLongAnswerIsDrawnInShortPiecesAndCopiedWhole() {
        let prose = String(repeating: "word ", count: 8000).trimmingCharacters(in: .whitespaces)
        let line = String(repeating: "x", count: 9000)
        let emoji = String(repeating: "👩‍👩‍👧", count: 900)
        // One character each, as far as Unicode goes: marks of one unit, and of two at odd places.
        let marks = "e" + String(repeating: "\u{0301}", count: 9000), pairs = "ee" + String(repeating: "\u{1D165}", count: 4000)
        for (source, whole) in [(prose, prose), ("```\n\(line)\nend\n```", line + "\nend"), (emoji, emoji), (marks, marks), (pairs, pairs)] {
            let made = AnswerLayout.make(AnswerText(source), style).text
            let text = made.string as NSString
            var at = 0, longest = 0
            while at < text.length {
                let r = text.paragraphRange(for: NSRange(location: at, length: 0))
                longest = max(longest, r.length)
                at = r.upperBound
            }
            #expect(longest <= AnswerLayout.longest + 32)
            #expect(AnswerLayout.plain(made, NSRange(location: 0, length: made.length)) == whole)
        }
    }

    @Test func theLayoutStopsWithTheSheet() async {
        let answer = AnswerText(String(repeating: "word and `code` in **bold** text.\n\n", count: 1900)), style = style
        let whole = AnswerLayout.make(answer, style).text.length
        let stopped = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return AnswerLayout.make(answer, style).text.length
        }
        #expect(await stopped.value < whole / 2)
        let sheet = Task { await AnswerLayout.made(answer, style)?.text.length }
        sheet.cancel()
        #expect(await sheet.value == nil)
        #expect(await AnswerLayout.made(answer, style)?.text.length == whole)
    }

    @Test func theLongestAnswersAreReadyInAMoment() {
        for source in [String(repeating: "*a*b", count: 16_000), String(repeating: "word and `code` in **bold** text. ", count: 1900),
                       String(repeating: "- item\n", count: 9000), "|a|b|\n|-|-|\n" + String(repeating: "|1|2|\n", count: 10_000),
                       "```\n" + String(repeating: "let a = 1\n", count: 6500) + "```", String(repeating: "[", count: 65_000)] {
            let start = ContinuousClock.now
            let answer = AnswerText(source)
            let made = AnswerLayout.make(answer, style).text
            let took = ContinuousClock.now - start
            #expect(made.length > 0)
            #expect(took < .seconds(4), "\(source.prefix(12)): \(took)")
            print("ANSWER_TIME \(source.prefix(12).debugDescription) \(took)")
        }
    }

    /// Scrolls a long answer from end to end, a third of a screen at a time.
    @Test func scrollingALongAnswerStaysQuick() async throws {
        let part = LastAnswerDemo.text + "\n\n" + String(repeating: "A long paragraph with `code` in it. ", count: 90) + "\n\n"
        let made = AnswerLayout.make(AnswerText(String(repeating: part, count: 14)), style)
        let view = AnswerTextView(text: made, style: style, selection: AnswerSelection(), onLink: { _ in }, onReply: nil)
        let window = Hosted.window(view)
        defer { window.isHidden = true }
        let scroll = try await Hosted.eventually { Hosted.views(AnswerUITextView.self, in: window).first }
        #expect(scroll.textLayoutManager != nil)
        try? await Task.sleep(for: .milliseconds(300))
        var steps: [Duration] = []
        for _ in 0..<240 {
            let start = ContinuousClock.now
            scroll.contentOffset.y = min(scroll.contentOffset.y + 260, max(0, scroll.contentSize.height - scroll.bounds.height))
            scroll.layoutIfNeeded()
            CATransaction.flush()
            steps.append(ContinuousClock.now - start)
            try? await Task.sleep(for: .milliseconds(4))
        }
        steps.sort()
        print("ANSWER_SCROLL median \(steps[120]) p95 \(steps[228]) worst \(steps[239]) at \(scroll.contentOffset.y) of \(scroll.contentSize.height)")
        #expect(steps[120] < .milliseconds(16))
    }
}

/// Draws the sheet in each state, to be looked at (`answer-shots` in the test host's temporary folder).
@MainActor
struct LastAnswerShotsTests {
    @Test(arguments: [false, true])
    func everyState(dark: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("answer-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: "answer-shots-\(UUID().uuidString)"))
        let prefs = Prefs(defaults: defaults)
        prefs.systemScheme = dark ? .dark : .light
        let server = ServerConnection(config: ServerConfig(name: "studio", url: "https://studio-rex.tail1234.ts.net"), prefs: prefs,
                                      notifier: AgentNotifier(), deviceID: "a1b2c3d4")
        let sizes: [(String, CGSize, UIContentSizeCategory)] = [
            ("phone", CGSize(width: 402, height: 820), .large), ("folded", CGSize(width: 382, height: 720), .large),
            ("open", CGSize(width: 820, height: 640), .large), ("small-window", CGSize(width: 320, height: 480), .large),
            ("largest-type", CGSize(width: 402, height: 820), .accessibilityExtraExtraExtraLarge),
        ]
        for (name, size, category) in sizes {
            for state in ["text", "cut", "ask", "allowing", "failed", "moved"] {
                let look = LastAnswer(place: LastAnswerTests.place, agent: "Claude", detail: "studio › web-app › filters", computer: "studio",
                                      parts: LastAnswerDemo.parts(state))
                look.start()
                if state == "allowing" { look.allow() } else { await look.work?.value }
                defer { look.close() }
                let window = Hosted.window(LastAnswerSheet(model: look, server: server, prefs: prefs, onReply: { _ in }, onPane: {}, onClose: {}), size: size, category: category)
                window.overrideUserInterfaceStyle = dark ? .dark : .light
                try? await Task.sleep(for: .milliseconds(700))
                if state == "text" {
                    _ = await eventually { !Hosted.views(AnswerUITextView.self, in: window).isEmpty }
                    let view = try #require(Hosted.views(AnswerUITextView.self, in: window).first)
                    #expect(view.contentSize.width <= view.bounds.width + 1)
                }
                let image = UIGraphicsImageRenderer(size: size).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                try #require(image.pngData()).write(to: folder.appendingPathComponent("\(name)-\(state)-\(dark ? "dark" : "light").png"))
                window.isHidden = true
            }
        }
    }
}
