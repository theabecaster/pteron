import GlanceModel
import RexKit
import Testing
import UIKit
@testable import Pteron

@MainActor
/// One at a time: the covers go over the test host's one scene.
@Suite(.serialized) struct AppLockTests {
    /// The time, the app's place and iOS's answer, moved by hand.
    @MainActor
    final class World {
        var now = ContinuousClock.now
        var active = true
        var method = LockMethod.faceID
        var asked: [String] = []
        var cancels = 0
        private var pending: [CheckedContinuation<AppLock.Answer, Never>] = []
        /// Checks that were answered and don't run on yet.
        private var waking = 0

        var parts: AppLock.Parts {
            AppLock.Parts(now: { self.now }, isActive: { self.active }, check: { reason in
                self.asked.append(reason)
                let answer = await withCheckedContinuation { self.pending.append($0) }
                self.waking -= 1
                return answer
            }, cancel: {
                self.cancels += 1
                self.answer(.refused)
            }, method: { self.method })
        }

        func answer(_ a: AppLock.Answer) {
            let all = pending
            pending = []
            waking += all.count
            for p in all { p.resume(returning: a) }
        }

        /// What was answered has run on, and a check the lock began has asked.
        func settle() async {
            await eventually { waking == 0 }
            await mainTurn()
        }

        /// iOS is asked: the check of a setting begins on another thread.
        func question() async { await eventually { !pending.isEmpty } }

        /// Unlock is tapped and iOS lets the person in.
        func pass(_ lock: AppLock) async {
            let before = asked.count
            lock.unlock()
            await eventually { asked.count > before }
            answer(.passed)
            await eventually { !lock.hides }
            await settle()
        }

        /// A check of `lock` that iOS answers with `a`, its panel over the app meanwhile.
        func panel(_ lock: AppLock, _ a: AppLock.Answer) async {
            await question()
            lock.resigned()
            active = false
            answer(a)
            await settle()
            active = true
            lock.becameActive()
            await settle()
        }
    }

    private func away(_ lock: AppLock, _ world: World, _ seconds: Double) { Self.away(lock, world, seconds) }

    static func away(_ lock: AppLock, _ world: World, _ seconds: Double) {
        lock.resigned()
        lock.enteredBackground()
        world.now += .seconds(seconds)
        lock.willEnterForeground()
        lock.becameActive()
    }

    @Test func offItStaysOffWhateverTheAppDoes() {
        let world = World(), lock = AppLock(on: false, parts: world.parts)
        var changes = 0
        lock.changed = { changes += 1 }
        lock.start()
        away(lock, world, 3600)
        #expect(lock.state == .off && !lock.hides && changes == 0 && world.asked.isEmpty)
    }

    @Test func aLaunchIsLockedAndAsksOnceByItself() async {
        let world = World(), lock = AppLock(on: true, parts: world.parts)
        #expect(lock.state == .locked && lock.hides)
        lock.becameActive()
        await world.panel(lock, .refused)
        // The panel's own coming and going asks for nothing: Unlock does.
        #expect(lock.state == .locked && world.asked.count == 1)
        lock.unlock()
        lock.unlock()
        await world.settle()
        #expect(world.asked.count == 2)
        await world.panel(lock, .passed)
        #expect(lock.state == .open && world.asked.count == 2)
    }

    /// The check passes while iOS's panel is still up: nothing shows until the app is active.
    @Test func ownPanelKeepsTheCoverUntilTheAppIsActive() async {
        let world = World(), lock = AppLock(on: true, parts: world.parts)
        lock.becameActive()
        await world.settle()
        lock.resigned()
        world.active = false
        world.answer(.passed)
        await world.settle()
        #expect(lock.state == .covered)
        world.active = true
        lock.becameActive()
        #expect(lock.state == .open)
    }

    @Test func aShortTripAsksForNothingAndAMinuteDoes() async {
        let world = World(), lock = AppLock(on: false, parts: world.parts)
        async let turned = lock.turn(on: true)
        await world.question()
        world.answer(.passed)
        #expect(await turned == .passed && lock.state == .open)
        let before = world.asked.count
        // Control Center: covered, and open again.
        lock.resigned()
        #expect(lock.state == .covered)
        world.now += .seconds(600)
        lock.becameActive()
        #expect(lock.state == .open)
        away(lock, world, 59)
        await world.settle()
        #expect(lock.state == .open && world.asked.count == before)
        away(lock, world, 60)
        await world.settle()
        #expect(lock.state == .locked && world.asked.count == before + 1)
        // Left with the question up: it is taken down, its answer counts for nothing, and the
        // next return asks again.
        lock.resigned()
        lock.enteredBackground()
        await world.settle()
        #expect(world.cancels == 1 && lock.state == .locked)
        lock.willEnterForeground()
        lock.becameActive()
        await world.settle()
        #expect(world.asked.count == before + 2)
        world.answer(.refused)
    }

