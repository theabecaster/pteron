import Network
import PencilKit
import WebKit
import XCTest
@testable import Pteron

/// The preview browser's addresses: what it shows and copies, whatever loads underneath.
final class PreviewAddressTests: XCTestCase {
    private func link(_ s: String) -> LocalhostLink? { URL(string: s).flatMap { LocalhostLink($0) } }

    func testATappedLinkShowsItsOwnHostAndPortAsWritten() throws {
        XCTAssertEqual(link("http://localhost:3000/x")?.shown, "localhost:3000")
        XCTAssertEqual(link("http://127.0.0.1:5173")?.shown, "127.0.0.1:5173")
        XCTAssertEqual(link("http://0.0.0.0:8000/")?.shown, "0.0.0.0:8000")
        XCTAssertEqual(link("http://[::1]:4000/a")?.shown, "[::1]:4000")
        XCTAssertEqual(link("http://[::]:8000/")?.shown, "[::]:8000")
        // A LAN address, as dev servers print beside localhost.
        let lan = try XCTUnwrap(LocalhostLink(lan: XCTUnwrap(URL(string: "http://172.16.0.9:3000/app"))))
        XCTAssertEqual(lan.shown, "172.16.0.9:3000")
        // What loads is still the phone's own listener, by the name the page's requests need.
        XCTAssertEqual(lan.url(localPort: 49200)?.absoluteString, "http://localhost:49200/app")
        XCTAssertEqual(link("http://0.0.0.0:8000/")?.url(localPort: 8000)?.absoluteString, "http://localhost:8000/")
    }

    func testAPortsRowOrTheMenuShowsLocalhost() {
        XCTAssertEqual(LocalhostLink(port: 3000, dialHost: "::1").shown, "localhost:3000")
        XCTAssertEqual(LocalhostLink(port: 8765, dialHost: "127.0.0.1").shown, "localhost:8765")
    }

    func testTheChromeNeverShowsWhatLoadsUnderneath() throws {
        // The phone's port was taken, so the listener is on another one.
        let load = try XCTUnwrap(URL(string: "http://localhost:49200/"))
        for shown in ["localhost:3000", "127.0.0.1:5173", "0.0.0.0:8000", "[::1]:4000", "172.16.0.9:3000"] {
            let page = PreviewPage(load: load, shown: shown)
            let deep = URL(string: "http://localhost:49200/admin/users?x=1#top")
            XCTAssertEqual(PreviewAddress.display(nil, page), shown)
            XCTAssertEqual(PreviewAddress.display(deep, page), shown)
            XCTAssertEqual(PreviewAddress.errorTitle(deep, page), "Couldn't load \(shown)")
            XCTAssertEqual(PreviewAddress.link(deep, page), "http://\(shown)/admin/users?x=1#top")
            XCTAssertEqual(PreviewAddress.link(nil, page), "http://\(shown)/")
            XCTAssertFalse(PreviewAddress.link(deep, page).contains("49200"))
        }
    }

    func testAnHttpsLinkKeepsItsScheme() throws {
        let l = try XCTUnwrap(link("https://localhost:3443/a"))
        let page = PreviewPage(load: try XCTUnwrap(l.url(localPort: 3443)), shown: l.shown, scheme: l.scheme)
        XCTAssertEqual(PreviewAddress.link(URL(string: "https://localhost:3443/b"), page), "https://localhost:3443/b")
    }

    func testAPageThatLeftTheServerShowsItsOwnHost() throws {
        let page = PreviewPage(load: try XCTUnwrap(URL(string: "http://localhost:49200/")), shown: "localhost:3000")
        let away = URL(string: "https://example.com/docs")
        XCTAssertFalse(PreviewAddress.isOwn(away, page))
        XCTAssertEqual(PreviewAddress.display(away, page), "example.com")
        XCTAssertEqual(PreviewAddress.link(away, page), "https://example.com/docs")
        // Another port of the phone is not the opened server either.
        XCTAssertEqual(PreviewAddress.display(URL(string: "http://localhost:5000/"), page), "localhost:5000")
    }

    func testAnAgentIsToldTheComputersAddressNeverASharedOne() throws {
        let load = try XCTUnwrap(URL(string: "http://127.0.0.1:52011/"))
        let page = PreviewPage(load: load, shown: "localhost:3000", shared: true)
        XCTAssertEqual(PreviewAddress.onComputer(URL(string: "http://127.0.0.1:52011/a?b=1#c"), page), "http://localhost:3000/a?b=1#c")
        XCTAssertEqual(PreviewAddress.onComputer(URL(string: "https://example.com/x"), page), "https://example.com/x")
    }

    func testWhichFailuresShowTheErrorPage() {
        XCTAssertTrue(PreviewAddress.showsError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)))
        XCTAssertFalse(PreviewAddress.showsError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        XCTAssertFalse(PreviewAddress.showsError(NSError(domain: "WebKitErrorDomain", code: 102)), "a load that became a download")
    }

    func testWhatDownloadsAndWhatLoads() {
        XCTAssertTrue(PreviewAddress.isDownload(canShow: false, disposition: nil))
        XCTAssertTrue(PreviewAddress.isDownload(canShow: true, disposition: " Attachment; filename=\"a.txt\""))
        XCTAssertFalse(PreviewAddress.isDownload(canShow: true, disposition: "inline"))
        XCTAssertFalse(PreviewAddress.isDownload(canShow: true, disposition: nil))
        XCTAssertTrue(PreviewAddress.loads(URL(string: "http://localhost:3000/")))
        XCTAssertFalse(PreviewAddress.loads(URL(string: "tel:5550100")))
        XCTAssertFalse(PreviewAddress.loads(URL(string: "rexduo://open")))
    }
}

/// The places are a navigation controller's toolbar's own, read from it on iOS 27.2 on each
/// shape (the view is the sheet's; centres are given, in its coordinates).
final class PreviewBarLayoutTests: XCTestCase {
    private func centre(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }

    func testAnIPhoneUprightWithOrWithoutAHomeIndicator() {
        // iPhone 17 Pro: a 402 x 812 sheet. The iPhone SE's is the same from its bottom edge up.
        let l = PreviewBarLayout.make(size: CGSize(width: 402, height: 812), verticalBar: nil, compactHeight: false, floats: false, rightToLeft: false)
        XCTAssertEqual(l.room, 86, "the page ends 86 pt above the sheet's edge, the home indicator's 34 included")
        XCTAssertEqual(l.strip, CGRect(x: 0, y: 726, width: 402, height: 86))
        XCTAssertEqual([l.back, l.forward, l.reload].map(centre), [CGPoint(x: 52, y: 760), CGPoint(x: 140, y: 760), CGPoint(x: 350, y: 760)])
        XCTAssertEqual(l.back.size, CGSize(width: 48, height: 48))
    }

