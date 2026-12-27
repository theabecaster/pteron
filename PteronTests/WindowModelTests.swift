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
}