    /// What the person started and that waits compares it: a lock counts once, from the moment it is due, and
    /// opening it again takes nothing back.
    @Test func eachLockCountsFromTheMomentItIsDue() async {
        let world = World(), lock = AppLock(on: false, parts: world.parts)
        away(lock, world, 3600)
        #expect(lock.locks == 0, "off")
        async let turned = lock.turn(on: true)
        await world.question()
        world.answer(.passed)
        #expect(await turned == .passed)
        away(lock, world, 59)
        #expect(lock.locks == 0 && lock.state == .open)
        // The app may run on for a while in the background.
        lock.resigned()
        lock.enteredBackground()
        world.now += .seconds(59)
        #expect(lock.locks == 0)
        world.now += .seconds(1)
        #expect(lock.locks == 1)
        lock.willEnterForeground()
        #expect(lock.locks == 1 && lock.state == .locked)
        lock.becameActive()
        await world.panel(lock, .passed)
        #expect(lock.locks == 1 && lock.state == .open)
        async let off = lock.turn(on: false)
        await world.question()
        world.answer(.passed)
        #expect(await off == .passed && lock.locks == 1)
    }

    @Test func turningItOnOrOffNeedsTheCheck() async {
        let world = World(), lock = AppLock(on: false, parts: world.parts)
        async let cancelled = lock.turn(on: true)
        await world.question()
        world.answer(.refused)
        #expect(await cancelled == .refused && lock.state == .off)
        async let on = lock.turn(on: true)
        await world.question()
        world.answer(.passed)
        #expect(await on == .passed && lock.state == .open)
        async let refused = lock.turn(on: false)
        await world.question()
        world.answer(.refused)
        #expect(await refused == .refused && lock.state == .open)
        async let off = lock.turn(on: false)
        await world.question()
        world.answer(.passed)
        #expect(await off == .passed && lock.state == .off)
    }

    /// The passcode was removed: the app stays locked and says what to do, and Unlock works
    /// again once there is one.
    @Test func aRemovedPasscodeIsNoDeadEnd() async {
        let world = World(), lock = AppLock(on: true, parts: world.parts)
        lock.becameActive()
        await world.question()
        world.answer(.noPasscode)
        await world.settle()
        #expect(lock.state == .locked && lock.needsPasscode)
        await world.pass(lock)
        #expect(lock.state == .open && !lock.needsPasscode)
    }

    @Test func whatWaitsRunsOnceItOpensAndTheNewestOfAKindWins() async {
        let world = World(), lock = AppLock(on: true, parts: world.parts)
        var ran: [String] = []
        lock.whenOpen(.pane) { ran.append("old pane") }
        lock.whenOpen(.link) { ran.append("link") }
        lock.whenOpen(.pane) { ran.append("pane") }
        lock.whenOpen(.tab) { ran.append("tab") }
        #expect(ran.isEmpty)
        await world.pass(lock)
        #expect(ran == ["tab", "pane", "link"])
        lock.whenOpen(.tab) { ran.append("now") }
        #expect(ran.last == "now")
    }

    @Test func theTestHostsModelHasNoLockAndNoCover() {
        let name = "PteronTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = Prefs(defaults: defaults)
        #expect(!prefs.requireFaceID)
        prefs.requireFaceID = true
        #expect(Prefs(defaults: defaults).requireFaceID)
        let model = AppModel(prefs: prefs, connect: false)
        #expect(model.lock.state == .off && !LockWindow.isUp)
    }

    // MARK: The cover

    private func hosted(_ world: World) throws -> (AppModel, UIWindow) {
        let name = "PteronTests.\(UUID().uuidString)"
        let model = AppModel(prefs: Prefs(defaults: UserDefaults(suiteName: name)!), connect: false, lock: AppLock(on: true, parts: world.parts))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        model.front.uiWindow = window
        return (model, window)
    }

