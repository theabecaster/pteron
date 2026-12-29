import Foundation
import GlanceModel
import OSLog
import RexKit
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// Root commands in the app: the way there from a notification, through Beacon, the sheet with its lock, and
/// the setup in Settings. Every command here is made up.
@MainActor
@Suite(.serialized) struct RootApprovalTests {
    static let address = "https://desk-rex.tail1234.ts.net"

    /// The app with one computer, whose root program is played.
    @MainActor
    final class Desk {
        let model: AppModel, server: ServerConnection, window: UIWindow, computer = RootStandIn(), keys = TestRootKeys(), lock = AppLockTests.World()

        init(locked: Bool = false, paired: Bool = true) async throws {
            let defaults = try #require(UserDefaults(suiteName: "root-\(UUID().uuidString)"))
            model = AppModel(prefs: Prefs(defaults: defaults), connect: false, lock: AppLock(on: locked, parts: lock.parts))
            server = ServerConnection(config: ServerConfig(name: "Desk", url: RootApprovalTests.address), prefs: model.prefs, notifier: model.notifier,
                                      deviceID: "a1b2c3d4")
            model.servers = [server]
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.rootViewController = UIViewController()
            window.makeKeyAndVisible()
            model.front.uiWindow = window
            let computer = computer
            model.root.carry = { _, message, mayLeave in await computer.carry(message, mayLeave) }
            // The real keys need Face ID. What the computer's messages are opened with is an ordinary key.
            if paired {
                let device: any RootKeys = .device
                try model.root.pairings.put(server.id, computer.pair(try await device.make()))
            }
            Notice.shared.dismiss()
        }

        func ask(_ words: String...) { computer.request = RootFixture.request(words) }
        var presented: RootSheetController? { window.rootViewController?.presentedViewController as? RootSheetController }
    }

    private func route(_ tapped: Bool, _ more: [String: Any] = [:], category: String = "ROOT_REQUEST") -> RootRoute? {
        RootRoute(category: category, userInfo: ["server": Self.address].merging(more) { $1 }, isTapped: tapped)
    }

    // MARK: The notification

