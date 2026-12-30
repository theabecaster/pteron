import GlanceModel
import RexKit
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// What one window holds, and its tie to the app.
@MainActor
@Suite(.serialized) struct WindowModelTests {
    private func app() -> AppModel {
        AppModel(prefs: Prefs(defaults: UserDefaults(suiteName: "PteronTests.\(UUID().uuidString)")!), connect: false)
    }

    /// The root and the tab both listen, and tabs overlap while one replaces another.
    @Test func aCommandIsTakenOnce() throws {
        let app = app()
        app.front.perform(.settings)
        let first = try #require(app.front.lastCommand)
        #expect(app.front.claim(first))
        #expect(!app.front.claim(first))
        app.front.perform(.settings)
        let second = try #require(app.front.lastCommand)
        #expect(second.id != first.id && app.front.claim(second), "the same command again is a new request")
    }

    private func root(_ app: AppModel) -> some View {
        RootView().environment(app).environment(app.front).environment(app.prefs)
    }

    /// As when the system lets a scene go: the window's root goes with it.
    private func remove(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
        window.windowScene = nil
    }

    /// With its palette, its answers, a sheet and a root used, neither keeps the other, and
    /// nothing keeps what the root had.
    @Test func theAppAndItsWindowLetGoOfEachOther() async throws {
        weak var app: AppModel?
        weak var window: WindowModel?
        weak var pool: TerminalHostPool?
        do {
            let made = self.app()
            made.front.palette.open(.anything, target: nil)
            made.front.palette.close()
            _ = made.front.answers
            made.front.openAction(ActionLink(server: UUID().uuidString, name: "deploy", title: "Deploy"))
            #expect(made.front.runAction != nil)
            made.front.runAction?.close()
            let screen = Hosted.window(root(made))
            #expect(await eventually { made.front.panes != nil && made.front.uiWindow === screen })
            #expect(made.front.palette.padHold.apply[.pad] != nil, "the root gave the palette its closures")
            (app, window, pool) = (made, made.front, made.pool)
            remove(screen)
        }
        await eventually { app == nil && window == nil && pool == nil }
        #expect(app == nil && window == nil && pool == nil)
    }

    /// A launch from a control: its link comes before any window is on screen, waits for the app's
    /// first screen, and its card comes up over that.
    @Test func anActionsLinkBeforeTheWindowShowsItsCardOnTheRoot() async {
        let app = app()
        app.openLink(ActionLink(server: UUID().uuidString, name: "deploy", title: "Deploy").url)
        #expect(app.front.runAction == nil && app.front.uiWindow == nil)
        let window = Hosted.window(root(app))
        defer { remove(window) }
        #expect(await eventually { app.front.uiWindow != nil })
        #expect(app.front.uiWindow === window, "the root tells which window it is in")
        #expect(window.rootViewController?.presentedViewController == nil)
        app.releaseLinks()
        #expect(app.front.runAction?.link.name == "deploy")
        #expect(await eventually { window.rootViewController?.presentedViewController?.viewIfLoaded?.window != nil })
        window.rootViewController?.dismiss(animated: false)
    }

    // MARK: A tab asked for while there is no root

    /// One computer with a session of two tabs, the first on screen. The tabs hold no panes.
    private func appWithTabs() -> (AppModel, ServerConnection) {
        let app = app()
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: app.prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(s)
        s.sessions = [SessionEntry(id: "work", label: "work")]
        s.views["work"] = CloseNextTests.view("work", ["w1", "w2"], blocks: ["w1": [], "w2": []])
        s.phase = .online
        s.synced = true
        s.agentsWereRead()
        app.front.select(s, session: "work", window: "w1")
        return (app, s)
    }

    /// Mounts a root, gives it time to do what it would, removes it, and waits until it is gone:
    /// one on its way out may still take a request, which would hide a new root that takes none.
    private func showRoot(_ app: AppModel, whileUp: () async -> Void = {}) async {
        let window = Hosted.window(root(app))
        #expect(await eventually { app.front.uiWindow === window })
        try? await Task.sleep(for: .milliseconds(300))
        await whileUp()
        remove(window)
        #expect(await eventually { app.front.panes == nil }, "the root is gone")
    }