    func testAnIPhoneOnItsSide() {
        let l = PreviewBarLayout.make(size: CGSize(width: 874, height: 402), verticalBar: nil, compactHeight: true, floats: false, rightToLeft: false)
        XCTAssertEqual(l.room, 78)
        XCTAssertEqual([l.back, l.forward, l.reload].map(centre), [CGPoint(x: 60, y: 356), CGPoint(x: 144, y: 356), CGPoint(x: 814, y: 356)])
        XCTAssertEqual(l.reload.size, CGSize(width: 44, height: 44))
    }

    func testASheetThatFloats() {
        // An iPad's form sheet, 580 x 660.
        let l = PreviewBarLayout.make(size: CGSize(width: 580, height: 660), verticalBar: nil, compactHeight: false, floats: true, rightToLeft: false)
        XCTAssertEqual(l.room, 64)
        XCTAssertEqual([l.back, l.forward, l.reload].map(centre), [CGPoint(x: 32, y: 628), CGPoint(x: 116, y: 628), CGPoint(x: 548, y: 628)])
    }

    func testTheDuosVerticalBarHoldsThemFromTheBottomUp() {
        // The outer screen upright: a 450 x 670 sheet, the bar on the right.
        let right = PreviewBarLayout.make(size: CGSize(width: 450, height: 670), verticalBar: .right, compactHeight: false, floats: false, rightToLeft: false)
        XCTAssertEqual(right.room, 0, "the page keeps its height beside a vertical bar")
        XCTAssertNil(right.strip, "and the bar has no background")
        XCTAssertEqual([right.back, right.forward, right.reload].map(centre), [CGPoint(x: 410, y: 474), CGPoint(x: 410, y: 562), CGPoint(x: 410, y: 622)])
        // On its side, the bar on the left: a 662 x 458 sheet.
        let left = PreviewBarLayout.make(size: CGSize(width: 662, height: 458), verticalBar: .left, compactHeight: true, floats: false, rightToLeft: false)
        XCTAssertEqual([left.back, left.forward, left.reload].map(centre), [CGPoint(x: 40, y: 262), CGPoint(x: 40, y: 350), CGPoint(x: 40, y: 410)])
        XCTAssertEqual(left.back.size, CGSize(width: 48, height: 48))
    }

    /// Sizes nobody read a toolbar on: other iPhones, Split View, a sheet resized. Each gets the
    /// rule of its case, and the buttons stay inside the view, apart and in their order.
    func testASizeThatWasNeverMeasuredGetsASaneBar() {
        for width in stride(from: CGFloat(280), through: 1100, by: 37) {
            for height in stride(from: CGFloat(320), through: 1100, by: 53) {
                let size = CGSize(width: width, height: height), view = CGRect(origin: .zero, size: size)
                for (compact, floats) in [(false, false), (true, false), (false, true)] {
                    for rightToLeft in [false, true] {
                        let l = PreviewBarLayout.make(size: size, verticalBar: nil, compactHeight: compact, floats: floats, rightToLeft: rightToLeft)
                        let name = "\(size) compact \(compact) floats \(floats) rtl \(rightToLeft)"
                        XCTAssertEqual(l.strip, CGRect(x: 0, y: height - l.room, width: width, height: l.room), name)
                        for button in [l.back, l.forward, l.reload] {
                            XCTAssertTrue(view.contains(button), name)
                            XCTAssertTrue(l.strip?.contains(button) ?? false, "on the strip: \(name)")
                        }
                        XCTAssertFalse(l.back.intersects(l.forward), name)
                        XCTAssertFalse(l.forward.intersects(l.reload), name)
                        let order = [l.back.midX, l.forward.midX, l.reload.midX]
                        XCTAssertEqual(order, rightToLeft ? order.sorted(by: >) : order.sorted(), name)
                    }
                }
                for side in [PreviewBarLayout.Side.left, .right] {
                    let l = PreviewBarLayout.make(size: size, verticalBar: side, compactHeight: false, floats: false, rightToLeft: false)
                    XCTAssertEqual(l.room, 0)
                    for button in [l.back, l.forward, l.reload] { XCTAssertTrue(view.contains(button), "\(size) \(side)") }
                    XCTAssertLessThan(l.back.maxY, l.forward.minY)
                    XCTAssertLessThan(l.forward.maxY, l.reload.minY)
                    XCTAssertEqual(side == .right ? width - l.reload.midX : l.reload.midX, 40, "in the bar's column")
                }
            }
        }
        // An iPhone 16e's sheet (390 x 797): the upright rule, from its own edges.
        let other = PreviewBarLayout.make(size: CGSize(width: 390, height: 797), verticalBar: nil, compactHeight: false, floats: false, rightToLeft: false)
        XCTAssertEqual([other.back, other.forward, other.reload].map(centre), [CGPoint(x: 52, y: 745), CGPoint(x: 140, y: 745), CGPoint(x: 338, y: 745)])
        // Too narrow for a toolbar's distance between the arrows: forward moves in.
        let narrow = PreviewBarLayout.make(size: CGSize(width: 230, height: 500), verticalBar: nil, compactHeight: false, floats: false, rightToLeft: false)
        XCTAssertFalse(narrow.forward.intersects(narrow.reload))
        XCTAssertFalse(narrow.back.intersects(narrow.forward))
    }

