import Foundation
import GlanceModel
import Testing
@testable import Pteron

/// One computer that is in the app twice, with SSH and with Tailscale. Its Beacon holds the phone once.
@MainActor
struct SameComputerTests {
    private let ssh = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let tailscale = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    /// `takesOver`: who may take the phone over at Beacon, as the user it runs as may over SSH.
    private func world(takesOver: Set<UUID>? = nil) -> (PushWorld, HelperStandIn.Computer) {
        let w = PushWorld()
        let mac = w.helpers.add(ssh, name: "Studio")
        w.helpers.add(tailscale, computer: mac)
        mac.takesOver = takesOver ?? [ssh]
        return (w, mac)
    }

    /// Takes the computer out of the app, as `AppModel.rebuildServers` does: it is in the list until all were told.
    private func remove(_ id: UUID, _ w: PushWorld, _ r: PushReconciler) -> Task<Void, Never>? {
        let connection = HelperStandIn()
        connection.add(id, computer: w.helpers[id])
        defer { w.helpers.remove(id) }
        return r.forget(id, leaving: connection)
    }

    private func secret(_ w: PushWorld, _ id: UUID) -> String? { w.store.value?.servers[id.uuidString]?.pushSecret }
    private func deletes(_ w: PushWorld) -> Int { w.gateway.lines.filter { $0.hasPrefix("DELETE") }.count }

    @Test func theSecondEntrySaysWhichOneTheNotificationsComeThrough() async {
        let (w, mac) = world()
        let r = w.reconciler()
        await r.run(tailscale)
        await r.run(ssh)
        #expect(r.helpers[tailscale] == .running(pushEnabled: true) && mac.holder == ssh)
        r.helperLost(tailscale)
        await eventually { r.helpers[tailscale] == .through(ssh) }
        #expect(r.helpers[tailscale] == .through(ssh) && r.helpers[ssh] == .running(pushEnabled: true))
        #expect(!r.retrying.contains(tailscale) && !r.stopped.contains(tailscale))
        #expect(mac.holder == ssh && mac.secret == secret(w, ssh))
    }

    /// A secret says nothing of who has the phone at Beacon: only a registration it confirmed does.
    @Test func withoutAConfirmedRegistrationItIsAnotherAccounts() async {
        let another = PushReconciler.Helper.failed("\(Brand.beaconName) on Studio belongs to another account.")
        let (w, mac) = world()
        await w.reconciler().run(ssh)
        #expect(secret(w, ssh) != nil)
        mac.holder = UUID()
        mac.takesOver = []
        let r = w.reconciler()
        await r.run(tailscale)
        #expect(r.helpers[tailscale] == another)
        await r.run(ssh)
        await r.run(tailscale)
        #expect(r.helpers[ssh] == another && r.helpers[tailscale] == another)
        // Another computer in the app is no reason either: its Beacon has another key.
        let loft = UUID()
        w.helpers.add(loft, name: "Loft")
        await r.run(loft)
        await r.run(tailscale)
        #expect(r.helpers[loft] == .running(pushEnabled: true) && r.helpers[tailscale] == another)
    }

    @Test func removingTheOneThatHoldsThePhoneHandsItToTheOther() async {
        let (w, mac) = world()
        let r = w.reconciler()
        await r.run(ssh)
        await r.run(tailscale)
        await remove(ssh, w, r)?.value
        #expect(mac.count("unregister_push") == 1)
        await eventually { r.helpers[tailscale] == .running(pushEnabled: true) && deletes(w) == 1 }
        #expect(r.helpers[tailscale] == .running(pushEnabled: true) && deletes(w) == 1 && secret(w, ssh) == nil)
        #expect(mac.holder == tailscale && mac.secret != nil && mac.secret == secret(w, tailscale))
    }

    @Test func theSecretGoesAtOnceWhateverBeaconDoes() async {
        let (w, mac) = world()
        let r = w.reconciler()
        await r.run(ssh)
        mac.latency = 1_000_000_000
        let goodbye = remove(ssh, w, r)
        await eventually { deletes(w) == 1 }
        #expect(deletes(w) == 1 && secret(w, ssh) == nil && mac.holder == ssh, "Beacon hasn't answered yet")
        await goodbye?.value
        #expect(mac.holder == nil)
    }

