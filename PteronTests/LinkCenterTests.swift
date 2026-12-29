import Foundation
import GlanceModel
import RexKit
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// Links a program asks the app to open: what the program is told, what shows and for how long,
/// and what a tap opens. The clock is the test's.
@MainActor
@Suite struct LinkCenterTests {
    @MainActor
    final class Rig {
        let links = LinkCenter()
        var time = Date(timeIntervalSince1970: 10_000)
        var screen = LinkCenter.Screen(panes: ["block:1"])
        var opened: [(String, LinkCenter.Way)] = []
        var reaches = true
        private var ended = false
        var notices: [String] = []
        private var sleepers: [(until: Date, go: CheckedContinuation<Void, Never>)] = []
        /// Sleepers that were woken and don't run yet.
        private var waking = 0
        private var calls = 0

        init() {
            links.now = { [unowned self] in time }
            links.screen = { [unowned self] _ in screen }
            links.open = { [unowned self] in opened.append(($0.link.shown, $1)) }
            links.announce = { _ in }
            links.reaches = { [unowned self] in $0.reachesPorts && reaches }
            links.notify = { [unowned self] in notices.append($0) }
            // Weak: a wait may start after a short test has ended.
            links.sleep = { [weak self] s in
                guard let self, !ended else { throw CancellationError() }
                await withCheckedContinuation { self.sleepers.append((self.time.addingTimeInterval(s), $0)) }
                self.waking -= 1
                try Task.checkCancellation()
            }
        }

        func place(_ block: String = "block:1", reaches: Bool = true, sample: Bool = false) -> LinkCenter.Place {
            LinkCenter.Place(serverID: UUID(), sessionID: "session:1", blockID: block, reachesPorts: reaches, isSample: sample)
        }

        @discardableResult
        func ask(_ url: String, at place: LinkCenter.Place? = nil, action: String = OpenLink.action, forward: JSONObject? = nil) -> PerformRequest.Answer {
            calls += 1
            var args: JSONObject = ["url": url]
            if let forward { args["forward"] = forward }
            let r = PerformRequest(["call_id": "\(calls)", "action": action, "args": args])!
            return links.receive(r, place: place ?? self.place())
        }

        /// Moves the clock on, a second at a time, waking whoever slept until then.
        func pass(_ seconds: TimeInterval) async {
            let end = time.addingTimeInterval(seconds)
            while true {
                // Whoever began to wait sleeps by now.
                await mainTurn()
                time = min(end, time.addingTimeInterval(1))
                let due = sleepers.filter { $0.until <= time }
                sleepers.removeAll { $0.until <= time }
                waking += due.count
                for s in due { s.go.resume() }
                await eventually { waking == 0 }
                if time >= end { return }
            }
        }

        /// Ends every wait, so no continuation is left behind.
        func finish() {
            ended = true
            links.clear()
            waking += sleepers.count
            for s in sleepers { s.go.resume() }
            sleepers = []
        }

        func refusal(_ a: PerformRequest.Answer) -> String? { if case .refused(let m) = a { m } else { nil } }
    }

    // MARK: What shows

    @Test func aLinkShowsItsHostAndNothingOpensUntilTheTap() async {
        let rig = Rig()
        defer { rig.finish() }
        #expect(rig.ask("https://user:pw@login.example.com/x") == .done, "answered at once, before any tap")
        #expect(rig.links.shown?.link.shown == "login.example.com")
        await rig.pass(5)
        #expect(rig.opened.isEmpty)
        let id = rig.links.shown!.id
        #expect(rig.links.tapped(id))
        #expect(rig.opened.map(\.0) == ["login.example.com"] && rig.opened.first?.1 == .browser)
        #expect(rig.links.shown == nil)
        #expect(!rig.links.tapped(id), "one tap, one page")
    }

