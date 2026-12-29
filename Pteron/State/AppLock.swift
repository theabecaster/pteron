import Foundation
import GlanceModel
import LocalAuthentication
import Observation
import UIKit

/// When the app's cover is up and when it takes Face ID to lift it (docs/architecture.md,
/// Require Face ID). Pure; the moments and the time are passed in.
struct LockRules: Equatable {
    enum State: Equatable {
        /// The setting is off.
        case off
        case open
        /// The app isn't in front: the cover hides it, and goes by itself on a quick return.
        case covered
        /// Only Face ID, Touch ID or the passcode opens it.
        case locked
    }

    /// A return within this long asks for nothing.
    static let grace: Duration = .seconds(60)

    private(set) var state: State
    /// When the app went to the background, on a clock that also runs while the phone sleeps.
    private var left: ContinuousClock.Instant?
    /// The check that starts by itself was made since the app came to the front.
    private var asked = false
    private var lockCount = 0

    /// A launch with the setting on is locked.
    init(on: Bool) { state = on ? .locked : .off }

    /// The app stops being active: the app switcher, Control Center, or Face ID's own panel.
    mutating func resigned() {
        if state == .open { state = .covered }
    }

    mutating func enteredBackground(at now: ContinuousClock.Instant) {
        guard state != .off else { return }
        if state == .open { state = .covered }
        left = now
        asked = false
    }

    mutating func willEnterForeground(at now: ContinuousClock.Instant) {
        if isDue(at: now) {
            state = .locked
            lockCount += 1
        }
        left = nil
    }

    /// The app was away too long to open again without the check.
    private func isDue(at now: ContinuousClock.Instant) -> Bool {
        state == .covered && left.map { now - $0 >= Self.grace } ?? false
    }

    /// How often the app has locked since its launch. A lock counts from the moment it is due: the app may
    /// still run in the background, and only its return makes it `locked`.
    func locks(at now: ContinuousClock.Instant) -> Int { lockCount + (isDue(at: now) ? 1 : 0) }

    /// The app is active. True when the check starts by itself: once for each stay in front, so
    /// a person who cancelled it is not asked again until they tap Unlock.
    mutating func becameActive() -> Bool {
        if state == .covered { state = .open }
        guard state == .locked, !asked else { return false }
        asked = true
        return true
    }

    /// The check passed. While Face ID's panel is still up the app is not active yet: the cover
    /// stays until it is.
    mutating func passed(active: Bool) {
        if state == .locked { state = active ? .open : .covered }
    }

    /// The setting changed, after a check of its own.
    mutating func turned(on: Bool) {
        let count = lockCount
        self = LockRules(on: on)
        lockCount = count
        if on { state = .open }
    }
}

/// How this device checks who holds it, as Settings and the cover name it.
enum LockMethod: Equatable {
    case faceID, touchID, opticID
    /// No Face ID or Touch ID for the app. `refused`: the one the device has, turned off for
    /// the app in iOS Settings.
    case passcode(refused: String? = nil)
    /// The device has no passcode, so nothing can be checked.
    case none

    var name: String {
        switch self {
        case .faceID, .none: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        case .passcode: "Passcode"
        }
    }

    var symbol: String {
        switch self {
        case .faceID, .none: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .passcode: "lock"
        }
    }

    /// Face ID or Touch ID by its name, also while none is set up: for what the passcode never does.
    static func biometryName() -> String {
        let context = LAContext()
        // The type is known only after this question.
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return biometryName(context.biometryType)
    }

    static func biometryName(_ type: LABiometryType) -> String {
        switch type {
        case .touchID: LockMethod.touchID.name
        case .opticID: LockMethod.opticID.name
        default: LockMethod.faceID.name
        }
    }

    static func read() -> LockMethod {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return .none }
        var error: NSError?
        let works = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let kind: LockMethod
        switch context.biometryType {
        case .faceID: kind = .faceID
        case .touchID: kind = .touchID
        case .opticID: kind = .opticID
        default: return .passcode()
        }
        // Locked after too many tries: the check then takes the passcode by itself.
        if works || error?.code == LAError.biometryLockout.rawValue { return kind }
        return .passcode(refused: error?.code == LAError.biometryNotAvailable.rawValue ? kind.name : nil)
    }
}