    /// The app's first root finds it, too.
    @Test func aTabAskedForBeforeTheFirstRootShows() async {
        let (app, s) = appWithTabs()
        #expect(app.front.openPane(s, session: "work", window: "w2", block: nil))
        await showRoot(app) { #expect(app.front.selection?.windowID == "w2") }
    }

    /// A notification is tapped while the system builds the scene anew.
    @Test func aTabAskedForWithNoRootShowsWhenOneComesAndOnlyOnce() async {
        let (app, s) = appWithTabs()
        await showRoot(app)
        app.front.showSettings = true
        #expect(app.front.openPane(s, session: "work", window: "w2", block: nil))
        #expect(app.front.selection?.windowID == "w1", "nothing shows it yet")
        await showRoot(app) {
            #expect(app.front.selection?.windowID == "w2")
            #expect(!app.front.showSettings, "no sheet comes back over the tab")
        }
        // Not a pick of the person's, which would end the request by itself.
        app.front.select(s, session: "work", window: "w1", byUser: false)
        await showRoot(app) {
            #expect(app.front.selection?.windowID == "w1", "a request that was shown is not shown again")
        }
    }

    /// The tab that holds the pane now, in whichever session: not the one named with it, which may still be there.
    @Test func aPaneThatMovedOpensWhereItIsNow() {
        let (app, s) = appWithTabs()
        s.views["work"] = CloseNextTests.view("work", ["w1", "w2"], blocks: ["w1": ["b1"], "w2": ["b2", "b3"]])
        s.views["play"] = CloseNextTests.view("play", ["p1"], blocks: ["p1": ["b4"]])
        for (block, session, tab) in [("b3", "work", "w2"), ("b4", "play", "p1"), ("b1", "work", "w1"), ("gone", "work", "w1")] {
            #expect(app.front.openPane(s, session: "work", window: "w1", block: block))
            #expect(app.front.openRequest?.selection == .init(serverID: s.id, sessionID: session, windowID: tab), "\(block)")
        }
    }

    @Test func aTabPickedAfterTheRequestStays() async {
        let (app, s) = appWithTabs()
        #expect(app.front.openPane(s, session: "work", window: "w2", block: nil))
        app.front.select(s, session: "work", window: "w1")
        await showRoot(app) { #expect(app.front.selection?.windowID == "w1") }
        // The next one counts again.
        #expect(app.front.openPane(s, session: "work", window: "w2", block: nil))
        await showRoot(app) { #expect(app.front.selection?.windowID == "w2") }
    }

    /// The root puts away every sheet when it shows the tab a notification asked for. The sheet of the
    /// notification's own request comes after that, and stays.
    /// Slow sheets are still on their way up when the next request comes.
    @Test(arguments: [1, 0.25]) func aNotificationsRequestStaysOverItsTab(speed: Double) async throws {
        let (app, s) = appWithTabs()
        s.views["work"] = CloseNextTests.view("work", ["w1", "w2"], blocks: ["w1": [], "w2": ["b2"]])
        let window = Hosted.window(root(app))
        defer { remove(window) }
        window.layer.speed = Float(speed)
        #expect(await eventually { app.front.uiWindow === window })
        var route = try #require(PushRoute(userInfo: ["server": s.config.url, "session_id": "work", "window_id": "w2", "block_id": "b2",
                                                      "ask": AgentChoiceTests.id]))
        func sheet() -> UIViewController? { window.rootViewController?.presentedViewController }
        for (over, ask) in [("nothing", AgentChoiceTests.id), ("the same request", AgentChoiceTests.id), ("another request", "ffffffffffffffff"), ("Settings", "eeeeeeeeeeeeeeee")] {
            if over == "Settings" {
                app.front.choices.locked()
                #expect(await eventually { sheet() == nil })
                app.front.showSettings = true
                #expect(await eventually { sheet()?.viewIfLoaded?.window != nil })
                try? await Task.sleep(for: .milliseconds(800))
            }
            app.front.select(s, session: "work", window: "w1", byUser: false)
            route.ask = ask
            // The one that is up goes first, and on a slow machine it takes its time.
            let before = sheet()
            #expect(await app.open(route, timeout: 1))
            #expect(await eventually {
                app.front.choices.shown?.query == .ask(ask) && sheet() is ChoiceSheetController && sheet() !== before
            }, "over \(over)")
            // Longer than any sheet takes to go.
            try? await Task.sleep(for: .milliseconds(1200))
            #expect(sheet() is ChoiceSheetController && sheet()?.isBeingDismissed == false, "over \(over)")
            #expect(app.front.choices.shown?.query == .ask(ask) && app.front.selection?.windowID == "w2" && !app.front.showSettings, "over \(over)")
        }
        app.front.choices.locked()
        #expect(await eventually { sheet() == nil })

        // Its pane has moved to a tab of another session since. The tab that the notification names is still there.
        s.sessions.append(SessionEntry(id: "play", label: "play"))
        s.views["work"] = CloseNextTests.view("work", ["w1", "w2"], blocks: ["w1": [], "w2": ["b1"]])
        s.views["play"] = CloseNextTests.view("play", ["p1"], blocks: ["p1": ["b2"]])
        route.ask = "dddddddddddddddd"
        #expect(await app.open(route, timeout: 1))
        #expect(await eventually { app.front.choices.shown?.query == .ask("dddddddddddddddd") && sheet() is ChoiceSheetController })
        let tab = try #require(s.views["play"]?.window("p1"))
        #expect(app.front.selection?.windowID == "p1" && app.front.choices.shown?.tab == WindowTitle.of(tab, server: s))
        app.front.choices.locked()
        #expect(await eventually { sheet() == nil })
    }

    /// The sheet of a notification's request waits for its tab, or for another sheet to go. Meanwhile the
    /// person can go elsewhere: then it doesn't come, there or later.
    @Test func aNotificationsRequestDoesNotFollowThePersonElsewhere() async throws {
        let (app, s) = appWithTabs()
        s.views["work"] = CloseNextTests.view("work", ["w1", "w2"], blocks: ["w1": [], "w2": ["b2"]])
        let window = Hosted.window(Color.clear)
        defer { remove(window) }
        app.front.uiWindow = window
        let route = try #require(PushRoute(userInfo: ["server": s.config.url, "session_id": "work", "window_id": "w2", "block_id": "b2",
                                                      "ask": AgentChoiceTests.id]))
        /// As a root does.
        func shows() {
            if let r = app.front.takeOpenRequest() { app.front.selection = r.selection }
        }
        let elsewhere: [(String, () -> Void)] = [
            ("another tab, before it showed", { app.front.select(s, session: "work", window: "w1") }),
            ("another tab, after it showed", { shows(); app.front.select(s, session: "work", window: "w1") }),
            ("another notification", { app.front.openPane(s, session: "work", window: "w1", block: nil); shows() }),
        ]
        for (name, go) in elsewhere {
            #expect(await app.open(route, timeout: 1))
            go()
            try? await Task.sleep(for: .milliseconds(300))
            #expect(app.front.choices.shown == nil, "\(name)")
            // Nor when the person comes to its tab later.
            app.front.select(s, session: "work", window: "w2")
            try? await Task.sleep(for: .milliseconds(100))
            #expect(app.front.choices.shown == nil, "\(name)")
        }

        // Another request's sheet goes first, and the person moves on while it does.
        #expect(await app.open(route, timeout: 1))
        shows()
        let first = try await Hosted.eventually { app.front.choices.shown }
        try? await Task.sleep(for: .milliseconds(800))
        var other = route
        other.ask = "ffffffffffffffff"
        #expect(await app.open(other, timeout: 1))
        shows()
        #expect(await eventually { window.rootViewController?.presentedViewController?.isBeingDismissed == true })
        app.front.select(s, session: "work", window: "w1")
        #expect(await eventually { window.rootViewController?.presentedViewController == nil })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(first.phase == .closed && window.rootViewController?.presentedViewController == nil)
        #expect(app.front.choices.shown?.query != .ask("ffffffffffffffff"))
    }

    // MARK: Sign-in

    /// The scene is built anew while the phone's listener starts: the page comes up in the window
    /// that is there by then.
    @Test func aSignInComesUpInTheWindowThatIsThereWhenItShows() async throws {
        let (app, s) = appWithTabs()
        let old = Hosted.window(Color.clear), new = Hosted.window(Color.clear)
        defer {
            remove(old)
            remove(new)
        }
        // Any free port: the listener must get this one.
        let probe = PageServer()
        let port = try await probe.start()
        try await probe.stop()
        let link = try OpenLink(args: ["url": "https://login.example.com/?redirect_uri=http://localhost:\(port)/cb"])
        let place = LinkCenter.Place(serverID: s.id, sessionID: "work", blockID: "b1")
        let way = try LinkCenter.way(link, place).get()
        guard case .signIn = way else { Issue.record("not a sign-in: \(way)"); return }
        app.front.uiWindow = old
        app.links.open(LinkCenter.Item(id: 1, place: place, link: link), way)
        app.front.uiWindow = new
        #expect(await eventually { (old.rootViewController?.presentedViewController ?? new.rootViewController?.presentedViewController) != nil })
        #expect(new.rootViewController?.presentedViewController is SignInBrowser)
        #expect(old.rootViewController?.presentedViewController == nil)
        for w in [old, new] { w.rootViewController?.dismiss(animated: false) }
        #expect(await eventually { app.forward.forward == nil }, "the listener goes with the page")
    }
}
