import Foundation
import GlanceModel
import RexKit
import Testing
@testable import Pteron

/// The card that asks before a Rex action from a control, a widget or a shortcut runs.
@MainActor
@Suite struct RunActionModelTests {
    /// A made-up computer: no connection, and time the test holds.
    @MainActor
    final class Desk {
        var computer: RunActionModel.Computer? = .init(name: "Studio", connected: true)
        var live = RunActionModel.Live(action: Desk.action("Deploy"), version: "h1")
        var look: RunActionModel.Look?
        /// The look waits for `letLook`.
        var holdsLook = false
        var looks = 0
        var runs: [String] = []
        var reached = 0
        var told: [RunActionModel.Outcome] = []
        var closed = 0
        var active = true
        let clock = HeldClock()
        private var looking: CheckedContinuation<Void, Never>?
        private var running: CheckedContinuation<Void, Never>?
        private var ending = GoToCenter.RunEnd.unknown

        static func action(_ title: String, about: String? = "Builds it.", needs: Bool = false) -> LuaAction {
            LuaAction(name: "deploy", title: title, description: about, category: "Work", keywords: nil, needsArguments: needs)
        }

        func card(title: String? = "Deploy") -> RunActionModel {
            RunActionModel(link: ActionLink(server: "A", name: "deploy", title: title), parts: .init(
                computer: { self.computer },
                reach: { self.reached += 1 },
                look: {
                    self.looks += 1
                    if self.holdsLook { await withCheckedContinuation { self.looking = $0 } }
                    return self.look ?? .found(self.live)
                },
                run: { title in
                    self.runs.append(title)
                    await withCheckedContinuation { self.running = $0 }
                    return self.ending
                },
                tell: { self.told.append($0) },
                closed: { self.closed += 1 },
                active: { self.active },
                clock: .init(now: { [clock] in clock.now }, sleep: { [clock] in await clock.sleep($0) })))
        }

        func letLook() {
            holdsLook = false
            looking?.resume()
            looking = nil
        }

        func end(_ end: GoToCenter.RunEnd) {
            ending = end
            running?.resume()
            running = nil
        }

        /// A card on screen whose Run works.
        func ready(title: String? = "Deploy") async -> RunActionModel {
            let card = card(title: title)
            card.appeared()
            await RunActionModelTests.until { card.step == .ready }
            _ = await clock.fireWhenWaiting(RunActionModel.settles)
            await RunActionModelTests.until { card.canRun }
            return card
        }

        func running() async -> RunActionModel {
            let card = await ready()
            card.run()
            await RunActionModelTests.until { self.runs.count == 1 }
            return card
        }
    }

    static func until(_ done: () -> Bool) async {
        let end = Date().addingTimeInterval(10)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        let ended = done()
        #expect(ended)
    }

    /// A value the test changes under a closure.
    @MainActor
    final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func outcome(_ card: RunActionModel) -> RunActionModel.Outcome? {
        if case .over(let o) = card.step { o } else { nil }
    }

    @Test func nothingRunsByItselfOrBeforeTheCardHasSettled() async {
        let desk = Desk()
        let card = desk.card()
        card.run()
        await Self.until { card.step == .ready }
        // Not on screen yet: no time counts.
        #expect(desk.clock.waiting(RunActionModel.settles) == 0)
        card.run()
        card.appeared()
        card.run()
        #expect(!card.canRun && desk.runs.isEmpty)
        _ = await desk.clock.fireWhenWaiting(RunActionModel.settles)
        await Self.until { card.canRun }
        #expect(desk.runs.isEmpty)
        desk.clock.end()
    }

    @Test func aDoubleTapRunsOnce() async {
        let desk = Desk()
        let card = await desk.ready()
        card.run()
        card.run()
        await Self.until { desk.runs.count == 1 }
        card.run()
        // The same control again, while it runs.
        #expect(card.again())
        #expect(card.isRunning)
        desk.end(.ran([]))
        await Self.until { outcome(card)?.ran == true }
        card.run()
        card.tryAgain()
        #expect(desk.runs == ["Deploy"])
        #expect(outcome(card)?.text == "Deploy ran on Studio.")
        // It goes by itself.
        let lingers = Task { await card.linger() }
        _ = await desk.clock.fireWhenWaiting(RunActionModel.lingers)
        await lingers.value
        #expect(desk.closed == 1 && desk.told.isEmpty)
        desk.clock.end()
    }

