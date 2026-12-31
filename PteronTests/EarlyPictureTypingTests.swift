import XCTest
@testable import Pteron
@_spi(Bench) @testable import RexKit

/// What the hands are in the middle of as an early picture comes over a pane and goes again: with the pane's
/// real keyboard focus, the key bar's own keys, and what the stream writes to its server.
@MainActor
final class EarlyPictureTypingTests: XCTestCase {
    private var window: UIWindow!
    private var trace: KeyboardTrace!
    private var setup: KeyBarSetup?

    override func setUp() async throws {
        trace = KeyboardTrace()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 640))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "the test host is not in the foreground")
        setup = Prefs.shared.keyBarSetup
        Prefs.shared.keyBarSetup = .standard
    }

    override func tearDown() async throws {
        trace.stop()
        if let setup { Prefs.shared.keyBarSetup = setup }
        // UIKit keeps the last responder, and its pane with it, until another takes the keyboard.
        let scratch = UITextField()
        window.rootViewController?.view.addSubview(scratch)
        scratch.becomeFirstResponder()
        scratch.resignFirstResponder()
        for v in window.rootViewController?.view.subviews ?? [] {
            (v as? TerminalHost)?.stop()
            v.removeFromSuperview()
        }
        window.isHidden = true
        window = nil
    }

    @MainActor
    private struct Pane {
        let host: TerminalHost
        let stream: TerminalStream
        let link: ScriptedEchoLink
        let snapshot: (ready: [UInt8], rest: [UInt8])
        var written: [String] { link.written }
    }

    /// A live pane with a screen and the keyboard, on a slow link.
    private func pane() async throws -> Pane {
        let link = ScriptedEchoLink(writeDelay: .zero) { _ in await Task.yield() }
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let stream = link.stream(control: control, sessionID: "s", blockID: "b", echoGate: nil)
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        host.voiceOver = { false }
        host.hardwareKeyboard = { false }
        host.early.linkIsSlow = { true }
        host.early.make = { $2(SnapshotPicture.Picture(image: UIImage(), size: CGSize(width: 360, height: 300), cursorRow: 3, rowHeight: 15)) }
        host.isActive = true
        host.frame = CGRect(x: 0, y: 0, width: 360, height: 300)
        window.rootViewController?.view.addSubview(host)
        trace.follow(host)
        host.layoutIfNeeded()
        await wait("the stream to be live with its fence down") { link.isOpen && stream.isLive && !stream.isFenced }
        link.deliver(Array("$ ".utf8))
        await wait("the pane's screen") { host.hasScreen }
        host.focusKeyboard()
        try await eventually(after: trace.giveBack) { host.term.isFirstResponder && host.keyBar.window != nil }
        try XCTSkipUnless(host.term.isFirstResponder, "the test host gave no first responder")
        let source = GhosttyCore(cols: 80, rows: 24)
        source.feed(Array(((0..<200).map { "line \($0)\r\n" }.joined() + "$ ").utf8))
        source.sync()
        return Pane(host: host, stream: stream, link: link, snapshot: try cutAtReady(try XCTUnwrap(source.encodeSnapshot())))
    }

    /// The stream starts over, and the picture of its new screen is there.
    private func cover(_ p: Pane) {
        p.stream.fence.raise(exact: true)
        _ = p.host.streamGhosttySnapshot(.begin)
        p.snapshot.ready.withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
        _ = p.host.streamGhosttySnapshot(.ready)
        XCTAssertTrue(p.host.showsPicture)
    }

    /// The history is here, and the pane is live.
    private func uncover(_ p: Pane) async {
        p.snapshot.rest.withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
        XCTAssertTrue(p.host.streamGhosttySnapshot(.end(complete: true)))
        p.stream.fence.arrived()
        await wait("the live screen") { !p.stream.isFenced }
        XCTAssertFalse(p.host.showsPicture)
    }

    /// `begins` runs over the old screen or under the picture, and `goesOn` at the live screen: nothing of it
    /// reaches the program, and the next key does, as it was typed.
    private func acrossThePicture(_ name: String, begins: (Pane) -> Void, goesOn: (Pane) -> Void) async throws {
        for under in [false, true] {
            let p = try await pane(), when = "\(name), begun \(under ? "under the picture" : "before it")"
            if !under { begins(p) }
            await wait("what was typed before") { !p.stream.hasPendingInput }
            let before = p.written
            cover(p)
            if under { begins(p) }
            await uncover(p)
            goesOn(p)
            p.host.term.insertText("c")
            await wait("the next key") { p.written.count > before.count && !p.stream.hasPendingInput }
            XCTAssertEqual(Array(p.written.dropFirst(before.count)), ["c"], when)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    func testACompositionEndsWithTheScreenItWasBegunAt() async throws {
        try await acrossThePicture("a composition", begins: { $0.host.term.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0)) },
                                   goesOn: { $0.host.term.unmarkText() })
    }

    func testACorrectionOfWhatWasTypedBeforeChangesNothing() async throws {
        try await acrossThePicture("a correction", begins: { $0.host.term.insertText("helo") }, goesOn: {
            $0.host.term.replace(GhosttyTextRange(NSRange(location: 0, length: 4)), withText: "hello")
        })
    }

    func testADragOfTheSpaceBarMovesNothingMore() async throws {
        try await acrossThePicture("the space bar", begins: { $0.host.term.beginFloatingCursor(at: CGPoint(x: 100, y: 100)) }, goesOn: {
            $0.host.term.updateFloatingCursor(at: CGPoint(x: 60, y: 100))
            $0.host.term.endFloatingCursor()
        })
    }

    func testAModifierForTheNextKeyIsNotForTheNextScreens() async throws {
        for key in ["ctrl", "alt", "shift", "cmd"] {
            try await acrossThePicture(key, begins: { $0.host.keyBar.fire(key) }, goesOn: {
                XCTAssertEqual($0.host.keyBar.shift, .off, "only the bar's own keys read it")
            })
        }
    }

    func testALockedModifierStays() async throws {
        let p = try await pane()
        p.host.keyBar.fire("ctrl")
        p.host.keyBar.fire("ctrl")
        XCTAssertEqual(p.host.keyBar.ctrl, .locked)
        cover(p)
        await uncover(p)
        XCTAssertEqual(p.host.keyBar.ctrl, .locked)
        p.host.term.insertText("c")
        await wait("the key") { p.written == ["\u{3}"] }
    }

    /// UIKit goes on typing a key until it comes up.
    func testAKeyHeldOnAKeyboardRepeatsAtNoOtherScreen() async throws {
        let keys: [(name: String, usage: UIKeyboardHIDUsage, text: String, types: @MainActor (GhosttyTerminalView) -> Void)] = [
            ("a letter", .keyboardA, "a", { $0.insertText("a") }), ("Return", .keyboardReturnOrEnter, "\r", { $0.insertText("\n") }),
            ("Delete", .keyboardDeleteOrBackspace, "\u{8}", { $0.deleteBackward() }),
        ]
        for key in keys {
            try await acrossThePicture(key.name, begins: {
                XCTAssertFalse($0.host.term.hardwareKeyDown(usage: key.usage.rawValue, flags: [], characters: key.text,
                                                            charactersIgnoringModifiers: key.text))
                key.types($0.host.term)
            }, goesOn: {
                for _ in 0..<3 { key.types($0.host.term) }
            })
        }
        // The same letter counts again once its key came up.
        let p = try await pane(), usage = UIKeyboardHIDUsage.keyboardA.rawValue
        _ = p.host.term.hardwareKeyDown(usage: usage, flags: [], characters: "a", charactersIgnoringModifiers: "a")
        cover(p)
        await uncover(p)
        p.host.term.insertText("a")
        p.host.term.hardwareKeyUp(usage: usage)
        XCTAssertFalse(p.stream.hasPendingInput)
        p.host.term.insertText("a")
        await wait("the letter") { !p.written.isEmpty && !p.stream.hasPendingInput }
        XCTAssertEqual(p.written, ["a"])
    }

    /// What was said to the screen before can come late, and dictation that begins at the live one counts.
    func testDictationNeverEndsAtAnotherScreen() async throws {
        func dictates(_ p: Pane) {
            p.host.term.inputState.layoutLanguage = "dictation"
            NotificationCenter.default.post(name: UITextInputMode.currentInputModeDidChangeNotification, object: nil)
        }
        try await acrossThePicture("dictation", begins: {
            dictates($0)
            $0.host.term.insertDictationResult([Phrase("said")])
        }, goesOn: {
            $0.host.term.insertDictationResult([Phrase("late")])
            $0.host.term.insertText("later")
            $0.host.term.replace(GhosttyTextRange(NSRange(location: 0, length: 0)), withText: "latest")
            $0.host.term.inputState.layoutLanguage = "en-US"
        })
        let p = try await pane()
        cover(p)
        await uncover(p)
        dictates(p)
        p.host.term.insertDictationResult([Phrase("new")])
        await wait("the words") { !p.written.isEmpty && !p.stream.hasPendingInput }
        XCTAssertEqual(p.written.joined(), "new")
    }

    /// The palette closes, and runs what was picked in it a turn later: by then the live screen can be there.
    func testAnActionPickedOverThePictureDoesNotRunAtTheLiveScreen() async throws {
        let p = try await pane()
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "EarlyPictureTypingTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false), front = app.front
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(server)
        server.sessions = [SessionEntry(id: "work", label: "work")]
        server.views["work"] = CloseNextTests.view("work", ["w1"])
        server.phase = .online
        server.synced = true
        front.select(server, session: "work", window: "w1")
        let panes = WindowPanes(), key = TerminalHostPool.Key(server: server.id, session: "work", block: "bw1")
        front.panes = panes
        app.pool.add(p.host, for: key)
        panes.take(p.host, key: key)
        defer { withExtendedLifetime(panes) {}; Notice.shared.dismiss() }
        cover(p)
        front.palette.open(.anything, target: GoToTarget(serverID: server.id, sessionID: "work", windowID: "w1", blockID: "bw1"))
        let row = try XCTUnwrap(front.goTo?.runs.first { if case .pane(.sendKey) = $0.value { true } else { false } }?.key)
        Notice.shared.dismiss()
        front.palette.run(row)
        XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting)
        // The fence comes down in the same turn.
        p.stream.fence.reset()
        XCTAssertFalse(p.host.showsPicture)
        for _ in 0..<3 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        p.host.term.insertText("c")
        await wait("the next key") { !p.written.isEmpty && !p.stream.hasPendingInput }
        XCTAssertEqual(p.written, ["c"])
    }

    /// Dictation ends when the keyboard is told that the text changed, also where none came yet.
    func testTheKeyboardIsToldAtBothEnds() async throws {
        let p = try await pane(), log = KeyOrderLog()
        p.host.term.inputDelegate = log
        cover(p)
        XCTAssertEqual(log.events, KeyOrderLog.told)
        log.events = []
        await uncover(p)
        XCTAssertEqual(log.events, KeyOrderLog.told)
    }

    // MARK: The key bar

    private final class Finger: UITouch {
        var at = CGPoint(x: 20, y: 20)
        override func location(in view: UIView?) -> CGPoint { at }
    }

    func testADragOfTheTrackpadKeyMovesNothingMore() async throws {
        var finger = Finger()
        func drag(_ p: Pane, by x: CGFloat) {
            finger.at.x += x
            _ = p.host.keyBar.rightCaps.first?.continueTracking(finger, with: nil)
        }
        try await acrossThePicture("the trackpad key", begins: {
            finger = Finger()
            XCTAssertEqual($0.host.keyBar.rightCaps.first?.key, "arrows")
            _ = $0.host.keyBar.rightCaps.first?.beginTracking(finger, with: nil)
            drag($0, by: 30)
        }, goesOn: {
            drag($0, by: 60)
            $0.host.keyBar.rightCaps.first?.endTracking(finger, with: nil)
        })
        let p = try await pane()
        _ = p.host.keyBar.rightCaps.first?.beginTracking(finger, with: nil)
        drag(p, by: 30)
        await wait("a new drag's arrows") { !p.written.isEmpty }
    }

    func testAKeyHeldAcrossItIsNotTyped() async throws {
        try await acrossThePicture("esc", begins: { p in
            XCTAssertNotNil(p.host.keyBar.caps.first { $0.key == "esc" })
            _ = p.host.keyBar.caps.first { $0.key == "esc" }?.beginTracking(Finger(), with: nil)
        }, goesOn: { p in
            p.host.keyBar.caps.first { $0.key == "esc" }?.endTracking(Finger(), with: nil)
        })
    }

    /// The finger that dragged is still down as the person taps a modifier at the live screen.
    func testAnOldFingerThatLiftsLeavesANewModifierAlone() async throws {
        let p = try await pane(), arrows = try XCTUnwrap(p.host.keyBar.rightCaps.first), finger = Finger()
        cover(p)
        _ = arrows.beginTracking(finger, with: nil)
        finger.at.x += 60
        _ = arrows.continueTracking(finger, with: nil)
        await uncover(p)
        p.host.keyBar.fire("ctrl")
        arrows.endTracking(finger, with: nil)
        XCTAssertEqual(p.host.keyBar.ctrl, .once)
    }

    /// Compose closes under the finger, at the live screen as after a picture.
    func testAKeyThatBeganInTheMessageNeverEndsInTheProgram() async throws {
        for under in [false, true] {
            let p = try await pane(), bar = p.host.keyBar
            if under { cover(p) }
            p.host.openCompose()
            try await eventually(after: trace.giveBack) { p.host.composeHoldsKeyboard }
            try XCTSkipUnless(p.host.composeHoldsKeyboard, "the test host gave compose no keyboard")
            let character = try XCTUnwrap(bar.caps.first { $0.key == "shortcut" && $0.editsCompose?() == true }), finger = Finger()
            _ = character.beginTracking(finger, with: nil)
            if under { await uncover(p) }
            p.host.closeCompose()
            await wait("the terminal's keyboard") { p.host.term.isFirstResponder }
            character.endTracking(finger, with: nil)
            p.host.term.insertText("c")
            await wait("the next key") { !p.written.isEmpty && !p.stream.hasPendingInput }
            XCTAssertEqual(p.written, ["c"])
            XCTAssertEqual(p.host.composeSlot.text, "")
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// Compose is written while the picture shows. Its keys go on over the change, a key that is the program's
    /// doesn't, and the message goes once, when the person sends it.
    func testAMessageWrittenAtThePictureIsSentOnceFromTheLiveScreen() async throws {
        let p = try await pane(), bar = p.host.keyBar, field = bar.compose.field
        cover(p)
        p.host.openCompose()
        try await eventually(after: trace.giveBack) { p.host.composeHoldsKeyboard }
        try XCTSkipUnless(p.host.composeHoldsKeyboard, "the test host gave compose no keyboard")
        field.insertText("fix ")
        field.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        Notice.shared.dismiss()
        p.host.sendCompose()
        XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting)
        XCTAssertNotNil(field.markedTextRange, "refused before the message is touched")
        Notice.shared.dismiss()
        let character = try XCTUnwrap(bar.caps.first { $0.key == "shortcut" && $0.editsCompose?() == true }), enter = try XCTUnwrap(bar.pinnedCaps.last), finger = Finger()
        _ = character.beginTracking(finger, with: nil)
        _ = enter.beginTracking(finger, with: nil)
        bar.fire("shift")
        await uncover(p)
        XCTAssertTrue(p.host.composeHoldsKeyboard)
        XCTAssertNotNil(field.markedTextRange, "an input method goes on in the message")
        XCTAssertEqual(bar.shift, .once)
        field.unmarkText()
        enter.endTracking(finger, with: nil)
        XCTAssertEqual(field.text, "fix に")
        character.endTracking(finger, with: nil)
        let message = try XCTUnwrap(field.text)
        XCTAssertEqual(message.count, 6, "the held character is in it: \(message)")
        XCTAssertEqual(p.written, [])

        let send = try XCTUnwrap(bar.compose.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityLabel == "Send" })
        XCTAssertTrue(send.isEnabled)
        send.sendActions(for: .touchUpInside)
        await wait("the message") { p.written.count >= 2 && !p.stream.hasPendingInput }
        XCTAssertEqual(p.written, [message, "\r"])
        await wait("the empty draft") { p.host.composeSlot.text.isEmpty }
    }
}
