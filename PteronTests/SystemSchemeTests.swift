import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// The system's Light or Dark Mode reaches the app at once, while the window keeps the theme's.
@MainActor
@Suite(.serialized)
struct SystemSchemeTests {
    @Test func takesTheModeOnlyFromASceneOnItsWayToTheScreen() {
        #expect(SystemSchemeReader.scheme(.dark, in: .foregroundActive) == .dark)
        #expect(SystemSchemeReader.scheme(.light, in: .foregroundActive) == .light)
        #expect(SystemSchemeReader.scheme(.dark, in: .foregroundInactive) == .dark)
        // The app switcher's pictures are taken in both modes, in the background.
        #expect(SystemSchemeReader.scheme(.light, in: .background) == nil)
        #expect(SystemSchemeReader.scheme(.dark, in: .unattached) == nil)
        #expect(SystemSchemeReader.scheme(.unspecified, in: .foregroundActive) == nil)
    }

    /// The root as `RootView` builds it: the reader, and a sheet that asks for its own mode.
    private struct Root: View {
        let isDark: Bool
        let seen: (ColorScheme) -> Void
        @State private var sheet = true

        var body: some View {
            Color.clear
                .background(SystemSchemeReader(isDark: isDark, onSystem: seen))
                .sheet(isPresented: $sheet) { Text("Sheet").preferredColorScheme(isDark ? .dark : .light) }
        }
    }

    /// The scene's own trait stands in for the system's mode, which a test can't change.
    @Test func hearsEveryChangeUnderAWindowThatKeepsTheThemesMode() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        defer { scene.traitOverrides.remove(UITraitUserInterfaceStyle.self) }
        scene.traitOverrides.userInterfaceStyle = .dark
        var seen: [ColorScheme] = []
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Root(isDark: false) { seen.append($0) })
        window.makeKeyAndVisible()
        defer {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
        }
        #expect(await Hosted.settle { seen.last == .dark && window.rootViewController?.presentedViewController != nil })
        for (style, scheme) in [(UIUserInterfaceStyle.light, ColorScheme.light), (.dark, .dark), (.light, .light)] {
            scene.traitOverrides.userInterfaceStyle = style
            #expect(await Hosted.settle { seen.last == scheme })
            #expect(window.traitCollection.userInterfaceStyle == .light)
        }
    }

    @Test func theWindowTakesTheThemesModeWhenTheThemeChanges() async throws {
        let window = Hosted.window(SystemSchemeReader(isDark: true) { _ in })
        defer { window.isHidden = true }
        #expect(await Hosted.settle { window.overrideUserInterfaceStyle == .dark })
        let host = try #require(window.rootViewController as? UIHostingController<SystemSchemeReader>)
        host.rootView = SystemSchemeReader(isDark: false) { _ in }
        #expect(await Hosted.settle { window.overrideUserInterfaceStyle == .light })
    }
}
