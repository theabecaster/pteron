import Foundation
import GlanceModel
import RexKit
import SwiftUI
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
        rig.model.front.actionCovered = { false }
        rig.model.appActive = { true }
        rig.model.front.openAction(link(rig))
        let card = try #require(rig.model.front.runAction)
        await Self.until { card.step == .ready }
        rig.model.front.openAction(link(rig))
        #expect(rig.model.front.runAction === card, "the same control twice is one card")
        #expect(rig.fake.count("client.action") == 0)
        rig.fake.reply("client.action", [:])
        card.appeared()
        await Self.until { card.canRun }
        card.run()
        await Self.until { outcome(card)?.ran == true }
        #expect(rig.fake.count("client.action") == 1)
        #expect(rig.fake.calls("client.action").last?["session_id"] == nil)
        card.close()
        #expect(rig.model.front.runAction == nil)
    }

    /// Two of one computer's actions: the first runs without its card while the second one asks.
    @Test func aRunIsShownAgainAfterAnotherActionsCardAndItsEndIsSaidOnceInFront() async throws {
        var keymap = GoToModelTests.configured
        keymap["actions"] = ["dev_layout", "wipe"].map { ["name": $0, "kind": "lua"] as JSONObject }
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(keymap))
        defer { rig.stop() }
        await rig.connect()
        let active = Box(true)
        rig.model.front.actionCovered = { false }
        rig.model.appActive = { active.value }
        rig.fake.reply("client.action", .none)
        rig.model.front.openAction(link(rig))
        let first = try #require(rig.model.front.runAction)
        first.appeared()
        await Self.until { first.canRun }
        first.run()
        await Self.until { rig.fake.count("client.action") == 1 }
        first.close()
        rig.model.front.openAction(ActionLink(server: rig.server.id.uuidString, name: "wipe", title: "Wipe"))
        let second = try #require(rig.model.front.runAction)
        #expect(second !== first)
        second.close()
        rig.model.front.openAction(link(rig))
        #expect(rig.model.front.runAction === first && first.isRunning)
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
        rig.model.front.actionCovered = { false }
        rig.model.appActive = { true }
        rig.fake.reply("client.action", .none)
        rig.model.front.openAction(link(rig))
        let card = try #require(rig.model.front.runAction)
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
        await Self.until { rig.model.front.goTo?.prompt?.callID == "call:1" }
        rig.model.front.palette.cancelPrompt()
        await Self.until { rig.model.front.goTo == nil }
        #expect(!card.aside && rig.model.front.runAction === card && card.isRunning)
    }

    @Test func aLinkWaitsForTheScreenAndIsDroppedWhenTheAppIsLeft() async throws {
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(GoToModelTests.configured))
        defer { rig.stop() }
        let clock = HeldClock()
        defer { clock.end() }
        let held = OpenWaiting.Clock(now: { clock.now }, sleep: { await clock.sleep($0) })
        let covered = Box(true)
        rig.model.front.actionCovered = { covered.value }
        rig.model.front.openAction(link(rig), clock: held)
        _ = await clock.fireWhenWaiting(0.1)
        #expect(rig.model.front.runAction == nil)
        covered.value = false
        _ = await clock.fireWhenWaiting(0.1)
        await Self.until { rig.model.front.runAction != nil }
        rig.model.front.runAction?.close()
        covered.value = true
        rig.model.front.openAction(link(rig), clock: held)
        rig.model.front.leftAction()
        covered.value = false
        clock.fire(0.1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.model.front.runAction == nil && rig.model.front.actionHeld == nil)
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
        rig.model.front.actionCovered = { false }
        rig.model.appActive = { true }
        let reads = rig.fake.count("client.keymap")
        for id in [SampleComputer.id, UUID()] {
            rig.model.front.openAction(ActionLink(server: id.uuidString, name: "dev_layout", title: "Dev Layout"))
            let card = try #require(rig.model.front.runAction)
            await Self.until { outcome(card) != nil }
            #expect(outcome(card)?.text == Messages.actionComputerGone)
            card.run()
            card.close()
        }
        #expect(rig.fake.count("client.keymap") == reads && rig.fake.count("client.action") == 0)
    }

    // MARK: Require Face ID

    /// A model whose lock the test moves, without the cover's window.
    private func locked(on: Bool = true) async throws -> (GoToModelTests.Rig, AppLockTests.World) {
        let world = AppLockTests.World()
        let rig = try await GoToModelTests.Rig(revision: 18, keymap: .result(GoToModelTests.configured), lock: AppLock(on: on, parts: world.parts))
        rig.model.lock.changed = {}
        rig.model.front.actionCovered = { false }
        rig.model.appActive = { true }
        await rig.connect()
        return (rig, world)
    }

    private func unlock(_ rig: GoToModelTests.Rig, _ world: AppLockTests.World) async {
        rig.model.lock.unlock()
        await world.settle()
        world.answer(.passed)
        await world.settle()
        #expect(rig.model.lock.state == .open)
    }

    /// Out of the app for longer than the lock lets pass, and back in front of the cover.
    private func away(_ rig: GoToModelTests.Rig, _ world: AppLockTests.World) {
        rig.model.lock.resigned()
        rig.model.front.runAction?.resigned()
        rig.model.lock.enteredBackground()
        rig.model.front.leftAction()
        world.now += .seconds(3600)
        rig.model.lock.willEnterForeground()
        rig.model.returnedToAction()
        #expect(rig.model.lock.state == .locked)
    }

    /// A card on screen whose Run works.
    private func asking(_ rig: GoToModelTests.Rig) async throws -> RunActionModel {
        rig.model.front.openAction(link(rig))
        let card = try #require(rig.model.front.runAction)
        card.appeared()
        await Self.until { card.canRun }
        return card
    }

    @Test func aLinkAsksOnlyOnceTheAppIsUnlocked() async throws {
        let (rig, world) = try await locked()
        defer { rig.stop() }
        rig.model.releaseLinks()
        rig.model.openLink(link(rig).url)
        #expect(rig.model.front.runAction == nil && rig.model.front.actionHeld == nil)
        await unlock(rig, world)
        #expect(rig.model.front.runAction?.link == link(rig))
        #expect(rig.fake.count("client.action") == 0)
    }

    @Test func nothingRunsUnderTheCoverAndTheCardAsksAnewAfterTheUnlock() async throws {
        let (rig, world) = try await locked()
        defer { rig.stop() }
        await unlock(rig, world)
        rig.fake.reply("client.action", [:])
        let card = try await asking(rig)
        // Whatever presses Run: the button, a key and VoiceOver all come here.
        rig.model.lock.resigned()
        card.run()
        #expect(card.step == .ready)
        away(rig, world)
        card.run()
        #expect(rig.model.front.runAction == nil)
        await unlock(rig, world)
        let anew = try #require(rig.model.front.runAction)
        #expect(anew !== card && anew.link == card.link && !anew.canRun)
        #expect(rig.fake.count("client.action") == 0)
        anew.appeared()
        await Self.until { anew.canRun }
        // Something else was opened meanwhile, as by a tapped notification.
        away(rig, world)
        rig.model.front.openRequest = OpenRequest(selection: Selection(serverID: rig.server.id, sessionID: "session:1", windowID: "w"))
        await unlock(rig, world)
        #expect(rig.model.front.runAction == nil)
    }

    @Test func aRunThatWasSentShowsItsEndOnceAfterTheUnlock() async throws {
        let (rig, world) = try await locked()
        defer { rig.stop() }
        await unlock(rig, world)
        rig.fake.reply("client.action", [:])
        rig.fake.delay("client.action", seconds: 0.5)
        // On its card.
        let card = try await asking(rig)
        card.run()
        await Self.until { rig.fake.count("client.action") == 1 }
        away(rig, world)
        await Self.until { outcome(card)?.ran == true }
        // Left once more without the unlock: nobody has seen it.
        away(rig, world)
        #expect(rig.model.front.runAction === card)
        await unlock(rig, world)
        #expect(rig.model.front.runAction === card && outcome(card)?.ran == true)
        card.close()
        // In a notice, when its card was closed.
        let other = try await asking(rig)
        other.run()
        await Self.until { rig.fake.count("client.action") == 2 }
        other.close()
        away(rig, world)
        let words = Messages.actionRan("Dev Layout", computer: "Desk")
        await Self.until { !rig.model.actionNews.isEmpty }
        #expect(rig.model.actionNews.map(\.text) == [words] && Notice.shared.message != words)
        await unlock(rig, world)
        #expect(rig.model.actionNews.isEmpty && Notice.shared.message == words)
        let told = Notice.shared.lastPlain
        rig.model.returnedToAction()
        #expect(Notice.shared.lastPlain == told, "once")
        #expect(rig.fake.count("client.action") == 2)
        Notice.shared.dismiss()
    }

    @Test func underTheCoverTheCardSaysNothingAloudAndDoesNotGoByItself() async throws {
        let world = AppLockTests.World()
        let prefs = Prefs(defaults: UserDefaults(suiteName: "PteronTests.\(UUID().uuidString)")!)
        let model = AppModel(prefs: prefs, connect: false, lock: AppLock(on: true, parts: world.parts))
        model.lock.changed = {}
        let desk = Desk()
        defer { desk.clock.end() }
        let card = await desk.running()
        desk.end(.ran([]))
        await Self.until { outcome(card)?.ran == true }
        let said = Box<[String]>([])
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RunActionCard(card: card) { said.value.append($0) }
            .environment(model).environment(model.front).environment(prefs).environment(\.scenePhase, .active))
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(500))
        #expect(said.value.isEmpty && desk.clock.waiting(RunActionModel.lingers) == 0)
        model.lock.unlock()
        await world.settle()
        world.answer(.passed)
        await Self.until { desk.clock.waiting(RunActionModel.lingers) == 1 }
        #expect(said.value == ["Deploy ran on Studio."])
    }

    /// Turned on, the names go from the file, the control, the widget and Shortcuts at once, and
    /// turned off they are back, an offline computer's too.
    @Test func theSettingTakesTheNamesOutOfTheListAndBringsThemBack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("list-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GlanceStore(directory: dir), world = AppLockTests.World()
        func suite() throws -> UserDefaults { try #require(UserDefaults(suiteName: "PteronTests.\(UUID().uuidString)")) }
        let model = AppModel(prefs: Prefs(defaults: try suite()), connect: true,
                             files: LaunchFiles(defaults: try suite(), testHost: false, drafts: dir, results: dir.appendingPathComponent("results.json"), actions: { store }),
                             lock: AppLock(on: false, parts: world.parts))
        model.lock.changed = {}
        model.actionList.computers = { [.init(id: "A", name: "Studio", actions: [("deploy", "Ship It")]), .init(id: "B", name: "Attic", actions: [("wipe", "Wipe")])] }
        await model.actionList.flush()
        model.actionList.computers = { [.init(id: "A", name: "Studio", actions: [("deploy", "Ship It")]), .init(id: "B", name: "Attic", actions: nil)] }
        func turn(_ on: Bool) async {
            async let done = model.requireFaceID(on)
            await world.settle()
            world.answer(.passed)
            #expect(await done)
        }
        func entity(_ id: String) -> ActionEntity? { ActionList.pin(id, in: store.actions()).map(ActionEntity.init) }
        await turn(true)
        #expect(store.actions()?.rows.isEmpty == true)
        for id in ["A/deploy", "B/wipe"] {
            let hidden = try #require(entity(id))
            #expect(hidden.id == id && hidden.pin.label == "Rex Action · Computer")
            #expect(String(localized: hidden.displayRepresentation.title) == "Rex Action")
            #expect(!OpenLinkIntent(action: hidden.pin.link).link.contains("title"))
        }
        await turn(false)
        #expect(entity("A/deploy")?.pin.label == "Ship It · Studio" && entity("B/wipe")?.pin.label == "Wipe · Attic")
    }

    @Test func aChangeOfTheSettingReloadsAndNoNameStaysInAListThatCannotBeWritten() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("list-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GlanceStore(directory: dir), file = dir.appendingPathComponent("glance/actions.json")
        let reloads = Box(0), on = Box(false)
        let writer = ActionListWriter(store: { store }) { reloads.value += 1 }
        writer.computers = { [.init(id: "A", name: "Studio", actions: [("deploy", "Deploy")])] }
        writer.redacts = { on.value }
        await writer.flush()
        on.value = true
        await writer.flush()
        #expect(reloads.value == 2 && store.actions()?.hidden == true)
        on.value = false
        await writer.flush()
        #expect(reloads.value == 3 && store.actions()?.rows.map(\.title) == ["Deploy"])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        on.value = true
        await writer.flush()
        #expect(reloads.value == 4 && !FileManager.default.fileExists(atPath: file.path))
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
