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

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
        app = AppModel(prefs: Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "LaunchSplashTests-\(UUID().uuidString)"))), connect: false)
        splash = LaunchSplashView(frame: window.bounds)
        window.addSubview(splash)
        splash.layoutIfNeeded()
        (opened, ended) = ([], [])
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
            renderer = try StickerPeelRenderer.make(kit: kit, timeline: timeline, scale: scale, t0: t0, slow: 1) { _ in }
            animate(t0, renderer)
            return t0
        }
        let t0 = CACurrentMediaTime() + 0.1
        animate(t0, nil)
        return t0
    }

    private func animate(_ t0: CFTimeInterval, _ renderer: StickerPeelRenderer?) {
        splash.animate(t0: t0, renderer: renderer, content: nil, live: live, opens: { self.opened.append(CACurrentMediaTime()) },
                       completion: { self.ended.append(CACurrentMediaTime()) })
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
        live.came()
        let pace = try XCTUnwrap(splash.running?.pace)
        XCTAssertGreaterThan(try XCTUnwrap(pace.hurried), 0.25)
        live.came()
        XCTAssertEqual(splash.running?.pace, pace)
        XCTAssertNotNil(splash.superview)
        await checkTheEnd(t0, pace)
    }

    func testAPaneThatWasLiveBeforeThePeelIsNotForgotten() async throws {
        live.came()
        let t0 = try start()
        let pace = try XCTUnwrap(splash.running?.pace)
        XCTAssertEqual(pace.hurried, 0)
        await checkTheEnd(t0, pace)
    }

    func testALivePaneWhileTheHoleOpensDoesNotOpenItTwice() async throws {
        let t0 = try start()
        await wait("the opening") { !opened.isEmpty }
        live.came()
        let pace = splash.running?.pace ?? LaunchPace()
        await checkTheEnd(t0, pace)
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
        live.came()
        await pause(until: t0 + 1.7)
        XCTAssertEqual([opened.count, ended.count], [1, 1])
        XCTAssertNil(splash.superview)
    }

    func testTheFoldTakesItsTimeAlsoOverALivePane() async throws {
        live.came()
        let t0 = try start(peel: false)
        XCTAssertNil(splash.running?.pace.hurried)
        await checkTheEnd(t0, LaunchPace(), peel: false)
    }

    /// Neither sooner nor later: nor does it wait for a pane that never comes.
    func testReduceMotionFadesAsItAlwaysDid() async {
        for isLive in [true, false] {
            (opened, ended) = ([], [])
            if isLive { live.came() }
            let view = LaunchSplashView(frame: window.bounds), now = CACurrentMediaTime()
            window.addSubview(view)
            view.run(content: nil, live: isLive ? live : nil, reduceMotion: true, opens: { self.opened.append(CACurrentMediaTime()) },
                     completion: { self.ended.append(CACurrentMediaTime()) })
            await wait("the end") { !ended.isEmpty }
            XCTAssertGreaterThan(opened[0], now + LaunchSplashView.handoff - 0.01)
            XCTAssertGreaterThan(ended[0], now + LaunchSplashView.handoff + 0.27)
            XCTAssertEqual([opened.count, ended.count], [1, 1])
            XCTAssertNil(view.superview)
        }
    }
}
