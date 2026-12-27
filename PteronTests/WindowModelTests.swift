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
            #expect(await Hosted.settle { made.front.palette.pool != nil && made.front.uiWindow === screen })
            #expect(made.front.palette.padHold.apply[.pad] != nil, "the root gave the palette its closures")
            (app, window, pool) = (made, made.front, made.front.palette.pool)
            remove(screen)
        }
        for _ in 0..<250 where app != nil || window != nil || pool != nil { try await Task.sleep(for: .milliseconds(20)) }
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
        #expect(await Hosted.settle { app.front.uiWindow != nil })
        #expect(app.front.uiWindow === window, "the root tells which window it is in")
        #expect(window.rootViewController?.presentedViewController == nil)
        app.releaseLinks()
        #expect(app.front.runAction?.link.name == "deploy")
        #expect(await Hosted.settle { window.rootViewController?.presentedViewController?.viewIfLoaded?.window != nil })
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
        #expect(await Hosted.settle { app.front.uiWindow === window })
        try? await Task.sleep(for: .milliseconds(300))
        await whileUp()
        remove(window)
        #expect(await Hosted.settle { app.front.palette.pool == nil }, "the root is gone")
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

    @Test func aTabPickedAfterTheRequestStays() async {
        let (app, s) = appWithTabs()
        #expect(app.front.openPane(s, session: "work", window: "w2", block: nil))
        app.front.select(s, session: "work", window: "w1")
        await showRoot(app) { #expect(app.front.selection?.windowID == "w1") }
        // The next one counts again.
        #expect(app.front.openPane(s, session: "work", window: "w2", block: nil))
        await showRoot(app) { #expect(app.front.selection?.windowID == "w2") }
    }
}