    @Test func anActionChangedOnTheComputerIsShownAndAskedAgain() async {
        let desk = Desk()
        let card = await desk.ready()
        // The title is the same; only what it does changed.
        desk.live.version = "h2"
        card.run()
        await Self.until { card.step == .ready }
        #expect(desk.runs.isEmpty && !card.canRun && card.note != nil)
        // VoiceOver says what is asked now, and why it is asked again.
        #expect(RunActionCard(card: card).spoken == "Run Deploy on Studio? \(Messages.actionChanged(computer: "Studio")) Builds it.")
        _ = await desk.clock.fireWhenWaiting(RunActionModel.settles)
        await Self.until { card.canRun }
        // Now it has another name.
        desk.live.action = Desk.action("Wipe")
        card.run()
        await Self.until { card.step == .ready }
        #expect(desk.runs.isEmpty && card.title == "Wipe")
        _ = await desk.clock.fireWhenWaiting(RunActionModel.settles)
        await Self.until { card.canRun }
        card.run()
        await Self.until { desk.runs.count == 1 }
        #expect(desk.runs == ["Wipe"])
        desk.end(.ran([]))
        desk.clock.end()
    }

    @Test func aNewNameSinceItWasChosenIsSaid() async {
        let desk = Desk()
        desk.live.action = Desk.action("Wipe")
        let card = await desk.ready(title: "Deploy")
        #expect(card.title == "Wipe" && card.note == Messages.actionRenamed("Deploy", computer: "Studio"))
        #expect(RunActionCard(card: card).spoken?.contains("This was called Deploy.") == true)
        // Not for the name made up for one that wasn't listed.
        for title in ["Deploy", nil] {
            let same = Desk()
            if title == nil { same.live.action = Desk.action("Wipe") }
            let shown = await same.ready(title: title)
            #expect(shown.note == nil && RunActionCard(card: shown).spoken == nil)
            same.clock.end()
        }
        desk.clock.end()
    }

    @Test func whatIsGoneOrCantRunIsSaidPlainly() async {
        let gone = Desk()
        gone.live.action = nil
        var card = gone.card()
        await Self.until { outcome(card) != nil }
        #expect(outcome(card)?.text == "Deploy isn't on Studio any more.")
        let removed = Desk()
        removed.computer = nil
        card = removed.card()
        await Self.until { outcome(card) != nil }
        #expect(outcome(card)?.text == Messages.actionComputerGone && removed.looks == 0)
        let needs = Desk()
        needs.live.action = Desk.action("Deploy", needs: true)
        card = needs.card()
        await Self.until { outcome(card) != nil }
        #expect(outcome(card)?.text == Messages.actionNeedsDetails("Deploy"))
        card.run()
        card.tryAgain()
        #expect(gone.runs.isEmpty && removed.runs.isEmpty && needs.runs.isEmpty)
    }

    @Test func anOfflineComputerEndsInTryAgainWhichAsksAgain() async {
        let desk = Desk()
        desk.computer?.connected = false
        let card = desk.card()
        card.appeared()
        while card.step == .connecting {
            guard await desk.clock.fireWhenWaiting(RunActionModel.poll) else { break }
            await Self.until { desk.clock.waiting(RunActionModel.poll) == 1 || card.step != .connecting }
        }
        #expect(card.step == .unreachable && desk.looks == 0 && desk.reached == 1)
        desk.computer?.connected = true
        card.tryAgain()
        await Self.until { card.step == .ready }
        #expect(desk.reached == 2 && desk.runs.isEmpty && !card.canRun)
        desk.clock.end()
    }

    @Test func onlyWhatNeverLeftOffersTryAgain() async {
        let desk = Desk()
        var card = await desk.running()
        desk.end(.notSent)
        await Self.until { card.step == .unreachable }
        let lost = Desk()
        card = await lost.running()
        lost.end(.unknown)
        await Self.until { outcome(card) != nil }
        #expect(outcome(card)?.text == "The connection dropped. Deploy may have run.")
        let failed = Desk()
        card = await failed.running()
        failed.end(.failed("Couldn't run Deploy."))
        await Self.until { outcome(card) != nil }
        #expect(outcome(card) == RunActionModel.Outcome(text: "Couldn't run Deploy.", detail: Messages.actionPartly))
        for d in [desk, lost, failed] {
            #expect(d.runs.count == 1)
            d.clock.end()
        }
    }

