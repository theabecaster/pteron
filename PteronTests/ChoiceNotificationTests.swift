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

    static func response(_ action: String = PushAction.allowOnce, delivered: Date = Base.delivered, info: [String: String] = info) -> PushActionResponse {
        PushActionResponse(action: action, request: "note-1", delivered: delivered, title: "Claude · api", subtitle: "work", thread: Base.address, info: info)
    }

    @MainActor
    final class World {
        var asked: [String] = []
        var end = ChoiceEnd.sent
        /// Whether the answer got as far as leaving.
        var leaves = true
        var left = 0
        var held: CheckedContinuation<Void, Never>?
        var holds = false
        let rig: Base.Rig

        init(servers: [PushAction.Server] = Base.servers, locked: Bool = false, held: Base.HeldLimits? = nil) {
            rig = Base.Rig(held: held, locked: locked)
            var model = rig.model(servers)
            model.choose = { ask, role, computer, mayLeave in
                self.asked.append("\(role) \(ask) \(computer)")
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

    /// Hazards 12 and 13: what isn't certain is said, and only a request nothing was sent for opens again.
    @Test func eachEndHasItsWords() async {
        let ends: [(ChoiceEnd, String, Bool)] = [
            (.ended, "Already answered.", false), (.unsure, "It may have been answered. Look in the pane.", false),
            (.onlyInPane, "Answer this one in the pane.", false), (.unreached, NotificationCopy.choiceUnreached, true),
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

    /// Hazard 14: Require Face ID came on after the notification did.
    @Test func withRequireFaceIDNothingLeavesAndNoWordsComeBack() async {
        let w = World(locked: true)
        await w.rig.handle(Self.response())
        #expect(w.left == 0 && w.rig.seen.removed.isEmpty)
        let back = w.rig.seen.replaced.first
        #expect(back?.title != "Claude · api" && back?.info["ask"] == AgentChoiceTests.id)
        #expect(Set(back?.info.keys.map { $0 } ?? []).isSubset(of: ["server", "session_id", "window_id", "block_id", "ask"]))
    }

    // MARK: The app's half

    private func model() throws -> AppModel {
        AppModel(prefs: Prefs(defaults: try #require(UserDefaults(suiteName: "choices-\(UUID().uuidString)"))), connect: false)
    }

    /// A computer that isn't the app's, the sample one, and any while Require Face ID is on: nothing is even asked.
    @Test func theAppAnswersOnlyForItsOwnComputers() async throws {
        let model = try model()
        #expect(await model.answerChoice(AgentChoiceTests.id, .allow, on: UUID().uuidString, mayLeave: { true }) == .unreached)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"), prefs: model.prefs,
                                      notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers = [server]
        model.prefs.requireFaceID = true
        #expect(await model.answerChoice(AgentChoiceTests.id, .allow, on: server.id.uuidString, mayLeave: { true }) == .unreached)
    }
}
