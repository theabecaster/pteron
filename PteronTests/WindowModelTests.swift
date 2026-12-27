import GlanceModel
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// What one window holds, and its tie to the app.
@MainActor
struct WindowModelTests {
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

    /// With its palette, its answers and a sheet used, neither keeps the other.
    @Test func theAppAndItsWindowLetGoOfEachOther() async throws {
        weak var app: AppModel?
        weak var window: WindowModel?
        do {
            let made = self.app()
            made.front.palette.open(.anything, target: nil)
            made.front.palette.close()
            _ = made.front.answers
            made.front.openAction(ActionLink(server: UUID().uuidString, name: "deploy", title: "Deploy"))
            #expect(made.front.runAction != nil)
            made.front.runAction?.close()
            (app, window) = (made, made.front)
        }
        for _ in 0..<50 where app != nil || window != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(app == nil && window == nil)
    }

    /// A launch from a control: its link comes before any window is on screen, and the card waits
    /// for the root to show it.
    @Test func anActionsLinkBeforeTheWindowKeepsItsCard() {
        let app = app()
        #expect(app.front.uiWindow == nil)
        app.front.openAction(ActionLink(server: UUID().uuidString, name: "deploy", title: "Deploy"))
        #expect(app.front.runAction != nil && app.front.actionHeld == nil)
    }

    @Test func theRootTellsWhichWindowItIsIn() async {
        weak var found: UIWindow?
        let window = Hosted.window(Color.clear.background(WindowReader { found = $0 }))
        defer { window.isHidden = true }
        #expect(await Hosted.settle { found != nil })
        #expect(found === window)
    }
}