    @Test func itGoesByItself() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.ask("https://a.example")
        await rig.pass(LinkCenter.lifetime - 1)
        #expect(rig.links.shown != nil)
        await rig.pass(2)
        #expect(rig.links.shown == nil && rig.opened.isEmpty)
    }

    /// A tap meant for the terminal lands on the notice as it slides in, or on the link that has
    /// just taken another's place: it opens nothing and puts nothing away.
    @Test func aTapAsItAppearsDoesNothing() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.ask("https://a.example")
        let first = rig.links.shown!.id
        #expect(!rig.links.tapped(first))
        rig.links.dismiss(first)
        #expect(rig.links.shown?.id == first)
        await rig.pass(2)
        rig.ask("https://b.example")
        let second = rig.links.shown!.id
        #expect(rig.links.shown?.link.shown == "b.example", "the newer link takes the notice")
        #expect(!rig.links.tapped(first) && !rig.links.tapped(second))
        await rig.pass(2)
        // The tab was swiped away and back: it appears again.
        rig.links.appeared(second)
        #expect(!rig.links.tapped(second))
        await rig.pass(1)
        #expect(!rig.links.tapped(first), "the link it replaced is gone")
        #expect(rig.links.tapped(second))
        #expect(rig.opened.map(\.0) == ["b.example"])
    }

    @Test func theReplacedLinksTimeDoesNotEndTheNewOne() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.ask("https://a.example")
        await rig.pass(8)
        rig.ask("https://b.example")
        await rig.pass(5)
        #expect(rig.links.shown?.link.shown == "b.example")
        rig.links.dismiss(rig.links.shown!.id)
        #expect(rig.links.shown == nil && rig.opened.isEmpty)
    }

    @Test func aFloodIsRefusedAfterAFew() async {
        let rig = Rig()
        defer { rig.finish() }
        let answers = (0..<30).map { rig.ask("https://a\($0).example") }
        #expect(answers.filter { $0 == .done }.count == LinkLimiter.most)
        #expect(rig.links.shown?.link.shown == "a2.example")
        await rig.pass(LinkCenter.lifetime + 1)
        #expect(rig.links.shown == nil)
        #expect(rig.refusal(rig.ask("https://again.example")) != nil, "still quiet")
        await rig.pass(LinkLimiter.window)
        #expect(rig.ask("https://later.example") == .done)
    }

    /// The server came back without tunnels while the notice was up: on this phone the address
    /// would be the phone itself.
    @Test func aLocalhostLinkNeverGoesToThePhonesBrowser() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.ask("http://localhost:3000/")
        await rig.pass(2)
        rig.reaches = false
        #expect(!rig.links.tapped(rig.links.shown!.id))
        #expect(rig.opened.isEmpty && rig.links.shown == nil && rig.notices.count == 1)
        rig.ask("https://a.example")
        await rig.pass(2)
        #expect(rig.links.tapped(rig.links.shown!.id), "any other link needs no tunnel")
    }

    // MARK: Where it may show

    @Test func aPaneThatIsNotOnScreenGetsNoNotice() {
        let rig = Rig()
        defer { rig.finish() }
        // Another tab's pane, or a parked one.
        #expect(rig.refusal(rig.ask("https://a.example", at: rig.place("block:2"))) == LinkCenter.offScreen)
        rig.screen.active = false
        #expect(rig.refusal(rig.ask("https://a.example")) == LinkCenter.offScreen)
        // A request that names no pane the app knows.
        let r = PerformRequest(["call_id": "x", "action": OpenLink.action, "args": ["url": "https://a.example"] as JSONObject])!
        #expect(rig.links.receive(r, place: nil) == .refused(LinkCenter.offScreen))
        #expect(rig.links.shown == nil)
        // None of those counted toward the flood.
        rig.screen.active = true
        #expect((0..<LinkLimiter.most).allSatisfy { rig.ask("https://b\($0).example") == .done })
    }

    @Test func underASheetTheNewestLinkWaitsForItToGo() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.screen.covered = true
        #expect(rig.ask("https://a.example") == .done)
        #expect(rig.ask("https://b.example") == .done)
        await rig.pass(5)
        #expect(rig.links.shown == nil)
        rig.screen.covered = false
        await rig.pass(2)
        #expect(rig.links.shown?.link.shown == "b.example" && rig.links.held == nil)
    }

    @Test func aLinkUnderASheetIsDroppedWhenItsPaneGoesOrTheSheetStays() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.screen.covered = true
        rig.ask("https://a.example")
        rig.screen = .init(panes: ["block:2"])
        await rig.pass(2)
        #expect(rig.links.shown == nil && rig.links.held == nil)
        rig.screen = .init(panes: ["block:1"], covered: true)
        rig.ask("https://b.example")
        await rig.pass(LinkCenter.holds + 2)
        #expect(rig.links.held == nil)
        rig.screen.covered = false
        await rig.pass(2)
        #expect(rig.links.shown == nil, "a minute later it would surprise")
    }

    @Test func leavingTheAppTakesItAway() {
        let rig = Rig()
        defer { rig.finish() }
        rig.ask("https://a.example")
        rig.links.clear()
        #expect(rig.links.shown == nil)
        rig.screen.covered = true
        rig.ask("https://b.example")
        rig.links.clear()
        #expect(rig.links.held == nil)
    }

    // MARK: What is taken

    @Test func otherActionsSchemesAndTheSampleAreAnsweredWithAnError() {
        let rig = Rig()
        defer { rig.finish() }
        #expect(rig.ask("https://a.example", action: "client.close") == .unknownAction)
        #expect(rig.ask("https://a.example", at: rig.place(sample: true)) == .unknownAction)
        #expect(rig.refusal(rig.ask("file:///etc/passwd")) == OpenLink.Refusal.scheme.message)
        #expect(rig.refusal(rig.ask("https://" + String(repeating: "a", count: 20_000))) == OpenLink.Refusal.tooLong.message)
        #expect(rig.links.shown == nil)
    }

    @Test func aLinkOpensTheWayThatWorks() async {
        let rig = Rig()
        defer { rig.finish() }
        func way(_ url: String, forward: JSONObject? = nil, reaches: Bool = true) -> LinkCenter.Way? {
            var args: JSONObject = ["url": url]
            if let forward { args["forward"] = forward }
            return try? LinkCenter.way(OpenLink(args: args), rig.place(reaches: reaches)).get()
        }
        let page = "https://accounts.example.com/auth"
        #expect(way("https://a.example") == .browser)
        #expect(way("http://10.0.0.5:3000/") == .browser)
        #expect(way("http://localhost:3000/x") == .port)
        #expect(way("http://localhost:3000/x", reaches: false) == nil, "on this phone it would be the phone")
        #expect(way("http://127.1:3000/") == nil)
        #expect(way("http://localhost:9229/") == nil, "a debugger")
        #expect(way(page, forward: ["port": 8085, "host": "localhost"]) == .signIn(.init(port: 8085, host: "localhost", dialHost: "localhost")))
        #expect(way(page + "?redirect_uri=http://127.0.0.1:8085/cb") == .signIn(.init(port: 8085, host: "127.0.0.1", dialHost: "localhost")))
        #expect(way(page, forward: ["port": 80, "host": "localhost"]) == nil, "the phone can't listen there")
        #expect(way(page, forward: ["port": 1024, "host": "localhost"]) == nil)
        #expect(way(page, forward: ["port": 1025, "host": "localhost"]) != nil)
        #expect(way(page + "?redirect_uri=http://localhost:70000/cb") == nil)
        #expect(way(page, forward: ["port": 9229, "host": "localhost"]) == nil)
        #expect(way(page, forward: ["port": 8085, "host": "::1"]) == nil, "the phone listens on 127.0.0.1")
        #expect(way(page, forward: ["port": 8085, "host": "localhost"], reaches: false) == nil)
        #expect(rig.refusal(rig.ask(page, forward: ["port": 80, "host": "localhost"]))?.contains("port 80") == true)
    }

    // MARK: On the wire

    @Test func theServerIsToldTheAppOpensLinks() {
        #expect(KeyActions.declared.contains { $0.str("name") == OpenLink.action })
        #expect(KeyActions.byName[OpenLink.action] == nil, "no key and no palette row runs it")
    }

    @Test func aRequestIsAnsweredInTheTurnItArrives() async throws {
        let rig = try await ServerEventsTests.Rig(revision: 24)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        func send(_ id: String?, _ action: String) {
            var p: JSONObject = ["action": action, "args": ["url": "https://a.example"] as JSONObject, "block_id": "block:1"]
            if let id { p["call_id"] = id }
            rig.server.handle(event: ["type": "client_perform_requested", "payload": p])
        }
        send("1", OpenLink.action)
        rig.server.prompts.onPerform = { $0.blockID == "block:1" ? .done : .refused("no") }
        send("2", OpenLink.action)
        send(nil, OpenLink.action)
        #expect(await eventually { rig.fake.count("client.reply") == 2 })
        let replies = rig.fake.calls("client.reply")
        #expect(replies.map { $0.str("call_id") } == ["1", "2"])
        #expect(replies[0].obj("error")?.str("code") == "not_supported")
        #expect(replies[1]["result"] is NSNull && replies[1]["error"] == nil)
    }

    // MARK: Drawn

    /// The capsule keeps its Open whole beside a host far too long for the pane, at every width
    /// and at the largest text.
    @Test(arguments: [CGFloat(180), 402, 1000], [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge])
    func theNoticeFitsItsPane(width: CGFloat, category: UIContentSizeCategory) {
        let host = "accounts.google.com." + String(repeating: "long-", count: 30) + "evil.example"
        let view = LinkNotice(host: host, theme: ThemeStore.theme(Prefs.defaultDarkTheme), onOpen: {}, onDismiss: {})
        let controller = UIHostingController(rootView: view)
        controller.traitOverrides.preferredContentSizeCategory = category
        let size = controller.sizeThatFits(in: CGSize(width: width, height: 400))
        #expect(size.width <= min(width, 520) + 0.5 && size.height >= 44 && size.height < 90)
    }
}