    @Test func theNotificationNamesOnlyAComputer() throws {
        // Apple Watch shows the same category with the same buttons.
        for allows in [true, false] {
            let all = AppDelegate.notificationCategories(allows: allows)
            let category = try #require(all.first { $0.identifier == "ROOT_REQUEST" })
            #expect(category.actions.isEmpty, "nothing can be approved from a notification")
            for other in all where other.identifier != PushAction.choice {
                #expect(!other.actions.contains { PushAction.role($0.identifier) != nil }, "\(other.identifier)")
            }
        }
        #expect(PushRegistration.version == 6)
        // Whatever else came with it is left where it is.
        #expect(route(true, ["command": "apt-get update", "ask": "00112233445566ff", "seconds": 90]) == route(true))
        #expect(route(true, category: "AGENT_CHOICE") == nil && route(true, ["server": ""]) == nil && route(true, ["server": 7]) == nil)
        // Nor is it one of the requests that a notification or the watch can answer, whatever it is told to carry.
        let studio = [PushAction.Server(id: "1", url: Self.address, hostName: nil)]
        #expect(PushAction.ask(["server": Self.address], servers: studio) == nil && PushAction.target(["server": Self.address], servers: studio) == nil)
        #expect([RootMessage.ask(about: Data(count: 16)), .approve(identity: Data(count: 32), signature: Data(count: 64)), .deny(identity: Data(count: 32))]
            .allSatisfy { ["root_ask", "root_answer"].contains($0.action) })
        // Not one that opens a pane.
        #expect(PushRoute(userInfo: ["server": Self.address]) == nil)
    }

    /// A computer added with SSH goes by the app's own name for it, which fits no other one.
    @Test func aComputerOverSSHIsFoundByItsName() async throws {
        let desk = try await Desk()
        defer { desk.window.isHidden = true }
        desk.ask("apt-get", "update")
        let name = PushRoute.name(of: desk.server.id.uuidString)
        let studio = [PushAction.Server(id: desk.server.id.uuidString, url: Self.address, hostName: nil)]
        #expect(PushAction.ask(["server": name], servers: studio) == nil && PushAction.target(["server": name], servers: studio) == nil)
        #expect(route(true, ["server": "unix:/home/alex/.local/state/rex/run/server.sock"]) == nil, "a socket's path names no computer")
        await desk.model.open(try #require(route(true, ["server": PushRoute.name(of: UUID().uuidString)])), timeout: .milliseconds(1))
        #expect(desk.presented == nil)
        await desk.model.open(try #require(route(true, ["server": name])))
        #expect(await eventually { desk.presented != nil })
    }

    /// Hazard 15: in front, a notice; the sheet only after a tap.
    @Test func noticeNotSheet() async throws {
        let desk = try await Desk()
        defer { desk.window.isHidden = true }
        desk.ask("apt-get", "update")
        await desk.model.open(try #require(route(false)))
        #expect(Notice.shared.message == "studio asks for root" && Notice.shared.actionTitle == "Show")
        #expect(desk.model.front.root.shown == nil && desk.presented == nil && desk.computer.heard.isEmpty, "nothing was even asked")

        await desk.model.open(try #require(route(true)))
        let look = try await Hosted.eventually { desk.model.front.root.shown }
        #expect(await eventually { look.request != nil })
        #expect(look.request?.line == "apt-get update" && look.computer == "studio" && desk.computer.approvals.isEmpty)
        desk.model.front.root.locked()
    }

    @Test func theSheetTellsComputersOfTheSameNameApart() async throws {
        let desk = try await Desk()
        defer { desk.window.isHidden = true }
        try desk.model.root.pairings.put(UUID(), RootStandIn().pair(try await desk.keys.make()))
        desk.ask("apt-get", "update")
        await desk.model.open(try #require(route(false)))
        #expect(Notice.shared.message == "studio (Desk) asks for root")
        await desk.model.open(try #require(route(true)))
        #expect(try await Hosted.eventually { desk.model.front.root.shown }.computer == "studio (Desk)")
        desk.model.front.root.locked()
    }

    @Test func aComputerThatIsNotPairedSaysNothing() async throws {
        let desk = try await Desk(paired: false)
        defer { desk.window.isHidden = true }
        await desk.model.open(try #require(route(false)))
        #expect(Notice.shared.message == nil)
        await desk.model.open(try #require(route(true)))
        let look = try await Hosted.eventually { desk.model.front.root.shown }
        #expect(await eventually { look.phase == .ended(.notPaired) })
        desk.model.front.root.locked()
    }

    /// Hazard 16, on screen: the next request is told of once the first has ended.
    @Test func theNextOneIsToldOfAfterTheFirst() async throws {
        let desk = try await Desk()
        defer { desk.window.isHidden = true }
        desk.ask("apt-get", "update")
        await desk.model.open(try #require(route(true)))
        let look = try await Hosted.eventually { desk.model.front.root.shown }
        #expect(await eventually { look.request != nil && look.takesTouches })
        await desk.model.open(try #require(route(false)))
        #expect(Notice.shared.message == nil && desk.model.front.root.waiting != nil && look.request?.line == "apt-get update")
        look.deny()
        #expect(await eventually { look.phase == .ended(.denied) })
        #expect(Notice.shared.message == "studio asks for root" && desk.model.front.root.waiting == nil)
        desk.model.front.root.locked()
    }

    // MARK: Several windows

    /// A second window of the app, with a screen of its own.
    private func second(_ desk: Desk) throws -> (WindowModel, UIWindow) {
        let w = WindowModel(app: desk.model, later: true), screen = UIWindow(windowScene: try #require(desk.window.windowScene))
        w.rooted = true
        w.sceneID = "scene-2"
        screen.rootViewController = UIViewController()
        screen.isHidden = false
        desk.model.windowList.join(w)
        w.uiWindow = screen
        return (w, screen)
    }

    /// One computer's request has its sheet in one window: where the person asked for it last. The one before
    /// can't be tapped any more, and an answer that is on its way is not interrupted.
    @Test func theSheetIsInOneWindow() async throws {
        let desk = try await Desk(), one = desk.model.front, (two, screen) = try second(desk)
        defer {
            desk.window.isHidden = true
            screen.isHidden = true
            Notice.shared.place = nil
        }
        desk.ask("apt-get", "update")
        one.root.open(desk.server)
        let first = try await Hosted.eventually { one.root.shown }
        #expect(await eventually { first.request != nil && first.takesTouches })
        // Told in the window with the sheet, once that is over, and not beside it.
        two.root.told(desk.server)
        #expect(two.root.waiting == nil && one.root.waiting != nil && Notice.shared.message == nil)

        two.used()
        await desk.model.open(try #require(route(true)))
        let look = try await Hosted.eventually { two.root.shown }
        #expect(first.phase == .closed)
        first.approve()
        first.deny()
        #expect(await eventually { look.request != nil && look.takesTouches && desk.presented == nil })
        #expect(desk.computer.heard.count == 2 && desk.computer.approvals.isEmpty, "read twice, answered never")

        // Its answer is on the way: the other window opens nothing over it.
        let held = Held()
        desk.model.root.carry = { [computer = desk.computer] _, message, mayLeave in
            await held.wait()
            return await computer.carry(message, mayLeave)
        }
        look.deny()
        one.root.open(desk.server)
        #expect(look.phase == .denying && one.root.shown?.isSettled != false && two.root.waiting != nil)
        held.go()
        #expect(await eventually { look.phase == .ended(.denied) })
        for w in [one, two] { w.root.locked() }
    }

    /// Two looks at one request, as two windows would have them: the first answer counts, and the second sends
    /// nothing and asks for no Face ID.
    @Test func noRequestIsAnsweredTwice() async throws {
        let w = RootWorld()
        try await w.paired()
        let first = await w.look(), second = await w.look()
        #expect(first.request == second.request)
        w.keys.answers = [.success(()), .success(())]
        first.approve()
        await first.work?.value
        #expect(first.phase == .ended(.running))
        second.approve()
        #expect(second.phase == .ended(.answered) && w.keys.proofs.count == 1)
        // The stand-in would take it again: this phone doesn't show it any more.
        let third = await w.look()
        #expect(third.phase == .ended(.answered) && RootEnd.answered.text("studio") == "Already answered. Look in the pane.")

        // Both had Face ID's yes already.
        let id = Data(repeating: 7, count: 32), a = await w.look(id: id), b = await w.look(id: id)
        let request = try #require(a.request), pairing = try #require(w.center.pairings[w.id])
        let signature = try await w.keys.signed(RootWire.approval(request.identity), pairing.keys), heard = w.computer.heard.count
        #expect(await w.center.approve(w.id, request, signature, mayLeave: { true }) == .started)
        #expect(await w.center.approve(w.id, request, signature, mayLeave: { true }) == .answered)
        b.deny()
        await b.work?.value
        #expect(b.phase == .ended(.answered) && w.computer.heard.count == heard + 1)
    }

    /// A denial that may not have arrived, and an approval that never left, can be given again.
    @Test func whatDidNotLeaveCanBeAnsweredAgain() async throws {
        let w = RootWorld()
        try await w.paired()
        let first = await w.look()
        w.computer.codes = ["timed_out"]
        first.deny()
        await first.work?.value
        #expect(first.phase == .ended(.denyUnsure))
        let again = await w.look(), request = try #require(again.request), pairing = try #require(w.center.pairings[w.id])
        let signature = try await w.keys.signed(RootWire.approval(request.identity), pairing.keys)
        #expect(await w.center.approve(w.id, request, signature, mayLeave: { false }) == .expired)
        again.deny()
        await again.work?.value
        #expect(again.phase == .ended(.denied) && w.computer.approvals.isEmpty)
    }

    /// The app locks while Beacon is busy with something else, also when the sheet was closed before: nothing
    /// leaves any more.
    @Test func aLockEndsAnAnswerThatHasNotLeft() async throws {
        for denies in [false, true] {
            let w = RootWorld()
            try await w.paired()
            var locks = 0
            w.center.locks = { locks }
            let look = await w.look()
            w.computer.codes = ["busy"]
            w.computer.onMessage = { message in
                if case .ask = message { return }
                look.close()
                locks += 1
            }
            w.keys.answers = [.success(())]
            denies ? look.deny() : look.approve()
            await look.work?.value
            #expect(w.computer.approvals.isEmpty && w.computer.request != nil && w.computer.heard.count == 2)
            #expect(w.late == [denies ? .denyUnsure : .unsure])
        }
    }

    /// The lock takes the sheet of every window. A window that closes takes Face ID's question with it, and
    /// leaves what it had to tell to the next.
    @Test func everyWindowsSheetGoes() async throws {
        let desk = try await Desk(), one = desk.model.front, (two, screen) = try second(desk)
        defer {
            desk.window.isHidden = true
            screen.isHidden = true
            Notice.shared.place = nil
        }
        desk.ask("apt-get", "update")
        two.root.open(desk.server)
        let look = try await Hosted.eventually { two.root.shown }
        #expect(await eventually { look.request != nil && look.takesTouches })
        one.root.told(desk.server)
        #expect(two.root.waiting != nil)
        desk.model.windowList.sceneGone(two)
        #expect(look.phase == .closed && two.root.waiting == nil && Notice.shared.message == "studio asks for root")

        let setup = RootSetup(id: UUID(), computer: "Desk", arch: .x86, center: desk.model.root, isInFront: { true })
        let (three, other) = try second(desk)
        defer { other.isHidden = true }
        three.rootSetup = setup
        setup.opened()
        #expect(desk.model.root.isSettingUp)
        desk.model.windowList.sceneGone(three)
        #expect(!desk.model.root.isSettingUp, "or no notification would show again")
    }

    // MARK: The lock and the app's coming and going

    @Test func theSheetWaitsForTheLockAndGoesWithIt() async throws {
        let desk = try await Desk(locked: true)
        defer { desk.window.isHidden = true }
        desk.ask("apt-get", "update")
        await desk.model.open(try #require(route(true)))
        #expect(desk.model.front.root.shown == nil && desk.computer.heard.isEmpty)
        await desk.lock.pass(desk.model.lock)
        let look = try await Hosted.eventually { desk.model.front.root.shown }
        #expect(await eventually { look.request != nil && desk.presented?.isBeingPresented == false && look.takesTouches })
        desk.model.lock.enteredBackground()
        desk.lock.now += .seconds(61)
        desk.model.lock.willEnterForeground()
        #expect(look.phase == .closed)
        #expect(await eventually { desk.presented == nil })
    }

    /// The person tapped one computer's notification at the lock, and then another computer asks.
    @Test func aRequestThatComesAtTheLockDoesNotTakeATapsPlace() async throws {
        let desk = try await Desk(locked: true)
        defer { desk.window.isHidden = true }
        let attic = ServerConnection(config: ServerConfig(name: "Attic", url: "https://attic.tail1234.ts.net"), prefs: desk.model.prefs,
                                     notifier: desk.model.notifier, deviceID: "a1b2c3d4")
        desk.model.servers.append(attic)
        try desk.model.root.pairings.put(attic.id, RootStandIn().pair(try await desk.keys.make()))
        desk.ask("apt-get", "update")
        await desk.model.open(try #require(route(true)))
        await desk.model.open(try #require(route(false, ["server": attic.config.url])))
        // Nor does the same computer's next one, whose sheet asks what waits now.
        await desk.model.open(try #require(route(false)))
        #expect(desk.model.front.root.shown == nil)
        await desk.lock.pass(desk.model.lock)
        let look = try await Hosted.eventually { desk.model.front.root.shown }
        #expect(await eventually { look.request?.line == "apt-get update" })
        #expect(desk.model.front.root.waiting?.server === attic, "told of once the first has ended")
        desk.model.front.root.locked()
    }

    @Test func eachComputerHasOnePlaceAtTheLock() {
        let a = UUID(), b = UUID(), c = UUID(), now = ContinuousClock.now
        func shown(_ came: [(UUID, Bool)]) -> [RootsWaiting.Place] {
            var waiting = RootsWaiting()
            for (id, tapped) in came { waiting.add(.init(computer: id, isTapped: tapped, scene: nil, came: now)) }
            let all = waiting.take()
            #expect(waiting.take().isEmpty)
            return all
        }
        func place(_ id: UUID, _ tapped: Bool) -> RootsWaiting.Place { .init(computer: id, isTapped: tapped, scene: nil, came: now) }
        #expect(shown([(a, true), (b, false)]) == [place(a, true), place(b, false)])
        #expect(shown([(b, false), (a, true), (a, false)]) == [place(a, true), place(b, false)])
        #expect(shown([(a, false), (a, true)]) == [place(a, true)])
        #expect(shown([(a, false), (b, false), (a, false)]) == [place(b, false), place(a, false)])
        #expect(shown([(a, true), (b, true), (c, false)]) == [place(b, true), place(a, false), place(c, false)])
    }

    /// Hazard 20. The command is on the sheet and nowhere else: not in a file, the log, a notice, or iOS's
    /// picture for the app switcher.
    @Test func nothingLeaves() async throws {
        let desk = try await Desk(), moments = NotificationCenter(), scene = desk.window.windowScene, marker = "zz-only-on-the-sheet", began = Date()
        defer { desk.window.isHidden = true }
        desk.model.front.root.moments = moments
        desk.ask("apt-get", "install", "-y", marker)
        await desk.model.open(try #require(route(true)))
        let sheet = try await Hosted.eventually { desk.presented }
        let look = sheet.look
        #expect(await eventually { look.request?.line.contains(marker) == true && look.takesTouches })
        #expect(sheet.cover.isHidden)
        for gone in [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            moments.post(name: UIScene.didActivateNotification, object: scene)
            #expect(sheet.cover.isHidden)
            moments.post(name: gone, object: nil)
            #expect(sheet.cover.isHidden, "another window's")
            moments.post(name: gone, object: scene)
            #expect(!sheet.cover.isHidden && sheet.cover.backgroundColor?.cgColor.alpha == 1 && sheet.view.subviews.last === sheet.cover, "\(gone.rawValue)")
        }
        moments.post(name: UIScene.didActivateNotification, object: nil)
        #expect(!sheet.cover.isHidden, "another window came to the front")
        moments.post(name: UIScene.didActivateNotification, object: scene)
        #expect(await eventually { look.takesTouches })
        look.deny()
        #expect(await eventually { look.phase == .ended(.denied) })
        #expect(Notice.shared.message?.contains(marker) != true)

        let log = try OSLogStore(scope: .currentProcessIdentifier)
        let lines = try log.getEntries(at: log.position(date: began)).filter { $0.composedMessage.contains(marker) }
        #expect(lines.isEmpty, "\(lines.map(\.composedMessage))")
        let bytes = Data(marker.utf8)
        let files = FileManager.default.enumerator(at: URL(fileURLWithPath: NSHomeDirectory()), includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey])
        while let file = files?.nextObject() as? URL {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]), values.isRegularFile == true,
                  let changed = values.contentModificationDate, changed >= began, let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            #expect(data.range(of: bytes) == nil, "\(file.lastPathComponent)")
        }
        desk.model.front.root.locked()
    }

    /// Leaving takes Face ID's question down, through iOS's own moments.
    @Test func leavingTheAppEndsFaceID() async throws {
        let w = RootWorld()
        try await w.paired()
        let look = await w.look(), moments = NotificationCenter(), prefs = Prefs(defaults: try #require(UserDefaults(suiteName: "root-\(UUID().uuidString)")))
        let sheet = RootSheetController(look: look, prefs: prefs, moments: moments, isThere: { true }, onClose: {})
        look.approve()
        #expect(await eventually { w.keys.isAsking })
        // Its own panel makes the app resign: the command stays readable beside it, and the question up.
        moments.post(name: UIScene.willDeactivateNotification, object: nil)
        #expect(look.isProving && sheet.cover.isHidden && !w.keys.proofs[0].ended)
        moments.post(name: UIScene.didEnterBackgroundNotification, object: nil)
        #expect(!look.isProving && w.keys.proofs[0].ended && !sheet.cover.isHidden)
        w.keys.answer(.success(()))
        await w.quiet()
        #expect(w.computer.approvals.isEmpty)
    }

    // MARK: Through Beacon

    @Test func beaconCarriesTheMessagesAsTheyAre() async throws {
        let studio = UUID(), w = PushWorld(), computer = RootStandIn(), keys = TestRootKeys()
        let beacon = w.helpers.add(studio, name: "Studio")
        beacon.statusSays = ["root": "x86_64"]
        beacon.root = { action, args in
            guard args.count == 1, let bytes = args.str("message").flatMap(RootMessage.read) else { return .failure(HelperFailure(code: "bad_request", message: "")) }
            let message: RootMessage
            switch (action, bytes.count, bytes[1]) {
            case ("root_ask", 18, 1): message = .ask(about: bytes.dropFirst(2))
            case ("root_answer", 98, 2): message = .approve(identity: Data(bytes[2..<34]), signature: Data(bytes[34...]))
            case ("root_answer", 34, 3): message = .deny(identity: Data(bytes[2...]))
            default: return .failure(HelperFailure(code: "bad_request", message: ""))
            }
            return switch await computer.carry(message, { true }) {
            case .message(let data): .success(["message": RootMessage.written(data)])
            case .failed(let code): .failure(HelperFailure(code: code, message: ""))
            case .unsent: .failure(HelperFailure(code: "", message: ""))
            }
        }
        w.defaults.set(PushWorld.token, forKey: "pushToken.last")
        w.prefs.pushEnabled = true
        let push = PushRegistrar(prefs: w.prefs, deviceID: "abcd1234", environment: "sandbox", defaults: w.defaults, parts: w.parts,
                                 system: NotificationChoiceTests.Phone().system)
        await push.refresh()
        #expect(await eventually { push.rootArch(studio) == .x86 })
        let center = RootCenter(pairings: RootPairings(file: nil), keys: keys) { await push.rootMessage($0, $1, mayLeave: $2) }
        try center.pairings.put(studio, computer.pair(try await keys.make()))
        computer.request = RootFixture.request(["apt-get", "update"])
        guard case .asked(let request, _) = await center.read(studio) else { return #expect(Bool(false), "not read") }
        let signature = try await keys.signed(RootWire.approval(request.identity), center.pairings[studio]!.keys)
        #expect(await center.approve(studio, request, signature, mayLeave: { false }) == .expired && computer.approvals.isEmpty)
        #expect(await center.approve(studio, request, signature, mayLeave: { true }) == .started && computer.approvals == [request.identity])
        // Its Beacon forgot this phone: signed up again, as after any other question that says so.
        let registered = beacon.count("register_push")
        beacon.secret = nil
        #expect(await center.read(studio) == .unreached)
        #expect(await eventually { beacon.count("register_push") > registered && beacon.secret != nil })
        // A word that isn't one of the two.
        beacon.statusSays = ["root": "x86_64; reboot"]
        beacon.serial = 2
        await push.refresh()
        #expect(await eventually { push.rootArch(studio) == nil })
    }

    // MARK: The menu

    @Test func theMenuHasOneQuietItem() {
        var facts = ComputerFacts(name: "Studio", version: "0.14.0")
        #expect(!ComputerStatus.make(facts).menu.contains(.rootCommands))
        facts.hasRoot = true
        facts.hasAccess = true
        #expect(ComputerStatus.make(facts).menu == [.sendTest, .showDetails, .agentAccess, .rootCommands, .reinstall, .remove])
        #expect(NotificationMenuItem.rootCommands.title == "Approve Root Commands…")
        #expect(ComputerStatus.make(facts).line == ComputerStatus.make(ComputerFacts(name: "Studio", version: "0.14.0")).line, "and nothing else says so")
    }

    // MARK: The sheet

    private func shown(_ state: String) async throws -> RootLook {
        let look = RootLook(computer: "studio", parts: RootDemo.parts(state))
        look.cameUp()
        look.start()
        await look.work?.value
        return look
    }

    private func sheet(_ look: RootLook, _ prefs: Prefs) -> RootSheet { RootSheet(look: look, prefs: prefs, isThere: { true }, onClose: {}) }

    private func prefs() throws -> Prefs { Prefs(defaults: try #require(UserDefaults(suiteName: "root-\(UUID().uuidString)"))) }

    /// VoiceOver hears what the command does, the command with every sign, and what an approval means, before
    /// the buttons.
    @Test func voiceOverReadsItAllBeforeTheButtons() async throws {
        try #require(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        let look = try await shown("install"), window = Hosted.window(sheet(look, try prefs()))
        defer { window.isHidden = true }
        let wanted = ["Run This as Root on studio?", "Installs or updates ripgrep.", "Command", "Program: /usr/bin/apt-get", "Folder: /", "Input: none",
                      "Asked by: a program running as abe", "This gives the command full control of studio. " + RootCopy.rest, "Approve", "Deny"]
        var labels: [String] = []
        _ = await eventually {
            labels = Hosted.accessibilityElements(in: window).compactMap(\.accessibilityLabel).filter(wanted.contains)
            return Set(labels) == Set(wanted)
        }
        var seen: [String] = []
        for label in labels where !seen.contains(label) { seen.append(label) }
        #expect(seen == wanted)
        let command = try #require(Hosted.views(CodeText.View.self, in: window).first)
        #expect(command.text == "apt-get install -y ripgrep" && command.accessibilityValue == command.text)
        #expect(command.accessibilityAttributedValue?.attribute(.accessibilitySpeechPunctuation, at: 0, effectiveRange: nil) as? Bool == true)
    }

    /// What the app can't say in a sentence is shown whole, with Deny alone.
    @Test func withoutASentenceThereIsNoApprove() async throws {
        try #require(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        let look = try await shown("unexplained"), window = Hosted.window(sheet(look, try prefs()))
        defer { window.isHidden = true }
        var labels: [String] = []
        #expect(await eventually {
            labels = Hosted.accessibilityElements(in: window).compactMap(\.accessibilityLabel)
            return labels.contains(RootCopy.deny)
        })
        #expect(labels.contains(RootCopy.unexplained) && labels.contains("Command") && labels.contains("Program: /usr/bin/apt-get"))
        #expect(!labels.contains(RootCopy.approve) && !labels.contains { $0.hasPrefix(RootCopy.warning) })
    }

    private func labels(_ step: String) async throws -> (labels: [String], codes: [String]) {
        let setup = RootSetup(id: UUID(), computer: "Studio", arch: .x86, hashes: [.x86: RootDemo.hash], center: RootWorld().center,
                              method: { "Face ID" }, biometry: { .faceID }, isInFront: { false })
        setup.simulate(try #require(RootDemo.steps[step]))
        let window = Hosted.window(RootSetupSheet(setup: setup, theme: try prefs().theme), size: CGSize(width: 402, height: 2400))
        defer { window.isHidden = true }
        var labels: [String] = []
        #expect(await eventually {
            labels = Hosted.accessibilityElements(in: window).compactMap(\.accessibilityLabel)
            return !Hosted.views(CodeText.View.self, in: window).isEmpty && labels.contains { $0.contains("Studio") }
        })
        return (labels, Hosted.views(CodeText.View.self, in: window).map(\.text))
    }

    /// The install line pairs nobody at a computer that is paired already, with this phone or a lost one.
    @Test func theSetupShowsTheLineThatPairs() async throws {
        try #require(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        let page = try await labels("setup-lines")
        #expect(page.codes == [RootProgram.download(.x86), RootProgram.install(.x86, hash: RootDemo.hash), RootProgram.pair])
        #expect(page.labels.contains(RootSetupCopy.thenPair))
        #expect(page.labels.contains(RootSetupCopy.digits))
    }

    /// Nothing was paired here, and perhaps somebody else's phone was: the way out stands beside it.
    @Test func aFailureSaysHowToEndAStrangersPairing() async throws {
        try #require(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        let page = try await labels("setup-problem")
        #expect(page.codes == [RootProgram.remove] && page.labels.contains(RootSetupCopy.broke))
        #expect(page.labels.contains(RootSetupCopy.another("Studio").replacingOccurrences(of: "`", with: "")))
    }

    /// While the sheet is on screen the app shows no push, through the way that iOS asks.
    @Test func theSetupSheetHoldsNotificationsBack() async throws {
        let desk = try await Desk(), app = AppDelegate()
        defer { desk.window.isHidden = true }
        app.attach(desk.model)
        #expect(app.shows(test: true, local: false).contains(.banner))
        let setup = RootSetup(id: desk.server.id, computer: "Desk", arch: .x86, center: desk.model.root, isInFront: { true })
        let window = Hosted.window(RootSetupSheet(setup: setup, theme: desk.model.prefs.theme))
        #expect(await eventually { desk.model.root.isSettingUp })
        // Not even one that says it is the test.
        #expect(app.shows(test: true, local: false) == [] && app.shows(test: false, local: false) == [])
        window.rootViewController = UIViewController()
        #expect(await eventually { !desk.model.root.isSettingUp })
        #expect(app.shows(test: true, local: false).contains(.banner))
        window.isHidden = true
    }

    /// Removing the computer from the app takes its pairing and both keys along, and no other's.
    @Test func aRemovedComputerTakesItsKeysAlong() async throws {
        let model = AppModel(prefs: try prefs(), connect: false), keys = TestRootKeys(), computer = RootStandIn()
        let gone = ServerConfig(name: "Desk", url: Self.address), stays = ServerConfig(name: "Attic", url: "https://attic.tail1234.ts.net")
        model.prefs.servers = [gone, stays]
        model.rebuildServers()
        for id in [gone.id, stays.id] { try model.root.pairings.put(id, computer.pair(try await keys.make())) }
        model.prefs.servers = [stays]
        model.rebuildServers()
        #expect(model.root.pairings[gone.id] == nil && model.root.pairings[stays.id] != nil)
    }

    /// Hazard 15: Approve comes after the whole command, at any text size.
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge])
    func approveAfterTheEnd(_ size: UIContentSizeCategory) async throws {
        let look = try await shown("long"), window = Hosted.window(sheet(look, try prefs()), size: CGSize(width: 375, height: 667), category: size)
        defer { window.isHidden = true }
        let text = try await Hosted.eventually { Hosted.views(CodeText.View.self, in: window).first { $0.bounds.height > 0 } }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(text.text == look.request?.line)
        let needs = text.sizeThatFits(CGSize(width: text.bounds.width, height: .greatestFiniteMagnitude))
        #expect(text.bounds.height + 1 >= needs.height && needs.width <= text.bounds.width + 1 && !text.isScrollEnabled)
        let scroll = try #require(Hosted.views(UIScrollView.self, in: window).first { !($0 is UITextView) && text.isDescendant(of: $0) })
        #expect(scroll.contentSize.height > scroll.convert(text.bounds, from: text).maxY + 88, "the buttons come after it")
        #expect(scroll.contentSize.height > scroll.bounds.height, "and have to be scrolled to")
    }

    // MARK: Pictures

    /// Each state as it looks (`root-shots` in the test host's temporary folder), to be looked at: an iPhone,
    /// the folded and unfolded iPhone Duo, half its screen, an iPad's sheet and the largest text.
    @Test(arguments: Array(RootDemo.commands.keys) + RootDemo.ends + Array(RootDemo.steps.keys))
    func pictures(_ state: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("root-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefs = try prefs()
        let shapes: [(String, CGSize, UIContentSizeCategory, Bool)] = [
            ("phone", CGSize(width: 402, height: 820), .large, false), ("phone", CGSize(width: 402, height: 820), .large, true),
            ("folded", CGSize(width: 382, height: 660), .large, false), ("unfolded", CGSize(width: 820, height: 640), .large, true),
            ("half", CGSize(width: 320, height: 600), .large, false), ("ipad", CGSize(width: 704, height: 980), .large, false),
            ("largest", CGSize(width: 402, height: 820), .accessibilityExtraExtraExtraLarge, false),
        ]
        for (name, size, category, dark) in shapes {
            prefs.systemScheme = dark ? .dark : .light
            let view: AnyView
            if let step = RootDemo.steps[state] {
                let setup = RootSetup(id: UUID(), computer: "Studio", arch: .x86, hashes: [.x86: RootDemo.hash], center: RootWorld().center,
                                      method: { "Face ID" }, biometry: { state == "setup-noface" ? .passcode() : .faceID }, isOff: { state == "setup-off" }, isInFront: { false })
                setup.simulate(step)
                view = AnyView(RootSetupSheet(setup: setup, theme: prefs.theme))
            } else {
                let look = try await shown(state)
                RootDemo.play(state, look)
                if RootDemo.ends.contains(state) {
                    #expect(await eventually { look.phase == .sent || look.isSettled || state == "unavailable" && look.phase != .asking(look.request!, problem: nil) && !look.isProving })
                    if state != "sent" { #expect(await eventually { look.phase != .sent && look.phase != .denying && !look.isProving }) }
                }
                view = AnyView(sheet(look, prefs))
            }
            let window = Hosted.window(view, size: size, category: category)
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

/// Holds whoever waits until `go`.
@MainActor
private final class Held {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func go() {
        isOpen = true
        for w in waiting { w.resume() }
        waiting = []
    }
}

extension TestRootKeys {
    /// A signature as after Face ID.
    @MainActor func signed(_ message: Data, _ keys: RootKeyPair) async throws -> Data {
        answers.insert(.success(()), at: 0)
        return try await sign(message, proof(""), keys)
    }
}