    @Test func aConnectionLostBeforeRunSendsNothing() async {
        let desk = Desk()
        let card = await desk.ready()
        desk.computer?.connected = false
        card.run()
        await Self.until { card.step == .unreachable }
        #expect(desk.runs.isEmpty)
        desk.clock.end()
    }

    @Test func leavingBeforeItWasSentDropsIt() async {
        let desk = Desk()
        var card = await desk.ready()
        desk.holdsLook = true
        card.run()
        await Self.until { desk.looks == 2 }
        card.left()
        #expect(desk.closed == 1)
        desk.letLook()
        await card.work?.value
        #expect(desk.runs.isEmpty && desk.told.isEmpty)
        // A card nobody answered goes too.
        card = await desk.ready()
        card.left()
        #expect(desk.closed == 2)
        card.run()
        #expect(desk.runs.isEmpty)
        desk.clock.end()
    }

    /// The phone is locked, or Control Center opened, while the computer is asked once more.
    @Test func aRunThatHasNotLeftWhenTheAppStopsBeingActiveIsAskedAgain() async {
        // `back`: it is active again by the time the answer comes.
        for back in [true, false] {
            let desk = Desk()
            let card = await desk.ready()
            desk.holdsLook = true
            card.run()
            await Self.until { desk.looks == 2 }
            desk.active = false
            if back {
                desk.holdsLook = false
                card.resigned()
                desk.active = true
            }
            desk.letLook()
            await Self.until { card.step == .ready }
            #expect(desk.runs.isEmpty && !card.canRun && card.note == Messages.actionLeft)
            #expect(desk.closed == 0)
            desk.active = true
            _ = await desk.clock.fireWhenWaiting(RunActionModel.settles)
            await Self.until { card.canRun }
            card.run()
            await Self.until { desk.runs.count == 1 }
            // One that left is not taken back.
            card.resigned()
            #expect(card.isRunning && card.sent)
            desk.end(.ran([]))
            await Self.until { outcome(card) != nil }
            #expect(desk.runs == ["Deploy"])
            desk.clock.end()
        }
    }

    @Test func aResultThatCameWhileTheAppWasAwayWaitsOnTheCard() async {
        for end in [GoToCenter.RunEnd.ran([]), .notSent] {
            let desk = Desk()
            let card = await desk.running()
            desk.active = false
            desk.end(end)
            await Self.until { !card.isRunning }
            card.left()
            #expect(desk.closed == 0)
            desk.active = true
            card.returned()
            card.left()
            #expect(desk.closed == 1, "seen, it goes as any other")
            desk.clock.end()
        }
    }

    @Test func leavingOrClosingARunThatLeftKeepsItsResult() async {
        let desk = Desk()
        let card = await desk.running()
        card.left()
        #expect(desk.closed == 0)
        card.close()
        #expect(desk.closed == 1 && desk.told.isEmpty)
        desk.end(.unknown)
        await Self.until { desk.told.count == 1 }
        #expect(desk.told.first?.text == Messages.actionUnknown("Deploy"))
        // A failure that is on screen waits for the return.
        let other = Desk()
        let shown = await other.running()
        other.end(.failed("No."))
        await Self.until { outcome(shown) != nil }
        shown.left()
        #expect(other.closed == 0)
        desk.clock.end()
        other.clock.end()
    }

    @Test func stepsForTheAppAreLeftOutAndSaid() async {
        let desk = Desk()
        let card = await desk.running()
        desk.end(.ran([["action": "tab.close"]]))
        await Self.until { outcome(card) != nil }
        #expect(outcome(card) == RunActionModel.Outcome(text: "Deploy ran on Studio.", detail: Messages.actionSkipped, ran: true))
        desk.clock.end()
    }

    // MARK: In the app, against a stand-in server

    private func link(_ rig: GoToModelTests.Rig, _ title: String = "Dev Layout") -> ActionLink {
        ActionLink(server: rig.server.id.uuidString, name: "dev_layout", title: title)
    }

