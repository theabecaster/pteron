import SwiftUI
import UIKit

@main
struct PteronApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var prefs: Prefs
    @State private var model: AppModel
    /// Takes the system's crash and hang reports for as long as the app runs.
    private let diagnosticReports: DiagnosticReportsSubscriber?
    @Environment(\.scenePhase) private var phase

    /// Unit tests run inside this app. The test host must not connect: fit mode would claim and
    /// resize real panes on the owner's servers.
    static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        LinkMarks.mark("app")  // PERF
        #if DEBUG || BENCH
        PerfProbe.cleanUpIfAsked()
        PortsLoop.runIfAsked()
        #endif
        // Copies of files a crash or a kill left on their way to or from a pane.
        FileStaging.clearAll()
        let prefs = Prefs.shared
        _prefs = State(initialValue: prefs)
        // An offline replay or demo has no server either.
        let connect = !Self.isTestHost && !Self.runsOffline
        let log = connect ? ConnectionDiagnostics.launchLog() : nil
        // Crash and hang reports are taken from the first moment; the system hands over the
        // ones of earlier launches then.
        diagnosticReports = connect ? DiagnosticReportsSubscriber(reports: .standard) : nil
        diagnosticReports?.start()
        // A shared diagnostics file a kill left behind, off the launch path.
        Task.detached(priority: .utility) { ConnectionDiagnostics.clearShareFile() }
        let model = AppModel(prefs: prefs, connect: connect, log: log)
        _model = State(initialValue: model)
        // For an action on a notification in a launch that never shows a view.
        AppDelegate.launching(with: model)
        LinkMarks.mark("model")  // PERF
    }

    /// A launch argument asked for an offline screen instead of the app: `-replay <file>` (Debug
    /// and benchmark builds) or `-ghosttyDemo <path>` (Debug builds). Never in a shipped app.
    fileprivate static var runsOffline: Bool {
        #if DEBUG || BENCH
        if ReplayConfig.current != nil { return true }
        #endif
        #if DEBUG
        if GhosttyDemo.path != nil { return true }
        #endif
        return false
    }

    var body: some Scene {
        WindowGroup(
            makeContent: AppWindow(appDelegate: appDelegate, model: model, prefs: prefs).maker
        )
        .commands {
            if !Self.isTestHost { AppShortcutCommands(model: model) }
        }
        // `initial`: the phase the scene starts in counts too (old and new are then the same).
        .onChange(of: phase, initial: true) { old, p in
            guard !Self.isTestHost else { return }
            ConnectionDiagnostics.phaseChanged(p, log: model.connectionLog)
            for step in ScenePhases.steps(for: p, from: old, initial: old == p) {
                switch step {
                case .sceneVisible:
                    model.sceneVisible()
                case .foreground:
                    model.foregroundResumed()
                case .background:
                    model.enteredBackground()
                    model.push.enteredBackground()
                case .leftFront:
                    model.leftFront()
                }
            }
        }
    }
}

/// What a window shows. SwiftUI asks `WindowGroup` for it on its rendering thread at times, and a
/// closure written in `PteronApp.body` belongs to the main actor, so Swift stops the app there.
/// `maker` belongs to no actor and only hands over this value, made on the main thread; everything
/// that needs the main actor is in `body`, which SwiftUI runs there.
struct AppWindow: View {
    let appDelegate: AppDelegate
    let model: AppModel
    let prefs: Prefs

    /// For `WindowGroup`: safe on any thread. Its type doesn't take a closure of the main actor.
    nonisolated var maker: @Sendable () -> AppWindow { { self } }

    /// The offline screen a launch argument asked for, if any.
    @ViewBuilder private var offlineScreen: some View {
        #if DEBUG || BENCH
        if let replay = ReplayConfig.current {
            // Offline replay through a real TerminalHost: `-replay <file>`.
            ReplayScreen(config: replay).ignoresSafeArea()
        }
        #endif
        #if DEBUG
        if ReplayConfig.current == nil, let demo = GhosttyDemo.path {
            // Offline replay of a capture file (development): `-ghosttyDemo <path>`.
            GhosttyDemoScreen(path: demo).ignoresSafeArea()
        }
        #endif
    }

    var body: some View {
        if PteronApp.runsOffline {
            offlineScreen
        } else if PteronApp.isTestHost {
            // Show nothing, so no real pane is ever opened.
            Color.clear
        } else {
            WindowRoot(appDelegate: appDelegate, model: model, prefs: prefs)
        }
    }
}

/// One window of the app: the `WindowModel` it takes from the app's (`AppWindows`), and its root.
private struct WindowRoot: View {
    let appDelegate: AppDelegate
    let model: AppModel
    let prefs: Prefs
    @State private var place = Place()

    /// The window this root shows, taken with its first body and free again when the root is gone.
    @MainActor
    @Observable
    final class Place {
        private(set) var window: WindowModel?
        @ObservationIgnored private var first: WindowModel?

        func window(of model: AppModel) -> WindowModel {
            if let window { return window }
            if first == nil { first = model.windowList.take() }
            return first!
        }

        /// The root's scene is known. A scene the system built a new root for keeps its window.
        func found(_ screen: UIWindow, in model: AppModel) {
            let mine = window(of: model)
            guard !mine.joined, let old = model.windowList.window(scene: screen.windowScene?.session.persistentIdentifier) else {
                return model.windowList.found(screen, for: mine)
            }
            old.rooted = true
            first = old
            window = old
        }

        isolated deinit { first?.rooted = false }
    }

    var body: some View {
        let window = place.window(of: model)
        if window.joined {
            content(window)
                .id(ObjectIdentifier(window))
        } else {
            // A later window, for the moment until its scene is known.
            prefs.theme(for: .dark).bg.ignoresSafeArea()
                .background(WindowReader { place.found($0, in: model) })
        }
    }

    @ViewBuilder private func root(_ window: WindowModel) -> some View {
        if window.later {
            RootView(mode: prefs.sidebarMode)
        } else {
            RootView(launchHold: window.launchHold, mode: prefs.sidebarMode)
                .launchTransition(live: window.launchLive) { window.savedTabs.splashOpens() }
        }
    }

    private func content(_ window: WindowModel) -> some View {
            root(window)
                .agentToasts()
                .environment(model)
                .environment(window)
                .environment(prefs)
                // A view that appears is a scene on screen: the servers start here too, in
                // case no change of phase ever arrives (`sceneVisible` acts once). Not in a
                // launch the system made in the background, which builds the scene as well.
                .onAppear {
                    if ScenePhases.appearedCounts(inBackground: UIApplication.shared.applicationState == .background) {
                        model.sceneVisible()
                    }
                    appDelegate.attach(model)
                }
                // Links from the controls (`rexduo:`, navigation only). The test host and
                // the offline screens take none.
                // A link comes to a window there is, and never makes one.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onOpenURL { model.openLink($0, in: window) }
    }
}
