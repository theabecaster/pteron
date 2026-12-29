import Foundation
import GlanceModel
import RexKit
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// The sheet that answers an agent: what it shows, when its buttons work, and that an answer goes to the
/// request on it or to none. Every request here is made up.
@MainActor
struct ChoiceLookTests {
    /// The app as one look sees it.
    @MainActor
    final class World {
        var allowed: Bool? = true
        var offer = AgentAccess.Offer.all
        var outcome = AllowOutcome.allowed(note: nil)
        var asked: [AgentAccess.Offer] = []
        var reads: [ChoiceRead] = []
        var readCount = 0
        var ends: [ChoiceEnd] = []
        var answered: [(id: String, answer: ChoiceAnswer)] = []
        var held: CheckedContinuation<Void, Never>?
        var holds = false
        var there = true
        /// What the pane says, and how often it was asked.
        var waits: Bool? = false
        var looks = 0
        /// What came first: the answer to an answer, or the look at the pane.
        var order: [String] = []
        var now = ContinuousClock.now
        var sent = 0
        var late: [ChoiceEnd] = []

        func look(_ query: ChoiceQuery = .pane(session: "s1", block: "b1")) -> ChoiceLook {
            let look = ChoiceLook(query: query, agent: "Codex", tab: "api", computer: "desk", parts: .init(
                isAllowed: { self.allowed }, offer: { self.offer },
                allow: { offer, _ in
                    self.asked.append(offer)
                    return self.outcome
                },
                read: { _ in
                    self.readCount += 1
                    return self.reads.isEmpty ? .none : self.reads.removeFirst()
                },
                answer: { choice, answer, mayLeave in
                    if self.holds { await withCheckedContinuation { self.held = $0 } }
                    guard mayLeave() else { return .unreached }
                    self.answered.append((choice.id, answer))
                    self.order.append("answer")
                    return self.ends.isEmpty ? .sent : self.ends.removeFirst()
                },
                stillWaits: {
                    self.looks += 1
                    self.order.append("look")
                    return self.waits
                },
                isThere: { self.there }, now: { self.now }))
            look.onSent = { self.sent += 1 }
            look.onLate = { self.late.append($0) }
            return look
        }

