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
        let category = try #require(AppDelegate.notificationCategories.first { $0.identifier == "ROOT_REQUEST" })
        #expect(category.actions.isEmpty, "nothing can be approved from a notification")
        #expect(PushRegistration.version == 5)
        // Whatever else came with it is left where it is.
        #expect(route(true, ["command": "apt-get update", "ask": "00112233445566ff", "seconds": 90]) == route(true))
        #expect(route(true, category: "AGENT_CHOICE") == nil && route(true, ["server": ""]) == nil && route(true, ["server": 7]) == nil)
        // Not one that opens a pane.
        #expect(PushRoute(userInfo: ["server": Self.address]) == nil)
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
        #expect(await Hosted.settle { look.request != nil })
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
        #expect(await Hosted.settle { look.phase == .ended(.notPaired) })
        desk.model.front.root.locked()
    }

    /// Hazard 16, on screen: the next request is told of once the first has ended.
    @Test func theNextOneIsToldOfAfterTheFirst() async throws {
        let desk = try await Desk()
        defer { desk.window.isHidden = true }
        desk.ask("apt-get", "update")
        await desk.model.open(try #require(route(true)))
        let look = try await Hosted.eventually { desk.model.front.root.shown }
        #expect(await Hosted.settle { look.request != nil && look.takesTouches })
        await desk.model.open(try #require(route(false)))
        #expect(Notice.shared.message == nil && desk.model.front.root.waiting != nil && look.request?.line == "apt-get update")
        look.deny()
        #expect(await Hosted.settle { look.phase == .ended(.denied) })
        #expect(Notice.shared.message == "studio asks for root" && desk.model.front.root.waiting == nil)
        desk.model.front.root.locked()
    }

    // MARK: The lock and the app's coming and going

    @Test func theSheetWaitsForTheLockAndGoesWithIt() async throws {
        let desk = try await Desk(locked: true)
        defer { desk.window.isHidden = true }
        desk.ask("apt-get", "update")
        await desk.model.open(try #require(route(true)))
        #expect(desk.model.front.root.shown == nil && desk.computer.heard.isEmpty)
        desk.model.lock.unlock()
        await desk.lock.settle()
        desk.lock.answer(.passed)
        await desk.lock.settle()
        let look = try await Hosted.eventually { desk.model.front.root.shown }
        #expect(await Hosted.settle { look.request != nil && desk.presented != nil })
        try? await Task.sleep(for: .milliseconds(800))
        desk.model.lock.enteredBackground()
        desk.lock.now += .seconds(61)
        desk.model.lock.willEnterForeground()
        #expect(look.phase == .closed)
        #expect(await Hosted.settle { desk.presented == nil })
    }

    /// Hazard 20. The command is on the sheet and nowhere else: not in a file, the log, a notice, or iOS's
    /// picture for the app switcher.
    @Test func nothingLeaves() async throws {
        let desk = try await Desk(), marker = "zz-only-on-the-sheet", began = Date()
        defer { desk.window.isHidden = true }
        desk.ask("apt-get", "install", "-y", marker)
        await desk.model.open(try #require(route(true)))
        let sheet = try await Hosted.eventually { desk.presented }
        let look = sheet.look
        #expect(await Hosted.settle { look.request?.line.contains(marker) == true && look.takesTouches })
        #expect(sheet.cover.isHidden)
        for gone in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            #expect(sheet.cover.isHidden)
            NotificationCenter.default.post(name: gone, object: nil)
            #expect(!sheet.cover.isHidden && sheet.cover.backgroundColor?.cgColor.alpha == 1 && sheet.view.subviews.last === sheet.cover, "\(gone.rawValue)")
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(await Hosted.settle { look.takesTouches })
        look.deny()
        #expect(await Hosted.settle { look.phase == .ended(.denied) })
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
        let look = await w.look(), prefs = Prefs(defaults: try #require(UserDefaults(suiteName: "root-\(UUID().uuidString)")))
        let sheet = RootSheetController(look: look, prefs: prefs, isThere: { true }, onClose: {})
        look.approve()
        await w.settle()
        // Its own panel makes the app resign: the command stays readable beside it, and the question up.
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        #expect(look.isProving && sheet.cover.isHidden && !w.keys.proofs[0].ended)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(!look.isProving && w.keys.proofs[0].ended && !sheet.cover.isHidden)
        w.keys.answer(.success(()))
        await w.settle()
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
        await w.eventually { push.rootArch(studio) != nil }
        #expect(push.rootArch(studio) == .x86)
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
        await w.eventually { beacon.count("register_push") > registered }
        #expect(beacon.secret != nil)
        // A word that isn't one of the two.
        beacon.statusSays = ["root": "x86_64; reboot"]
        beacon.serial = 2
        await push.refresh()
        await w.quiet()
        #expect(push.rootArch(studio) == nil)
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
        _ = await Hosted.settle {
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
        #expect(await Hosted.settle {
            labels = Hosted.accessibilityElements(in: window).compactMap(\.accessibilityLabel)
            return labels.contains(RootCopy.deny)
        })
        #expect(labels.contains(RootCopy.unexplained) && labels.contains("Command") && labels.contains("Program: /usr/bin/apt-get"))
        #expect(!labels.contains(RootCopy.approve) && !labels.contains { $0.hasPrefix(RootCopy.warning) })
    }

    private func labels(_ step: String) async throws -> (labels: [String], codes: [String]) {
        let setup = RootSetup(id: UUID(), computer: "Studio", arch: .x86, hashes: [.x86: RootDemo.hash], center: RootWorld().center,
                              method: { "Face ID" }, isInFront: { false })
        setup.simulate(try #require(RootDemo.steps[step]))
        let window = Hosted.window(RootSetupSheet(setup: setup, theme: try prefs().theme), size: CGSize(width: 402, height: 2400))
        defer { window.isHidden = true }
        var labels: [String] = []
        #expect(await Hosted.settle {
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
        #expect(await Hosted.settle { desk.model.root.isSettingUp })
        // Not even one that says it is the test.
        #expect(app.shows(test: true, local: false) == [] && app.shows(test: false, local: false) == [])
        window.rootViewController = UIViewController()
        #expect(await Hosted.settle { !desk.model.root.isSettingUp })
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
                                      method: { "Face ID" }, isOff: { state == "setup-off" }, isInFront: { false })
                setup.simulate(step)
                view = AnyView(RootSetupSheet(setup: setup, theme: prefs.theme))
            } else {
                let look = try await shown(state)
                RootDemo.play(state, look)
                if RootDemo.ends.contains(state) {
                    #expect(await Hosted.settle { look.phase == .sent || look.isSettled || state == "unavailable" && look.phase != .asking(look.request!, problem: nil) && !look.isProving })
                    if state != "sent" { #expect(await Hosted.settle { look.phase != .sent && look.phase != .denying && !look.isProving }) }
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

extension TestRootKeys {
    /// A signature as after Face ID.
    @MainActor func signed(_ message: Data, _ keys: RootKeyPair) async throws -> Data {
        answers.insert(.success(()), at: 0)
        return try await sign(message, proof(""), keys)
    }
}
