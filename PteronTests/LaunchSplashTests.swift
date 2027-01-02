import SwiftUI
import XCTest
@testable import Pteron

/// The splash's one end and its one opening, whatever comes of the pane under it.
@MainActor
final class LaunchSplashTests: XCTestCase {
    private var window: UIWindow!
    private var app: AppModel!
    private var splash: LaunchSplashView!
    private var opened: [CFTimeInterval] = [], ended: [CFTimeInterval] = []
    private var live: LaunchLive { app.front.launchLive }
    private var steps: [String] = []
    private var sticker = Sticker()
    private var isLive = false

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
        app = AppModel(prefs: Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "LaunchSplashTests-\(UUID().uuidString)"))), connect: false)
        splash = LaunchSplashView(frame: window.bounds)
        window.addSubview(splash)
        splash.layoutIfNeeded()
        (opened, ended, steps, sticker, isLive) = ([], [], [], Sticker(), false)
        live.isLive = { [unowned self] in self.isLive }
    }

    override func tearDown() async throws {
        splash.removeFromSuperview()
        window.isHidden = true
        (splash, window, app) = (nil, nil, nil)
    }

    /// Starts the transition 0.1 s from now and says when that is.
    private func start(peel: Bool = true) throws -> CFTimeInterval {
        var renderer: StickerPeelRenderer?
        if peel {
            let kit = try StickerPeelKit(), scale = window.traitCollection.displayScale
            try XCTSkipUnless(kit.artScale == scale, "the art isn't at this screen's scale")
            let timeline = StickerPeelTimeline(art: splash.artRect, size: splash.bounds.size, outline: LaunchArt.silhouette)
            let t0 = CACurrentMediaTime() + 0.3
            sticker.splash = splash
            renderer = try StickerPeelRenderer.make(kit: kit, timeline: timeline, scale: scale, t0: t0, slow: 1) { [sticker] stats in
                Task { @MainActor in sticker.finished(stats) }
            }
            animate(t0, renderer)
            return t0
        }
        let t0 = CACurrentMediaTime() + 0.1
        animate(t0, nil)
        return t0
    }

    private func animate(_ t0: CFTimeInterval, _ renderer: StickerPeelRenderer?) {
        splash.hold(opens: { self.opened.append(CACurrentMediaTime()) }, completion: { self.ended.append(CACurrentMediaTime()) })
        splash.animate(t0: t0, renderer: renderer, content: nil, live: live)
    }

    /// Tells the splash that its sticker's renderer is done, as the splash's own does.
    @MainActor
    private final class Sticker {
        weak var splash: LaunchSplashView?
        private(set) var hasGone = false
        func finished(_ stats: StickerPeelStats) {
            splash?.peelFinished(stats)
            hasGone = true
        }
    }

    private func paneIsLive() {
        isLive = true
        live.look()
    }

    private func pause(until time: CFTimeInterval) async {
        try? await Task.sleep(for: .seconds(max(time - CACurrentMediaTime(), 0)))
    }

    /// It opens and ends once, neither sooner than `pace` says, and nothing comes after today's end.
    private func checkTheEnd(_ t0: CFTimeInterval, _ pace: LaunchPace, peel: Bool = true, line: UInt = #line) async {
        let start = peel ? StickerPeelTimeline.flightStart : 0.45
        let end = start + (peel ? LaunchSplashView.metalIris : LaunchSplashView.foldIris)
        await wait("the end", { !ended.isEmpty }, line: line)
        XCTAssertGreaterThan(ended[0], t0 + pace.time(of: end) - 0.03, line: line)
        // A hurried one is over well before the plain one would be.
        XCTAssertLessThan(ended[0], t0 + (pace.hurried == nil ? end + 0.25 : (pace.time(of: end) + end) / 2), line: line)
        XCTAssertGreaterThan(opened.first ?? 0, t0 + pace.time(of: start) - 0.01, line: line)
        XCTAssertLessThanOrEqual(opened.first ?? .infinity, ended[0], line: line)
        XCTAssertNil(splash.superview, line: line)
        await pause(until: t0 + end + 0.2)
        XCTAssertEqual([opened.count, ended.count], [1, 1], line: line)
        XCTAssertNil(splash.running, line: line)
    }

    func testWithNothingLiveItTakesItsTime() async throws {
        let t0 = try start()
        XCTAssertNil(splash.running?.pace.hurried)
        await checkTheEnd(t0, LaunchPace())
    }

    /// Animations that are replaced end at once, and with them the transaction they came in.
    func testALivePaneDuringThePeelShortensTheRestAndEndsItOnce() async throws {
        let t0 = try start()
        await pause(until: t0 + 0.25)
        paneIsLive()
        let pace = try XCTUnwrap(splash.running?.pace)
        XCTAssertGreaterThan(try XCTUnwrap(pace.hurried), 0.25)
        live.look()
        XCTAssertEqual(splash.running?.pace, pace)
        XCTAssertNotNil(splash.superview)
        await checkTheEnd(t0, pace)
    }

    /// The pace is set first, and the animations are put on once.
    func testAPaneThatWasLiveBeforeThePeelIsNotForgotten() async throws {
        paneIsLive()
        let t0 = try start()
        let pace = try XCTUnwrap(splash.running?.pace)
        XCTAssertEqual(pace.hurried, 0)
        XCTAssertEqual(splash.running?.serial, 1)
        await checkTheEnd(t0, pace)
    }

    func testALivePaneWhileTheHoleOpensDoesNotOpenItTwice() async throws {
        let t0 = try start()
        await wait("the opening") { !opened.isEmpty }
        paneIsLive()
        let pace = try XCTUnwrap(splash.running?.pace)
        XCTAssertNotNil(pace.hurried)
        await checkTheEnd(t0, pace)
    }

    func testALivePaneAfterTheStickerHasGoneShortensTheRestOfTheHole() async throws {
        let t0 = try start()
        await wait("the sticker to go") { sticker.hasGone }
        let late = CACurrentMediaTime() - t0
        try XCTSkipUnless(late < StickerPeelTimeline.flightStart + LaunchSplashView.metalIris * 0.85 - 0.05, "too slow here")
        paneIsLive()
        let pace = try XCTUnwrap(splash.running?.pace)
        XCTAssertNotNil(pace.hurried)
        await wait("the end") { !ended.isEmpty }
        XCTAssertLessThan(ended[0], t0 + StickerPeelTimeline.flightStart + LaunchSplashView.metalIris)
    }

    /// The ordinary opening is drawn as it was before there was a faster one.
    func testOnlyAHurryPutsOtherAnimationsOn() async throws {
        let content = UIView(frame: window.bounds), t0 = CACurrentMediaTime() + 0.1
        window.addSubview(content)
        defer { content.removeFromSuperview() }
        splash.animate(t0: t0, renderer: nil, content: content, live: nil)
        XCTAssertTrue(content.layer.animation(forKey: "launchZoom") is CASpringAnimation)
        let iris = splash.layer.sublayers?.compactMap { $0.animation(forKey: "iris") as? CAKeyframeAnimation }.first
        XCTAssertEqual(iris?.values?.count, 49)
        XCTAssertEqual(iris?.keyTimes?.count, 49)
        XCTAssertEqual(iris?.beginTime ?? 0, t0 + 0.45, accuracy: 1e-6)
        XCTAssertEqual(iris?.duration ?? 0, LaunchSplashView.foldIris, accuracy: 1e-6)
    }

    /// Nobody means a pane they can't see, and what is touched as it begins to show is the app's.
    func testTheSplashTakesEveryTouchUntilItOpens() async throws {
        let middle = CGPoint(x: 200, y: 400), t0 = try start()
        XCTAssertTrue(window.hitTest(middle, with: nil) === splash)
        await pause(until: t0 + 0.3)
        XCTAssertTrue(window.hitTest(middle, with: nil) === splash)
        await wait("the opening") { !opened.isEmpty }
        XCTAssertNotNil(splash.superview)
        XCTAssertFalse(window.hitTest(middle, with: nil) === splash)
    }

    /// Its view has no opacity of its own from the start of the fade on, and would let touches through.
    func testTheFadeOfReduceMotionTakesTouchesToo() async {
        splash.run(live: live, reduceMotion: true, opens: { self.opened.append(CACurrentMediaTime()) }, completion: {})
        XCTAssertTrue(window.hitTest(CGPoint(x: 200, y: 400), with: nil) === splash)
        await wait("the opening") { !opened.isEmpty }
        XCTAssertFalse(window.hitTest(CGPoint(x: 200, y: 400), with: nil) === splash)
    }

    /// Also where the end comes before the time to open.
    func testReduceMotionOpensBeforeItEndsAlsoWhenItsFadeIsTakenAway() async {
        splash.run(live: nil, reduceMotion: true, opens: { self.steps.append("opens") }, completion: { self.steps.append("done") })
        try? await Task.sleep(for: .milliseconds(50))
        splash.layer.removeAllAnimations()
        await wait("the end") { steps.contains("done") }
        try? await Task.sleep(for: .seconds(0.7))
        XCTAssertEqual(steps, ["opens", "done"])
    }

    func testTakenOffItsWindowItOpensAndEndsToo() async throws {
        let t0 = try start()
        splash.removeFromSuperview()
        XCTAssertEqual([opened.count, ended.count], [1, 1])
        await pause(until: t0 + 1.7)
        XCTAssertEqual([opened.count, ended.count], [1, 1])
    }

    private func aTurn() async { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }

    /// Before its clock starts, which is a turn after it hides the app, and while it still waits for Metal, whose answer
    /// then comes too late.
    func testTakenOffItsWindowBeforeItMovesItOpensAndEndsToo() async {
        for turns in [0, 1] {
            for reduceMotion in [false, true] {
                steps = []
                let view = LaunchSplashView(frame: window.bounds)
                var metal: (@Sendable (StickerPeel.Outcome) -> Void)?
                view.takeKit = { metal = $0 }
                window.addSubview(view)
                view.run(live: live, reduceMotion: reduceMotion, opens: { self.steps.append("opens") }, completion: { self.steps.append("done") })
                for _ in 0..<turns { await aTurn() }
                let waits = turns == 1 && !reduceMotion
                XCTAssertEqual(view.pending != nil, waits, "\(turns) \(reduceMotion)")
                XCTAssertEqual(metal != nil, waits, "\(turns) \(reduceMotion)")
                view.removeFromSuperview()
                XCTAssertEqual(steps, ["opens", "done"], "\(turns) \(reduceMotion)")
                metal?(.failed("late"))
                try? await Task.sleep(for: .seconds(1))
                XCTAssertEqual(steps, ["opens", "done"], "\(turns) \(reduceMotion)")
                XCTAssertNil(view.running)
            }
        }
    }

    /// Nobody takes the splash off it: it goes with it.
    func testAWindowThatGoesWithItsSplashOpensAndEndsToo() async {
        autoreleasepool {
            let gone = UIWindow(frame: window.bounds), view = LaunchSplashView(frame: window.bounds)
            gone.addSubview(view)
            view.run(live: nil, reduceMotion: false, opens: { self.steps.append("opens") }, completion: { self.steps.append("done") })
        }
        let isOver = await within(3) { steps.count == 2 }
        XCTAssertTrue(isOver)
        XCTAssertEqual(steps, ["opens", "done"])
    }

    /// The app's own, from its root: the window model outlives the scene, and the next root finds it open.
    func testTheAppsWindowIsNotLeftWithoutInput() async throws {
        let model = app.front, root = UIHostingController(rootView: Color.clear.launchTransition(of: model))
        window.rootViewController = root
        window.layoutIfNeeded()
        await wait("the splash") { model.underSplash }
        let shown = window.subviews.compactMap { $0 as? LaunchSplashView }.filter { $0 !== splash }
        try XCTUnwrap(shown.first).removeFromSuperview()
        let isOpen = await within(3) { !model.underSplash }
        XCTAssertTrue(isOpen)
        XCTAssertFalse(model.launchLive.isWaiting)
        window.rootViewController = nil
    }

    /// Its opening is due half a second later and holds on to nothing. What it held back is let go of all the same.
    func testASplashThatHasGoneIsFreed() async {
        weak var gone: LaunchSplashView?
        var opens = 0
        autoreleasepool {
            let view = LaunchSplashView(frame: window.bounds)
            gone = view
            view.hold(opens: { opens += 1 }, completion: {})
            view.animate(t0: CACurrentMediaTime() + 30, renderer: nil, content: nil, live: nil)
        }
        await wait("the splash to go") { gone == nil }
        await wait("the opening") { opens == 1 }
    }

    /// The link of a layer that is in no window never calls.
    func testAStickerThatIsCancelledUnseenLeavesItsThread() async throws {
        for wait in [0, 0.3] { try await checkACancelledStickerLeaves(after: wait) }
    }

    private func checkACancelledStickerLeaves(after seconds: Double) async throws {
        weak var gone: StickerPeelRenderer?
        let started = try autoreleasepool {
            let kit = try StickerPeelKit(), scale = window.traitCollection.displayScale
            try XCTSkipUnless(kit.artScale == scale, "the art isn't at this screen's scale")
            let timeline = StickerPeelTimeline(art: splash.artRect, size: splash.bounds.size, outline: LaunchArt.silhouette)
            let renderer = try StickerPeelRenderer.make(kit: kit, timeline: timeline, scale: scale, t0: CACurrentMediaTime(), slow: 1) { _ in }
            gone = renderer
            renderer.start()
            return Unmanaged.passRetained(renderer)
        }
        if seconds > 0 { await pause(until: CACurrentMediaTime() + seconds) }
        started.takeUnretainedValue().cancel()
        started.release()
        await wait("the thread's end") { gone == nil }
    }

    /// The system takes the animations away, as it does when the app leaves the screen.
    func testItEndsOnceWhenItsAnimationsAreTakenAway() async throws {
        let t0 = try start()
        await pause(until: t0 + 0.1)
        for layer in splash.layer.sublayers ?? [] {
            layer.removeAllAnimations()
            for l in layer.sublayers ?? [] { l.removeAllAnimations() }
        }
        await wait("the end") { !ended.isEmpty }
        XCTAssertLessThan(ended[0], t0 + 0.5)
        paneIsLive()
        await pause(until: t0 + 1.7)
        XCTAssertEqual([opened.count, ended.count], [1, 1])
        XCTAssertNil(splash.superview)
    }

    func testTheFoldTakesItsTimeAlsoOverALivePane() async throws {
        let t0 = try start(peel: false)
        XCTAssertFalse(live.isWaiting, "nobody waits for a pane")
        paneIsLive()
        XCTAssertNil(splash.running?.pace.hurried)
        await checkTheEnd(t0, LaunchPace(), peel: false)
    }

    /// Neither sooner nor later: nor does it wait for a pane that never comes.
    func testReduceMotionFadesAsItAlwaysDid() async {
        for isLive in [true, false] {
            (opened, ended) = ([], [])
            self.isLive = isLive
            let view = LaunchSplashView(frame: window.bounds), now = CACurrentMediaTime()
            window.addSubview(view)
            view.run(live: isLive ? live : nil, reduceMotion: true, opens: { self.opened.append(CACurrentMediaTime()) },
                     completion: { self.ended.append(CACurrentMediaTime()) })
            await wait("the end") { !ended.isEmpty }
            XCTAssertGreaterThan(opened[0], now + LaunchSplashView.handoff - 0.01)
            XCTAssertGreaterThan(ended[0], now + LaunchSplashView.handoff + 0.27)
            XCTAssertLessThan(ended[0], now + LaunchSplashView.handoff + 0.8)
            XCTAssertEqual([opened.count, ended.count], [1, 1])
            XCTAssertNil(view.superview)
        }
    }
}