        /// A look at one open request, all the way up and still.
        func asking(_ o: JSONObject = AgentChoiceTests.permission(), _ query: ChoiceQuery = .pane(session: "s1", block: "b1")) async throws -> ChoiceLook {
            reads.append(.choice(try #require(AgentChoice(o))))
            let look = look(query)
            look.cameUp()
            look.start()
            await look.work?.value
            now += .seconds(1)
            return look
        }
    }

    static let allow = ChoiceAnswer.decision("d0")

    // MARK: When the buttons work

    /// Hazard 11. A touch meant for what was there before allows nothing.
    @Test func theButtonsWorkOnceTheSheetStoodStillForHalfASecond() async throws {
        let w = World(), choice = try #require(AgentChoice(AgentChoiceTests.permission()))
        w.reads = [.choice(choice)]
        let look = w.look()
        look.start()
        await look.work?.value
        #expect(look.phase == .asking(choice))
        // Still on its way up.
        w.now += .seconds(5)
        look.answer(Self.allow)
        #expect(look.phase == .asking(choice))
        look.cameUp()
        for wait in [Duration.zero, .milliseconds(499)] {
            w.now += wait
            look.answer(Self.allow)
            #expect(look.phase == .asking(choice) && w.answered.isEmpty, "\(wait)")
        }
        // Its size changed: the wait begins anew.
        look.moved()
        w.now += .milliseconds(499)
        look.answer(Self.allow)
        #expect(w.answered.isEmpty && look.phase == .asking(choice))
        w.now += .milliseconds(1)
        look.answer(Self.allow)
        look.answer(Self.allow)
        await look.work?.value
        #expect(w.answered.map(\.id) == [choice.id] && w.answered.first?.answer == Self.allow && w.sent == 1)
    }

    /// Hazards 10 and 11: another request that is open by now changes nothing on the sheet.
    @Test func theSheetKeepsItsRequestWhateverElseIsOpen() async throws {
        let w = World(), other = try #require(AgentChoice(AgentChoiceTests.permission(id: "ffffffffffffffff")))
        let look = try await w.asking(), first = look.choice
        w.reads = [.choice(other)]
        look.start()
        look.tryAgain()
        await look.work?.value
        #expect(look.choice == first && w.readCount == 1)
        look.answer(Self.allow)
        await look.work?.value
        #expect(w.answered.map(\.id) == [AgentChoiceTests.id])
        // Answered: no other comes by itself.
        #expect(w.readCount == 1 && w.sent == 1)
    }

    // MARK: How it ends

    @Test func eachEndIsSaid() async throws {
        for (end, phase) in [(ChoiceEnd.answered, ChoiceLook.Phase.answered), (.ended, .ended), (.unsure, .unsure), (.onlyInPane, .onlyInPane), (.notAllowed, .permission(problem: nil))] {
            let w = World(), look = try await w.asking()
            w.ends = [end]
            look.answer(Self.allow)
            await look.work?.value
            #expect(look.phase == phase && w.sent == 0, "\(end)")
            // None of them has another try.
            look.tryAgain()
            look.answer(Self.allow)
            await look.work?.value
            #expect(w.answered.count == 1, "\(end)")
        }
    }

    /// Beacon says `ended` also of a request it forgot with a restart. So its pane is asked after that word
    /// came, and nobody is said to have answered. Nothing is offered again.
    @Test func aRequestBeaconDoesntKnowIsWhatItsPaneSays() async throws {
        for (waits, phase, late) in [(false, ChoiceLook.Phase.ended, ChoiceEnd.ended), (true, .onlyInPane, .waits), (nil, .unsure, .unsure)] as [(Bool?, ChoiceLook.Phase, ChoiceEnd)] {
            let w = World(), look = try await w.asking()
            w.waits = waits
            w.ends = [.ended]
            #expect(w.looks == 0)
            look.answer(Self.allow)
            await look.work?.value
            #expect(look.phase == phase && w.order == ["answer", "look"], "\(phase)")
            look.answer(Self.allow)
            look.tryAgain()
            await look.work?.value
            #expect(look.choice == nil && w.answered.count == 1 && w.sent == 0, "\(phase)")

            // From the notification, where Beacon no longer has it.
            w.reads = [.none]
            let opened = w.look(.ask(AgentChoiceTests.id))
            opened.start()
            await opened.work?.value
            #expect(opened.phase == phase && w.looks == 2, "\(phase)")

            // Its sheet was closed meanwhile.
            let closed = try await w.asking()
            w.ends = [.ended]
            closed.answer(Self.allow)
            closed.close()
            await closed.work?.value
            #expect(w.late == [late] && closed.phase == .closed, "\(phase)")
        }
        // Any other end is certain by itself.
        for end in [ChoiceEnd.sent, .answered, .unsure, .unreached, .onlyInPane, .notAllowed] {
            #expect(await end.checked { Issue.record("asked"); return true } == end)
        }
    }

    /// Hazard 12: only the person sends it again, and it is the same answer.
    @Test func whatDidntLeaveWaitsForThePerson() async throws {
        let w = World(), look = try await w.asking()
        w.ends = [.unreached, .sent]
        look.answer(Self.allow)
        await look.work?.value
        let choice = try #require(look.choice)
        #expect(look.phase == .unsent(choice, Self.allow) && w.answered.count == 1)
        look.answer(.decision("d1"))
        #expect(look.phase == .unsent(choice, Self.allow))
        look.tryAgain()
        await look.work?.value
        #expect(w.answered.map(\.answer) == [Self.allow, Self.allow] && w.sent == 1)
    }

    /// Hazard 13, from the notification; a pane that waits for what Beacon doesn't know of; and no connection.
    @Test func whatIsNotOpenIsSaidAsItIs() async throws {
        for (read, query, phase) in [(ChoiceRead.none, ChoiceQuery.ask(AgentChoiceTests.id), ChoiceLook.Phase.ended),
                                     (.none, .pane(session: "s1", block: "b1"), .onlyInPane), (.onlyInPane, .ask(AgentChoiceTests.id), .onlyInPane),
                                     (.notAllowed, .ask(AgentChoiceTests.id), .permission(problem: nil)), (.unreached, .ask(AgentChoiceTests.id), .unread)] {
            let w = World()
            w.allowed = nil
            w.reads = [read]
            let look = w.look(query)
            look.start()
            await look.work?.value
            #expect(look.phase == phase, "\(read)")
        }
        let w = World(), choice = try #require(AgentChoice(AgentChoiceTests.permission()))
        w.reads = [.unreached, .choice(choice)]
        let look = w.look()
        look.start()
        await look.work?.value
        look.tryAgain()
        await look.work?.value
        #expect(look.phase == .asking(choice))
    }

    @Test func aClosedSheetTellsHowItsAnswerEnded() async throws {
        let w = World(), look = try await w.asking()
        w.holds = true
        look.answer(Self.allow)
        try #require(await eventually { w.held != nil })
        look.close()
        w.held?.resume()
        await look.work?.value
        #expect(w.late == [.sent] && w.sent == 0 && look.phase == .closed)
    }

    /// The app locked before it left: nothing leaves.
    @Test func nothingLeavesOnceTheAppIsLocked() async throws {
        let w = World(), look = try await w.asking()
        w.holds = true
        look.answer(Self.allow)
        try #require(await eventually { w.held != nil })
        look.stop()
        w.held?.resume()
        await look.work?.value
        #expect(w.answered.isEmpty && w.late == [.unreached] && look.phase == .closed)
    }

    // MARK: Allowing

    /// Hazards 17 and 18.
    @Test func allowingAsksForWhatIsOnTheSheetAndSaysWhatFollows() async throws {
        let choice = try #require(AgentChoice(AgentChoiceTests.permission()))
        for (read, note, phase) in [(ChoiceRead.none, String?.none, ChoiceLook.Phase.allowed(note: nil)), (.onlyInPane, nil, .allowed(note: nil)),
                                    (.choice(choice), nil, .asking(choice)), (.choice(choice), "Claude: No.", .allowed(note: "Claude: No."))] {
            let w = World()
            w.allowed = false
            w.reads = [read]
            w.outcome = .allowed(note: note)
            let look = w.look()
            look.start()
            #expect(look.phase == .permission(problem: nil) && look.offer == .all && w.readCount == 0)
            // What the computer says meanwhile changes nothing of what the person read.
            w.offer = .answers
            look.allow()
            look.allow()
            await look.work?.value
            #expect(w.asked == [.all] && look.phase == phase, "\(phase)")
            #expect(w.answered.isEmpty)
        }
        let w = World()
        w.allowed = false
        w.outcome = .failed
        let look = w.look()
        look.start()
        look.allow()
        await look.work?.value
        #expect(look.phase == .permission(problem: AccessCopy.notAllowed("desk")))
        #expect(ChoiceCopy.next == "Allowed. The next request can be answered here. This one is in its pane.")
    }

    @Test func theQuestionNamesAllThatIsAskedForAndNothingElse() {
        let all = AccessCopy.about(.all, "studio").map { String($0.characters) }, device = DeviceWord.current
        #expect(AccessCopy.title(.all, "studio") == "Answer Agents From This \(device)?")
        #expect(all == [
            "\(Brand.appName) can show the permissions and questions your agents wait with on studio, and give them your answer. It can also show an agent's last answer as text. \(Brand.beaconName) on that computer sends them to this \(device) and keeps none of them.",
            "A short request is shown whole in its notification, with the command and a line that says what it does. It then passes through \(Brand.appName)'s notification service and Apple, as every notification does. With Require Face ID on, notifications leave it out.",
            "For Claude Code and Qwen Code, Beacon adds one entry to their settings on studio, and takes it out when you stop allowing this or remove Beacon. Qwen Code's requests can be answered only from their notifications, and only when those show them whole.",
        ])
        #expect(AgentAccess.Offer.all.names == ["answers", "choices", "hooks"])
        // A Beacon that knows last answers only is asked for those, in the words there were.
        #expect(AccessCopy.title(.answers, "studio") == "Read Answers From studio?" && AgentAccess.Offer.answers.names == ["answers"])
        #expect(AccessCopy.about(.answers, "studio").count == 1)
        #expect(AgentAccess(["agents": ["answers": ["codex"], "allowed": [String]()] as JSONObject])?.offer == .answers)
        #expect(AgentAccess(["agents": ["answers": ["codex"], "choices": [String](), "allowed": [String]()] as JSONObject])?.offer == .all)
    }

