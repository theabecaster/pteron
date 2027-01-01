import SwiftUI
import UIKit

/// The app's windows, and which one is in use. There is always at least one: the first is made with
/// the model, before any scene, since a launch in the background needs one too.
///
/// With one window nothing here changes and nothing is watched: every rule is about another window
/// of the app (docs/architecture.md, Windows).
@MainActor
@Observable
final class AppWindows {
    private(set) var all: [WindowModel] = []
    /// The one in use while there are several.
    private var inUse: WindowModel?
    /// Where the app-wide watchers run while there are several (`AppWatchers`).
    private var watching: WindowModel?
    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private var counter = 0
    /// Never removed: the list lives as long as the app, and they hold it weakly.
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Whether the device can show several windows at all. Tests say so themselves.
    @ObservationIgnored var allowed: @MainActor () -> Bool = { UIApplication.shared.supportsMultipleScenes }

    /// What the window asked for shows (`open`), until its root is there. The request carries its
    /// number, so no other window that comes meanwhile takes it (`requested`).
    struct Ticket {
        var id: Int
        /// The scene the system makes for it.
        var scene: String?
        /// The tab that moves there; nil for New Window.
        var tab: Selection?
        weak var from: WindowModel?
    }
    @ObservationIgnored private(set) var ticket: Ticket?
    /// How long a window asked for has to come.
    @ObservationIgnored var ticketLife: Duration = .seconds(5)
    /// The window that was asked for and has just come (`FrontWindow`).
    @ObservationIgnored private weak var justAsked: WindowModel?
    /// Asks the system for a window beside `scene`, for the ticket of that number. Tests put their own here.
    @ObservationIgnored var activate: @MainActor (UIWindowScene?, Int, @escaping @MainActor () -> Void) -> Void = { scene, ticket, failed in
        let options = UIWindowScene.ActivationRequestOptions()
        options.requestingScene = scene
        let request = UISceneSessionActivationRequest(role: .windowApplication, userActivity: WindowRequest.activity(ticket), options: options)
        UIApplication.shared.activateSceneSession(for: request) { _ in
            Task { @MainActor in failed() }
        }
    }

    /// The window in use: its tab, its palette and its sheets are what keys and links act on.
    var front: WindowModel { inUse ?? all[0] }
    var watcher: WindowModel { watching ?? all[0] }
    var several: Bool { all.count > 1 }