    /// Its registration reaches Beacon, and the answer comes when the computer is gone from the app.
    @Test func aRegistrationThatWasOnItsWayIsTakenBackToo() async {
        for alike in [false, true] {
            let (w, mac) = world(takesOver: alike ? [] : [ssh])
            if alike { mac.alike = [ssh, tailscale] }
            let r = w.reconciler()
            await r.run(tailscale)
            mac.latency = 400_000_000
            let late = Task { await r.run(ssh) }
            // Beacon has said who it is, and the registration comes next.
            await eventually { w.gateway.lines.contains { $0.hasSuffix(w.store.value?.servers[ssh.uuidString]?.secretID ?? "-") } }
            await w.quiet()
            // Two that come the same way have a connection each: the other one's registration overtakes it.
            if alike { mac.latency = 0 }
            let goodbye = remove(ssh, w, r)
            await late.value
            await goodbye?.value
            await eventually { mac.holder == tailscale && r.isSettled(tailscale) }
            #expect(mac.holder == tailscale && mac.secret != nil && mac.secret == secret(w, tailscale), "alike: \(alike)")
        }
    }

    /// Over SSH Beacon would forget what came through Tailscale as well.
    @Test func aRegistrationThatCameTheOtherWayIsNotForgotten() async {
        let (w, mac) = world()
        let r = w.reconciler()
        await r.run(tailscale)
        w.store.value?.servers[ssh.uuidString] = ServerPush(helperKey: mac.publicKey)
        let held = mac.secret
        await remove(ssh, w, r)?.value
        await eventually { r.isSettled(tailscale) }
        #expect(mac.count("unregister_push") == 0 && mac.holder == tailscale && held != nil && mac.secret == held)
    }

    /// One person to Beacon, which can't tell whose registration it would forget.
    @Test func twoEntriesThatComeTheSameWayAreNotUnregistered() async {
        for (gone, stays, isReached) in [(ssh, tailscale, true), (tailscale, ssh, true), (tailscale, ssh, false)] {
            let (w, mac) = world(takesOver: [])
            mac.alike = [ssh, tailscale]
            let r = w.reconciler()
            await r.run(ssh)
            await r.run(tailscale)
            if isReached { await remove(gone, w, r)?.value } else { r.forget(gone) }
            await eventually { mac.holder == stays && r.isSettled(stays) && deletes(w) == 1 }
            #expect(mac.count("unregister_push") == 0 && mac.count("register_push") == 3)
            #expect(mac.holder == stays && mac.secret != nil && mac.secret == secret(w, stays))
        }
    }

    /// Notifications are off since before the launch, so nothing was registered in it.
    @Test func aPausedRegistrationFromBeforeGoesTooAndTheOtherRegistersOnceItIsOn() async {
        let (w, mac) = world()
        let before = w.reconciler()
        await before.run(tailscale)
        await before.run(ssh)
        mac.paused = true
        w.intents = [ssh: .paused, tailscale: .paused]
        let r = w.reconciler()
        r.reconcileAll()
        await w.quiet()
        await remove(ssh, w, r)?.value
        #expect(mac.count("unregister_push") == 1 && mac.holder == nil)
        w.intents = [:]
        r.reconcileAll(by: .person)
        await eventually { r.isSettled(tailscale) }
        #expect(r.helpers[tailscale] == .running(pushEnabled: true) && mac.holder == tailscale && !mac.paused)
    }

    @Test func aComputerThatCannotBeReachedIsNotAsked() async {
        let (w, mac) = world()
        let r = w.reconciler()
        await r.run(ssh)
        mac.serial = nil
        #expect(remove(ssh, w, r) == nil)
        await eventually { deletes(w) == 1 }
        #expect(deletes(w) == 1 && secret(w, ssh) == nil && mac.count("unregister_push") == 0)
    }

    @Test func theRowSaysItCalmly() {
        func row(_ name: String, _ change: (inout ComputerFacts) -> Void = { _ in }) -> ComputerStatus {
            var f = ComputerFacts(name: "Studio", through: name, link: .failed)
            change(&f)
            return ComputerStatus.make(f)
        }
        #expect(row("Loft") == ComputerStatus(switchOn: true, line: NotificationLine(text: "Notifications come through Loft", tint: .secondary),
                                              menu: [.showDetails, .reinstall, .remove]))
        #expect(row("Studio").line?.text == "Notifications come through the other Studio")
        #expect(row("Loft") { $0.choice = false }.line == nil)
        #expect(row("Loft") { $0.online = false }.line?.text == "Offline")
    }
}