    @Test func answerIsOfferedWhereItCanWork() throws {
        let access = AgentAccess(readable: [], choosable: ["codex"], hooks: ["claude-code": false])
        #expect(access.offers("codex") && access.offers("claude-code") && access.offers("claude") && !access.offers("aider"))
        // Beacon names no agent here that only a notification can answer.
        #expect(!access.offers("qwen-code"))
        var allowed = access
        allowed.allowed = ["answers", "choices", "hooks"]
        // Its entry isn't there, and another Allow wouldn't bring it.
        #expect(allowed.offers("codex") && !allowed.offers("claude-code"))
        #expect(!AgentAccess(readable: ["codex"]).offers("codex"), "an older Beacon")
        // Both names, or this phone is asked again.
        allowed.allowed = ["answers", "choices"]
        #expect(!allowed.answersRequests)
    }

    // MARK: From the phone to Beacon

    private func world(_ id: UUID) -> PushWorld {
        let w = PushWorld()
        let beacon = w.helpers.add(id, name: "Studio")
        beacon.knows = ["answers", "choices", "hooks"]
        beacon.statusSays = ["agents": ["answers": ["codex"], "choices": ["codex"], "hooks": ["claude-code": false] as JSONObject] as JSONObject]
        w.defaults.set(PushWorld.token, forKey: "pushToken.last")
        w.prefs.pushEnabled = true
        return w
    }