/// The sign-in page and the phone's listener that takes its callback to the computer.
@MainActor
@Suite struct LinkSignInTests {
    @MainActor
    final class Rig {
        let listener: StubListener
        let forward: PortForward
        let server = FakeTunnelServer()
        let signIn: LinkSignIn
        let link = try! OpenLink(args: ["url": "https://login.example.com/?redirect_uri=http://localhost:8085/cb"])
        var notices: [String] = []
        var pages: [URL] = []
        var close: (@MainActor () -> Void)?
        var sleeps: [(seconds: TimeInterval, go: CheckedContinuation<Void, Never>)] = []
        var shows = true
        private var ended = false

        init() {
            let name = "LinkSignInTests-\(UUID().uuidString)"
            let l = StubListener()
            listener = l
            forward = PortForward(tag: { "a1b2c3d4" }, ledger: TunnelLedger(defaults: UserDefaults(suiteName: name)!), makeListener: { l })
            forward.beginBackground = { _ in {} }
            forward.portRetry = .milliseconds(1)
            signIn = LinkSignIn(forward: forward, in: nil)
            signIn.notify = { [unowned self] in notices.append($0) }
            signIn.present = { [unowned self] url, close in
                pages.append(url)
                self.close = close
                return shows
            }
            signIn.sleep = { [weak self] s in
                guard let self, !ended else { throw CancellationError() }
                await withCheckedContinuation { self.sleeps.append((s, $0)) }
                try Task.checkCancellation()
            }
            server.onSocket = { s in
                s.push(Data("HTTP/1.1 200 OK\r\n\r\nSigned in".utf8))
                s.push(Data())
            }
        }