    @Test func theCoverIsAboveEverythingAndTheAppsWindowIsStillFound() async throws {
        let world = World()
        let (model, window) = try hosted(world)
        defer { window.isHidden = true }
        let trace = KeyboardTrace()
        defer { trace.stop() }
        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        window.rootViewController?.view.addSubview(field)
        field.becomeFirstResponder()
        model.lockCover.update()
        let cover = try #require(window.windowScene?.windows.compactMap { $0 as? LockWindow }.first { !$0.isHidden })
        #expect(cover.windowLevel == LockWindow.level, "UIKit takes the level as it is")
        #expect(cover.isKeyWindow && cover.accessibilityViewIsModal)
        #expect(LockWindow.isUp && window.accessibilityElementsHidden)
        #expect(!(ScreenInspector.keyWindow is LockWindow))
        #expect(!field.isFirstResponder && model.front.palette.padHold.active, "the keyboard goes, and its room stays")
        // Unlock is all there is to touch, and no other point of it lets a touch through.
        #expect(!cover.screenView.button.isHidden)
        #expect(cover.hitTest(CGPoint(x: 3, y: 3), with: nil) != nil)

        await world.pass(model.lock)
        // The keyboard may take a slow simulator longer than a few turns.
        try await eventually(after: trace.giveBack) { field.isFirstResponder }
        #expect(!LockWindow.isUp && !window.accessibilityElementsHidden && field.isFirstResponder)
    }

