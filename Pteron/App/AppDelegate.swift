import GlanceModel
import UIKit
import UserNotifications

/// APNs token callbacks, push taps and the actions of an agent's push. SwiftUI creates it
/// before the app's first view, so it sets the notification delegate early enough to receive
/// the tap that cold-launched the app; that tap waits here until the app hands over its model,
/// and an action waits for it in `NotificationActions`, for a limited time.
@MainActor
final class AppDelegate: UIResponder, UIApplicationDelegate {
    /// The helper's push categories without actions (docs/notifications.md): a tap opens the
    /// pane. A question from a Beacon that names no wait is one of them.
    static let categories = [PushAction.plain, PushAction.finishedPlain, PushAction.notice, PushAction.replyKept, PushAction.pick, PushAction.question,
                             RootRoute.category]

    /// Every category the app registers: the ones above, a finish that names its report, with Reply,
    /// a question that names its wait, with Enter and Interrupt in the watch's words, and a request that
    /// the notification shows whole, with Deny and Allow Once. All of these ask
    /// for the unlocked phone, since they type into a terminal. iOS shows them when the
    /// notification is expanded.
    ///
    /// Show comes before them and opens the app, as a tap does: a Double Tap at the wrist runs the
    /// first action that isn't marked as destructive, and that must never send anything.
    ///
    /// `allows`: false leaves Allow Once out, where a request's notification may not be whole
    /// (`NotificationRoom`). A tap on it is checked again.
    static func notificationCategories(allows: Bool = true) -> Set<UNNotificationCategory> {
        let show = UNNotificationAction(identifier: PushAction.show, title: "Show", options: [.foreground])
        let actions = WatchAction.Kind.allCases.map { kind in
            UNNotificationAction(identifier: PushAction.identifier(kind), title: WatchText.title(kind),
                                 options: kind == .interrupt ? [.authenticationRequired, .destructive] : [.authenticationRequired])
        }
        var all = Set(categories.map { UNNotificationCategory(identifier: $0, actions: [], intentIdentifiers: [], options: []) })
        all.insert(UNNotificationCategory(identifier: PushAction.category, actions: [show] + actions, intentIdentifiers: [], options: []))
        let reply = UNTextInputNotificationAction(identifier: PushAction.reply, title: "Reply", options: [.authenticationRequired],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        all.insert(UNNotificationCategory(identifier: PushAction.finished, actions: [show, reply], intentIdentifiers: [], options: []))
        let choices = ([(PushAction.deny, "Deny")] + (allows ? [(PushAction.allowOnce, "Allow Once")] : [])).map {
            UNNotificationAction(identifier: $0.0, title: $0.1, options: [.authenticationRequired])
        }
        all.insert(UNNotificationCategory(identifier: PushAction.choice, actions: [show] + choices, intentIdentifiers: [], options: []))
        return all
    }

    private weak var model: AppModel?
    private var notifications: NotificationDelegate?
    private var pendingRoute: (route: PushRoute, scene: String?)?
    private var pendingRoot: (route: RootRoute, scene: String?)?
    private let actions = NotificationActions()
    /// Whether the registered category has Allow Once. Nil: none is registered yet.
    private var offersAllow: Bool?
    /// Keeps a launch in the background running until it is known whether there is a watch: Allow Once
    /// is registered only then, and stays away until the next launch if iOS suspends the app before.
    private(set) var watchTask: BackgroundTask?
    /// Hands the categories to the system. Tests have their own.
    var register: @MainActor (Set<UNNotificationCategory>) -> Void = { UNUserNotificationCenter.current().setNotificationCategories($0) }

    /// The model `PteronApp.init` made, handed over through this one slot. It exists because
    /// SwiftUI builds the `App` value before this delegate exists, so `init` has no delegate
    /// to give the model to, and it is left here for `didFinishLaunching` to take. It is how a
    /// launch with no scene (the system started the app in the background for an action,
    /// after the app was swiped away) still has a model to answer with: no view ever appears
    /// to hand one over. The slot is weak, so it keeps no model alive (the app's `@State`
    /// owns it), and it is set once, by `launching(with:)` in the app's `init`. Nothing else
    /// reads or writes it: it is a hand-over, not a way to reach the model.
    private static weak var launchModel: AppModel?

    /// Called once, by the app's `init`.
    static func launching(with model: AppModel) {
        launchModel = model
    }

    /// Whether an action on a notification has a model to answer with.
    var answersActions: Bool { actions.isAttached }

    /// Gives the model of this launch to the actions. It starts nothing: no server, no push
    /// registration. Those wait for the app to be on screen (`attach`).
    func takeLaunchModel() {
        if let model = Self.launchModel { attachActions(model) }
    }

    private func attachActions(_ model: AppModel) {
        actions.attach(NotificationActions.Model(
            servers: { [weak model] in
                (model?.servers ?? []).map { PushAction.Server(id: $0.id.uuidString, url: $0.config.url, hostName: $0.hostName) }
            },
            handle: { [weak model] action, mayWrite in
                // No model any more: nothing was typed.
                guard let model else { return .fresh(.unreachable) }
                return await model.actions.take(action, mayWrite: mayWrite)
            },
            reply: { [weak model] text, tap, target, progress, mayWrite in
                guard let model else { return .lost }
                return await model.replies.send(text, tap: tap, to: target, progress: progress, mayWrite: mayWrite)
            },
            choose: { [weak model] ask, role, shown, mayLeave in
                guard let model else { return .unreached }
                return await model.answerChoice(ask, role, shown: shown, mayLeave: mayLeave)
            },
            showsWhole: { [weak model] in NotificationRoom.now(hasWatch: model?.bridge.isWatchPaired).showsWhole }))
        model.bridge.watchChanged = { [weak self] in self?.registerCategories() }
        if model.bridge.isWatchPaired == nil, watchTask == nil { watchTask = BackgroundTask(name: "watch_known") {} }
        registerCategories()
    }

    /// Again when the text size or the watch changes: what is registered then holds for the
    /// notifications that are there too.
    @objc private func registerCategories() {
        let hasWatch = (model ?? Self.launchModel)?.bridge.isWatchPaired
        let allows = NotificationRoom.now(hasWatch: hasWatch).showsWhole == true
        if allows != offersAllow {
            offersAllow = allows
            register(Self.notificationCategories(allows: allows))
        }
        actions.roomChanged()
        guard hasWatch != nil else { return }
        watchTask?.end()
        watchTask = nil
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let n = NotificationDelegate(onOpen: { [weak self] route, scene in
            Task { @MainActor in self?.open(route, scene: scene?.session.persistentIdentifier) }
        }, onRoot: { [weak self] route, scene in
            Task { @MainActor in self?.open(route, scene: scene?.session.persistentIdentifier) }
        }, onAction: { [weak self] response, done in
            Task { @MainActor in
                guard let self else { return done() }
                await self.actions.handle(response) { done() }
            }
        }, shows: { [weak self] test, local in self?.shows(test: test, local: local) ?? [] })
        notifications = n
        let center = UNUserNotificationCenter.current()
        center.delegate = n
        registerCategories()
        NotificationCenter.default.addObserver(self, selector: #selector(registerCategories), name: UIContentSizeCategory.didChangeNotification, object: nil)
        takeLaunchModel()
        return true
    }

    /// Before a scene connects: says which one is the window the person asked for (`AppWindows.open`).
    /// The configuration is the system's own, which SwiftUI completes.
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let ticket = WindowRequest.ticket(in: options.userActivities) {
            (model ?? Self.launchModel)?.windowList.requested(ticket, by: connectingSceneSession.persistentIdentifier)
        }
        return UISceneConfiguration(name: connectingSceneSession.configuration.name, sessionRole: connectingSceneSession.role)
    }

    /// What the app shows of a notification that arrives while it is in front.
    func shows(test: Bool, local: Bool) -> UNNotificationPresentationOptions {
        PushPresentation.options(test: test, local: local, settingUp: model?.root.isSettingUp == true)
    }

    /// Puts ⌘, in the place of the system's Settings item (`AppShortcuts.settingsItem`). The rest of
    /// the menu is SwiftUI's (`AppShortcutCommands`).
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system === UIMenuSystem.main, let model = model ?? Self.launchModel else { return }
        let item = AppShortcuts.settingsItem(AppShortcutCommands.list(model), action: #selector(runSettingsItem))
        if builder.menu(for: .preferences) != nil {
            builder.replaceChildren(ofMenu: .preferences) { _ in [item] }
        } else {
            builder.insertChild(UIMenu(identifier: .preferences, options: .displayInline, children: [item]), atEndOfMenu: .application)
        }
    }

    /// Reads the keymap again: the menu may be older than it.
    @objc private func runSettingsItem() {
        guard let model = model ?? Self.launchModel else { return }
        let bound = AppShortcutCommands.list(model).first(where: AppShortcuts.isSettingsKey)
        AppShortcutCommands.run(bound?.command ?? .settings, model)
    }

    /// The app is on screen: start push registration, open a pane a push asked for, and let a
    /// link that arrived first run.
    func attach(_ model: AppModel) {
        guard self.model !== model else { return }
        self.model = model
        attachActions(model)
        #if DEBUG
        // `-sample` (screenshots): push is never started.
        if AppModel.debugSample == nil { model.push.start() }
        #else
        model.push.start()
        #endif
        if let r = pendingRoute {
            pendingRoute = nil
            open(r.route, scene: r.scene)
        }
        if let r = pendingRoot {
            pendingRoot = nil
            open(r.route, scene: r.scene)
        }
        model.releaseLinks()
    }

    /// `scene`: the one the system brought to the front for the tap.
    private func open(_ route: PushRoute, scene: String?) {
        guard let model else { pendingRoute = (route, scene); return }
        Task { await model.open(route, scene: scene) }
    }

    private func open(_ route: RootRoute, scene: String?) {
        guard let model else { return pendingRoot = (route, scene) }
        Task { await model.open(route, scene: scene) }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        model?.push.tokenReceived(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        model?.push.tokenFailed(error)
    }
}

/// What the app shows of a notification that arrives while it is in front.
enum PushPresentation {
    /// Nothing: agents that need the person get a toast instead. Two exceptions. The one
    /// "Send Test Notification" asks for is there to be seen. And a notification the app made
    /// itself, which is only ever the one that takes the place of a question whose action
    /// typed nothing, or tells of a reply that wasn't sent (`NotificationActions`), goes into the
    /// list without a banner or a sound, or it would be lost.
    ///
    /// While a computer is being paired for root commands no push shows, not even the test: a Beacon can put
    /// digits of its own into one, and the person is about to type digits.
    static func options(test: Bool, local: Bool, settingUp: Bool = false) -> UNNotificationPresentationOptions {
        if test, !settingUp { return [.banner, .list, .sound] }
        return local ? [.list] : []
    }
}

/// iOS's word that a response was handled. iOS lets it be called from any thread, and each
/// one is called exactly once, by the one task it is handed to.
struct ResponseHandled: @unchecked Sendable {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    func callAsFunction() {
        handler()
    }
}

/// While the app is in front it shows no system notifications (`PushPresentation`); a tapped
/// push opens its pane, and a tapped action is handed on with iOS's completion handler, which
/// is called once the action has ended. It holds only Sendable closures, so iOS may call it on
/// any queue.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    private let onOpen: @Sendable (PushRoute, UIScene?) -> Void
    private let onRoot: @Sendable (RootRoute, UIScene?) -> Void
    private let onAction: @Sendable (PushActionResponse, ResponseHandled) -> Void
    private let shows: @MainActor @Sendable (_ test: Bool, _ local: Bool) -> UNNotificationPresentationOptions

    init(onOpen: @escaping @Sendable (PushRoute, UIScene?) -> Void,
         onRoot: @escaping @Sendable (RootRoute, UIScene?) -> Void,
         onAction: @escaping @Sendable (PushActionResponse, ResponseHandled) -> Void,
         shows: @escaping @MainActor @Sendable (_ test: Bool, _ local: Bool) -> UNNotificationPresentationOptions) {
        self.onOpen = onOpen
        self.onRoot = onRoot
        self.onAction = onAction
        self.shows = shows
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let test = PushTest.isTest(threadID: notification.request.content.threadIdentifier)
        let local = !(notification.request.trigger is UNPushNotificationTrigger)
        if let route = RootRoute(notification.request.content, isTapped: false) { onRoot(route, nil) }
        // iOS lets it be called later and from any thread, and it is called once.
        nonisolated(unsafe) let show = completionHandler
        Task { @MainActor [shows] in show(shows(test, local)) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if PushAction.kind(response.actionIdentifier) != nil || response.actionIdentifier == PushAction.reply
            || PushAction.role(response.actionIdentifier) != nil {
            // Handled only once the action has ended: until then iOS keeps the app running.
            onAction(PushActionResponse(response), ResponseHandled(completionHandler))
            return
        }
        if PushAction.opens(response.actionIdentifier),
           let route = RootRoute(response.notification.request.content, isTapped: true) {
            onRoot(route, response.targetScene)
        } else if PushAction.opens(response.actionIdentifier),
           var route = PushRoute(userInfo: response.notification.request.content.userInfo) {
            route.compose = response.notification.request.content.categoryIdentifier == PushAction.replyKept
            onOpen(route, response.targetScene)
        }
        completionHandler()
    }
}