        func start() async {
            await signIn.start(link, target: PortForward.Target(sessionID: "session:1", port: 8085, dialHost: "127.0.0.1"), on: server)
        }

        /// Ends the wait of that many seconds.
        func wake(_ seconds: TimeInterval) async {
            _ = await eventually { self.sleeps.contains { $0.seconds == seconds } }
            guard let i = sleeps.firstIndex(where: { $0.seconds == seconds }) else { return }
            sleeps.remove(at: i).go.resume()
        }

        func finish() {
            ended = true
            for s in sleeps { s.go.resume() }
            sleeps = []
        }
    }

    @Test func theCallbackReachesTheComputerAndTheListenerGoes() async {
        let rig = Rig()
        defer { rig.finish() }
        await rig.start()
        #expect(rig.listener.starts == [8085] && rig.pages.map(\.host) == ["login.example.com"])
        #expect(rig.server.calls.isEmpty, "nothing on the computer before the page comes back")
        let browser = StubLocal("GET /cb?code=1 HTTP/1.1\r\n\r\n")
        rig.listener.accept?(browser)
        #expect(await eventually { rig.signIn.served })
        #expect(browser.writes.map { String(decoding: $0, as: UTF8.self) } == ["HTTP/1.1 200 OK\r\n\r\nSigned in"])
        #expect(rig.server.sockets.first?.sent.first == Data("GET /cb?code=1 HTTP/1.1\r\n\r\n".utf8))
        #expect(rig.forward.forward != nil, "the page may still ask for more")
        await rig.wake(LinkSignIn.quiet)
        #expect(await eventually { rig.forward.forward == nil && rig.listener.stops > 0 })
        rig.close?()
        #expect(rig.notices.isEmpty)
    }