    /// A tap on what tells of a kept reply: the tab changes under the cover, Compose waits for the
    /// check, and a newer tap takes its place.
    @Test func aKeptReplyOpensInComposeOnlyOnceTheAppIsOpen() async throws {
        let world = World()
        let (model, window) = try hosted(world)
        defer { window.isHidden = true }
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers = [server]
        let blocks = ["old", "new"].map { ["block_id": $0, "creator_name": "com.superlogical.terminal"] as JSONObject }
        let tab: JSONObject = ["window_id": "w1", "layers": [["kind": "tiled", "blocks": blocks] as JSONObject]]
        server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "label": "api", "active_window_id": "w1", "windows": [tab]])]
        func slot(_ block: String) -> ComposeSlot { model.compose.slots.slot(for: .init(server: server.id, session: "s1", block: block)) }
        for block in ["old", "new"] {
            var route = PushRoute(server: server.config.url, sessionID: "s1", windowID: "w1", blockID: block)
            route.compose = true
            #expect(await model.open(route, timeout: 1))
        }
        #expect(model.focusedPane["w1"] == "new" && !slot("new").open && !slot("old").open)
        await world.pass(model.lock)
        #expect(slot("new").open && !slot("old").open)
    }

    /// One window goes to the background while the app stays in front with another: iOS takes a picture
    /// of it for the app switcher as the post returns.
    @Test func aWindowThatGoesAloneIsCoveredUntilItIsBack() async throws {
        let world = World()
        let (model, window) = try hosted(world)
        defer { window.isHidden = true }
        let scene = try #require(window.windowScene)
        func covers() -> [LockWindow] { scene.windows.compactMap { $0 as? LockWindow }.filter { !$0.isHidden } }
        func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: scene) }
        model.lock.start()
        await world.pass(model.lock)
        #expect(model.lock.state == .open && covers().isEmpty)
        window.rootViewController?.present(UIViewController(), animated: false)

        post(UIScene.didEnterBackgroundNotification)
        #expect(covers().count == 1 && covers().first?.windowLevel == LockWindow.level, "over its sheets too")
        #expect(covers().first?.screenView.button.isHidden == true)
        #expect(!LockWindow.isUp && !window.accessibilityElementsHidden, "the app itself is open")
        // The app leaves and comes back with the other window only.
        model.lock.resigned()
        #expect(LockWindow.isUp && covers().count == 1)
        model.lock.becameActive()
        #expect(covers().count == 1 && !LockWindow.isUp)

        post(UIScene.willEnterForegroundNotification)
        #expect(covers().isEmpty)
        // Back while the app is locked: the cover stays until the check.
        post(UIScene.didEnterBackgroundNotification)
        model.lock.resigned()
        post(UIScene.willEnterForegroundNotification)
        #expect(covers().count == 1 && LockWindow.isUp)
        model.lock.becameActive()
        #expect(covers().isEmpty)
    }

    @Test func aWindowThatGoesAloneIsNotCoveredWithTheSettingOff() throws {
        let model = AppModel(prefs: Prefs(defaults: UserDefaults(suiteName: "PteronTests.\(UUID().uuidString)")!), connect: false)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        model.lock.start()
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        #expect(!scene.windows.contains { $0 is LockWindow })
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
    }

    /// A launch: SwiftUI shows the app's window after the cover is up.
    @Test func aWindowThatComesUnderTheLockIsHiddenFromVoiceOverToo() async throws {
        let world = World()
        let (model, first) = try hosted(world)
        defer { first.isHidden = true }
        model.lockCover.update()
        let window = UIWindow(windowScene: try #require(first.windowScene))
        defer { window.isHidden = true }
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        #expect(window.accessibilityElementsHidden && !window.isKeyWindow)

        await world.pass(model.lock)
        #expect(!LockWindow.isUp && !window.accessibilityElementsHidden)
    }

    /// With an agent's answer up: the cover is there before `willResignActive` returns, and so before iOS
    /// takes the app switcher's picture, and VoiceOver can't reach the answer. Once locked, it is gone.
    @Test func anAnswerIsCoveredBeforeTheAppSwitchersPicture() async throws {
        let world = World()
        let (model, window) = try hosted(world)
        defer { window.isHidden = true }
        model.lock.start()
        await world.pass(model.lock)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.front.answers.present(server, LastAnswerTests.place, LastAnswerDemo.parts("text"))
        let text = try await Hosted.eventually { Hosted.views(AnswerUITextView.self, in: window).first { $0.window != nil } }
        let look = try #require(model.front.answers.shown)
        #expect(!LockWindow.isUp && text.window === window && !window.accessibilityElementsHidden)
        try? await Task.sleep(for: .milliseconds(700))
        try Hosted.draw(window.windowScene, to: "answer-shots", "lock-before")

        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        let cover = try #require(window.windowScene?.windows.compactMap { $0 as? LockWindow }.first { !$0.isHidden })
        #expect(cover.windowLevel > window.windowLevel && cover.accessibilityViewIsModal && cover.alpha == 1)
        #expect(cover.convert(cover.bounds, to: nil).contains(text.convert(text.bounds, to: nil)))
        #expect(window.accessibilityElementsHidden, "the sheet is in this window")
        try Hosted.draw(window.windowScene, to: "answer-shots", "lock-covered")
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(!LockWindow.isUp && !window.accessibilityElementsHidden)
        guard case .shown = look.phase else { return #expect(Bool(false), "a short trip took it away") }

        away(model.lock, world, 60)
        #expect(model.lock.state == .locked && LockWindow.isUp && look.phase == .closed)
        #expect(await eventually { window.rootViewController?.presentedViewController == nil })
        await world.question()
        world.answer(.passed)
        await world.settle()
        #expect(!LockWindow.isUp)
    }

    /// Left before the check began: iOS is never asked in the background.
    @Test func aCheckThatHadNotBegunWhenTheAppLeftAsksNothing() async {
        let world = World(), lock = AppLock(on: true, parts: world.parts)
        lock.becameActive()
        lock.resigned()
        lock.enteredBackground()
        await world.settle()
        #expect(world.asked.isEmpty)
        lock.willEnterForeground()
        lock.becameActive()
        await world.settle()
        #expect(world.asked.count == 1)
        world.answer(.refused)
    }

    @Test func theCoverAloneTakesNoKeyboard() async throws {
        let world = World()
        let (model, window) = try hosted(world)
        defer { window.isHidden = true }
        await world.pass(model.lock)
        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        window.rootViewController?.view.addSubview(field)
        field.becomeFirstResponder()
        model.lock.resigned()
        let cover = try #require(window.windowScene?.windows.compactMap { $0 as? LockWindow }.first { !$0.isHidden })
        #expect(cover.screenView.button.isHidden && field.isFirstResponder && !model.front.palette.padHold.active)
        model.lock.becameActive()
        #expect(!LockWindow.isUp && field.isFirstResponder)
    }

    // MARK: Its words

    @Test func settingsNameTheComputersThatStillShowText() {
        #expect(LockCopy.stillShown(old: [], away: []).isEmpty)
        #expect(LockCopy.stillShown(old: ["Studio"], away: ["Laptop"])
            == ["Notifications from Studio still show their text. Update \(Brand.beaconName) there.",
                "Notifications from Laptop still show their text until \(Brand.appName) connects there."])
        #expect(LockCopy.title(.touchID) == "Require Touch ID" && LockCopy.title(.passcode()) == "Require Passcode")
    }
}
