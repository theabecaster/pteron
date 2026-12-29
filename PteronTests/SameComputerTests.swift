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

    /// Takes the computer out of the app, and gives its connection.
    private func leaves(_ id: UUID, _ w: PushWorld) -> HelperStandIn {
        let connection = HelperStandIn()
        connection.add(id, computer: w.helpers.remove(id))
        return connection
    }

    private func secret(_ w: PushWorld, _ id: UUID) -> String? { w.store.value?.servers[id.uuidString]?.pushSecret }
    private func deletes(_ w: PushWorld) -> Int { w.gateway.lines.filter { $0.hasPrefix("DELETE") }.count }

    @Test func theSecondEntrySaysWhichOneTheNotificationsComeThrough() async {
        let (w, mac) = world()
        let r = w.reconciler()
        await r.run(ssh)
        await r.run(tailscale)
        #expect(r.helpers[ssh] == .running(pushEnabled: true) && r.helpers[tailscale] == .through(ssh))
        #expect(!r.retrying.contains(tailscale) && !r.stopped.contains(tailscale))
        #expect(mac.holder == ssh && mac.secret == secret(w, ssh))
        // Tailscale came first, and SSH took over.
        let (w2, mac2) = world()
        let r2 = w2.reconciler()
        await r2.run(tailscale)
        await r2.run(ssh)
        #expect(r2.helpers[tailscale] == .running(pushEnabled: true))
        r2.helperLost(tailscale)
        await eventually { r2.helpers[tailscale] == .through(ssh) }
        #expect(r2.helpers[tailscale] == .through(ssh) && mac2.holder == ssh)
    }

    @Test func aPhoneOfAnotherAccountIsStillCalledThat() async {
        let (w, mac) = world(takesOver: [])
        mac.holder = UUID()
        let r = w.reconciler()
        // Both are refused, so neither can point at the other, whichever was asked first.
        await r.run(ssh)
        await r.run(tailscale)
        await r.run(ssh)
        for id in [ssh, tailscale] {
            #expect(r.helpers[id] == .failed("\(Brand.beaconName) on Studio belongs to another account."))
        }
        // Another computer in the app is no reason either: its Beacon has another key.
        let (w2, mac2) = world(takesOver: [])
        w2.helpers.remove(tailscale)
        mac2.holder = UUID()
        let loft = UUID()
        w2.helpers.add(loft, name: "Loft")
        let r2 = w2.reconciler()
        await r2.run(loft)
        await r2.run(ssh)
        #expect(r2.helpers[ssh] == .failed("\(Brand.beaconName) on Studio belongs to another account."))
    }

    @Test func removingTheOneThatHoldsThePhoneHandsItToTheOther() async {
        let (w, mac) = world()
        let r = w.reconciler()
        await r.run(ssh)
        await r.run(tailscale)
        let connection = leaves(ssh, w)
        mac.latency = 500_000_000
        let goodbye = r.forget(ssh, leaving: connection)
        await w.quiet()
        #expect(goodbye != nil && deletes(w) == 0 && secret(w, ssh) != nil, "the secret goes after Beacon was told")
        await goodbye?.value
        mac.latency = 0
        #expect(mac.count("unregister_push") == 1)
        await eventually { r.helpers[tailscale] == .running(pushEnabled: true) && deletes(w) == 1 }
        #expect(r.helpers[tailscale] == .running(pushEnabled: true) && deletes(w) == 1 && secret(w, ssh) == nil)
        #expect(mac.holder == tailscale && mac.secret != nil && mac.secret == secret(w, tailscale))
    }

    @Test func removingTheOtherLeavesTheRegistrationAlone() async {
        let (w, mac) = world()
        let r = w.reconciler()
        // Over SSH Beacon would remove what Tailscale registered: the app must not ask.
        await r.run(tailscale)
        w.intents[ssh] = .paused
        w.store.value?.servers[ssh.uuidString] = ServerPush(helperKey: mac.publicKey)
        let held = mac.secret
        await r.forget(ssh, leaving: leaves(ssh, w))?.value
        await eventually { secret(w, ssh) == nil && w.store.value?.servers[ssh.uuidString] == nil }
        await w.quiet()
        #expect(mac.count("unregister_push") == 0 && mac.count("register_push") == 1)
        #expect(mac.holder == tailscale && held != nil && mac.secret == held)

        // And the one that was refused.
        let (w2, mac2) = world()
        let r2 = w2.reconciler()
        await r2.run(ssh)
        await r2.run(tailscale)
        let asked = mac2.count("register_push")
        await r2.forget(tailscale, leaving: leaves(tailscale, w2))?.value
        await eventually { deletes(w2) == 1 }
        await w2.quiet()
        #expect(mac2.count("unregister_push") == 0 && mac2.count("register_push") == asked)
        #expect(mac2.holder == ssh && mac2.secret == secret(w2, ssh))
    }

    /// Both come as one person, by two addresses: the last to register holds the phone.
    @Test func twoEntriesOfOnePersonGoByTheLastRegistration() async {
        for (gone, stays) in [(ssh, tailscale), (tailscale, ssh)] {
            let (w, mac) = world(takesOver: [ssh, tailscale])
            let r = w.reconciler()
            await r.run(ssh)
            await r.run(tailscale)
            await r.forget(gone, leaving: leaves(gone, w))?.value
            await eventually { deletes(w) == 1 && mac.holder == stays }
            await w.quiet()
            #expect(mac.count("unregister_push") == (gone == tailscale ? 1 : 0))
            #expect(mac.holder == stays && mac.secret != nil && mac.secret == secret(w, stays))
        }
    }

    /// Its notifications are off, so nothing was registered there since the launch.
    @Test func aPausedRegistrationFromBeforeGoesToo() async {
        let (w, mac) = world()
        await w.reconciler().run(ssh)
        mac.paused = true
        w.intents[ssh] = .paused
        let r = w.reconciler()
        await r.run(ssh)
        await r.run(tailscale)
        #expect(r.helpers[tailscale] == .through(ssh))
        await r.forget(ssh, leaving: leaves(ssh, w))?.value
        #expect(mac.count("unregister_push") == 1)
        await eventually { r.helpers[tailscale] == .running(pushEnabled: true) }
        #expect(r.helpers[tailscale] == .running(pushEnabled: true) && mac.holder == tailscale && !mac.paused)
    }

    @Test func aComputerThatCannotBeReachedIsNotWaitedFor() async {
        let (w, mac) = world()
        w.helpers.remove(tailscale)
        let r = w.reconciler()
        await r.run(ssh)
        let connection = leaves(ssh, w)
        mac.serial = nil
        #expect(r.forget(ssh, leaving: connection) == nil)
        await eventually { deletes(w) == 1 }
        #expect(deletes(w) == 1 && secret(w, ssh) == nil && mac.count("unregister_push") == 0)
    }

    @Test func aComputerThatIsThereOnceIsToldToo() async {
        let (w, mac) = world()
        w.helpers.remove(tailscale)
        let r = w.reconciler()
        await r.run(ssh)
        await r.forget(ssh, leaving: leaves(ssh, w))?.value
        #expect(mac.count("unregister_push") == 1 && mac.holder == nil)
        await eventually { deletes(w) == 1 }
        #expect(deletes(w) == 1)
    }

    @Test func theRowSaysItCalmly() {
        func row(_ name: String, _ change: (inout ComputerFacts) -> Void = { _ in }) -> ComputerStatus {
            var f = ComputerFacts(name: "Studio", through: .init(name: name, isOn: true), link: .pending)
            change(&f)
            return ComputerStatus.make(f)
        }
        #expect(row("Loft") == ComputerStatus(switchOn: true, line: NotificationLine(text: "Notifications come through Loft", tint: .secondary),
                                              menu: [.showDetails, .reinstall, .remove]))
        #expect(row("Studio").line?.text == "Notifications come through the other Studio")
        #expect(row("Loft") { $0.through?.isOn = false }.line
            == NotificationLine(text: "Same computer as Loft, where notifications are off", tint: .secondary))
        #expect(row("Loft") { $0.choice = false }.line == nil)
        #expect(row("Loft") { $0.online = false }.line?.text == "Offline")
    }
}