    private func signedUp(_ w: PushWorld) async -> PushRegistrar {
        let push = PushRegistrar(prefs: w.prefs, deviceID: "abcd1234", environment: "sandbox", defaults: w.defaults, parts: w.parts,
                                 system: NotificationChoiceTests.Phone().system)
        await push.refresh()
        await eventually { w.helpers.computers.allSatisfy { w.helpers[$0].secret != nil && !push.reconciler.isBusy($0) } }
        await w.quiet()
        return push
    }

    /// All the way against a Beacon that checks the proofs itself.
    @Test func theBeaconThatWasGivenTheCodeTakesThisPhonesAnswers() async throws {
        let studio = UUID(), w = world(studio), beacon = w.helpers[studio], push = await signedUp(w), code = SetupCode.make()
        await eventually { push.agentAccess(studio) != nil }
        #expect(push.agentAccess(studio) == AgentAccess(readable: ["codex"], choosable: ["codex"], hooks: ["claude-code": false]))
        beacon.requests = [AgentChoiceTests.permission()]
        let pane = ChoiceQuery.pane(session: "s1", block: "b1")
        // Never allowed: it isn't even asked.
        #expect(ChoiceRead(await push.choices(studio, pane), for: pane) == .notAllowed && beacon.choicesAsked.isEmpty)

        // A phone that may read answers may not see requests.
        beacon.allowCode = code
        #expect(await push.allowAgents(studio, .answers, code: code) == .done(note: nil))
        await w.quiet()
        #expect(push.agentAccess(studio)?.readsAnswers == true && push.agentAccess(studio)?.answersRequests == false)
        #expect(ChoiceRead(await push.choices(studio, pane), for: pane) == .notAllowed)

        beacon.allowCode = code
        beacon.hooksLeft = ["claude-code": "Its settings file couldn't be read, so nothing was changed."]
        #expect(await push.allowAgents(studio, .all, code: code) == .done(note: "Claude: Its settings file couldn't be read, so nothing was changed."))
        await w.quiet()
        #expect(beacon.allowsAsked.last?["allow"] as? [String] == ["answers", "choices", "hooks"])
        #expect(push.agentAccess(studio)?.answersRequests == true)
        for query in [pane, .ask(AgentChoiceTests.id)] {
            guard case .choice(let choice) = ChoiceRead(await push.choices(studio, query), for: query) else { return #expect(Bool(false), "refused") }
            #expect(choice.id == AgentChoiceTests.id)
        }
        // One that may not leave doesn't.
        #expect(await push.answerChoice(studio, choice: AgentChoiceTests.id, action: "a", answer: "{}", mayLeave: { false }) == nil)
        #expect(beacon.choiceAnswers.isEmpty)
        let reply = await push.answerChoice(studio, choice: AgentChoiceTests.id, action: "a", answer: #"{"decision":"d0"}"#, mayLeave: { true })
        #expect(ChoiceAnswers.end(of: reply) == .sent && beacon.choiceAnswers.count == 1)

        // Taking it back takes all of it.
        #expect(await push.revokeAgents(studio) == .done(note: "Claude: Its settings file couldn't be read, so nothing was changed."))
        await w.quiet()
        #expect(push.agentAccess(studio)?.allowed == [])
        #expect(ChoiceRead(await push.choices(studio, pane), for: pane) == .notAllowed)
    }

    /// An older Beacon refuses names it doesn't know, and nothing counts as allowed.
    @Test func partOfWhatWasAskedForIsNotAYes() async throws {
        let studio = UUID(), w = world(studio), beacon = w.helpers[studio], push = await signedUp(w), code = SetupCode.make()
        beacon.knows = ["answers"]
        beacon.allowCode = code
        #expect(await push.allowAgents(studio, .all, code: code) == .failed)
        #expect(beacon.allowed.isEmpty)
    }

    /// The short connection of a notification's button: it proves the pinned key anew, and another Beacon
    /// than this phone's gets nothing signed.
    @Test func aShortConnectionReachesOnlyThisPhonesBeacon() async throws {
        let studio = UUID(), w = world(studio), beacon = w.helpers[studio], push = await signedUp(w), code = SetupCode.make()
        beacon.allowCode = code
        #expect(await push.allowAgents(studio, .all, code: code) == .done(note: nil))
        await w.quiet()
        beacon.requests = [AgentChoiceTests.permission()]
        // The app's own connection is gone, as in the background.
        let short = HelperStandIn()
        let same = short.add(studio, name: "Studio")
        same.key = beacon.key
        same.secret = beacon.secret
        same.answerKey = beacon.answerKey
        same.allowed = beacon.allowed
        same.requests = beacon.requests
        beacon.serial = nil
        let ask = ChoiceQuery.ask(AgentChoiceTests.id)
        #expect(ChoiceRead(await push.choices(studio, ask), for: ask) == .unreached)
        guard case .choice = ChoiceRead(await push.choices(studio, ask, over: short), for: ask) else { return #expect(Bool(false), "refused") }
        #expect(!same.calls.contains("push_presence") && !same.calls.contains("register_push"))
        same.key = .init()
        let asked = same.choicesAsked.count
        #expect(await push.choices(studio, ask, over: short) == nil && same.choicesAsked.count == asked)
    }

    // MARK: The sheet

    private func computer() throws -> ServerConnection {
        let model = AppModel(prefs: Prefs(defaults: try #require(UserDefaults(suiteName: "choices-\(UUID().uuidString)"))), connect: false)
        return ServerConnection(config: ServerConfig(name: "studio", url: "https://studio-rex.tail1234.ts.net"), prefs: model.prefs,
                                notifier: model.notifier, deviceID: "a1b2c3d4")
    }

    private func sheet(_ look: ChoiceLook, _ server: ServerConnection) -> ChoiceSheet {
        ChoiceSheet(look: look, server: server, prefs: server.prefs, onPane: {}, onClose: {})
    }

    /// VoiceOver hears Beacon's line, the warnings, the whole command with its signs, the folder and the
    /// agent's words as the agent's, in that order, and only then the buttons.
    @Test func voiceOverReadsTheRequestBeforeItsButtons() async throws {
        try #require(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        let w = World(), look = try await w.asking(ChoiceDemo.requests["danger"]!)
        let window = Hosted.window(sheet(look, try computer()))
        defer { window.isHidden = true }
        let wanted = ["Delete ~/Documents/old and everything in it", "Warning: Deletes outside pteron", "Command", "In", "Claude says, Remove old files",
                      "Deny", "Allow Once"]
        var labels: [String] = []
        _ = await eventually {
            labels = Hosted.accessibilityElements(in: window).compactMap(\.accessibilityLabel).filter(wanted.contains)
            return Set(labels) == Set(wanted)
        }
        var seen: [String] = []
        for label in labels where !seen.contains(label) { seen.append(label) }
        #expect(seen == wanted)
        let command = try #require(Hosted.views(CodeText.View.self, in: window).first { $0.accessibilityLabel == "Command" })
        #expect(command.text == "rm -rf ~/Documents/old" && command.accessibilityValue == command.text && command.isSelectable && !command.isEditable)
        #expect(command.accessibilityAttributedValue?.attribute(.accessibilitySpeechPunctuation, at: 0, effectiveRange: nil) as? Bool == true)
    }

    /// Hazard 6 on the sheet: a long command is there to its end, above the buttons, at any text size.
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge])
    func aLongCommandIsWholeAndAboveTheButtons(_ size: UIContentSizeCategory) async throws {
        let w = World(), look = try await w.asking(ChoiceDemo.requests["long"]!)
        let window = Hosted.window(sheet(look, try computer()), size: CGSize(width: 375, height: 667), category: size)
        defer { window.isHidden = true }
        let text = try await Hosted.eventually { Hosted.views(CodeText.View.self, in: window).first { $0.accessibilityLabel == "Command" && $0.bounds.height > 0 } }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(text.text == look.choice?.details.first?.text)
        let needs = text.sizeThatFits(CGSize(width: text.bounds.width, height: .greatestFiniteMagnitude))
        #expect(text.bounds.height + 1 >= needs.height && needs.width <= text.bounds.width + 1 && !text.isScrollEnabled)
        let scroll = try #require(Hosted.views(UIScrollView.self, in: window).first { !($0 is UITextView) && text.isDescendant(of: $0) })
        #expect(scroll.contentSize.height > scroll.convert(text.bounds, from: text).maxY + 88, "the buttons come after it")
    }

    // MARK: Coming and going

    /// From a notification while the app is locked: the sheet waits for the check. The lock takes it away,
    /// and so does another request's notification, which gets a sheet of its own.
    @Test func theSheetWaitsForTheLockAndGoesWithIt() async throws {
        let lock = AppLockTests.World()
        let model = AppModel(prefs: Prefs(defaults: try #require(UserDefaults(suiteName: "choices-\(UUID().uuidString)"))), connect: false,
                             lock: AppLock(on: true, parts: lock.parts))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        model.front.uiWindow = window
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"), prefs: model.prefs,
                                      notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers = [server]
        server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "label": "api", "active_window_id": "w1", "windows": [
            ["window_id": "w1", "layers": [["kind": "tiled", "blocks": [["block_id": "b1", "creator_name": "com.superlogical.terminal"] as JSONObject]] as JSONObject]] as JSONObject,
        ]])]
        let info: [String: String] = ["server": server.config.url, "session_id": "s1", "window_id": "w1", "block_id": "b1"]
        var route = try #require(PushRoute(userInfo: info.merging(["ask": AgentChoiceTests.id]) { $1 }))
        #expect(route.ask == AgentChoiceTests.id && PushRoute(userInfo: info.merging(["ask": "../x"]) { $1 })?.ask == nil)
        // One that only its notification's buttons can answer: Show and a tap open the pane alone.
        let pane = try #require(PushRoute(userInfo: info.merging(["ask": AgentChoiceTests.id, "opens": "pane"]) { $1 }))
        #expect(pane.ask == nil)
        #expect(await model.open(pane, timeout: 1))
        #expect(model.front.takeOpenRequest() != nil)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(model.front.choices.shown == nil)
        /// As a root does.
        func shows() {
            guard let r = model.front.takeOpenRequest() else { Issue.record("no tab was asked for"); return }
            model.front.selection = r.selection
        }
        #expect(await model.open(route, timeout: 1))
        shows()
        #expect(model.front.choices.shown == nil)
        model.lock.unlock()
        await lock.question()
        lock.answer(.passed)
        await lock.settle()
        let first = try await Hosted.eventually { model.front.choices.shown }
        #expect(first.query == .ask(AgentChoiceTests.id))
        try? await Task.sleep(for: .milliseconds(800))

        // The same tap again changes nothing. Another request gets a sheet of its own.
        #expect(await model.open(route, timeout: 1))
        shows()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(model.front.choices.shown === first)
        route.ask = "ffffffffffffffff"
        #expect(await model.open(route, timeout: 1))
        shows()
        #expect(first.query == .ask(AgentChoiceTests.id))
        #expect(await eventually { model.front.choices.shown?.query == .ask("ffffffffffffffff") })
        #expect(first.phase == .closed)
        let second = try #require(model.front.choices.shown)
        try? await Task.sleep(for: .milliseconds(800))

        model.front.choices.locked()
        #expect(second.phase == .closed)
        #expect(await eventually { window.rootViewController?.presentedViewController == nil })
    }

    @MainActor @Observable final class There { var yes = true }

    @Test func theSheetGoesWithItsComputer() async throws {
        let w = World(), look = try await w.asking()
        let there = There()
        let parts = ChoiceLook(query: look.query, agent: "", tab: "", computer: "", parts: .init(
            isAllowed: { true }, offer: { .all }, allow: { _, _ in .failed }, read: { _ in .choice(look.choice!) }, answer: { _, _, _ in .sent },
            isThere: { there.yes }))
        parts.start()
        await parts.work?.value
        let server = try computer()
        var closed = 0
        let window = Hosted.window(ChoiceSheet(look: parts, server: server, prefs: server.prefs, onPane: {}, onClose: { closed += 1 }))
        defer { window.isHidden = true }
        #expect(closed == 0)
        there.yes = false
        #expect(await eventually { closed == 1 } && parts.phase == .closed)
    }

    // MARK: Pictures

    /// Each state as it looks (`choice-shots` in the test host's temporary folder), to be looked at: the
    /// folded and unfolded iPhone Duo, half its screen, an iPhone, and the largest text.
    @Test(arguments: ChoiceDemo.states)
    func pictures(_ state: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("choice-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let server = try computer()
        let shapes: [(String, CGSize, UIContentSizeCategory, Bool)] = [
            ("phone", CGSize(width: 402, height: 820), .large, false), ("phone", CGSize(width: 402, height: 820), .large, true),
            ("folded", CGSize(width: 382, height: 720), .large, false), ("unfolded", CGSize(width: 820, height: 640), .large, true),
            ("half", CGSize(width: 320, height: 600), .large, false), ("largest", CGSize(width: 402, height: 820), .accessibilityExtraExtraExtraLarge, false),
        ]
        for (name, size, category, dark) in shapes {
            server.prefs.systemScheme = dark ? .dark : .light
            let look = ChoiceLook(query: .pane(session: "s", block: "b"), agent: "Claude", tab: "api", computer: "studio",
                                  parts: ChoiceDemo.parts(state))
            look.cameUp()
            look.start()
            await look.work?.value
            if state == "question", let q = look.choice?.questions {
                look.form.pick("o1", q[0])
                look.form.pick("o0", q[1])
            }
            if ["allowed", "note"].contains(state) { look.allow() }
            if ["unsent", "ended", "unsure"].contains(state) {
                try? await Task.sleep(for: ChoiceLook.stillness)
                look.answer(.decision("d0"))
            }
            await look.work?.value
            let window = Hosted.window(sheet(look, server), size: size, category: category)
            defer { window.isHidden = true }
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            try? await Task.sleep(for: .milliseconds(500))
            func draw(_ end: String) throws {
                let image = UIGraphicsImageRenderer(size: size).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                try #require(image.pngData()).write(to: folder.appendingPathComponent("\(state)-\(name)-\(dark ? "dark" : "light")\(end).png"))
            }
            try draw("")
            if let scroll = Hosted.views(UIScrollView.self, in: window).filter({ !($0 is UITextView) }).max(by: { $0.contentSize.height < $1.contentSize.height }),
               scroll.contentSize.height + scroll.adjustedContentInset.top > scroll.bounds.height + 1 {
                scroll.contentOffset.y = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                try? await Task.sleep(for: .milliseconds(200))
                try draw("-end")
            }
        }
    }
}