    @Test func aLinkOnlyAsksAndRunSendsTheActionOnceWithNoPane() async throws {
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(GoToModelTests.configured))
        defer { rig.stop() }
        await rig.connect()
        rig.model.actionCovered = { false }
        rig.model.appActive = { true }
        rig.model.openAction(link(rig))
        let card = try #require(rig.model.runAction)
        await Self.until { card.step == .ready }
        rig.model.openAction(link(rig))
        #expect(rig.model.runAction === card, "the same control twice is one card")
        #expect(rig.fake.count("client.action") == 0)
        rig.fake.reply("client.action", [:])
        card.appeared()
        await Self.until { card.canRun }
        card.run()
        await Self.until { outcome(card)?.ran == true }
        #expect(rig.fake.count("client.action") == 1)
        #expect(rig.fake.calls("client.action").last?["session_id"] == nil)
        card.close()
        #expect(rig.model.runAction == nil)
    }

    /// Two of one computer's actions: the first runs without its card while the second one asks.
    @Test func aRunIsShownAgainAfterAnotherActionsCardAndItsEndIsSaidOnceInFront() async throws {
        var keymap = GoToModelTests.configured
        keymap["actions"] = ["dev_layout", "wipe"].map { ["name": $0, "kind": "lua"] as JSONObject }
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(keymap))
        defer { rig.stop() }
        await rig.connect()
        let active = Box(true)
        rig.model.actionCovered = { false }
        rig.model.appActive = { active.value }
        rig.fake.reply("client.action", .none)
        rig.model.openAction(link(rig))
        let first = try #require(rig.model.runAction)
        first.appeared()
        await Self.until { first.canRun }
        first.run()
        await Self.until { rig.fake.count("client.action") == 1 }
        first.close()
        rig.model.openAction(ActionLink(server: rig.server.id.uuidString, name: "wipe", title: "Wipe"))
        let second = try #require(rig.model.runAction)
        #expect(second !== first)
        second.close()
        rig.model.openAction(link(rig))
        #expect(rig.model.runAction === first && first.isRunning)
        first.close()
        // Its answer is lost while the app is away.
        active.value = false
        rig.fake.dropAll()
        await Self.until { !rig.model.actionNews.isEmpty }
        #expect(rig.model.actionNews.map(\.text) == [Messages.actionUnknown("Dev Layout")])
        active.value = true
        let before = Notice.shared.lastPlain
        rig.model.returnedToAction()
        #expect(Notice.shared.message == Messages.actionUnknown("Dev Layout") && Notice.shared.lastPlain != before)
        let told = Notice.shared.lastPlain
        rig.model.returnedToAction()
        #expect(Notice.shared.lastPlain == told, "once")
        #expect(rig.fake.count("client.action") == 1)
        Notice.shared.dismiss()
    }

    @Test func withoutAHashWhatTheServerSaysOfTheActionIsCompared() {
        func version(_ hash: String?, _ about: String) -> String {
            var r: JSONObject = ["actions": [["name": "deploy", "kind": "lua", "args": ["about": about] as JSONObject] as JSONObject]]
            if let hash { r["config"] = ["hash": hash] as JSONObject }
            return LuaAction.version(of: "deploy", in: r)
        }
        #expect(version("h", "a") == "h")
        #expect(version(nil, "a") == version(nil, "a") && version(nil, "a") != version(nil, "b"))
        #expect(!version(nil, "a").isEmpty && version("", "a") == version(nil, "a"))
    }

    @Test func aChangeDuringAReadIsOneMoreRead() async throws {
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(GoToModelTests.configured))
        defer { rig.stop() }
        await rig.connect()
        let keymap = rig.server.keymap, before = rig.fake.count("client.keymap")
        let published = Box<[[String]]>([])
        keymap.actionsRead = { published.value.append(keymap.luaActions.map(\.name)) }
        // The first read waits for its answer; the change comes meanwhile.
        rig.fake.delay("client.keymap", seconds: 0.5)
        let first = Task { await keymap.load() }
        await Self.until { !keymap.isCurrent }
        var changed = GoToModelTests.configured
        changed["actions"] = [JSONObject]()
        rig.fake.reply("client.keymap", .result(changed))
        // Also for the file it had before: the read on its way may bring another.
        keymap.configChanged(hash: "h")
        keymap.configChanged(hash: "h")
        await first.value
        await Self.until { keymap.isCurrent }
        #expect(rig.fake.count("client.keymap") == before + 2)
        #expect(published.value == [[]] && keymap.luaActions.isEmpty)
    }

    @Test func aQuestionTakesTheCardsPlaceAndTheCardComesBack() async throws {
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(GoToModelTests.configured))
        defer { rig.stop() }
        await rig.connect()
        rig.model.actionCovered = { false }
        rig.model.appActive = { true }
        rig.fake.reply("client.action", .none)
        rig.model.openAction(link(rig))
        let card = try #require(rig.model.runAction)
        card.appeared()
        await Self.until { card.canRun }
        card.run()
        await Self.until { rig.fake.count("client.action") == 1 }
        rig.fake.send(event: "client_prompt_requested", [
            "call_id": "call:1", "timeout_ms": 120_000, "action": "dev_layout",
            "prompt": ["kind": "input", "title": "Branch"] as JSONObject,
        ])
        await Self.until { card.aside }
        card.dismissed()
        await Self.until { rig.model.goTo?.prompt?.callID == "call:1" }
        rig.model.palette.cancelPrompt()
        await Self.until { rig.model.goTo == nil }
        #expect(!card.aside && rig.model.runAction === card && card.isRunning)
    }

    @Test func aLinkWaitsForTheScreenAndIsDroppedWhenTheAppIsLeft() async throws {
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(GoToModelTests.configured))
        defer { rig.stop() }
        let clock = HeldClock()
        defer { clock.end() }
        let held = OpenWaiting.Clock(now: { clock.now }, sleep: { await clock.sleep($0) })
        let covered = Box(true)
        rig.model.actionCovered = { covered.value }
        rig.model.openAction(link(rig), clock: held)
        _ = await clock.fireWhenWaiting(0.1)
        #expect(rig.model.runAction == nil)
        covered.value = false
        _ = await clock.fireWhenWaiting(0.1)
        await Self.until { rig.model.runAction != nil }
        rig.model.runAction?.close()
        covered.value = true
        rig.model.openAction(link(rig), clock: held)
        rig.model.leftAction()
        covered.value = false
        clock.fire(0.1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.model.runAction == nil && rig.model.actionHeld == nil)
    }

    @Test func theSampleComputerAndAnUnknownOneRunNothing() async throws {
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(GoToModelTests.configured))
        defer { rig.stop() }
        await rig.connect()
        // One that has the action and is connected, under the sample's id.
        let sample = ServerConnection(config: ServerConfig(id: SampleComputer.id, name: "Sample", url: rig.server.config.url),
                                      prefs: rig.model.prefs, notifier: rig.model.notifier, deviceID: "a1b2c3d4")
        rig.model.servers.append(sample)
        sample.start()
        defer { sample.stop() }
        // Its keymap is read last, and no read of the connections' own may come after the count below.
        await Self.until { sample.keymap.isCurrent && rig.server.keymap.isCurrent }
        rig.model.actionCovered = { false }
        rig.model.appActive = { true }
        let reads = rig.fake.count("client.keymap")
        for id in [SampleComputer.id, UUID()] {
            rig.model.openAction(ActionLink(server: id.uuidString, name: "dev_layout", title: "Dev Layout"))
            let card = try #require(rig.model.runAction)
            await Self.until { outcome(card) != nil }
            #expect(outcome(card)?.text == Messages.actionComputerGone)
            card.run()
            card.close()
        }
        #expect(rig.fake.count("client.keymap") == reads && rig.fake.count("client.action") == 0)
    }

    // MARK: The list a control chooses from

    @Test func theWriterWritesOnceAndOnlyWhatIsNew() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("list-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GlanceStore(directory: dir)
        let reloads = Box(0)
        let writer = ActionListWriter(store: { store }) { reloads.value += 1 }
        await writer.flush()
        #expect(store.actions() == nil && reloads.value == 0, "nothing to list is no file")
        writer.computers = { [.init(id: "A", name: "Studio", actions: [("deploy", "Deploy")])] }
        writer.changed()
        writer.changed()
        await writer.flush()
        #expect(store.actions()?.rows.map(\.name) == ["deploy"] && reloads.value == 1)
        await writer.flush()
        #expect(reloads.value == 1)
        writer.computers = { [] }
        await writer.flush()
        #expect(store.actions()?.rows.isEmpty == true && reloads.value == 2, "a removed computer's go")
        let off = ActionListWriter(store: nil) { reloads.value += 1 }
        await off.flush()
        #expect(reloads.value == 2 && !off.isOn)
    }

    @Test func theIntentCarriesAnActionsLinkAndNothingElse() {
        let link = ActionLink(server: "A", name: "deploy", title: "Deploy")
        #expect(OpenLinkIntent(action: link).url == link.url)
        #expect(OpenLinkIntent(link: .waiting).url == DeepLink.waiting.url)
        let intent = OpenLinkIntent()
        for raw in ["https://example.com", "rexduo://action?server=A", "rexduo://pane?server=a&session=b&window=c&block=d"] {
            intent.link = raw
            #expect(intent.url == DeepLink.open.url, "\(raw)")
        }
    }
}