    /// Called once, by the model.
    func begin(_ app: AppModel) {
        self.app = app
        let first = WindowModel(app: app)
        first.joined = true
        all = [first]
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor (AppWindows, String) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let scene = n.object as? UIWindowScene else { return }
                MainActor.assumeIsolated {
                    guard let self else { return }
                    body(self, scene.session.persistentIdentifier)
                }
            })
        }
        observe(UIScene.didEnterBackgroundNotification) { list, id in list.window(scene: id).map { list.set($0, onScreen: false) } }
        observe(UIScene.willEnterForegroundNotification) { list, id in list.window(scene: id).map { list.set($0, onScreen: true) } }
        observe(UIScene.didDisconnectNotification) { list, id in list.window(scene: id).map { list.sceneGone($0) } }
    }

    func window(scene id: String?) -> WindowModel? {
        guard let id else { return nil }
        return all.first { $0.sceneID == id }
    }

    // MARK: Coming and going

    /// Asks for another window. The tab stays where it is until that window is there: when the system
    /// refuses, or none comes, nothing has changed.
    func open(moving tab: Selection?, from w: WindowModel) {
        guard ticket == nil else { return }
        counter += 1
        let id = counter
        ticket = Ticket(id: id, tab: tab, from: w)
        activate(w.uiWindow?.windowScene, id) { [weak self] in
            guard let self, self.ticket?.id == id else { return }
            self.ticket = nil
            Notice.shared.show(Messages.noNewWindow)
        }
        Task { [weak self, ticketLife] in
            try? await Task.sleep(for: ticketLife)
            if let self, self.ticket?.id == id { self.ticket = nil }
        }
    }

    /// The system makes the scene `session` for the ticket of that number. It says so before the scene
    /// connects (`AppDelegate`).
    func requested(_ id: Int, by session: String) {
        if ticket?.id == id { ticket?.scene = session }
    }

    /// The window a new root shows: the one no root has, else a new one, which joins the others once
    /// its root is on screen (`found`).
    func take() -> WindowModel {
        if let free = all.first(where: { !$0.rooted }) ?? (allowed() ? nil : all[0]) {
            free.rooted = true
            return free
        }
        let made = WindowModel(app: all[0].app, later: true)
        made.rooted = true
        return made
    }

    /// The root of `w` is in `screen` now.
    func found(_ screen: UIWindow, for w: WindowModel) {
        if w.uiWindow !== screen {
            w.uiWindow = screen
            if several { w.watchUse() }
        }
        guard let scene = screen.windowScene, allowed() else { return }
        w.came(to: scene.session.persistentIdentifier)
        w.activeAppearance = screen.traitCollection.activeAppearance == .active
        // The first window of a launch, which picks its tab before its scene is known.
        if !w.later, w.selection == nil {
            w.ownTab = w.app.prefs.windowTabs[scene.session.persistentIdentifier]
            if let own = w.ownTab { w.app.launchLeads(to: own.serverID) }
        }
        w.watchAppearance { [weak self, weak w] in if let w { self?.appearance($0, of: w) } }
        // SwiftUI may be in the middle of an update, which must not start another one.
        DispatchQueue.main.async { [weak self, weak w, weak scene] in
            guard let self, let w, let scene, scene.activationState != .unattached else { return }
            let shows = scene.activationState != .background
            if w.joined { self.set(w, onScreen: shows) } else { self.join(w, onScreen: shows) }
        }
    }

    /// A new window is one of the app's from here on.
    func join(_ w: WindowModel, onScreen: Bool = true) {
        guard !w.joined, !w.closed, let app else { return }
        w.onScreen = onScreen
        all.append(w)
        for other in all { other.watchUse() }
        // One that was there first may have left the screen before anybody counted.
        for other in all where other !== w {
            if other.uiWindow?.windowScene?.activationState == .background { set(other, onScreen: false) }
        }
        counter += 1
        w.lastUse = counter
        let asked = ticket.flatMap { $0.scene != nil && $0.scene == w.sceneID ? $0 : nil }
        // The window the person asked for is the one in use from its first moment, before the system
        // draws it as the active one, or the next keys would go to the tab the old window moves on to.
        if asked != nil { justAsked = w }
        Notice.shared.place = { [weak self] in self?.several == true ? self?.front : nil }
        decide()
        Notice.shared.moved(from: nil, to: front)
        if asked != nil { ticket = nil }
        app.windowJoined(w, ticket: asked)
        w.joined = true
    }

    /// The system let go of a window's scene. The last window stays, for the next root.
    func sceneGone(_ w: WindowModel) {
        w.rooted = false
        guard several else { return w.leftScene() }
        w.closed = true
        w.panes?.closed = true
        all.removeAll { $0 === w }
        w.joined = false
        w.stopWatchingUse()
        w.stopWatchingAppearance()
        if !several { all[0].stopWatchingUse() }
        if watching === w { watching = nil }
        if inUse === w { inUse = nil }
        decide(before: w)
        Notice.shared.moved(from: w, to: front, closed: true, last: !several)
        app?.windowClosed(w)
    }

    // MARK: In use

    /// A touch, a key or a pick of the person's in `w`.
    func used(_ w: WindowModel) {
        guard several, w.lastUse != counter || w !== front else { return }
        if w !== justAsked { justAsked = nil }
        counter += 1
        w.lastUse = counter
        decide()
    }

    /// Before a menu key runs: the window that has the keyboard is the one in use, however it got it.
    func followKeyboard() {
        guard several, let holder = UIResponder.rexCurrentFirstResponder() as? UIView,
              let w = window(scene: holder.window?.windowScene?.session.persistentIdentifier) else { return }
        used(w)
    }

    /// The system draws `w` as the active window, or no longer.
    func appearance(_ active: Bool, of w: WindowModel) {
        guard w.activeAppearance != active else { return }
        // The window that was asked for is still on its way to that; another one being drawn so anew
        // is where the person went.
        if active, w !== justAsked { justAsked = nil }
        w.activeAppearance = active
        decide()
    }

    /// A scene came to the screen or left it. With one window the app itself says so, as ever.
    func set(_ w: WindowModel, onScreen: Bool) {
        guard w.onScreen != onScreen, several || onScreen else { return }
        if onScreen {
            // A window that comes back takes no tab from one that is being read.
            if let tab = w.tab, let reader = holder(of: tab), reader !== w, reader.onScreen { took(reader) }
            w.onScreen = true
            w.panes?.setAway(false)
        } else {
            w.onScreen = false
            w.panes?.setAway(true)
        }
        decide()
        if !w.onScreen { Notice.shared.moved(from: w, to: front) }
    }

    private func decide(before: WindowModel? = nil) {
        let was = before ?? front
        let id = FrontWindow.pick(all.map { .init(id: ObjectIdentifier($0), onScreen: $0.onScreen, active: $0.activeAppearance, lastUse: $0.lastUse) },
                                  now: ObjectIdentifier(was), asked: justAsked.map { ObjectIdentifier($0) })
        let now = all.first { ObjectIdentifier($0) == id } ?? all[0]
        if several { if inUse !== now { inUse = now } } else if inUse != nil { inUse = nil }
        if !several {
            if watching != nil { watching = nil }
        } else if !all.contains(where: { $0 === watcher }) || !watcher.onScreen && now.onScreen {
            watching = now
        } else if watching == nil {
            watching = all[0]
        }
        for w in all { w.panes?.setOtherInUse(w !== now) }
        if now !== was { app?.frontChanged() }
    }

    // MARK: Who shows a tab

    /// The person picked the tab of `w` there.
    func took(_ w: WindowModel) {
        guard several else { return }
        counter += 1
        w.took = counter
    }

    func holder(of tab: TabKey) -> WindowModel? {
        let id = TabHolder.holder(of: tab, in: all.map { .init(id: ObjectIdentifier($0), tab: $0.tab, onScreen: $0.onScreen, took: $0.took) })
        return all.first { ObjectIdentifier($0) == id }
    }

    /// Whether `w` shows the tab it has selected. Always with one window.
    func holds(_ w: WindowModel) -> Bool {
        guard several, let tab = w.tab, let holder = holder(of: tab) else { return true }
        return holder === w
    }

    /// The tabs the other windows on screen show, which `w` doesn't pick by itself.
    func elsewhere(from w: WindowModel) -> Set<TabKey> {
        guard several || !w.joined else { return [] }
        return Set(all.filter { $0 !== w && $0.onScreen }.compactMap(\.tab))
    }

    /// Where a tab asked for from outside the app opens: `place`, the window the system chose, when it
    /// is about to cover the others; else the window on screen that shows the tab already; else
    /// `place`, else the one in use. It makes no window and brings none to the front.
    func window(for tab: TabKey?, asked place: WindowModel? = nil) -> WindowModel {
        guard several else { return front }
        let place = place.flatMap { p in all.contains { $0 === p } ? p : nil }
        if let place, !place.onScreen || place.fillsScreen { return place }
        if let tab, let shows = holder(of: tab), shows.onScreen { return shows }
        return place ?? front
    }
}

/// A request for a new window, as the system carries it from `AppWindows.open` to the scene it makes.
enum WindowRequest {
    /// In Info.plist's `NSUserActivityTypes`.
    static let type = "dev.abrahamgonzalez.rexduo.window"
    private static let ticket = "ticket"

    static func activity(_ id: Int) -> NSUserActivity {
        let a = NSUserActivity(activityType: type)
        a.isEligibleForHandoff = false
        a.isEligibleForSearch = false
        a.userInfo = [ticket: id]
        return a
    }

    static func ticket(in activities: Set<NSUserActivity>) -> Int? {
        activities.first { $0.activityType == type }?.userInfo?[ticket] as? Int
    }
}

/// The watchers that look at the whole app: once, however many windows there are.
struct AppWatchers: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow

    var body: some View {
        if model.windowList.watcher === appWindow {
            #if DEBUG
            let _ = RenderCount.bump(.appWatchers)
            #endif
            ZStack {
                WaitingWatcher()
                GlanceWatcher()
                AwakeWatcher()
                ResultLooker()
                ParkWatcher()
            }
        }
    }
}
