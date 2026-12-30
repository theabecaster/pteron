import Foundation
import GlanceModel
@testable import RexKit
import Testing
import UIKit
import UserNotifications
@testable import Pteron

/// Deny and Allow Once on a request's notification: which request they answer, and what the notification
/// becomes. The way to Beacon is a stand-in (`AppModel.answerChoice` is tested in `ChoiceLookTests`).
@MainActor
struct ChoiceNotificationTests {
    typealias Base = NotificationActionsTests

    /// The payload's own fields, as Beacon sends them for a request the notification shows whole.
    static let info: [String: String] = ["server": Base.address, "session_id": "session:1", "window_id": "window:1",
                                         "block_id": "block:1a", "ask": AgentChoiceTests.id]

    static func response(_ action: String = PushAction.allowOnce, delivered: Date = Base.delivered, info: [String: String] = info,
                         title: String = "Claude · api", subtitle: String = "work", body: String = "Run a command?\nnpm test\n/app") -> PushActionResponse {
        PushActionResponse(action: action, request: "note-1", delivered: delivered, title: title, subtitle: subtitle, body: body, thread: Base.address, info: info)
    }

    @MainActor
    final class World {
        var asked: [String] = []
        var shown: [String] = []
        var end = ChoiceEnd.sent
        /// Whether the answer got as far as leaving.
        var leaves = true
        /// Beacon takes its time to say what is asked: the hold comes before the answer would leave.
        var slow = false
        var left = 0
        var held: CheckedContinuation<Void, Never>?
        var holds = false
        /// Whether the iPhone shows the notification whole.
        var room = true
        let rig: Base.Rig

        init(servers: [PushAction.Server] = Base.servers, locked: Bool = false, held: Base.HeldLimits? = nil) {
            rig = Base.Rig(held: held, locked: locked)
            var model = rig.model(servers)
            model.choose = { ask, role, shown, mayLeave in
                self.asked.append("\(role) \(ask.id) \(ask.computer) \(ask.session) \(ask.block)")
                self.shown.append(shown)
                if self.slow { await withCheckedContinuation { self.held = $0 } }
                if self.leaves {
                    guard mayLeave() else { return .unreached }
                    self.left += 1
                }
                if self.holds { await withCheckedContinuation { self.held = $0 } }
                return self.end
            }
            model.showsWhole = { self.room }
            rig.actions.attach(model)
        }
    }

    // MARK: Whether it was shown whole

    static func room(_ text: UIContentSizeCategory = .large, _ width: CGFloat = 402, _ height: CGFloat = 874) -> NotificationRoom {
        NotificationRoom(text: text, screen: CGSize(width: width, height: height))
    }

