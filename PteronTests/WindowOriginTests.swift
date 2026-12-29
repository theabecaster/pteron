import GlanceModel
import RexKit
import SwiftUI
import XCTest
@testable import Pteron

/// What began in one window of the app and acts later, when another window has the tab, or its own
/// is gone (`WindowModel.mayAct`). Against a stand-in server.
@MainActor
final class WindowOriginTests: XCTestCase {
    private var screens: [UIWindow] = []

    override func setUp() async throws { UserDefaults.standard.set("none", forKey: "focus") }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "focus")
        for w in screens {
            w.isHidden = true
            w.rootViewController = nil
            w.windowScene = nil
        }
        screens = []
        Notice.shared.place = nil
        Notice.shared.dismiss()
    }

    private typealias Rig = GoToModelTests.Rig

    /// A computer with one tab of two panes, which the first window shows.
    private func rig(_ keymap: JSONObject = GoToModelTests.configured) async throws -> Rig {
        let rig = try await Rig(revision: 18, keymap: .result(keymap))
        await rig.connect()
        rig.model.front.select(rig.server, session: "session:1", window: "window:1")
        return rig
    }

    private func second(_ app: AppModel) -> WindowModel {
        let w = WindowModel(app: app, later: true)
        w.rooted = true
        w.sceneID = "scene-2"
        app.windowList.join(w)
        return w
    }

    private func show(_ app: AppModel, _ w: WindowModel) -> UIWindow {
        let screen = Hosted.window(RootView().agentToasts().environment(app).environment(w).environment(app.prefs)
            .environment(\.scenePhase, .active))
        screens.append(screen)
        return screen
    }

    private func take(_ rig: Rig, in w: WindowModel) {
        w.select(rig.server, session: "session:1", window: "window:1")
    }

    private func pane(_ rig: Rig) -> TerminalHost? {
        rig.model.pool.host(for: .init(server: rig.server.id, session: "session:1", block: "block:1a"))
    }

    // MARK: The palette

    /// The palette opened over a tab that another window shows by the time a row is picked.
    func testThePaletteDoesNothingToAPaneAnotherWindowHasTaken() async throws {
        let rig = try await rig(), one = rig.model.front, two = second(rig.model)
        defer { rig.stop() }
        one.used()
        let a = show(rig.model, one), b = show(rig.model, two)
        await eventually { self.pane(rig)?.window === a }
        one.palette.open(.commands, target: one.palette.currentTarget())
        let palette = try XCTUnwrap(one.goTo), target = try XCTUnwrap(palette.target)
        let split = try XCTUnwrap(palette.runs.first { if case .pane(.splitAuto) = $0.value { true } else { false } }?.key)
        take(rig, in: two)
        await eventually { self.pane(rig)?.window === b }
        one.palette.run(split)
        XCTAssertNil(one.goTo)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(two.lastCommand, "nothing is split there")

        XCTAssertEqual(Notice.shared.message, "This tab is open in another window.")
        Notice.shared.dismiss()
        one.palette.runServer(rig.server.id, name: "dev_layout", args: nil, title: "Dev Layout", target: target)
        XCTAssertEqual(Notice.shared.message, "This tab is open in another window.")

        // Shown here again, it runs, and here: the pane's commands go where the pane is.
        take(rig, in: one)
        await eventually { self.pane(rig)?.window === a }
        one.palette.open(.commands, target: one.palette.currentTarget())
        one.palette.run(split)
        await wait("the split") { one.lastCommand != nil }
    }

    /// The palette of one window closes by itself while the person types in the other, which has the pane.
    func testAPaletteThatClosesTakesNoKeyboardForAPaneInAnotherWindow() async throws {
        let rig = try await rig(), one = rig.model.front, two = second(rig.model)
        defer { rig.stop() }
        one.used()
        let a = show(rig.model, one), b = show(rig.model, two)
        await eventually { self.pane(rig)?.window === a }
        let host = try XCTUnwrap(pane(rig))
        host.retakeKeyboard(.shown)
        try XCTSkipUnless(host.term.isFirstResponder, "the test host gave no first responder")
        one.palette.open(.commands, target: one.palette.currentTarget())
        _ = host.term.resignFirstResponder()
        take(rig, in: two)
        await eventually { host.window === b }
        one.palette.close()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(host.term.isFirstResponder)
    }

    /// The computer answers an action once the window it was run from is gone.
    func testAnActionThatEndsAfterItsWindowClosedAsksNothingOfTheApp() async throws {
        let rig = try await rig(), one = rig.model.front
        defer { rig.stop() }
        rig.fake.delay("client.action", seconds: 0.7)
        rig.fake.reply("client.action", ["client_actions": [["action": "client.tab.new"] as JSONObject]])
        weak var gone: WindowModel?
        do {
            let two = second(rig.model)
            gone = two
            two.palette.runServer(rig.server.id, name: "dev_layout", args: nil, title: "Dev Layout", target: nil)
            await wait("the action") { rig.fake.count("client.action") == 1 }
            rig.model.windowList.sceneGone(two)
        }
        await wait("the window to go") { gone == nil }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertNil(one.lastCommand)
        XCTAssertTrue(rig.model.front === one)
    }

    // MARK: A question over a pane, a sheet over it

    /// A paste or a send confirmed over a pane that another window has by now.
    func testAYesCountsOnlyWhileTheWindowThatAskedHasThePane() async throws {
        let rig = try await rig(), one = rig.model.front, two = second(rig.model)
        defer { rig.stop() }
        let a = show(rig.model, one), b = show(rig.model, two)
        await eventually { self.pane(rig)?.window === a }
        let host = try XCTUnwrap(pane(rig))
        var answers: [Bool] = []
        let answer = TerminalPrompt.held(PanePlace(of: host.term)) { answers.append($0) }
        answer(false)
        answer(true)
        take(rig, in: two)
        await eventually { host.window === b }
        answer(true)
        XCTAssertEqual(answers, [false, true, false])
        XCTAssertEqual(Notice.shared.message, "This tab is open in another window.")
        // Its window closes: the other one's own question still counts, the first one's never again.
        let other = PanePlace(host)
        rig.model.windowList.sceneGone(one)
        XCTAssertTrue(other.holds)
        answer(true)
        XCTAssertEqual(answers.last, false)
    }

    /// With one window whatever began acts, wherever the person has gone since.
    func testWithOneWindowEverythingActs() async throws {
        let rig = try await rig(), one = rig.model.front
        defer { rig.stop() }
        let shown = one.selection
        XCTAssertTrue(one.mayAct(onBlock: "block:1a") && one.mayAct(onTab: "window:1") && one.stays(on: shown))
        one.selection = nil
        XCTAssertTrue(one.mayAct(onBlock: "block:1a") && one.mayAct(onTab: "window:9"))
        XCTAssertFalse(one.stays(on: shown))
        let two = second(rig.model)
        XCTAssertFalse(one.mayAct(onBlock: "block:1a"))
        take(rig, in: two)
        XCTAssertTrue(two.mayAct(onBlock: "block:1a") && two.mayAct(onTab: "window:1"))
        XCTAssertFalse(two.mayAct(onBlock: "block:9") || one.mayAct(onTab: "window:1"))
    }

    /// The sheet of a window that isn't in use goes: the keyboard stays where the person types, and the
    /// pane has it again once its window is used.
    func testAKeyboardHandedBackWaitsForItsWindow() async throws {
        let rig = try await rig(), one = rig.model.front, two = second(rig.model)
        defer { rig.stop() }
        UserDefaults.standard.removeObject(forKey: "focus")
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "the test host is not in the foreground")
        one.used()
        let a = show(rig.model, one)
        await eventually { self.pane(rig)?.window === a }
        let host = try XCTUnwrap(pane(rig))
        host.hardwareKeyboard = { false }
        host.retakeKeyboard(.shown)
        try XCTSkipUnless(host.term.isFirstResponder, "the test host gave no first responder")
        let handBack = host.lendKeyboard()
        _ = host.term.resignFirstResponder()
        two.used()
        try await Task.sleep(for: .milliseconds(100))
        handBack()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(host.term.isFirstResponder)
        one.used()
        await wait("the keyboard") { host.term.isFirstResponder }
        // The same for what lies over the pane without a sheet, as the guide does.
        one.guide = .checklist
        await wait("the pane to let go") { host.underGuide && !host.term.isFirstResponder }
        two.used()
        one.guide = nil
        await wait("the guide to go") { !host.underGuide }
        // Longer than the second a pane has to take back a keyboard it lost: this one waits for its window.
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertFalse(host.term.isFirstResponder)
        one.used()
        await wait("the keyboard after the guide") { host.term.isFirstResponder }
        // The cover went first, and the other window comes into use before the pane has its keyboard back.
        host.coverChanged(covered: true)
        XCTAssertFalse(host.term.isFirstResponder)
        host.coverChanged(covered: false)
        two.used()
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertFalse(host.term.isFirstResponder)
        one.used()
        await wait("the keyboard that was on its way") { host.term.isFirstResponder }
    }

    /// Two windows side by side, and the person drags the edge between them. The one that isn't in use
    /// goes from one pane to its splits and back, which moves its pane to another place in it.
    func testAPaneMovedInTheOtherWindowHasItsKeyboardAgain() async throws {
        let rig = try await rig(), one = rig.model.front, two = second(rig.model)
        defer { rig.stop() }
        UserDefaults.standard.removeObject(forKey: "focus")
        // Closed: an open one is a drawer over the pane in the narrow window, and a pane under the drawer
        // gives a software keyboard up until the drawer goes. A simulator with a hardware keyboard shows
        // the software one for a moment, so a slow machine is in that moment and a fast one isn't.
        UserDefaults.standard.set("closed", forKey: "sidebar")
        defer { UserDefaults.standard.removeObject(forKey: "sidebar") }
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "the test host is not in the foreground")
        one.used()
        let a = show(rig.model, one)
        await eventually { self.pane(rig)?.window === a }
        let host = try XCTUnwrap(pane(rig))
        host.hardwareKeyboard = { false }
        host.retakeKeyboard(.shown)
        try XCTSkipUnless(host.term.isFirstResponder, "the test host gave no first responder")
        for size in [CGSize(width: 900, height: 700), CGSize(width: 402, height: 874)] {
            two.used()
            let place = host.superview
            a.frame = CGRect(origin: .zero, size: size)
            a.layoutIfNeeded()
            await wait("the pane to move at \(size)") { host.superview !== place && host.window === a }
            // Longer than the second a moved pane has to take its keyboard back.
            try await Task.sleep(for: .milliseconds(1200))
            one.used()
            await wait("the keyboard at \(size)") { host.term.isFirstResponder }
        }
    }

    // MARK: A split that comes back late

    func testASplitThatEndsLateMovesNothingInTheWindowThatHasTheTabNow() async throws {
        let rig = try await rig(), one = rig.model.front, two = second(rig.model)
        defer { rig.stop() }
        one.used()
        let a = show(rig.model, one)
        await eventually { self.pane(rig)?.window === a }
        rig.fake.reply("session.new_split", ["block_ids": ["block:new"]])
        rig.fake.delay("session.new_split", seconds: 0.5)
        one.perform(.splitRight)
        await wait("the split") { rig.fake.count("session.new_split") == 1 }
        take(rig, in: two)
        let focused = rig.model.focusedPane["window:1"]
        rig.server.views["session:1"] = SessionView(ServerEventsTests.view("session:1", extra: ["block:new"]))
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(rig.model.focusedPane["window:1"], focused)
    }

    // MARK: An action's card

    /// The card of a run that goes on, opened again in another window, is that window's.
    func testACardOpenedAgainInAnotherWindowClosesThere() async throws {
        let rig = try await rig(), one = rig.model.front, two = second(rig.model)
        defer { rig.stop() }
        for w in [one, two] { w.actionCovered = { false } }
        rig.fake.reply("client.action", .none)
        let link = ActionLink(server: rig.server.id.uuidString, name: "dev_layout", title: "Dev Layout")
        one.openAction(link)
        let card = try XCTUnwrap(one.runAction)
        card.appeared()
        await wait("Run") { card.canRun }
        card.run()
        await wait("the action") { rig.fake.count("client.action") == 1 }
        // Up in both: it goes from the first.
        two.openAction(link)
        XCTAssertTrue(two.runAction === card && one.runAction == nil)
        card.close()
        XCTAssertNil(two.runAction)
        // And from a window that is gone, back to the one there is.
        two.openAction(link)
        rig.model.windowList.sceneGone(two)
        one.openAction(link)
        XCTAssertTrue(one.runAction === card)
        card.close()
        XCTAssertNil(one.runAction)
    }
}
