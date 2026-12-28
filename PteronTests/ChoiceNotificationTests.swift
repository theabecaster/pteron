import Foundation
import GlanceModel
import RexKit
import Testing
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
                         body: String = "Run a command?\nnpm test\n/app") -> PushActionResponse {
        PushActionResponse(action: action, request: "note-1", delivered: delivered, title: "Claude · api", subtitle: "work", body: body, thread: Base.address, info: info)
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
        let rig: Base.Rig

        init(servers: [PushAction.Server] = Base.servers, locked: Bool = false, held: Base.HeldLimits? = nil) {
            rig = Base.Rig(held: held, locked: locked)
            var model = rig.model(servers)
            model.choose = { ask, role, shown, computer, mayLeave in
                self.asked.append("\(role) \(ask) \(computer)")
                self.shown.append(shown)
                if self.slow { await withCheckedContinuation { self.held = $0 } }
                if self.leaves {
                    guard mayLeave() else { return .unreached }
                    self.left += 1
                }
                if self.holds { await withCheckedContinuation { self.held = $0 } }
                return self.end
            }
            rig.actions.attach(model)
        }
    }

    // MARK: The categories

    /// Hazard 9. A Double Tap on the watch runs the first action that isn't destructive: that is Deny.
    @Test func denyIsFirstAndNothingLastingIsOffered() throws {
        let category = try #require(AppDelegate.notificationCategories.first { $0.identifier == "AGENT_CHOICE" })
        #expect(category.actions.map(\.identifier) == ["DENY", "ALLOW_ONCE"] && category.actions.map(\.title) == ["Deny", "Allow Once"])
        #expect(category.actions.first { !$0.options.contains(.destructive) }?.identifier == "DENY")
        #expect(category.actions.allSatisfy { $0.options == [.authenticationRequired] })
        for plain in ["AGENT_PICK", "QUESTION"] {
            #expect(try #require(AppDelegate.notificationCategories.first { $0.identifier == plain }).actions.isEmpty, "\(plain)")
        }
        #expect(PushAction.role("DENY") == .deny && PushAction.role("ALLOW_ONCE") == .allow)
        for other in ["ENTER", "REPLY", "ALLOW", "", UNNotificationDefaultActionIdentifier] { #expect(PushAction.role(other) == nil) }
        #expect(PushRegistration.version == 4)
    }

    // MARK: Which request

    /// Hazard 10: the request is the notification's own, and never one found by its pane.
    @Test func theAnswerGoesToTheNotificationsOwnRequest() async {
        for (action, role) in [(PushAction.allowOnce, "allow"), (PushAction.deny, "deny")] {
            let w = World()
            await w.rig.handle(Self.response(action))
            #expect(w.asked == ["\(role) \(AgentChoiceTests.id) \(Base.serverID)"])
            #expect(w.shown == ["Run a command?\nnpm test\n/app"], "the notification's own words, to be compared")
            #expect(w.rig.seen.removed == [["note-1"]] && w.rig.seen.replaced.isEmpty && w.rig.seen.handled == 1)
            #expect(w.rig.seen.log.first == "begin" && w.rig.seen.log.last == "end")
            // Nothing is ever typed for it.
            #expect(w.rig.channel?.calls.isEmpty == true)
        }
    }

    @Test func aNotificationThatNamesNoRequestOrNoOneComputerAnswersNothing() async {
        let two = Base.servers + [PushAction.Server(id: "other", url: Base.address, hostName: nil)]
        for (servers, ask) in [(Base.servers, nil), (Base.servers, "../../x"), ([], AgentChoiceTests.id), (two, AgentChoiceTests.id)] as [([PushAction.Server], String?)] {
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
            (.ended, "Already answered.", true), (.unsure, "It may have been answered. Look in the pane.", false),
            (.onlyInPane, "Not sent. Open Pteron to see the request.", true), (.unreached, NotificationCopy.choiceUnreached, true),
            (.notAllowed, NotificationCopy.actionLocked, true),
        ]
        for (end, words, isOpen) in ends {
            let w = World()
            w.end = end
            await w.rig.handle(Self.response())
            #expect(w.rig.seen.removed.isEmpty && w.rig.seen.replaced.map(\.body) == [words], "\(end)")
            let back = w.rig.seen.replaced.first
            #expect(back?.identifier == "note-1" && (back?.info["ask"] != nil) == isOpen, "\(end)")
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
            try #require(await Hosted.settle { w.held != nil })
            try #require(w.rig.seen.expire)()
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
            try #require(await Hosted.settle { w.held != nil })
            if system { try #require(w.rig.seen.expire)() } else { await held.release() }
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
        #expect(Set(back?.info.keys.map { $0 } ?? []).isSubset(of: ["server", "session_id", "window_id", "block_id", "ask"]))
    }

    // MARK: The words that were shown

    /// The gateway carries the words, and the signature doesn't cover them. Only Beacon's own text, whole and
    /// with one such decision, is answered; everything else sends nothing.
    @Test func onlyTheWordsBeaconHasAreAnswered() throws {
        func made(_ o: JSONObject) throws -> AgentChoice { try #require(AgentChoice(o)) }
        let shown = "Run the tests\nnpm test\nIn /app", choice = try made(AgentChoiceTests.permission(["notice": shown]))
        func verdict(_ role: AgentChoice.Decision.Role = .allow, _ text: String = shown, _ read: ChoiceRead) -> ChoiceNotice {
            ChoiceNotice(role, shown: text, read: read)
        }
        #expect(choice.whole)
        #expect(verdict(.choice(choice)) == .answer(choice, decision: "d0") && verdict(.deny, .choice(choice)) == .answer(choice, decision: "d1"))
        for role in [AgentChoice.Decision.Role.allow, .deny] {
            // Other text, down to one space.
            for other in ["", "Run the tests\nls\nIn /app", shown + " ", shown + "\n", "Run the tests", "Run a command?\nnpm test\n/app"] {
                #expect(verdict(role, other, .choice(choice)) == .sheet(.onlyInPane), "\(other)")
            }
            // Not whole.
            let cut = try made(AgentChoiceTests.permission(["whole": false, "notice": shown]))
            #expect(verdict(role, .choice(cut)) == .sheet(.onlyInPane))
            // Beacon says nothing that may stand in a notification.
            for notice: Any in [NSNull(), 3, ""] {
                #expect(verdict(role, "", .choice(try made(AgentChoiceTests.permission(["notice": notice])))) == .sheet(.onlyInPane))
            }
            // No decision of that role, or two.
            for roles in [["allow_always"], ["allow", "allow", "deny", "deny"]] {
                #expect(verdict(role, .choice(try made(AgentChoiceTests.permission(roles: roles, ["notice": shown])))) == .sheet(.onlyInPane), "\(roles)")
            }
            #expect(verdict(role, .none) == .sheet(.ended), "the request is gone")
            #expect(verdict(role, .unreached) == .sheet(.unreached), "no connection")
            #expect(verdict(role, .onlyInPane) == .sheet(.onlyInPane) && verdict(role, .notAllowed) == .sheet(.notAllowed))
        }
        // Written with other characters that Swift calls equal.
        let accent = try made(AgentChoiceTests.permission(["notice": "cat caf\u{E9}"]))
        #expect(verdict(.allow, "cat cafe\u{301}", .choice(accent)) == .sheet(.onlyInPane))
        #expect(verdict(.allow, "cat caf\u{E9}", .choice(accent)) == .answer(accent, decision: "d0"))
    }

    // MARK: The app's half

    private func model() throws -> AppModel {
        AppModel(prefs: Prefs(defaults: try #require(UserDefaults(suiteName: "choices-\(UUID().uuidString)"))), connect: false)
    }

    /// A computer that isn't the app's, the sample one, and any while Require Face ID is on: nothing is even asked.
    @Test func theAppAnswersOnlyForItsOwnComputers() async throws {
        let model = try model()
        #expect(await model.answerChoice(AgentChoiceTests.id, .allow, shown: "", on: UUID().uuidString, mayLeave: { true }) == .unreached)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"), prefs: model.prefs,
                                      notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers = [server]
        model.prefs.requireFaceID = true
        #expect(await model.answerChoice(AgentChoiceTests.id, .allow, shown: "", on: server.id.uuidString, mayLeave: { true }) == .unreached)
    }
}