    /// A connection the browser opens ahead, or one the computer refuses, is not the callback.
    @Test func aConnectionWithNoAnswerIsNotTheCallback() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.server.onSocket = { $0.serverClose(1001) }
        await rig.start()
        let browser = StubLocal()
        rig.listener.accept?(browser)
        #expect(await eventually { browser.resets > 0 })
        #expect(!rig.signIn.served && rig.forward.forward != nil)
    }

    @Test func doneEndsTheListener() async {
        let rig = Rig()
        defer { rig.finish() }
        await rig.start()
        rig.close?()
        #expect(rig.forward.forward == nil && rig.notices.isEmpty)
    }

    @Test func itsTimeRunsOutAndSaysSoOnceThePageIsClosed() async {
        let rig = Rig()
        defer { rig.finish() }
        await rig.start()
        await rig.wake(LinkSignIn.limit)
        #expect(await eventually { rig.forward.forward == nil })
        #expect(rig.notices.isEmpty, "the page is still up")
        rig.close?()
        #expect(rig.notices.count == 1)
    }

    @Test func aPortInUseOpensNoPageThatCouldNotFinish() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.listener.taken = [8085]
        await rig.start()
        #expect(rig.pages.isEmpty && rig.forward.forward == nil)
        #expect(rig.listener.starts.count == 5, "a forward just closed gets a moment to let go")
        #expect(rig.notices.count == 1 && rig.notices[0].contains("8085"))
    }

    @Test func withNothingToShowItFromTheListenerGoesAtOnce() async {
        let rig = Rig()
        defer { rig.finish() }
        rig.shows = false
        await rig.start()
        #expect(rig.forward.forward == nil && rig.notices.count == 1)
    }

    /// On the return the port is someone else's: another port would never see the callback.
    @Test func aPortLostWhileAwayIsSaid() async {
        let rig = Rig()
        defer { rig.finish() }
        var said: [String] = []
        rig.forward.notify = { said.append($0) }
        await rig.start()
        rig.forward.enteredBackground()
        #expect(await eventually { rig.listener.stops > 0 })
        rig.listener.taken = [8085]
        rig.forward.becameActive()
        #expect(await eventually { !said.isEmpty })
        #expect(said.count == 1 && said[0].contains("8085"))
        #expect(rig.forward.forward?.listening == false)
    }

    /// Off to another app for a code and back: the same port listens again.
    @Test func aTripToAnotherAppKeepsTheSignIn() async {
        let rig = Rig()
        defer { rig.finish() }
        await rig.start()
        rig.forward.enteredBackground()
        #expect(await eventually { rig.listener.stops > 0 })
        rig.forward.becameActive()
        #expect(await eventually { rig.listener.starts == [8085, 8085] })
        rig.listener.accept?(StubLocal())
        #expect(await eventually { rig.signIn.served })
    }
}