    /// Done, the title and the menu where the navigation bar put them on iOS 27.2 (read off
    /// the iPhone 17, its side, an iPad's form sheet and the iPhone Duo's outer screen).
    func testTheTopBarIsWhereANavigationBarIs() {
        let upright = PreviewBarLayout.top(size: CGSize(width: 402, height: 812), inset: 0, verticalBar: nil,
                                           compactHeight: false, floats: false, rightToLeft: false)
        XCTAssertEqual(upright.height, 70, "the page starts 70 pt down, under the line")
        XCTAssertEqual(upright.done, CGRect(x: 16, y: 16, width: 44, height: 44))
        XCTAssertEqual(upright.more, CGRect(x: 342, y: 16, width: 44, height: 44))
        XCTAssertEqual(upright.titleCentre, CGPoint(x: 201, y: 38))
        let side = PreviewBarLayout.top(size: CGSize(width: 874, height: 402), inset: 0, verticalBar: nil,
                                        compactHeight: true, floats: false, rightToLeft: false)
        XCTAssertEqual([side.done.minX, side.more.minX, side.done.minY], [38, 792, 24])
        let sheet = PreviewBarLayout.top(size: CGSize(width: 580, height: 660), inset: 0, verticalBar: nil,
                                         compactHeight: false, floats: true, rightToLeft: false)
        XCTAssertEqual([sheet.done.minX, sheet.more.minX, sheet.done.minY, sheet.titleCentre.x], [10, 526, 10, 290])
        let rtl = PreviewBarLayout.top(size: CGSize(width: 402, height: 812), inset: 0, verticalBar: nil,
                                       compactHeight: false, floats: false, rightToLeft: true)
        XCTAssertEqual(rtl.done, upright.more, "Done on the leading side")
        // The Duo: the strip holds the title, Done and the menu are in the vertical bar.
        let duo = PreviewBarLayout.top(size: CGSize(width: 450, height: 670), inset: 0, verticalBar: .right,
                                       compactHeight: false, floats: false, rightToLeft: false)
        XCTAssertEqual(duo.height, 74, "the page starts 74 pt down")
        XCTAssertEqual(duo.done, CGRect(x: 386, y: 166, width: 48, height: 48))
        XCTAssertEqual(duo.more, CGRect(x: 386, y: 226, width: 48, height: 48))
        XCTAssertEqual(duo.titleCentre, CGPoint(x: 195, y: 40))
        let duoSide = PreviewBarLayout.top(size: CGSize(width: 662, height: 458), inset: 0, verticalBar: .left,
                                           compactHeight: true, floats: false, rightToLeft: false)
        XCTAssertEqual(duoSide.done, CGRect(x: 16, y: 74, width: 48, height: 48))
        XCTAssertEqual(duoSide.more, CGRect(x: 16, y: 134, width: 48, height: 48))
        XCTAssertEqual(duoSide.titleCentre, CGPoint(x: 361, y: 40))
        XCTAssertEqual(duoSide.height, 74)
        let bottom = PreviewBarLayout.make(size: CGSize(width: 662, height: 458), verticalBar: .left, compactHeight: true, floats: false, rightToLeft: false)
        XCTAssertLessThan(duoSide.more.maxY, bottom.back.minY, "clear of the arrows")
    }

    /// Any size: the buttons stay in the view and apart, and the title's room is between them.
    func testTheTopBarFitsAnySize() {
        for width in stride(from: CGFloat(280), through: 1100, by: 41) {
            let size = CGSize(width: width, height: 700), view = CGRect(origin: .zero, size: size)
            for (compact, floats) in [(false, false), (true, false), (false, true)] {
                for rightToLeft in [false, true] {
                    let t = PreviewBarLayout.top(size: size, inset: 0, verticalBar: nil, compactHeight: compact, floats: floats, rightToLeft: rightToLeft)
                    XCTAssertTrue(view.contains(t.done) && view.contains(t.more))
                    XCTAssertFalse(t.title.intersects(t.done) || t.title.intersects(t.more))
                    XCTAssertEqual(t.done.midX < t.more.midX, !rightToLeft)
                }
            }
        }
    }

    func testRightToLeftPutsBackOnTheRight() {
        let l = PreviewBarLayout.make(size: CGSize(width: 402, height: 812), verticalBar: nil, compactHeight: false, floats: false, rightToLeft: true)
        XCTAssertEqual([l.back, l.forward, l.reload].map(centre), [CGPoint(x: 350, y: 760), CGPoint(x: 262, y: 760), CGPoint(x: 52, y: 760)])
    }
}

/// A web server on the phone's loopback, for the browser's own tests.
final class PageServer: @unchecked Sendable {
    // `@unchecked`: `listener` is set in `start` and `stop`, which a test calls in turn; connections live on `queue`.
    private let queue = DispatchQueue(label: "PageServer")
    private var listener: NWListener?

    /// On a busy Mac the system once had no address to give for a whole minute (`EADDRNOTAVAIL`), and a
    /// listener that waits doesn't ask again: a new one does.
    func start() async throws -> Int {
        for _ in 0..<2 {
            do { return try await listen() } catch { print("PageServer: \(error), once more") }
            listener?.cancel()
        }
        return try await listen()
    }

    private func listen() async throws -> Int {
        // On the loopback address only. On a simulator the ports are the whole Mac's: a listener on
        // every address can be given a port that another program holds on 127.0.0.1, and that program
        // then answers the browser.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: parameters)
        listener = l
        l.newConnectionHandler = { [queue] c in
            c.start(queue: queue)
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let head = String(decoding: data ?? Data(), as: UTF8.self)
                let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                // Content-Length says where the answer ends, and the browser closes. Neither the
                // connection nor its sending side ends here before that: the browser then loses
                // the answer now and then, all of it sent ("the network connection was lost").
                c.send(content: Self.answer(path, authorized: head.contains("Authorization: Basic")),
                       completion: .contentProcessed { _ in Self.closeAfterReader(c) })
            }
        }
        return Int(try await l.listen(on: queue))
    }

    private static func closeAfterReader(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, ended, error in
            if ended || error != nil { c.cancel() } else { closeAfterReader(c) }
        }
    }

    /// Returns once nothing listens on the port any more.
    func stop() async throws {
        guard let l = listener else { return }
        listener = nil
        try await l.end(on: queue)
    }

    /// The colour of a row of `/marks`.
    static func marks(_ row: Int) -> [Int] { [row * 8, 255 - row * 8, row % 3 * 100] }

    private static func answer(_ path: String, authorized: Bool) -> Data {
        func reply(_ status: String, _ headers: [String], _ body: String) -> Data {
            let lines = ["HTTP/1.1 \(status)", "Content-Length: \(body.utf8.count)", "Connection: close"] + headers
            return Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
        }
        let html = ["Content-Type: text/html; charset=utf-8"]
        switch path {
        case "/file": return reply("200 OK", ["Content-Type: text/plain", "Content-Disposition: attachment; filename=\"notes.txt\""], "notes")
        case "/secret" where !authorized: return reply("401 Unauthorized", ["WWW-Authenticate: Basic realm=\"Staging\""], "")
        case "/secret": return reply("200 OK", html, "<title>Secret</title>in")
        case "/marks":
            // Rows of 100 points, each of its own colour on the left half and black on the right.
            let rows = (0..<30).map { i in "<div style=\"background:linear-gradient(to right,rgb(\(marks(i).map(String.init).joined(separator: ","))) 50%,#000 50%)\"></div>" }
            return reply("200 OK", html, "<meta name=viewport content=\"width=device-width,initial-scale=1\"><title>Marks</title>"
                + "<style>body{margin:0}div{height:100px}</style>" + rows.joined())
        case "/second": return reply("200 OK", html, "<title>Second</title>two")
        default: return reply("200 OK", html, "<title>Fixture page</title><a id=n target=_blank href=/second>new</a>")
        }
    }
}