/// Keeps `LockRules` in step with the app and runs the check. Owned by `AppModel`. With the
/// setting off it observes nothing, makes no window and asks iOS nothing.
@MainActor
@Observable
final class AppLock {
    enum Answer: Equatable {
        case passed
        /// Cancelled, failed, or cut off because the app left.
        case refused
        case noPasscode
    }

    /// The check and the clock, so tests have their own.
    @MainActor
    struct Parts {
        var now: @MainActor () -> ContinuousClock.Instant = { .now }
        var isActive: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }
        /// Asks the person; the argument is the reason iOS shows.
        var check: @MainActor (String) async -> Answer
        /// Takes down a check that is still up.
        var cancel: @MainActor () -> Void
        var method: @MainActor () -> LockMethod

        static func live() -> Parts {
            var up: LAContext?
            return Parts(check: { reason in
                let context = LAContext()
                up = context
                do {
                    return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) ? .passed : .refused
                } catch {
                    return (error as? LAError)?.code == .passcodeNotSet ? .noPasscode : .refused
                }
            }, cancel: {
                up?.invalidate()
                up = nil
            }, method: LockMethod.read)
        }
    }

    /// What waits for the cover to go, one of each kind: a newer one takes its place.
    enum Waiting: Int, CaseIterable {
        case tab, pane, request, root, link, share, reply, list, outcome, spoken
    }

    private(set) var state: LockRules.State
    /// The device's passcode was removed while the setting is on.
    private(set) var needsPasscode = false

    /// The cover follows this: called in the turn the state changes, and when a scene connects
    /// under it.
    @ObservationIgnored var changed: @MainActor () -> Void = {}
    /// The scenes that are in the background while the app may be in front with another: covered, since
    /// iOS takes the app switcher's picture of each as it goes. Empty with the setting off.
    @ObservationIgnored private var away = NSHashTable<UIScene>.weakObjects()
    /// One of them left, or came back. The lock's own state is the same.
    @ObservationIgnored var awayChanged: @MainActor () -> Void = {}
    @ObservationIgnored private var rules: LockRules
    @ObservationIgnored private let parts: Parts
    /// The check under way. A check whose number is no longer this one was cut off.
    @ObservationIgnored private var checking: Int?
    @ObservationIgnored private var checks = 0
    @ObservationIgnored private var waiting: [Waiting: @MainActor () -> Void] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(on: Bool, parts: Parts? = nil) {
        rules = LockRules(on: on)
        state = rules.state
        self.parts = parts ?? .live()
    }

    /// Something hides the app: nothing in it is seen, and nothing typed or tapped reaches it.
    var hides: Bool { state == .covered || state == .locked }

    /// Whether `scene` alone is covered.
    func isAway(_ scene: UIScene) -> Bool { away.contains(scene) }

    var method: LockMethod { parts.method() }

    /// How often the app has locked (`LockRules.locks`). What the person started and that waited meanwhile
    /// compares it as the last thing before it leaves.
    var locks: Int { rules.locks(at: parts.now()) }

    /// Runs `work` now, or once the cover is gone.
    func whenOpen(_ kind: Waiting, _ work: @escaping @MainActor () -> Void) {
        if hides { waiting[kind] = work } else { work() }
    }

    // MARK: The app's moments

    /// Follows the app from now on. Nothing with the setting off.
    func start() {
        guard rules.state != .off, observers.isEmpty else { return }
        observe(UIApplication.willResignActiveNotification) { lock, _ in lock.resigned() }
        observe(UIApplication.didEnterBackgroundNotification) { lock, _ in lock.enteredBackground() }
        observe(UIApplication.willEnterForegroundNotification) { lock, _ in lock.willEnterForeground() }
        observe(UIApplication.didBecomeActiveNotification) { lock, _ in lock.becameActive() }
        observe(UIScene.willConnectNotification) { lock, _ in if lock.hides { lock.changed() } }
        observe(UIScene.didEnterBackgroundNotification) { lock, scene in lock.scene(scene, away: true) }
        observe(UIScene.willEnterForegroundNotification) { lock, scene in lock.scene(scene, away: false) }
        // Whatever came before it: no cover stays over a window that is in use.
        observe(UIScene.didActivateNotification) { lock, scene in lock.scene(scene, away: false) }
        // Turned on with a window in the background: its picture is taken again, covered.
        for scene in UIApplication.shared.connectedScenes where scene.activationState == .background {
            self.scene(scene, away: true)
            UIApplication.shared.requestSceneSessionRefresh(scene.session)
        }
    }

    private func scene(_ scene: UIScene?, away gone: Bool) {
        guard let scene, gone != away.contains(scene) else { return }
        if gone { away.add(scene) } else { away.remove(scene) }
        awayChanged()
    }

    private func observe(_ name: Notification.Name, _ body: @escaping @MainActor (AppLock, UIScene?) -> Void) {
        // No queue: UIKit posts these on the main thread, and the cover must be up before the
        // post returns, or the app switcher's picture shows the app.
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] n in
            let scene = n.object as? UIScene
            MainActor.assumeIsolated { if let self { body(self, scene) } }
        })
    }

    func resigned() { apply { $0.resigned() } }

    func enteredBackground() {
        // A check that is still up belongs to the stay that just ended.
        if checking != nil {
            checking = nil
            parts.cancel()
        }
        apply { $0.enteredBackground(at: parts.now()) }
    }

    func willEnterForeground() { apply { $0.willEnterForeground(at: parts.now()) } }

    func becameActive() {
        var asks = false
        apply { asks = $0.becameActive() }
        if asks { unlock() }
    }

    // MARK: The check

    /// Asks for Face ID, Touch ID or the passcode, one check at a time.
    func unlock() {
        guard state == .locked, checking == nil else { return }
        let mine = claim()
        Task {
            guard let answer = await check("Unlock \(Brand.appName)", as: mine) else { return }
            let missing = answer == .noPasscode
            if needsPasscode != missing {
                needsPasscode = missing
                changed()
            }
            if answer == .passed { apply { $0.passed(active: parts.isActive()) } }
        }
    }

    /// Turns the setting's lock on or off, once the person has shown it is them. The caller
    /// keeps the setting itself, and only when this says `.passed`.
    func turn(on: Bool) async -> Answer {
        guard checking == nil, let answer = await check(on ? "Turn on Require \(method.name)" : "Turn off Require \(method.name)", as: claim())
        else { return .refused }
        guard answer == .passed else { return answer }
        apply { $0.turned(on: on) }
        if on {
            start()
        } else {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            away.removeAllObjects()
            awayChanged()
        }
        return .passed
    }

    /// A new check's number. Taken in the turn that asks, so a second tap in it asks nothing.
    private func claim() -> Int {
        checks += 1
        checking = checks
        return checks
    }

    /// Nil when the app left meanwhile: that answer counts for nothing.
    private func check(_ reason: String, as mine: Int) async -> Answer? {
        guard checking == mine else { return nil }
        let answer = await parts.check(reason)
        guard checking == mine else { return nil }
        checking = nil
        return answer
    }

    private func apply(_ change: (inout LockRules) -> Void) {
        change(&rules)
        guard rules.state != state else { return }
        state = rules.state
        changed()
        guard !hides else { return }
        let work = waiting
        waiting = [:]
        for kind in Waiting.allCases { work[kind]?() }
    }

    #if DEBUG
    /// `-simulateLock <seconds>` (testing, with `-requireFaceID YES`): iOS's check is played,
    /// since nobody can answer it on a simulator driven from a script. It passes after that many
    /// seconds; 0 refuses, so the locked screen stays.
    static var simulated: Parts? {
        guard let text = UserDefaults.standard.string(forKey: "simulateLock") else { return nil }
        let seconds = Double(text) ?? 0
        return Parts(check: { _ in
            guard seconds > 0 else { return .refused }
            try? await Task.sleep(for: .seconds(seconds))
            return .passed
        }, cancel: {}, method: { .faceID })
    }
    #endif
}
