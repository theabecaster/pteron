import RexKit
import XCTest
@testable import Pteron

/// Who has the keyboard, with real hosts in a window: at most one terminal is first responder,
/// and it is the active pane's.
@MainActor
final class KeyboardFocusHostTests: XCTestCase {
    private var window: UIWindow!
    private var hardware = true
    private var trace: KeyboardTrace!

    override func setUp() async throws {
        trace = KeyboardTrace()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "the test host is not in the foreground")
    }

    override func tearDown() async throws {
        trace.stop()
        window.isHidden = true
        window = nil
    }

    private func makeHost() -> TerminalHost {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let host = TerminalHost(stream: TerminalStream(control: control, sessionID: "s", blockID: "b"), sizing: .mirror,
                                fontSize: 12, theme: ThemeStore.fallback)
        host.hardwareKeyboard = { [unowned self] in self.hardware }
        // Too small to lay out, so the host never starts its stream.
        host.frame = CGRect(x: 0, y: 0, width: 10, height: 10)
        window.rootViewController?.view.addSubview(host)
        trace.follow(host)
        return host
    }

    /// Lets the hosts' hops to the main queue run (two deep for a pane that gives up the keyboard).
    private func settle() async throws {
        for _ in 0..<4 {
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        }
        try await trace.giveBack()
    }

    /// The same, then until the keyboard is where it belongs: on a slow simulator it takes longer than
    /// a few turns.
    private func settle(until done: @autoclosure () -> Bool) async throws {
        try await settle()
        try await eventually(after: trace.giveBack) { done() }
    }

    /// Blocks the main thread for longer than a pane may claim the keyboard it had (a second).
    private func stall() { Thread.sleep(forTimeInterval: 1.1) }

    /// The first responders among the hosts' terminals.
    private func holders(_ hosts: [TerminalHost]) -> [Int] {
        hosts.indices.filter { hosts[$0].term.isFirstResponder }
    }

    func testTheReviewedDefect() async throws {
        // Split layout; the hide key on pane B; tap pane A; the pane.focus shortcut to B.
        // B showed as active but the keys still went to A.
        let a = makeHost(), b = makeHost()
        b.isActive = true
        try await settle(until: b.term.isFirstResponder)
        try XCTSkipUnless(b.term.isFirstResponder, "the test host gave no first responder")
        b.hideKeyboard()
        XCTAssertTrue(b.userHidKeyboard)

        // Tap A (keyboard not up there): it focuses and becomes the active pane.
        XCTAssertEqual(a.tap(at: CGPoint(x: 2, y: 2), shift: false, keyboardUp: false, hadSelection: false), .focus(clearsSelection: false))
        b.isActive = false
        a.isActive = true
        try await settle(until: holders([a, b]) == [0])
        XCTAssertEqual(holders([a, b]), [0])

        // The shortcut makes B active again.
        a.isActive = false
        b.isActive = true
        try await settle(until: holders([a, b]) == [1])
        XCTAssertEqual(holders([a, b]), [1], "the keyboard follows the active pane, hidden there or not")
        // And the software keyboard stays hidden on B: no key bar, an empty input view.
        XCTAssertTrue(b.keyboardQuiet)
        XCTAssertNil(b.term.inputAccessoryView)
        XCTAssertNotNil(b.term.inputView)
        XCTAssertTrue(b.userHidKeyboard)

        // A tap on B shows it again.
        _ = b.tap(at: CGPoint(x: 2, y: 2), shift: false, keyboardUp: false, hadSelection: false)
        XCTAssertFalse(b.keyboardQuiet)
        XCTAssertNotNil(b.term.inputAccessoryView)
        XCTAssertNil(b.term.inputView)
        XCTAssertFalse(b.userHidKeyboard)
        XCTAssertTrue(b.term.isFirstResponder)
    }

    func testAtMostOneTerminalHoldsTheKeyboardAndItIsTheActivePanes() async throws {
        let hosts = [makeHost(), makeHost(), makeHost()]
        hosts[0].isActive = true
        try await settle(until: hosts[0].term.isFirstResponder)
        try XCTSkipUnless(hosts[0].term.isFirstResponder, "the test host gave no first responder")
        // Every order SwiftUI may apply a pane switch in: the old pane first, or the new one.
        let switches: [(from: Int, to: Int, oldFirst: Bool)] = [(0, 1, true), (1, 2, false), (2, 0, true), (0, 2, false), (2, 1, true)]
        for s in switches {
            if s.oldFirst {
                hosts[s.from].isActive = false
                hosts[s.to].isActive = true
            } else {
                hosts[s.to].isActive = true
                hosts[s.from].isActive = false
            }
            try await settle(until: holders(hosts) == [s.to])
            XCTAssertEqual(holders(hosts), [s.to], "\(s)")
        }
    }

    func testAPaneThatStopsBeingActiveGivesTheKeyboardUpEvenWhenNoPaneTakesIt() async throws {
        let a = makeHost(), b = makeHost()
        a.isActive = true
        try await settle(until: a.term.isFirstResponder)
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")
        // B becomes active while it is off screen (its tab isn't shown): it can't take the keyboard.
        b.removeFromSuperview()
        a.isActive = false
        b.isActive = true
        try await settle()
        XCTAssertEqual(holders([a, b]), [], "the pane that was left must not keep typing")
    }

    func testTheHideKeyWithAHardwareKeyboardKeepsTheKeysAndHidesTheBar() async throws {
        let a = makeHost()
        a.isActive = true
        try await settle(until: a.term.isFirstResponder)
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")
        XCTAssertNotNil(a.term.inputAccessoryView)
        a.hideKeyboard()
        XCTAssertTrue(a.term.isFirstResponder, "a hardware keyboard still types into the active pane")
        XCTAssertTrue(a.keyboardQuiet)
        XCTAssertNil(a.term.inputAccessoryView)

        // Whatever frees the keyboard later (the app active again, a keyboard connecting) never
        // brings the software keyboard back.
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.keyboardQuiet)
        XCTAssertTrue(a.term.isFirstResponder)
    }

    func testTheHideKeyWithoutAHardwareKeyboardResignsAndStaysDown() async throws {
        hardware = false
        let a = makeHost()
        a.isActive = true
        a.focusKeyboard()
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")
        a.hideKeyboard()
        XCTAssertFalse(a.term.isFirstResponder)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder, "nothing brings a hidden keyboard back but a tap")

        // A hardware keyboard connects: its keys go to the active pane, and still nothing shows.
        hardware = true
        NotificationCenter.default.post(name: .GCKeyboardDidConnect, object: nil)
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.term.isFirstResponder, trace.report(a))
        XCTAssertTrue(a.keyboardQuiet)
        XCTAssertNil(a.term.inputAccessoryView)
    }

    func testACoveredPaneGivesUpTheKeyboardAndTakesItBack() async throws {
        hardware = false
        let a = makeHost()
        a.isActive = true
        a.focusKeyboard()
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")

        // A sheet, an alert or a menu went up over the pane (UIKit dims its tint).
        a.coverChanged(covered: true)
        XCTAssertFalse(a.term.isFirstResponder, "nothing types into a pane behind a sheet")
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)

        // The cover goes: the pane has the keyboard again, without a hardware keyboard too.
        a.coverChanged(covered: false)
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.term.isFirstResponder, trace.report(a))

        // A pane that had no keyboard takes none when a cover goes.
        let b = makeHost()
        b.coverChanged(covered: true)
        b.coverChanged(covered: false)
        try await settle()
        XCTAssertFalse(b.term.isFirstResponder)
    }

    /// The sidebar's drawer over the pane: the keyboard goes, and is back when the drawer goes
    /// without another tab picked.
    func testTheDrawerPutsTheKeyboardAwayAndBringsItBack() async throws {
        hardware = false
        let a = makeHost()
        a.isActive = true
        a.focusKeyboard()
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")

        a.setUnderDrawer(true)
        XCTAssertFalse(a.term.isFirstResponder)
        // A sheet from the drawer (Settings) comes and goes: the drawer is still there.
        a.coverChanged(covered: true)
        a.coverChanged(covered: false)
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder, "the drawer still covers the pane")
        a.setUnderDrawer(false)
        try await settle(until: a.keyboardUp)
        XCTAssertTrue(a.keyboardUp)

        // Another tab was picked: down, and a later cover doesn't raise it.
        a.setUnderDrawer(true)
        a.setUnderDrawer(false, restore: false)
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)
        a.coverChanged(covered: true)
        a.coverChanged(covered: false)
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)

        // Down as the drawer came: down when it goes.
        a.setUnderDrawer(true)
        XCTAssertFalse(a.drawerTookKeyboard)
        a.setUnderDrawer(false)
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)
    }

    /// Compose's field had the keyboard: it is the one that gets it back, draft and all.
    func testTheDrawerGivesTheKeyboardBackToCompose() async throws {
        hardware = false
        let a = makeHost()
        a.isActive = true
        a.focusKeyboard()
        // Compose takes the keyboard only once the key bar is in the keyboard's window.
        try await settle(until: a.keyBar.window != nil)
        a.openCompose()
        try await settle(until: a.composeHoldsKeyboard)
        try XCTSkipUnless(a.composeHoldsKeyboard, "the test host gave compose no keyboard")
        a.keyBar.compose.field.text = "half a mess"
        a.setUnderDrawer(true)
        XCTAssertFalse(a.composeHoldsKeyboard || a.term.isFirstResponder)
        a.setUnderDrawer(false)
        try await settle(until: a.composeHoldsKeyboard)
        XCTAssertTrue(a.composeHoldsKeyboard)
        XCTAssertEqual(a.keyBar.compose.field.text, "half a mess")
    }

    /// Text an input method is still composing would be cut short: the keyboard stays.
    func testTheDrawerLeavesTheKeyboardToMarkedText() async throws {
        hardware = false
        let a = makeHost()
        a.isActive = true
        a.focusKeyboard()
        // Compose takes the keyboard only once the key bar is in the keyboard's window.
        try await settle(until: a.keyBar.window != nil)
        a.openCompose()
        try await settle(until: a.composeHoldsKeyboard)
        try XCTSkipUnless(a.composeHoldsKeyboard, "the test host gave compose no keyboard")
        a.keyBar.compose.field.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        a.setUnderDrawer(true)
        XCTAssertTrue(a.composeHoldsKeyboard)
        XCTAssertNotNil(a.keyBar.compose.field.markedTextRange)
        a.setUnderDrawer(false)
        XCTAssertTrue(a.composeHoldsKeyboard)
    }

    /// Setup Guide from Settings: the sheet over the pane goes as the guide comes, and the pane
    /// must not take the keyboard back in between, with a hardware keyboard or without.
    func testThePaneUnderTheSetupGuideGivesTheKeyboardUpUntilTheGuideGoes() async throws {
        for hardware in [true, false] {
            self.hardware = hardware
            let a = makeHost()
            a.isActive = true
            a.focusKeyboard()
            try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")
            a.coverChanged(covered: true)
            // The sheet's dimming goes before the pane hears of the guide, and after it.
            a.coverChanged(covered: false)
            a.setUnderGuide(true)
            try await settle()
            XCTAssertFalse(a.term.isFirstResponder)
            a.coverChanged(covered: true)
            a.coverChanged(covered: false)
            try await settle()
            XCTAssertFalse(a.term.isFirstResponder, "the guide is still up")
            XCTAssertFalse(a.isFrontPane)
            // Close: the pane has its keyboard again.
            a.setUnderGuide(false)
            try await settle(until: a.term.isFirstResponder)
            XCTAssertTrue(a.term.isFirstResponder, trace.report(a))
            a.isActive = false
            a.removeFromSuperview()
        }
    }

    /// The main thread stalls for longer than a pane may claim the keyboard it had, right as the
    /// cover goes: the pane still gets it back, and only what it had.
    func testAStallAsTheCoverGoesDoesNotCostThePaneItsKeyboard() async throws {
        hardware = false
        let a = makeHost()
        a.isActive = true
        a.focusKeyboard()
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")
        a.coverChanged(covered: true)
        XCTAssertFalse(a.term.isFirstResponder)
        a.coverChanged(covered: false)
        stall()
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.term.isFirstResponder, trace.report(a))
        XCTAssertFalse(a.keyboardQuiet)

        // The user hides the keyboard: a cover and the same stall bring nothing up.
        a.hideKeyboard()
        XCTAssertFalse(a.term.isFirstResponder)
        a.coverChanged(covered: true)
        a.coverChanged(covered: false)
        stall()
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)
    }

    /// The same stall in the middle of a move to another place, as a slow layout after a fold is.
    func testAStallAsThePaneMovesDoesNotCostItItsKeyboard() async throws {
        hardware = false
        let a = makeHost()
        a.isActive = true
        a.focusKeyboard()
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")
        let place = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        window.rootViewController?.view.addSubview(place)
        a.removeFromSuperview()
        XCTAssertFalse(a.term.isFirstResponder)
        stall()
        place.addSubview(a)
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.term.isFirstResponder, trace.report(a))

        // The user hides the keyboard: the same move brings nothing up.
        a.hideKeyboard()
        XCTAssertFalse(a.term.isFirstResponder)
        a.removeFromSuperview()
        stall()
        window.rootViewController?.view.addSubview(a)
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)
    }

    /// The same stall as the drawer closes: on the same tab the keyboard comes back; with another
    /// tab picked it stays down, in the pane that was left and in the one that shows.
    func testAStallAsTheDrawerClosesKeepsWhatTheDrawerDecided() async throws {
        hardware = false
        let a = makeHost(), b = makeHost()
        a.isActive = true
        a.focusKeyboard()
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")
        a.setUnderDrawer(true)
        XCTAssertFalse(a.term.isFirstResponder)
        a.setUnderDrawer(false)
        stall()
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.term.isFirstResponder, trace.report(a))

        a.setUnderDrawer(true)
        XCTAssertFalse(a.term.isFirstResponder)
        a.setUnderDrawer(false, restore: false)
        a.isActive = false
        b.isActive = true
        stall()
        try await settle()
        XCTAssertEqual(holders([a, b]), [])
    }

    /// The person leaves the app as a sheet goes: the pane has its keyboard again when they are
    /// back, however long they were away. Only the pane that had it, and only if nobody put it
    /// away or took another pane or field meanwhile.
    func testACoverThatGoesWhileTheAppIsNotInFrontGivesTheKeyboardBackOnTheReturn() async throws {
        hardware = false
        var inFront = true
        let a = makeHost(), b = makeHost()
        a.appInFront = { inFront }
        b.appInFront = { inFront }
        func leaveAsTheCoverGoes() async throws {
            a.focusKeyboard()
            XCTAssertTrue(a.term.isFirstResponder, trace.report(a))
            a.coverChanged(covered: true)
            inFront = false
            a.coverChanged(covered: false)
            try await settle()
            // Longer than a pane may claim a keyboard it had.
            stall()
            XCTAssertFalse(a.term.isFirstResponder, "nothing takes the keyboard while the app isn't in front")
        }
        func comeBack() {
            inFront = true
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        a.isActive = true
        a.focusKeyboard()
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")

        try await leaveAsTheCoverGoes()
        comeBack()
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.term.isFirstResponder, trace.report(a))
        XCTAssertFalse(b.term.isFirstResponder)

        // The lock came meanwhile: the pane gets it when that goes, not before.
        try await leaveAsTheCoverGoes()
        a.setLocked(true)
        comeBack()
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)
        // Locked for longer than a pane may claim a keyboard it had.
        stall()
        a.setLocked(false)
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.term.isFirstResponder, trace.report(a))

        // The person put the keyboard away.
        try await leaveAsTheCoverGoes()
        a.hideKeyboard()
        comeBack()
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)

        // A field took it.
        try await leaveAsTheCoverGoes()
        let field = UITextField(frame: CGRect(x: 0, y: 100, width: 100, height: 30))
        window.rootViewController?.view.addSubview(field)
        XCTAssertTrue(field.becomeFirstResponder())
        comeBack()
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder)
        // The person is done with it right away: the keyboard goes and doesn't come up here.
        field.resignFirstResponder()
        try await settle()
        XCTAssertFalse(a.term.isFirstResponder, "nobody asked for this keyboard")
        field.removeFromSuperview()

        // Another pane is the active one.
        try await leaveAsTheCoverGoes()
        a.isActive = false
        b.isActive = true
        comeBack()
        try await settle()
        XCTAssertEqual(holders([a, b]), [])
    }

    func testTheTintDimmingOfASheetIsWhatCoversAPane() async throws {
        let a = makeHost()
        a.isActive = true
        try await settle(until: a.term.isFirstResponder)
        try XCTSkipUnless(a.term.isFirstResponder, "the test host gave no first responder")
        // What UIKit does to the views under a presentation.
        let root = try XCTUnwrap(window.rootViewController?.view)
        trace.mark("cover")
        root.tintAdjustmentMode = .dimmed
        XCTAssertEqual(a.tintAdjustmentMode, .dimmed)
        XCTAssertFalse(a.term.isFirstResponder)
        trace.mark("uncover")
        root.tintAdjustmentMode = .automatic
        try await settle(until: a.term.isFirstResponder)
        XCTAssertTrue(a.term.isFirstResponder, trace.report(a))
    }
}