@MainActor
final class PreviewBrowserTests: XCTestCase {
    private var server: PageServer!
    private var port = 0
    private var window: UIWindow!
    private var closes = 0

    override func setUp() async throws {
        server = PageServer()
        port = try await server.start()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        closes = 0
    }

    override func tearDown() async throws {
        try await server.stop()
        window.isHidden = true
        window = nil
    }

    /// One turn of the main queue.
    private func turn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
    }

    /// The browser on top of the test window, showing `path` of the fixture as `localhost:3000`.
    private func open(_ path: String = "/", port p: Int? = nil, markup: PreviewBrowser.Markup? = nil) async throws -> PreviewBrowser {
        let load = try XCTUnwrap(URL(string: "http://127.0.0.1:\(p ?? port)\(path)"))
        let page = PreviewPage(load: load, shown: "localhost:3000")
        XCTAssertTrue(PreviewBrowser.present(page, over: window.rootViewController?.view, markup: markup) { [weak self] in self?.closes += 1 })
        let shown = try XCTUnwrap(window.rootViewController?.presentedViewController)
        return try XCTUnwrap(shown as? PreviewBrowser, "the browser is the sheet itself")
    }

    func testThePageShowsItsTitleOverTheComputersAddress() async throws {
        let b = try await open()
        let titled = await eventually { b.shownTitle == "Fixture page" }
        XCTAssertTrue(titled)
        XCTAssertEqual(b.shownHost, "localhost:3000", "never the phone's own port \(port)")
        XCTAssertNil(b.shownError)
        var copied: [String] = []
        b.copy = { copied.append($0) }
        b.copyLink()
        XCTAssertEqual(copied, ["http://localhost:3000/"])
        b.close()
    }

    /// A page that asks for the camera or the microphone is refused, with no question to the person.
    func testAPageGetsNoCameraOrMicrophone() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        let web = try XCTUnwrap(b.webView)
        for ask in ["{video: true}", "{audio: true}"] {
            let answer = try await web.callAsyncJavaScript("""
                if (!navigator.mediaDevices) return "NotAllowedError";
                try { await navigator.mediaDevices.getUserMedia(\(ask)); return "given"; } catch (e) { return e.name; }
                """, contentWorld: .page)
            XCTAssertEqual(answer as? String, "NotAllowedError", ask)
        }
        // The lock behind it: WebKit asks the delegate, which it finds by this name.
        XCTAssertTrue(b.responds(to: NSSelectorFromString("webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:")))
        b.close()
    }

    func testTheWebViewIsMadeOnOpenAndGoneAfterClose() async throws {
        weak var browser: PreviewBrowser?
        weak var web: WKWebView?
        let released = expectation(description: "the browser is released")
        do {
            let b = try await open()
            await wait("the page") { b.shownTitle == "Fixture page" }
            browser = b
            web = b.webView
            XCTAssertNotNil(web, "one web view while the page is up")
            b.gone = { released.fulfill() }
            b.close()
            XCTAssertNil(b.webView, "let go at once on close")
        }
        XCTAssertEqual(closes, 1, "the forward is told once")
        // The browser says when it is released; the limit is only a net.
        await fulfillment(of: [released], timeout: 120)
        await turn()
        XCTAssertNil(browser, "nothing keeps the browser after it closed")
        XCTAssertNil(web, "nor its web view")
        XCTAssertEqual(closes, 1)
    }

    /// A leak test: after a close nothing of the page is alive. Not the browser, not what
    /// presented it, not the web view, nor what the web view was configured with (WebKit hands
    /// out its configuration as a copy, which shares the one user content controller). Nor
    /// anything that was in the bars: a `UIToolbar` kept its items, their buttons and the menu
    /// for every page opened, and so did the iPhone Duo's navigation bar, which is why both
    /// bars are the browser's own views.
    func testNothingOfAPageOutlivesItsClose() async throws {
        weak var browser: PreviewBrowser?
        weak var shown: UIViewController?
        weak var web: WKWebView?
        weak var configuration: WKWebViewConfiguration?
        weak var content: WKUserContentController?
        weak var done: UIButton?
        weak var more: UIButton?
        weak var menu: UIMenu?
        weak var title: UIView?
        weak var screen: PageMarkup?
        let buttons = NSHashTable<UIButton>.weakObjects()
        let released = expectation(description: "the browser is released")
        do {
            let b = try await open(markup: .init(offered: { true }, send: { _, _, _ in }))
            await wait("the page") { b.shownTitle == "Fixture page" && b.barButtons.count == 3 }
            browser = b
            // A picture of the page is up when the browser closes: it goes too.
            b.markUp()
            screen = await drawing(on: b)
            XCTAssertNotNil(screen)
            done = b.topButtons.first
            more = b.topButtons.last
            menu = more?.menu
            title = b.shownTitleView
            // No system bar holds anything: nothing of the page is a bar item.
            XCTAssertNil(b.navigationController)
            XCTAssertNil(b.navigationItem.leftBarButtonItem)
            XCTAssertNil(b.navigationItem.rightBarButtonItem)
            XCTAssertNil(b.navigationItem.titleView)
            for button in b.barButtons { buttons.add(button) }
            XCTAssertNotNil(done)
            XCTAssertNotNil(more)
            XCTAssertNotNil(menu)
            XCTAssertEqual(buttons.count, 3)
            shown = window.rootViewController?.presentedViewController
            web = b.webView
            configuration = b.webView?.configuration
            content = b.webView?.configuration.userContentController
            XCTAssertNotNil(web)
            XCTAssertNotNil(content)
            b.gone = { released.fulfill() }
            b.close()
        }
        await fulfillment(of: [released], timeout: 120)
        // WebKit lets its own objects go over a few turns of the main queue after the view.
        func left() -> Bool {
            web != nil || content != nil || configuration != nil || shown != nil || done != nil || more != nil || menu != nil
                || title != nil || screen != nil || !buttons.allObjects.isEmpty
        }
        await eventually { !left() }
        XCTAssertNil(browser, "the browser")
        XCTAssertNil(shown, "the controller that was presented")
        XCTAssertNil(web, "the web view")
        XCTAssertNil(configuration, "its configuration")
        XCTAssertNil(content, "its user content controller")
        XCTAssertNil(screen, "the picture of the page")
        XCTAssertNil(done, "Done")
        XCTAssertNil(more, "the menu's button")
        XCTAssertNil(menu, "the menu")
        XCTAssertNil(title, "the title and the address")
        XCTAssertEqual(buttons.allObjects.count, 0, "back, forward and reload")
        XCTAssertEqual(closes, 1)
    }

    /// What VoiceOver and the large content viewer get from the three buttons under the page.
    /// The drawing screen over the browser, once it is up.
    private func drawing(on b: PreviewBrowser) async -> PageMarkup? {
        await eventually { b.presentedViewController is PageMarkup && b.presentedViewController?.isBeingPresented == false }
        return b.presentedViewController as? PageMarkup
    }

    func testMarkUpPageHandsOverThePictureWithTheComputersAddress() async throws {
        @MainActor final class Seen {
            var sent: [MarkedPage] = []
            var agents = false
        }
        let seen = Seen()
        let b = try await open("/", markup: .init(offered: { seen.agents }, send: { page, _, _ in seen.sent.append(page) }))
        await wait("the page") { b.shownTitle == "Fixture page" && b.topButtons.last?.menu != nil }
        XCTAssertFalse(b.offersMarkup, "no agent runs there")
        b.markUp()
        XCTAssertNil(b.presentedViewController)
        seen.agents = true
        XCTAssertTrue(b.offersMarkup)
        b.markUp()
        let up = await drawing(on: b)
        let screen = try XCTUnwrap(up)
        XCTAssertEqual(screen.canvas.bounds.size, try XCTUnwrap(b.webView?.bounds.size), "what is on screen, no more")
        screen.makePicture()
        await eventually { !seen.sent.isEmpty }
        XCTAssertEqual(seen.sent.map(\.address), ["http://localhost:3000/"])
        XCTAssertNotNil(seen.sent.first.flatMap { UIImage(data: $0.png) })
        b.close()
    }

    /// The picture is the page as it is scrolled and zoomed, and a mark is on what it was drawn on.
    func testThePictureIsWhatIsOnScreenAndAMarkStaysOnIt() async throws {
        @MainActor final class Seen { var sent: [MarkedPage] = [] }
        let seen = Seen()
        let b = try await open("/marks", markup: .init(offered: { true }, send: { page, _, _ in seen.sent.append(page) }))
        let titled = await eventually { b.shownTitle == "Marks" }
        XCTAssertTrue(titled)
        let web = try XCTUnwrap(b.webView), scroll = web.scrollView
        // Set up once the page itself knows its zoom: an update WebKit had on its way from before
        // puts the view back to 1.
        var known = 0.0
        let zoomed = try await eventually(after: {
            if abs(scroll.zoomScale - 2) > 0.01 || abs(scroll.contentOffset.y - 400) > 1 {
                scroll.setZoomScale(2, animated: false)
                scroll.setContentOffset(CGPoint(x: 40, y: 400), animated: false)
            }
            known = try await web.evaluateJavaScript("visualViewport.scale") as? Double ?? 0
        }) { abs(known - 2) < 0.01 && abs(scroll.zoomScale - 2) < 0.01 && abs(scroll.contentOffset.y - 400) < 1 }
        XCTAssertTrue(zoomed, "the page knows \(known)")
        try await Task.sleep(for: .seconds(2))
        let zoom = scroll.zoomScale, at = scroll.contentOffset, size = web.bounds.size
        XCTAssertEqual(zoom, 2, accuracy: 0.01)
        XCTAssertEqual(at.y, 400, accuracy: 1)
        b.markUp()
        let up = await drawing(on: b)
        let screen = try XCTUnwrap(up)
        // The middle of three rows, on the view; the last one gets the mark.
        let rows = [2, 3, 4].map { (row: $0, y: (CGFloat($0) * 100 + 50) * zoom - at.y) }
        let edge = size.width / 2 * zoom - at.x
        XCTAssertTrue(rows.allSatisfy { $0.y > 0 && $0.y < size.height } && edge > 60 && edge < size.width - 10)
        screen.canvas.drawing = PKDrawing(strokes: [PageMarkupTests.line(CGPoint(x: 20, y: rows[2].y), CGPoint(x: edge - 40, y: rows[2].y))])
        screen.makePicture()
        await eventually { !seen.sent.isEmpty }
        let sent = try XCTUnwrap(seen.sent.first)
        let scale = CGFloat(try XCTUnwrap(UIImage(data: sent.png)?.cgImage?.width)) / size.width
        func colour(_ x: CGFloat, _ y: CGFloat) throws -> [Int] {
            try PageMarkupTests.pixel(sent.png, Int(x * scale), Int(y * scale)).map(Int.init)
        }
        func same(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 12 } }
        for r in rows.prefix(2) {
            let left = try colour(edge - 20, r.y), right = try colour(edge + 6, r.y)
            XCTAssertTrue(same(left, PageServer.marks(r.row)), "row \(r.row): \(left)")
            XCTAssertTrue(same(right, [0, 0, 0]), "right of the middle: \(right)")
        }
        let mark = try colour(edge / 2, rows[2].y), beside = try colour(edge / 2, rows[2].y + 20)
        XCTAssertTrue(mark[0] > 180 && mark[1] < 120, "\(mark)")
        XCTAssertTrue(same(beside, PageServer.marks(4)), "\(beside)")
        b.close()
    }

    /// A picture that comes after the page or its address changed is of neither for certain.
    func testAPictureTakenAcrossAChangeOfPageIsNotUsed() async throws {
        let b = try await open("/", markup: .init(offered: { true }, send: { _, _, _ in }))
        XCTAssertFalse(b.offersMarkup, "no page yet")
        await wait("the page") { b.shownTitle == "Fixture page" }
        let web = try XCTUnwrap(b.webView)
        var hand: (@MainActor (UIImage?) -> Void)?
        b.takePicture = { _, _, done in hand = done }
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { _ in }
        func settled(from change: Int) async -> Bool {
            await eventually { b.pageChanges > change && b.offersMarkup && !web.isLoading }
        }
        let changes: [(String, () -> Void)] = [
            ("reload", { web.reload() }),
            ("push", { web.evaluateJavaScript("history.pushState(1, '', '/pushed'); 0") }),
            ("replace", { web.evaluateJavaScript("history.replaceState(1, '', '/replaced'); 0") }),
            ("fragment", { web.evaluateJavaScript("location.hash = 'x'; 0") }),
            ("link", { web.evaluateJavaScript("location.href = '/second'; 0") }),
            ("back", { web.goBack() }),
        ]
        // The title shows before the load has ended, and a reload during it may never commit.
        let loaded = await settled(from: -1)
        XCTAssertTrue(loaded, "the first page")
        for (index, (name, change)) in changes.enumerated() {
            hand = nil
            b.markUp()
            XCTAssertNotNil(hand, "offered before \(name): \(web.url?.path ?? "-")")
            let before = b.pageChanges
            change()
            let there = await settled(from: before)
            // The steps after one that never settled would only fail with it.
            guard there else {
                XCTFail("\(name) never settled: changes \(b.pageChanges - before), offers \(b.offersMarkup), loading \(web.isLoading), "
                    + "progress \(web.estimatedProgress), at \(web.url?.path ?? "-"), error \(b.shownReason ?? "-")")
                return b.close()
            }
            hand?(picture)
            XCTAssertEqual(b.said, Array(repeating: Messages.pageChanged, count: index + 1), name)
            XCTAssertNil(b.presentedViewController, name)
        }
        // Another page was asked for, and the one before it is still on screen.
        hand = nil
        b.move(to: PortAddress(scheme: "http", shown: "localhost:3000", port: 3000, rest: "/second"))
        b.markUp()
        XCTAssertNil(hand)
        b.close()
    }

    func testAPageThatDidntLoadCantBeMarkedUp() async throws {
        let other = PageServer()
        let dead = try await other.start()
        try await other.stop()
        let b = try await open(port: dead, markup: .init(offered: { true }, send: { _, _, _ in }))
        let failed = await eventually { b.shownError != nil }
        XCTAssertTrue(failed)
        XCTAssertFalse(b.offersMarkup)
        b.close()
    }

    func testTheButtonsUnderThePageSayWhatTheyAre() async throws {
        let b = try await open()
        let up = await eventually { b.shownTitle == "Fixture page" && b.barButtons.count == 3 }
        XCTAssertTrue(up)
        let buttons = b.barButtons
        XCTAssertEqual(buttons.map(\.accessibilityLabel), ["Back", "Forward", "Reload"])
        for button in buttons {
            XCTAssertTrue(button.accessibilityTraits.contains(.button), "\(button.accessibilityLabel ?? "") is a button")
            XCTAssertTrue(button.isAccessibilityElement)
            XCTAssertTrue(button.showsLargeContentViewer)
            XCTAssertEqual(button.largeContentTitle, button.accessibilityLabel)
        }
        XCTAssertTrue(buttons[0].superview?.interactions.contains { $0 is UILargeContentViewerInteraction } ?? false,
                      "a long press shows a button large at the accessibility text sizes")
        // One page, so nowhere to go back or forward to: the arrows are off, and say so.
        XCTAssertFalse(buttons[0].isEnabled)
        XCTAssertFalse(buttons[1].isEnabled)
        XCTAssertTrue(buttons[0].accessibilityTraits.contains(.notEnabled))
        XCTAssertTrue(buttons[1].accessibilityTraits.contains(.notEnabled))
        XCTAssertTrue(buttons[2].isEnabled)
        XCTAssertFalse(buttons[2].accessibilityTraits.contains(.notEnabled))
        b.close()
    }

    /// Done, the title and the menu, as a navigation bar has them: what VoiceOver hears and in
    /// which order, and the menu's actions.
    func testTheBarOverThePageSaysWhatItIs() async throws {
        let b = try await open()
        let up = await eventually { b.shownTitle == "Fixture page" && b.topButtons.count == 2 }
        XCTAssertTrue(up)
        let done = try XCTUnwrap(b.topButtons.first), more = try XCTUnwrap(b.topButtons.last)
        XCTAssertEqual(b.topButtons.map(\.accessibilityLabel), ["Done", "More"])
        for button in b.topButtons {
            XCTAssertTrue(button.isAccessibilityElement)
            XCTAssertTrue(button.accessibilityTraits.contains(.button))
            XCTAssertTrue(button.showsLargeContentViewer)
        }
        let title = try XCTUnwrap(b.shownTitleView)
        XCTAssertEqual(title.accessibilityLabel, "Fixture page, localhost:3000")
        let order = try XCTUnwrap(b.view.accessibilityElements)
        XCTAssertTrue(order.count >= 3)
        XCTAssertTrue(order[0] as AnyObject === done && order[1] as AnyObject === title && order[2] as AnyObject === more,
                      "Done, the title, the menu, then the page")
        XCTAssertTrue(more.showsMenuAsPrimaryAction)
        let items = try XCTUnwrap(more.menu?.children.compactMap { $0 as? UIAction })
        XCTAssertEqual(items.map(\.title), ["Copy Link", "Share…"])
        // The page starts under the bar.
        XCTAssertGreaterThanOrEqual(b.webView?.frame.minY ?? 0, title.frame.maxY)
        b.close()
    }

    func testAFailedLoadShowsOurErrorPageWithTheComputersAddress() async throws {
        let other = PageServer()
        let dead = try await other.start()
        try await other.stop()
        let b = try await open(port: dead)
        let failed = await eventually { b.shownError != nil }
        XCTAssertTrue(failed)
        XCTAssertEqual(b.shownError, "Couldn't load localhost:3000")
        XCTAssertEqual(b.shownHost, "localhost:3000")
        XCTAssertEqual(b.shownTitle, "localhost:3000")
        var copied: [String] = []
        b.copy = { copied.append($0) }
        b.copyLink()
        XCTAssertEqual(copied, ["http://localhost:3000/"])
        b.close()
    }

    func testAFailedNavigationIsTitledByTheAddressNotByThePageBefore() async throws {
        let b = try await open()
        let titled = await eventually { b.shownTitle == "Fixture page" }
        XCTAssertTrue(titled)
        // The server goes, and the page is loaded again.
        try await server.stop()
        b.webView?.reload()
        let failed = await eventually { b.shownError != nil }
        XCTAssertTrue(failed)
        XCTAssertEqual(b.shownTitle, "localhost:3000", "the address, never the title of the page that was there")
        XCTAssertEqual(b.shownError, "Couldn't load localhost:3000")
        b.close()
    }

    func testALinkForANewWindowOpensInTheSameView() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        _ = try? await b.webView?.evaluateJavaScript("document.getElementById('n').click()")
        let moved = await eventually { b.shownTitle == "Second" }
        XCTAssertTrue(moved)
        XCTAssertEqual(b.webView?.url?.path, "/second")
        XCTAssertEqual(b.shownHost, "localhost:3000")
        XCTAssertTrue(b.webView?.canGoBack ?? false)
        b.close()
    }

    func testAServerThatAsksForAPasswordGetsAFormNamedByTheComputersAddress() async throws {
        let b = try await open("/secret")
        let asked = await eventually { b.presentedViewController is UIAlertController }
        XCTAssertTrue(asked)
        let alert = try XCTUnwrap(b.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, "Sign in to localhost:3000")
        XCTAssertEqual(alert.message, "Staging")
        XCTAssertEqual(alert.textFields?.count, 2)
        XCTAssertEqual(alert.textFields?.last?.isSecureTextEntry, true)
        alert.dismiss(animated: false)
        b.close()
    }

    /// The one download here that WebKit makes. The other tests are about what the browser does with a file,
    /// and hand it over (`arrive`): on a crowded machine WebKit can take most of a minute to begin a
    /// download, and has taken longer than these tests wait.
    func testAnAttachmentGoesToTheShareSheet() async throws {
        let b = try await open("/file")
        // The file first, then the sheet, which the system takes its own time to get ready: a
        // failure says which of the two never came.
        // WebKit gives a page a minute as well and begins to count later, so its own error comes
        // only after the first minute here.
        let ended: @MainActor () -> Bool = { !b.arrived.isEmpty || b.shownError != nil || !b.said.isEmpty }
        if await !eventually(ended) { await wait("the file", ended) }
        XCTAssertNil(b.shownError, "a download is not a failed load: \(b.shownReason ?? "")")
        XCTAssertEqual(b.said, [])
        await wait("the share sheet") { b.presentedViewController is UIActivityViewController }
        XCTAssertEqual(try b.arrived.map { try String(contentsOf: $0, encoding: .utf8) }, ["notes"])
        b.presentedViewController?.dismiss(animated: false)
        b.close()
    }

    private func load(_ path: String, in b: PreviewBrowser) throws {
        b.webView?.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))))
    }

    /// A download that WebKit began, with some of its bytes in its file.
    private func begin(_ download: NSObject, in b: PreviewBrowser) throws -> URL {
        let file = try XCTUnwrap(b.place(for: ObjectIdentifier(download), named: "notes.txt"))
        try Data("notes".utf8).write(to: file)
        return file
    }

    /// One that is done.
    private func arrive(in b: PreviewBrowser) throws {
        let download = NSObject()
        _ = try begin(download, in: b)
        b.finished(ObjectIdentifier(download))
    }

    private func message() -> UIAlertController {
        UIAlertController(title: nil, message: "Your file is ready.", preferredStyle: .alert)
    }

    /// Under a message of the page, and under the sheet of the file before it.
    func testAFileThatArrivesUnderSomethingElseGetsItsSheetAfterIt() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        let message = message()
        b.present(message, animated: false)
        await wait("the message") { b.presentedViewController === message }
        try arrive(in: b)
        await wait("the file") { b.arrived.count == 1 }
        XCTAssertTrue(b.presentedViewController === message)
        message.dismiss(animated: false)
        await wait("its sheet") { b.presentedViewController is UIActivityViewController }

        let sheet = try XCTUnwrap(b.presentedViewController)
        try arrive(in: b)
        await wait("the second file") { b.arrived.count == 2 }
        let files = b.arrived
        XCTAssertTrue(b.presentedViewController === sheet)
        sheet.dismiss(animated: false)
        await wait("the second one's sheet") { b.presentedViewController is UIActivityViewController && b.presentedViewController !== sheet }
        XCTAssertEqual(b.arrived, [files[1]])
        await wait("the first file to go with its sheet") { !FileManager.default.fileExists(atPath: files[0].path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[1].path))
        b.close()
    }

    /// The page says something while the system still gets the share sheet ready: only one of the
    /// two comes up, and the sheet comes after the message when it was not the one.
    func testAMessageThatTakesTheSheetsPlaceDoesNotLoseTheFile() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        try arrive(in: b)
        await wait("the file") { b.arrived.count == 1 }
        let message = message()
        if b.presentedViewController == nil { b.present(message, animated: false) }
        await wait("one of them") { b.presentedViewController != nil }
        if b.presentedViewController === message { message.dismiss(animated: false) }
        await wait("the share sheet") { b.presentedViewController is UIActivityViewController }
        XCTAssertEqual(try b.arrived.map { try String(contentsOf: $0, encoding: .utf8) }, ["notes"])
        b.close()
    }

    /// The page's own question, asked by its script, which then stands still until it is answered.
    private func askFromThePage(_ b: PreviewBrowser) {
        b.webView?.evaluateJavaScript("setTimeout(() => { document.title = 'said ' + confirm('Go on?') }, 0)", completionHandler: nil)
    }

    /// Under something else it waits, and it goes before a file that came first.
    func testAPagesQuestionUnderSomethingElseComesUpAfterItAndBeforeTheFiles() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        let message = message()
        b.present(message, animated: false)
        await wait("the message") { b.presentedViewController === message }
        try arrive(in: b)
        await wait("the file") { b.arrived.count == 1 }
        askFromThePage(b)
        await wait("the question") { b.questions.count == 1 }
        XCTAssertTrue(b.presentedViewController === message)
        message.dismiss(animated: false)
        await wait("its alert") { b.presentedViewController != nil && b.presentedViewController !== message }
        let alert = try XCTUnwrap(b.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.message, "Go on?")
        XCTAssertNotEqual(b.webView?.title, "said false")
        // Gone without a tap on one of its buttons: that is no, and the page goes on.
        alert.dismiss(animated: false)
        await wait("the page to go on") { b.webView?.title == "said false" }
        await wait("the share sheet") { b.presentedViewController is UIActivityViewController }
        XCTAssertEqual(b.arrived.count, 1)
        b.close()
    }

    /// The system still gets the share sheet ready, and drops whatever is asked for meanwhile.
    func testAPagesQuestionWhileTheShareSheetIsMadeReadyComesUpAfterIt() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        try arrive(in: b)
        await wait("the file") { b.arrived.count == 1 }
        askFromThePage(b)
        await wait("the question") { b.questions.count == 1 }
        await wait("one of them") { b.presentedViewController != nil }
        if let sheet = b.presentedViewController as? UIActivityViewController { sheet.dismiss(animated: false) }
        await wait("its alert") { (b.presentedViewController as? UIAlertController)?.message == "Go on?" }
        b.close()
    }

    /// Whatever waits is answered as cancelled, or the page would stand still for good.
    func testClosingTheBrowserAnswersWhatWaits() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        let web = try XCTUnwrap(b.webView), message = message()
        b.present(message, animated: false)
        await wait("the message") { b.presentedViewController === message }
        askFromThePage(b)
        await wait("the question") { b.questions.count == 1 }
        b.close()
        XCTAssertTrue(b.questions.isEmpty)
        await wait("the page to go on") { web.title == "said false" }
    }

    func testASignInUnderSomethingElseGetsItsFormAfterIt() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        let message = message()
        b.present(message, animated: false)
        await wait("the message") { b.presentedViewController === message }
        try load("/secret", in: b)
        await wait("the question") { b.questions.count == 1 }
        message.dismiss(animated: false)
        await wait("the form") { (b.presentedViewController as? UIAlertController)?.textFields?.count == 2 }
        b.close()
    }

    /// UIKit can refuse with nothing else over the page, and says so to nobody.
    func testAQuestionThatWasRefusedIsAskedAgain() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        var asks = 0
        b.putUp = { browser, next in
            asks += 1
            if asks > 1 { browser.present(next, animated: true) }
        }
        askFromThePage(b)
        await wait("its alert") { (b.presentedViewController as? UIAlertController)?.message == "Go on?" }
        XCTAssertEqual(asks, 2)
        XCTAssertEqual(b.questions.count, 1)
        b.close()
    }

    func testAQuestionThatIsAlwaysRefusedIsAnsweredAsCancelled() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        var asks = 0
        b.putUp = { _, _ in asks += 1 }
        askFromThePage(b)
        await wait("the page to go on") { b.webView?.title == "said false" }
        XCTAssertEqual(asks, PreviewBrowser.mostTries)
        XCTAssertTrue(b.questions.isEmpty)
        // The next one has its own tries.
        b.putUp = { $0.present($1, animated: true) }
        askFromThePage(b)
        await wait("its alert") { b.presentedViewController is UIAlertController }
        b.close()
    }

    /// Longer than an alert may take: the system is still getting it ready, and one sheet comes.
    func testAShareSheetThatTakesLongIsAskedForOnce() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        var asks = 0
        b.putUp = { browser, next in
            asks += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { browser.present(next, animated: true) }
        }
        try arrive(in: b)
        await wait("the share sheet") { b.presentedViewController is UIActivityViewController }
        XCTAssertEqual(asks, 1)
        XCTAssertEqual(b.arrived.count, 1)
        b.close()
    }

    /// Taps a button of an alert: UIKit offers no way to, so its handler is read.
    private func tap(_ title: String, of alert: UIAlertController) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.title == title })
        let handler = try XCTUnwrap(action.value(forKey: "handler"))
        unsafeBitCast(handler as AnyObject, to: (@convention(block) (UIAlertAction) -> Void).self)(action)
        alert.dismiss(animated: false)
    }

    func testAPageCanAskForText() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        for (button, said) in [("OK", "said Grace"), ("Cancel", "said null")] {
            _ = try await b.webView?.evaluateJavaScript("setTimeout(() => { document.title = 'said ' + prompt('Your name?', 'Ada') }, 0); 0")
            await wait("the prompt") { (b.presentedViewController as? UIAlertController)?.message == "Your name?" }
            let alert = try XCTUnwrap(b.presentedViewController as? UIAlertController)
            let field = try XCTUnwrap(alert.textFields?.first)
            XCTAssertEqual(field.text, "Ada")
            field.text = "Grace"
            try tap(button, of: alert)
            await wait("the answer to \(button)") { b.webView?.title == said }
            await wait("its alert to go") { b.presentedViewController == nil }
        }
        b.close()
    }

    /// The file stays while its sheet is up, and goes with it when the browser is closed by code,
    /// whether or not the sheet says that it is done.
    func testClosingTheBrowserUnderAShareSheetLeavesNoFile() async throws {
        for silent in [false, true] {
            let b = try await open()
            try arrive(in: b)
            await wait("the share sheet") { b.presentedViewController is UIActivityViewController }
            let file = try XCTUnwrap(b.arrived.first)
            if silent, let sheet = b.presentedViewController as? UIActivityViewController {
                // Holds what its handler holds, and never calls it.
                let handler = sheet.completionWithItemsHandler
                sheet.completionWithItemsHandler = { _, _, _, _ in _ = handler }
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            b.close()
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the sheet is still going")
            await wait("the file to go, silent \(silent)") { !FileManager.default.fileExists(atPath: file.path) }
            await wait("the browser to go") { self.window.rootViewController?.presentedViewController == nil }
        }
    }

    func testAQuestionIsAnsweredOnce() {
        var said: [String] = []
        let q = PageQuestion(UIAlertController()) { said.append("cancelled") }
        q.answered { said.append("yes") }
        q.answered { said.append("again") }
        q.cancel()
        XCTAssertEqual(said, ["yes"])
        let gone = PageQuestion(UIAlertController()) { said.append("cancelled") }
        gone.cancel()
        gone.cancel()
        gone.answered { said.append("late") }
        XCTAssertEqual(said, ["yes", "cancelled"])
    }

    /// On the browser itself: the app's own notices are under it.
    func testADownloadThatFailsSaysSoOverThePage() async throws {
        let b = try await open()
        await wait("the page") { b.shownTitle == "Fixture page" }
        let download = NSObject()
        let file = try begin(download, in: b)
        XCTAssertEqual(Array(b.downloads.values), [file])
        XCTAssertEqual(b.said, [])
        b.failed(ObjectIdentifier(download))
        XCTAssertEqual(b.said, [Messages.downloadFailed])
        XCTAssertEqual(b.arrived, [])
        XCTAssertTrue(b.downloads.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "what came of it goes")
        XCTAssertNil(b.shownError)
        XCTAssertNil(b.presentedViewController)
        b.close()
    }
}
