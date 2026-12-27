import CryptoKit
import Foundation
import RexKit
import Testing
@testable import Pteron

/// Keep Awake and the busy word as Beacon says them (Relay/README.md, steps 6 and 11): which
/// Beacon is asked, when, and that what is shown is never more than what it last answered.
@MainActor
struct ComputerReadingsTests {
    private let studio = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let laptop = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    @MainActor
    private struct Rig {
        let world: PushWorld
        let reconciler: PushReconciler
        let readings: ComputerReadings
    }

    private static func awake(on: Bool, can: Bool = true, holding: Bool = false, why: String = "idle", busy: Bool? = false) -> JSONObject {
        var status: JSONObject = ["keep_awake": ["can": can, "on": on, "holding": holding, "why": why] as JSONObject]
        if let busy { status["load"] = ["busy": busy] as JSONObject }
        return status
    }

    /// Two signed-up computers whose Beacons can do both, with the switch as Beacon keeps it.
    private func rig(signedUp: Bool = true) async -> Rig {
        let w = PushWorld()
        for (id, name) in [(studio, "Studio"), (laptop, "Laptop")] {
            let c = w.helpers.add(id, name: name)
            c.statusSays = Self.awake(on: false)
            c.keepAwake = { [unowned c] on in
                c.statusSays = Self.awake(on: on)
                return .success(["on": on])
            }
        }
        let r = w.reconciler()
        if signedUp { for id in w.helpers.computers { await r.run(id) } }
        return Rig(world: w, reconciler: r, readings: readings(w, r))
    }

    private func readings(_ w: PushWorld, _ r: PushReconciler) -> ComputerReadings {
        let made = ComputerReadings(channel: w.helpers, now: { [clock = w.clock] in clock.now }, sleep: { [clock = w.clock] in await clock.sleep($0) })
        made.beacon = { id in await r.provenRelay(id).map { .init(client: $0, registered: r.relay(id) == $0) } }
        return made
    }

    /// The app's own wiring of them, signed up on Studio.
    private func registrar(_ w: PushWorld) async -> PushRegistrar {
        w.defaults.set(PushWorld.token, forKey: "pushToken.last")
        w.prefs.pushEnabled = true
        let push = PushRegistrar(prefs: w.prefs, deviceID: "abcd1234", environment: "sandbox", defaults: w.defaults,
                                 parts: w.parts, system: NotificationChoiceTests.Phone().system)
        await push.refresh()
        await w.eventually { push.readings.keepAwake(self.studio) != nil }
        return push
    }

    /// Holds every answer that comes through until `open`.
    @MainActor
    private final class Gate {
        private(set) var held: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        func pass() async { if !isOpen { await withCheckedContinuation { held.append($0) } } }
        func open() {
            isOpen = true
            let all = held
            held = []
            for one in all { one.resume() }
        }
    }

    // MARK: What the status says

    @Test func theFieldsAreReadAsTheContractHasThem() {
        let holding = KeepAwake(status: Self.awake(on: true, holding: true, why: "working"))
        #expect(holding == KeepAwake(can: true, on: true, holding: true, why: .working))
        #expect(holding?.line == "Kept awake: an agent is working")
        #expect(KeepAwake(status: Self.awake(on: true, why: "battery"))?.line == "Not kept awake on battery")
        #expect(KeepAwake(status: Self.awake(on: true))?.line == nil)
        #expect(KeepAwake(status: Self.awake(on: false, why: "battery"))?.line == nil, "off says nothing")
        #expect(KeepAwake(status: Self.awake(on: true, why: "moonlight"))?.why == .idle, "an unknown word is idle")
        #expect(KeepAwake(status: ["version": "0.11.0"]) == nil, "an older Beacon")
        #expect(KeepAwake(status: ["keep_awake": ["can": true] as JSONObject]) == nil)
        // One that can't any more can still be switched off.
        #expect(KeepAwake(can: false, on: true).offered && !KeepAwake(can: false, on: false).offered)
    }