    /// Up to the standard text size, on a screen that is known to have the room. The app may read the other screen of a Duo
    /// than the notification was on, so both give the same answer.
    @Test(arguments: [
        ("iPhone 17", 402.0, 874.0, true), ("iPhone 17e", 390, 844, true), ("iPhone 16", 393, 852, true), ("iPhone 17 Pro Max", 440, 956, true),
        ("iPhone SE", 375, 667, true), ("Duo folded", 461, 678, true), ("simulated Duo folded", 466, 678, true), ("Duo open", 669, 951, true), ("Duo open, on its side", 951, 669, true),
        ("iPhone 13 mini", 375, 812, false), ("zoomed", 320, 693, false), ("zoomed SE", 320, 568, false), ("a smaller screen", 400, 582, false),
        ("another smaller screen", 574, 816, false), ("iPad mini", 744, 1133, false), ("nothing readable", 0, 0, false),
    ])
    func onlyAScreenKnownToHaveTheRoomCounts(_ name: String, width: Double, height: Double, whole: Bool) {
        for text in [UIContentSizeCategory.extraSmall, .medium, .large] { #expect(Self.room(text, width, height).showsWhole == whole, "\(text.rawValue)") }
        for text in [UIContentSizeCategory.extraLarge, .extraExtraExtraLarge, .accessibilityMedium, .accessibilityExtraExtraExtraLarge, .unspecified] {
            #expect(!Self.room(text, width, height).showsWhole, "\(text.rawValue)")
        }
    }

    /// Relay/fixtures/whole.json: Beacon's tests count the same texts and get the same.
    @Test func theLinesOfARequestAreCountedAsBeaconDoes() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Relay/fixtures/whole.json")
        let all = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? JSONObject)
        #expect(all["rooms"] as? [[Int]] == NotificationRoom.rooms.map { [$0.lines, $0.columns] })
        #expect(all["title"] as? Int == NotificationRoom.title && all["subtitle"] as? Int == NotificationRoom.subtitle)
        let texts = all.arr("texts")
        #expect(texts.count > 20)
        for one in texts {
            let text = try #require(one.str("text")), lines = try #require(one["lines"] as? [Any]).map { $0 as? Int }
            #expect(NotificationRoom.rooms.map { NotificationRoom.lines(text, of: $0.columns) } == lines, "\(text)")
            #expect(NotificationRoom.holds(title: "", subtitle: "", body: text) == zip(lines, NotificationRoom.rooms).allSatisfy { count, room in count.map { $0 <= room.lines } ?? false }, "\(text)")
        }
    }

    /// Nothing is even asked, and a tap opens the sheet. Deny allows nothing, so it goes through.
    @Test func allowIsRefusedWhereTheTextMayBeCut() async {
        let w = World()
        w.room = false
        await w.rig.handle(Self.response())
        #expect(w.asked.isEmpty && w.left == 0 && w.rig.seen.removed.isEmpty)
        #expect(w.rig.seen.replaced.map(\.body) == ["Not sent. Open \(Brand.appName) to see the request."])
        #expect(w.rig.seen.replaced.first?.info["ask"] == AgentChoiceTests.id && w.rig.seen.replaced.first?.category == PushAction.plain)
        let d = World()
        d.room = false
        await d.rig.handle(Self.response(PushAction.deny))
        #expect(d.left == 1 && d.rig.seen.removed == [["note-1"]])
    }

    /// The text size changes while Beacon is asked.
    @Test func theRoomIsLookedAtAgainBeforeTheAnswerLeaves() async throws {
        let held = Base.HeldLimits(), w = World(held: held)
        w.slow = true
        let tap = Task { await w.rig.handle(Self.response()) }
        try #require(await eventually { w.held != nil })
        w.room = false
        w.held?.resume()
        await tap.value
        await held.release()
        #expect(w.left == 0 && w.rig.seen.removed.isEmpty && w.rig.seen.replaced.map(\.body) == [NotificationCopy.choiceNotSent])
    }

    /// The title came through the gateway as it is, and a later Beacon may send more.
    @Test func allowIsRefusedForTextsOverWhatWasMeasured() async {
        func allows(title: String = "Claude · api", subtitle: String = "work", body: String = "ls") async -> Bool {
            let w = World()
            await w.rig.handle(Self.response(title: title, subtitle: subtitle, body: body))
            #expect(w.asked.count == w.left && (w.left == 1) == w.rig.seen.replaced.isEmpty)
            return w.left == 1
        }
        func n(_ count: Int) -> String { String(repeating: "n", count: count) }
        #expect(await allows(title: n(22), subtitle: n(20), body: "Create a, or mark it as changed now\ntouch a\nIn ~/app"))
        #expect(await allows(title: "Codex · " + n(11) + "…", subtitle: "漢字", body: "aé\nb\nc\nd"))
        // The last ones an older Beacon still sent: its limit was 100 columns and 6 lines.
        let over: [(String, String, String)] = [
            (n(23), "", "ls"), (String(repeating: "W", count: 12), "", "ls"), ("a\nb", "", "ls"), ("a😀", "", "ls"), ("﷽", "", "ls"),
            ("", n(21), "ls"), ("", "a\nb", "ls"), ("", "", "ls e\u{301}"), ("", "", "ls \u{202e}x"),
            ("", "", n(27)), ("", "", String(repeating: "W", count: 14)), ("", "", "a\nb\nc\nd\n"), ("", "", "a\nb\nc\nd\ne"),
        ]
        for (title, subtitle, body) in over {
            #expect(await !allows(title: title, subtitle: subtitle, body: body), "\(title) \(subtitle) \(body)")
        }
    }

    // MARK: The categories

    /// Where Allow Once would be refused it isn't offered. Everything else stays.
    @Test func allowOnceIsLeftOutWhereItWouldBeRefused() throws {
        let some = AppDelegate.notificationCategories(allows: false), all = AppDelegate.notificationCategories(allows: true)
        #expect(some.first { $0.identifier == "AGENT_CHOICE" }?.actions.map(\.identifier) == ["SHOW", "DENY"])
        #expect(some.count == all.count && some.symmetricDifference(all).allSatisfy { $0.identifier == "AGENT_CHOICE" })
    }

    /// The order and the marks decide what a Double Tap on Apple Watch does: it runs the first action that isn't
    /// destructive. That has to be Show, which only opens the app. Were Show marked as destructive it would be Deny, and
    /// with Deny marked as well it would be Allow Once, so neither may ever be, with Allow Once offered or not.
    @Test func aDoubleTapOnARequestIsShowAndNeverAnAnswer() throws {
        for (allows, order) in [(true, ["SHOW", "DENY", "ALLOW_ONCE"]), (false, ["SHOW", "DENY"])] {
            let actions = try #require(AppDelegate.notificationCategories(allows: allows).first { $0.identifier == "AGENT_CHOICE" }).actions
            #expect(actions.map(\.identifier) == order)
            for action in actions.prefix(2) { #expect(!action.options.contains(.destructive), "\(action.identifier)") }
        }
    }

    /// Hazard 9.
    @Test func showIsFirstAndNothingLastingIsOffered() throws {
        let category = try #require(AppDelegate.notificationCategories().first { $0.identifier == "AGENT_CHOICE" })
        #expect(category.actions.map(\.identifier) == ["SHOW", "DENY", "ALLOW_ONCE"] && category.actions.map(\.title) == ["Show", "Deny", "Allow Once"])
        #expect(category.actions.dropFirst().allSatisfy { $0.options == [.authenticationRequired] })
        for plain in ["AGENT_PICK", "QUESTION"] {
            let found = AppDelegate.notificationCategories().first { $0.identifier == plain }
            #expect(found?.actions.isEmpty == true, "\(plain)")
        }
        #expect(PushAction.role("DENY") == .deny && PushAction.role("ALLOW_ONCE") == .allow)
        for other in ["ENTER", "REPLY", "ALLOW", "", UNNotificationDefaultActionIdentifier] { #expect(PushAction.role(other) == nil) }
        #expect(PushRegistration.version == 6)
    }

    // MARK: Which request

    /// Hazard 10: the request is the notification's own, and never one found by its pane.
    @Test func theAnswerGoesToTheNotificationsOwnRequest() async {
        for (action, role) in [(PushAction.allowOnce, "allow"), (PushAction.deny, "deny")] {
            let w = World()
            await w.rig.handle(Self.response(action))
            #expect(w.asked == ["\(role) \(AgentChoiceTests.id) \(Base.serverID) session:1 block:1a"])
            #expect(w.shown == ["Run a command?\nnpm test\n/app"], "the notification's own words, to be compared")
            #expect(w.rig.seen.removed == [["note-1"]] && w.rig.seen.replaced.isEmpty && w.rig.seen.handled == 1)
            #expect(w.rig.seen.log == ["begin", "remove", "end", "handled"])
            // Nothing is ever typed for it.
            #expect(w.rig.channel?.calls.isEmpty == true)
        }
    }

    @Test func aNotificationThatNamesNoRequestOrNoOneComputerAnswersNothing() async {
        let two = Base.servers + [PushAction.Server(id: "other", url: Base.address, hostName: nil)]
        let cases: [([PushAction.Server], String?)] = [(Base.servers, nil), (Base.servers, "../../x"), ([], AgentChoiceTests.id), (two, AgentChoiceTests.id)]
        for (servers, ask) in cases {
            var info = Self.info
            info["ask"] = ask
            let w = World(servers: servers)
            await w.rig.handle(Self.response(info: info))
            #expect(w.asked.isEmpty && w.rig.seen.replaced.map(\.body) == [NotificationCopy.choiceUnreached], "\(ask ?? "none") \(servers.count)")
        }
    }

    // MARK: What becomes of it

    /// Hazards 12 and 13: what isn't certain is said. A tap opens the sheet, unless an answer may have arrived.
    @Test func eachEndHasItsWords() async {
        let ends: [(ChoiceEnd, String, Bool)] = [
            (.answered, "Already answered.", false), (.ended, "No longer waiting. Check the pane.", false), (.waits, "Answer this one in the pane.", false),
            (.unsure, "It may have been answered. Look in the pane.", false),
            (.onlyInPane, "Not sent. Open \(Brand.appName) to see the request.", true), (.unreached, NotificationCopy.choiceUnreached, true),
            (.notAllowed, NotificationCopy.actionLocked, true),
        ]
        for (end, words, isOpen) in ends {
            let w = World()
            w.end = end
            await w.rig.handle(Self.response())
            #expect(w.rig.seen.removed.isEmpty && w.rig.seen.replaced.map(\.body) == [words], "\(end)")
            let back = w.rig.seen.replaced.first
            #expect(back?.identifier == "unsent-note-1" && (back?.info["ask"] != nil) == isOpen, "\(end)")
            // A tap still finds the pane, and never a button.
            #expect(back?.info["block_id"] == "block:1a")
        }
    }

    /// iOS may hand the same tap over twice.
    @Test func theSameTapAnswersOnce() async {
        let w = World()
        await w.rig.handle(Self.response())
        await w.rig.handle(Self.response())
        #expect(w.asked.count == 1 && w.rig.seen.removed.count == 1 && w.rig.seen.replaced.isEmpty && w.rig.seen.handled == 2)
    }

    /// The system's time runs out: what had left may have arrived, and what hadn't never leaves.
    @Test func outOfTimeSaysWhatIsKnown() async throws {
        for leaves in [true, false] {
            let held = Base.HeldLimits(), w = World(held: held)
            w.holds = true
            w.leaves = leaves
            let tap = Task { await w.rig.handle(Self.response()) }
            try #require(await eventually { w.held != nil })
            let expire = try #require(w.rig.seen.expire)
            expire()
            #expect(w.rig.seen.posted.map(\.body) == [leaves ? ChoiceCopy.unsure : NotificationCopy.choiceUnreached], "\(leaves)")
            #expect((w.rig.seen.posted.first?.info["ask"] == nil) == leaves && w.rig.seen.handled == 1)
            w.held?.resume()
            await tap.value
            await held.release()
            // The late end changes nothing any more.
            #expect(w.rig.seen.removed.isEmpty && w.rig.seen.replaced.isEmpty && w.rig.seen.posted.count == 1, "\(leaves)")
        }
    }

    /// Beacon's own text comes only after the action's limit, or the system's, is over: nothing leaves.
    @Test func aSlowReadSendsNothing() async throws {
        for system in [true, false] {
            let held = Base.HeldLimits(), w = World(held: held)
            w.slow = true
            let tap = Task { await w.rig.handle(Self.response()) }
            try #require(await eventually { w.held != nil })
            let expire = try #require(w.rig.seen.expire)
            if system { expire() } else { await held.release() }
            await tap.value
            w.held?.resume()
            for _ in 0..<50 { await Task.yield() }
            await held.release()
            #expect(w.left == 0 && w.rig.seen.removed.isEmpty, "\(system)")
            let told = w.rig.seen.posted + w.rig.seen.replaced
            #expect(told.map(\.body) == [NotificationCopy.choiceUnreached] && told.first?.info["ask"] == AgentChoiceTests.id, "\(system)")
        }
    }

    /// Hazard 14: Require Face ID came on after the notification did.
    @Test func withRequireFaceIDNothingLeavesAndNoWordsComeBack() async {
        let w = World(locked: true)
        await w.rig.handle(Self.response())
        #expect(w.left == 0 && w.rig.seen.removed.isEmpty)
        let back = w.rig.seen.replaced.first
        #expect(back?.title != "Claude · api" && back?.info["ask"] == AgentChoiceTests.id)
        #expect(Set(back.map { Array($0.info.keys) } ?? []).isSubset(of: ["server", "session_id", "window_id", "block_id", "ask"]))
    }

    /// What comes back of one that only its buttons can answer still opens the pane, also with the words left out.
    @Test func aRequestOfTheNotificationAloneNeverOpensTheSheet() async throws {
        for locked in [false, true] {
            let w = World(locked: locked)
            w.end = .unreached
            await w.rig.handle(Self.response(info: Self.info.merging(["opens": "pane"]) { $1 }))
            #expect(w.left == (locked ? 0 : 1))
            let back = try #require(w.rig.seen.replaced.first)
            let route = try #require(PushRoute(userInfo: back.info))
            #expect(route.ask == nil && route.blockID == "block:1a", "\(locked)")
        }
    }

    // MARK: The words that were shown

    /// The gateway carries the words, and the signature doesn't cover them. Only Beacon's own text, whole and
    /// with one such decision, is answered; everything else sends nothing.
    @Test func onlyTheWordsBeaconHasAreAnswered() throws {
        let shown = "Run the tests\nnpm test\nIn /app"
        func choice(_ more: JSONObject, roles: [String] = ["allow", "deny"]) throws -> ChoiceRead {
            .choice(try #require(AgentChoice(AgentChoiceTests.permission(roles: roles, more: more))))
        }
        func verdict(_ role: AgentChoice.Decision.Role, _ read: ChoiceRead, shown text: String) -> ChoiceNotice {
            ChoiceNotice(role, shown: text, read: read)
        }
        let good = try #require(AgentChoice(AgentChoiceTests.permission(more: ["notice": shown])))
        #expect(good.whole)
        #expect(verdict(.allow, .choice(good), shown: shown) == .answer(good, decision: "d0"))
        #expect(verdict(.deny, .choice(good), shown: shown) == .answer(good, decision: "d1"))
        let cut = try choice(["whole": false, "notice": shown])
        let none = try choice(["notice": shown], roles: ["allow_always"])
        let two = try choice(["notice": shown], roles: ["allow", "allow", "deny", "deny"])
        for role in [AgentChoice.Decision.Role.allow, .deny] {
            // Other text, down to one space.
            for other in ["", "Run the tests\nls\nIn /app", shown + " ", shown + "\n", "Run the tests", "Run a command?\nnpm test\n/app"] {
                #expect(verdict(role, .choice(good), shown: other) == .sheet(.onlyInPane), "\(other)")
            }
            // Not whole, no decision of that role, and two of them.
            for read in [cut, none, two] { #expect(verdict(role, read, shown: shown) == .sheet(.onlyInPane)) }
            // Beacon says nothing that may stand in a notification.
            for notice in [NSNull(), 3, ""] as [Any] {
                #expect(verdict(role, try choice(["notice": notice]), shown: "") == .sheet(.onlyInPane))
            }
            // The request is gone, there is no connection, and the rest.
            #expect(verdict(role, ChoiceRead.none, shown: shown) == .sheet(.ended))
            #expect(verdict(role, .unreached, shown: shown) == .sheet(.unreached))
            #expect(verdict(role, .onlyInPane, shown: shown) == .sheet(.onlyInPane))
            #expect(verdict(role, .notAllowed, shown: shown) == .sheet(.notAllowed))
        }
        // Written with other characters that Swift calls equal.
        let accent = try choice(["notice": "cat caf\u{E9}"])
        #expect(verdict(.allow, accent, shown: "cat cafe\u{301}") == .sheet(.onlyInPane))
        #expect(verdict(.allow, accent, shown: "cat caf\u{E9}") != .sheet(.onlyInPane))
    }

    // MARK: The app's half

    private func model() throws -> AppModel {
        AppModel(prefs: Prefs(defaults: try #require(UserDefaults(suiteName: "choices-\(UUID().uuidString)"))), connect: false)
    }

    /// A computer that isn't the app's, the sample one, and any while Require Face ID is on: nothing is even asked.
    @Test func theAppAnswersOnlyForItsOwnComputers() async throws {
        let model = try model()
        func ask(_ computer: String) -> PushAction.Ask { .init(id: AgentChoiceTests.id, computer: computer, session: "session:1", block: "block:1a") }
        #expect(await model.answerChoice(ask(UUID().uuidString), .allow, shown: "", mayLeave: { true }) == .unreached)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"), prefs: model.prefs,
                                      notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers = [server]
        model.prefs.requireFaceID = true
        #expect(await model.answerChoice(ask(server.id.uuidString), .allow, shown: "", mayLeave: { true }) == .unreached)
    }

    /// A notification's short connection reads the pane's status after Beacon's "ended". Rex tells it
    /// only to a client that is attached to the session. Every refusal is "not known", never "nothing waits".
    @Test func theShortConnectionAsksThePaneWhetherItWaits() async throws {
        let ask = PushAction.Ask(id: AgentChoiceTests.id, computer: Base.serverID, session: "session:1", block: "block:1a")
        for (state, waits) in [("blocked", true), ("working", false), ("done", false)] {
            let w = try await GlanceActionsTests.World(record: ["id": "", "app": "codex", "state": state])
            defer { w.fake.stop() }
            let short = OneShotHelper(w.server.id, control: RexControl(address: w.address, client: ServerConnection.client(deviceID: "a1b2c3d4")))
            #expect(await short.connect())
            #expect(await short.stillWaits(ask) == waits, "\(state)")
            #expect(w.methods == ["session.attach", GlanceActionsTests.status])
            for method in [GlanceActionsTests.status, "session.attach"] {
                w.fake.onRequest { $0.method == method ? .error(code: "not_found", status: 404) : nil }
                #expect(await short.stillWaits(ask) == nil, "\(method)")
            }
            short.close()
            #expect(await short.stillWaits(ask) == nil, "no connection")
        }
        // What can't be read says nothing, unless another record there waits.
        let blocked: JSONObject = ["id": "a", "state": "blocked"], done: JSONObject = ["id": "b", "state": "done"]
        let replies: [(JSONObject, Bool?)] = [
            ([:], nil), (["records": NSNull()], nil), (["records": "none"], nil), (["records": [JSONObject]()], nil),
            (["records": [["id": "a"] as JSONObject]], nil), (["records": [["id": "a", "state": 3] as JSONObject]], nil),
            (["records": [done, "x"] as [Any]], nil), (["records": ["x", blocked] as [Any]], true), (["records": [done]], false),
        ]
        for (reply, waits) in replies {
            let w = try await GlanceActionsTests.World()
            defer { w.fake.stop() }
            w.fake.reply(GlanceActionsTests.status, reply)
            let short = OneShotHelper(w.server.id, control: RexControl(address: w.address, client: ServerConnection.client(deviceID: "a1b2c3d4")))
            #expect(await short.connect())
            #expect(await short.stillWaits(ask) == waits, "\(reply)")
            short.close()
        }
    }
}