    // MARK: No dead switch

    @Test func aComputerWhoseBeaconCantDoItShowsNothing() async {
        let g = await rig()
        // An older Beacon leaves both fields out.
        g.world.helpers[studio].statusSays = [:]
        await g.readings.read(studio)
        #expect(g.readings.keepAwake(studio) == nil && !g.readings.busy(studio))
        // This system can't, and it is off.
        g.world.helpers[studio].statusSays = Self.awake(on: false, can: false)
        await g.readings.read(studio)
        #expect(g.readings.keepAwake(studio) == nil)
        // No Beacon there now.
        g.world.helpers[laptop].installed = false
        g.reconciler.helperChanged(laptop)
        await g.world.quiet()
        await g.readings.read(laptop)
        #expect(g.readings.keepAwake(laptop) == nil)
    }

    @Test func aComputerThisPhoneNeverSignedUpOnIsNotAsked() async {
        let g = await rig(signedUp: false)
        g.world.helpers.add(SampleComputer.id, name: "Sample")
        let ids = [studio, laptop, SampleComputer.id]
        for id in ids { await g.readings.read(id) }
        await g.readings.refreshLoads(ids)
        #expect(await g.readings.setKeepAwake(studio, on: true) == .failed)
        // Its Beacon isn't looked for either.
        for id in ids { #expect(g.world.helpers[id].calls.isEmpty && g.world.helpers[id].lists == 0) }
        #expect(g.readings.keepAwake(studio) == nil)
    }

    // MARK: Which Beacon is asked

    @Test func aPausedComputerIsAskedOnceItsBeaconProvedItsKey() async {
        let g = await rig()
        g.world.intents[studio] = .paused
        g.reconciler.pause(studio)
        await g.world.eventually { g.world.helpers[self.studio].paused }
        // The app connects again: nothing signs up, so nothing has proved the key there.
        g.world.helpers[studio].serial = 2
        await g.reconciler.run(studio)
        #expect(g.reconciler.relay(studio) == nil)
        let requests = g.world.gateway.seen.count, proofs = g.world.helpers[studio].count("helper_identity")
        let signUps = g.world.helpers[studio].count("register_push")
        await g.readings.read(studio)
        let lists = g.world.helpers[studio].lists, loads = g.world.store.loads
        await g.readings.read(studio)
        #expect(g.world.helpers[studio].lists == lists && g.world.store.loads == loads, "what is known is kept in memory")
        #expect(g.readings.keepAwake(studio) == KeepAwake(can: true, on: false))
        #expect(await g.readings.setKeepAwake(studio, on: true) == .done)
        #expect(g.world.helpers[studio].count("helper_identity") == proofs + 1, "once on a connection")
        #expect(g.world.helpers[studio].count("register_push") == signUps && g.world.gateway.seen.count == requests)
        #expect(g.world.helpers[studio].paused, "notifications stay off")
    }

    @Test func aBeaconWithAnotherKeyIsAskedNothing() async {
        let g = await rig()
        g.world.intents[studio] = .paused
        g.world.helpers[studio].serial = 2
        g.world.helpers[studio].key = Curve25519.Signing.PrivateKey()
        let statuses = g.world.helpers[studio].count("helper_status")
        #expect(await !g.readings.read(studio))
        #expect(await g.readings.setKeepAwake(studio, on: true) == .failed)
        #expect(g.world.helpers[studio].count("helper_status") == statuses && g.world.helpers[studio].count("set_keep_awake true") == 0)
        #expect(g.readings.keepAwake(studio) == nil)
        // The key pinned before stays the pin.
        #expect(g.world.store.value?.servers[studio.uuidString]?.helperKey != g.world.helpers[studio].publicKey)
    }

    // MARK: The switch tells the truth

    @Test func theSwitchFollowsTheAnswerAndLooksOnceMore() async {
        let g = await rig()
        await g.readings.read(studio)
        g.world.helpers[studio].keepAwake = { [unowned c = g.world.helpers[studio]] on in
            // It takes hold a moment after its answer.
            c.statusSays = Self.awake(on: on, holding: on, why: on ? "working" : "idle")
            return .success(["on": on])
        }
        g.world.clock.passes = false
        let statuses = g.world.helpers[studio].count("helper_status")
        #expect(await g.readings.setKeepAwake(studio, on: true) == .done)
        #expect(g.readings.keepAwake(studio) == KeepAwake(can: true, on: true), "on, and nothing claimed yet")
        await g.world.eventually { g.world.clock.sleeps.last == ComputerReadings.settleAfter }
        g.world.clock.advance(by: ComputerReadings.settleAfter)
        await g.world.eventually { g.readings.keepAwake(self.studio)?.holding == true }
        #expect(g.readings.keepAwake(studio)?.line == "Kept awake: an agent is working")
        await g.world.quiet()
        #expect(g.world.helpers[studio].count("helper_status") == statuses + 1, "one look, no polling")

        #expect(await g.readings.setKeepAwake(studio, on: false) == .done)
        #expect(g.readings.keepAwake(studio) == KeepAwake(can: true, on: false))
        await g.world.quiet()
        #expect(g.world.helpers[studio].count("helper_status") == statuses + 1)
        g.world.clock.release()
    }

    @Test func aRefusedChangeLeavesTheSwitchAsBeaconHasIt() async {
        let g = await rig()
        await g.readings.read(studio)
        func answer(_ code: String, _ then: JSONObject) {
            g.world.helpers[studio].keepAwake = { [unowned c = g.world.helpers[studio]] _ in
                c.statusSays = then
                return .failure(HelperFailure(code: code, message: code))
            }
        }
        answer("not_saved", Self.awake(on: false))
        #expect(await g.readings.setKeepAwake(studio, on: true) == .failed)
        #expect(g.readings.keepAwake(studio)?.on == false && g.readings.changing.isEmpty)
        // This system refuses, or the person's phone is gone from there.
        answer("not_available", Self.awake(on: false, can: false))
        #expect(await g.readings.setKeepAwake(studio, on: true) == .unavailable)
        #expect(g.readings.keepAwake(studio) == nil)
        g.world.helpers[studio].statusSays = Self.awake(on: false)
        await g.readings.read(studio)
        answer("not_registered", [:])
        #expect(await g.readings.setKeepAwake(studio, on: true) == .unavailable)
        #expect(g.readings.keepAwake(studio) == nil)
    }

    @Test func aLostAnswerIsSettledByAskingAgain() async {
        let g = await rig()
        await g.readings.read(studio)
        let c = g.world.helpers[studio]
        // It was done, and the answer got lost.
        c.keepAwake = { [unowned c] on in
            c.statusSays = Self.awake(on: on)
            return .failure(HelperFailure(code: "timeout", message: "timeout"))
        }
        #expect(await g.readings.setKeepAwake(studio, on: true) == .done)
        #expect(g.readings.keepAwake(studio)?.on == true)
        // Nothing answers any more: how it stands isn't known, so nothing is shown.
        c.keepAwake = { [unowned c] _ in
            c.answersStatus = false
            return .failure(HelperFailure(code: "timeout", message: "timeout"))
        }
        #expect(await g.readings.setKeepAwake(studio, on: false) == .unknown)
        #expect(g.readings.keepAwake(studio) == nil)
    }

    @Test func aLostConnectionShowsNothingUntilItIsReadAgain() async {
        let g = await rig()
        await g.readings.read(studio)
        let c = g.world.helpers[studio]
        c.keepAwake = { [unowned c] on in
            c.statusSays = Self.awake(on: on)
            c.serial = nil
            return .failure(HelperFailure(code: "", message: "not connected"))
        }
        #expect(await g.readings.setKeepAwake(studio, on: true) == .unknown)
        #expect(g.readings.keepAwake(studio) == nil)
        c.serial = 2
        #expect(g.readings.keepAwake(studio) == nil, "that was the connection before")
        let looks = g.readings.looks[studio] ?? 0
        g.readings.synced(studio)
        g.readings.synced(studio)
        #expect(g.readings.looks[studio] == looks + 1, "a page that is open asks once for a new connection")
        await g.reconciler.run(studio)
        await g.readings.read(studio)
        #expect(g.readings.keepAwake(studio)?.on == true)
    }

    /// One Beacon's switch, as each phone's stand-in for it says and turns it.
    @MainActor
    private final class SharedSwitch {
        let phones: [HelperStandIn.Computer]
        /// The phone that turned it on.
        private var by: Int?

        init(_ phones: [HelperStandIn.Computer]) {
            self.phones = phones
            for (n, c) in phones.enumerated() {
                c.keepAwake = { [unowned self] on in
                    guard self.phones[n].secret != nil else { return .failure(HelperFailure(code: "not_registered", message: "not_registered")) }
                    self.by = on ? n : nil
                    self.tell()
                    return .success(["on": on])
                }
            }
        }

        func tell() {
            for c in phones { c.statusSays = c.secret == nil ? [:] : ComputerReadingsTests.awake(on: by != nil) }
        }

        func leaves(_ n: Int) {
            phones[n].secret = nil
            if by == n { by = nil }
            tell()
        }
    }

    /// Two phones, each with its own id, registration and connection, and one Beacon that keeps one
    /// switch, which goes off when the phone that turned it on leaves (Relay/README.md, step 6).
    @Test func aSecondPhoneSeesTheChangeWhenItReadsAgain() async {
        let one = PushWorld(), two = PushWorld()
        let first = one.helpers.add(studio, name: "Studio"), second = two.helpers.add(studio, name: "Studio")
        second.key = first.key
        second.relay = first.relay
        let beacon = SharedSwitch([first, second])
        let r1 = one.reconciler(deviceID: "phone1"), r2 = two.reconciler(deviceID: "phone2")
        await r1.run(studio)
        await r2.run(studio)
        #expect(first.secret != nil && second.secret != nil && first.secret != second.secret)
        beacon.tell()
        let mine = readings(one, r1), other = readings(two, r2)
        await mine.read(studio)
        await other.read(studio)
        #expect(await mine.setKeepAwake(studio, on: true) == .done)
        #expect(other.keepAwake(studio)?.on == false)
        await other.read(studio)
        #expect(other.keepAwake(studio)?.on == true)
        // A tap on what is shown sends that choice, not "the other one".
        #expect(await other.setKeepAwake(studio, on: false) == .done)
        #expect(second.calls.last == "set_keep_awake false" && first.count("set_keep_awake false") == 0)
        await mine.read(studio)
        #expect(mine.keepAwake(studio)?.on == false)
        // The phone that turned it on leaves: it is off for the other, who still has the switch.
        #expect(await mine.setKeepAwake(studio, on: true) == .done)
        await other.read(studio)
        #expect(other.keepAwake(studio)?.on == true)
        beacon.leaves(0)
        await mine.read(studio)
        await other.read(studio)
        #expect(mine.keepAwake(studio) == nil && other.keepAwake(studio) == KeepAwake(can: true, on: false))
    }

    @Test func aStatusFromBeforeAChangeDoesNotUndoIt() async {
        let g = await rig()
        await g.readings.read(studio)
        let before = g.readings.ticket(studio)
        #expect(await g.readings.setKeepAwake(studio, on: true) == .done)
        g.readings.take(Self.awake(on: false, busy: true), from: studio, before)
        #expect(g.readings.keepAwake(studio)?.on == true)
        #expect(g.readings.busy(studio), "the rest of it counts")
        // One from another Beacon's time counts for nothing.
        let old = g.readings.ticket(studio)
        g.readings.beaconChanged(studio)
        g.readings.take(Self.awake(on: true, busy: true), from: studio, old)
        #expect(g.readings.keepAwake(studio) == nil && !g.readings.busy(studio))
    }

    // MARK: One request at a time

    @Test func everyoneWhoWantsAStatusSharesTheOneOnItsWay() async {
        let g = await rig()
        let c = g.world.helpers[studio], gate = Gate()
        c.beforeStatus = { await gate.pass() }
        async let page = g.readings.read(studio)
        async let version = g.readings.read(studio)
        async let chooser: Void = g.readings.refreshLoads([studio, laptop])
        await g.world.eventually { !gate.held.isEmpty }
        await g.world.quiet()
        #expect(c.count("helper_status") == 1)
        gate.open()
        let answers = await (page, version)
        await chooser
        #expect(answers.0 && answers.1)
        #expect(c.count("helper_status") == 1)
        // Later ones: a page that opens right after goes without, a plain read asks.
        await g.readings.read(studio, unlessWithin: ComputerReadings.recent)
        #expect(c.count("helper_status") == 1)
        await g.readings.read(studio)
        #expect(c.count("helper_status") == 2)
    }

    @Test func aRequestFromBeforeAChangeIsWaitedForAndSaysNothingOfIt() async {
        let g = await rig()
        let c = g.world.helpers[studio], gate = Gate()
        c.beforeStatus = { await gate.pass() }
        async let before = g.readings.read(studio)
        await g.world.eventually { !gate.held.isEmpty }
        // The change is done and its answer lost, so the status is asked: not the one on its way.
        c.keepAwake = { [unowned c] on in
            c.statusSays = Self.awake(on: on)
            return .failure(HelperFailure(code: "timeout", message: "timeout"))
        }
        async let change = g.readings.setKeepAwake(studio, on: true)
        await g.world.eventually { c.count("set_keep_awake true") == 1 }
        await g.world.quiet()
        #expect(c.count("helper_status") == 1, "one at a time")
        gate.open()
        let ended = await (before, change)
        #expect(ended.0 && ended.1 == .done)
        #expect(c.count("helper_status") == 2 && g.readings.keepAwake(studio)?.on == true)
    }

    @Test func nothingIsAskedInTheBackground() async {
        let g = await rig()
        await g.readings.read(studio)
        let c = g.world.helpers[studio]
        g.world.clock.passes = false
        #expect(await g.readings.setKeepAwake(studio, on: true) == .done)
        await g.world.eventually { g.world.clock.sleeps.last == ComputerReadings.settleAfter }
        let statuses = c.count("helper_status")
        let app = NotificationChoiceTests.Phone()
        app.front = false
        g.readings.inFront = { app.front }
        g.world.clock.advance(by: 100)
        await g.world.quiet()
        await g.readings.refreshLoads([studio, laptop])
        #expect(c.count("helper_status") == statuses)
        // It went away while the Beacon was looked for: that try doesn't count as one.
        app.front = true
        let find = g.readings.beacon
        g.readings.beacon = { id in
            app.front = false
            return await find(id)
        }
        await g.readings.read(studio)
        #expect(c.count("helper_status") == statuses)
        app.front = true
        g.readings.beacon = find
        await g.readings.read(studio, unlessWithin: ComputerReadings.recent)
        #expect(c.count("helper_status") == statuses + 1)
        g.world.clock.release()
    }

    // MARK: Busy

    @Test func busyIsAskedWhenDueAndNotShownWhenOld() async {
        let g = await rig()
        g.world.helpers[studio].statusSays = Self.awake(on: false, busy: true)
        func asked() -> [Int] { [studio, laptop].map { g.world.helpers[$0].count("helper_status") } }
        // One computer: nothing to choose.
        await g.readings.refreshLoads([studio])
        #expect(asked() == [0, 0])
        await g.readings.refreshLoads([studio, laptop])
        #expect(asked() == [1, 1] && g.readings.busy(studio) && !g.readings.busy(laptop))
        g.world.clock.advance(by: ComputerReadings.askAfter)
        await g.readings.refreshLoads([studio, laptop])
        #expect(asked() == [1, 1])
        g.world.clock.advance(by: 1)
        await g.readings.refreshLoads([studio, laptop])
        #expect(asked() == [2, 2])
        // Nothing answers: the word stands for 5 minutes, and no longer.
        g.world.helpers[studio].answersStatus = false
        g.world.clock.advance(by: ComputerReadings.shownFor - 1)
        #expect(g.readings.busy(studio))
        g.world.clock.advance(by: 1)
        #expect(!g.readings.busy(studio))
        await g.readings.refreshLoads([studio, laptop])
        #expect(!g.readings.busy(studio))
    }

    @Test func aComputerThatCantSayIsNotAskedSoonerForIt() async {
        let g = await rig()
        g.world.helpers[laptop].statusSays = Self.awake(on: false, busy: nil)
        for _ in 0..<3 { await g.readings.refreshLoads([studio, laptop]) }
        #expect(g.world.helpers[laptop].count("helper_status") == 1 && !g.readings.busy(laptop))
    }

    @Test func aComputerThatGivesNoAnswerIsNotAskedSoonerForIt() async {
        let g = await rig()
        // Its Beacon is gone, and the app is connected anew.
        let c = g.world.helpers[laptop]
        c.installed = false
        c.serial = 2
        let lists = c.lists
        for _ in 0..<3 { await g.readings.refreshLoads([studio, laptop]) }
        #expect(c.lists == lists + 1)
        g.world.clock.advance(by: ComputerReadings.askAfter + 1)
        await g.readings.refreshLoads([studio, laptop])
        #expect(c.lists == lists + 2)
        // A new connection, or another Beacon, is asked at once.
        c.serial = 3
        await g.readings.refreshLoads([studio, laptop])
        #expect(c.lists == lists + 3)
        c.installed = true
        g.readings.beaconChanged(laptop)
        await g.readings.refreshLoads([studio, laptop])
        #expect(c.count("helper_status") == 1)
    }

    // MARK: In the app

    @Test func theRegistrarFeedsAndForgetsThem() async {
        let w = PushWorld()
        let c = w.helpers.add(studio, name: "Studio")
        c.statusSays = Self.awake(on: true, holding: true, why: "working", busy: true)
        let push = await registrar(w)
        // The status that comes with signing up says it: no call of its own.
        #expect(push.readings.keepAwake(studio)?.holding == true && push.readings.busy(studio))
        #expect(c.count("helper_status") == 1)
        // Off is a pause: the switch goes on working.
        push.setMaster(on: false)
        await w.eventually { c.paused }
        w.clock.advance(by: 60)
        push.readComputers([studio])
        await w.eventually { c.count("helper_status") == 2 }
        #expect(push.readings.keepAwake(studio)?.on == true)
        push.serverRemoved(studio)
        #expect(push.readings.keepAwake(studio) == nil && !push.readings.busy(studio))
    }

    @Test func aReturnToTheFrontWithThePageOpenAsksOnce() async {
        for pageFirst in [true, false] {
            let w = PushWorld()
            let c = w.helpers.add(studio, name: "Studio")
            c.statusSays = Self.awake(on: true)
            let push = await registrar(w)
            push.start()
            await w.quiet()
            w.clock.advance(by: 60)
            let statuses = c.count("helper_status")
            if pageFirst { push.readComputers([studio]) }
            push.becameActive()
            if !pageFirst { push.readComputers([studio]) }
            await w.eventually { c.count("helper_status") > statuses }
            await w.quiet()
            #expect(c.count("helper_status") == statuses + 1, "page first: \(pageFirst)")
        }
    }

    @Test func aNewConnectionWithThePageOpenAsksTwiceAtMost() async {
        let w = PushWorld()
        let c = w.helpers.add(studio, name: "Studio")
        c.statusSays = Self.awake(on: true)
        let push = await registrar(w)
        let model = AppModel(prefs: w.prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(id: studio, name: "Studio", url: "https://studio-rex.tail1.ts.net"),
                                      prefs: w.prefs, notifier: model.notifier, deviceID: "abcd1234")
        let statuses = c.count("helper_status"), looks = push.readings.looks[studio] ?? 0
        c.serial = 2
        // The page asks when the computer is connected and when it is synced; the registration asks
        // once more, since what a Beacon says depends on it.
        push.readComputers([studio])
        push.serverReady(server)
        #expect(push.readings.looks[studio] == looks + 1)
        push.readComputers([studio])
        await w.eventually { push.reconciler.isSettled(self.studio) && push.readings.keepAwake(self.studio) != nil }
        await w.quiet()
        #expect((1...2).contains(c.count("helper_status") - statuses))
        #expect(push.readings.keepAwake(studio)?.on == true)
    }

    /// Paused, so no sign-up finds the new Beacon, and no event told the app that it restarted.
    @Test func aBeaconThatLeftUnseenIsFoundAgain() async {
        let w = PushWorld()
        let c = w.helpers.add(studio, name: "Studio")
        c.statusSays = Self.awake(on: false)
        let push = await registrar(w)
        push.setMaster(on: false)
        await w.eventually { c.paused }
        c.serial = 2
        await push.readings.read(studio)
        #expect(push.reconciler.relay(studio) == nil && push.readings.keepAwake(studio)?.on == false)
        c.relay = "relay-2"
        c.statusSays = Self.awake(on: true)
        w.clock.advance(by: 60)
        let looks = push.readings.looks[studio] ?? 0, proofs = c.count("helper_identity")
        #expect(await !push.readings.read(studio))
        // With notifications off the new one is asked at once, so its answer may be here already.
        #expect(push.readings.keepAwake(studio)?.on != false, "what the one that left said is gone")
        #expect(push.readings.looks[studio] == looks + 1, "an open page asks again")
        push.readComputers([studio])
        await w.eventually { push.readings.keepAwake(self.studio)?.on == true }
        #expect(push.readings.keepAwake(studio)?.on == true && c.count("helper_identity") == proofs + 1, "it proved its key first")
        #expect(c.paused && push.reconciler.relay(studio) == nil)
        // Another came in its place: known only from the client list, as it can't prove the key.
        c.key = Curve25519.Signing.PrivateKey()
        push.helperClientChanged(studio)
        await w.quiet()
        #expect(await !push.readings.read(studio), "another key")
        c.relay = "relay-3"
        #expect(await !push.readings.read(studio))
        let statuses = c.count("helper_status"), lists = c.lists
        #expect(await !push.readings.read(studio))
        #expect(c.lists == lists + 1 && c.count("helper_status") == statuses, "looked for anew, and still not trusted")
    }

    // MARK: Words

    @Test func whatIsSaidAfterAChange() {
        #expect(Messages.keepAwake(.done, on: true, computer: "studio")
            == "Studio stays awake while an agent works and it is plugged in. Closing a laptop's lid still puts it to sleep.")
        #expect(Messages.keepAwake(.done, on: false, computer: "Studio") == nil)
        #expect(Messages.keepAwake(.failed, on: true, computer: "Studio") == "Couldn't change Keep Awake on Studio. Try again.")
        #expect(Messages.keepAwake(.unavailable, on: true, computer: "Studio") == "Keep Awake isn't available on Studio now.")
        #expect(Messages.keepAwake(.unknown, on: false, computer: "Studio")
            == "Couldn't confirm the change on Studio. Check Keep Awake there again.")
    }
}
