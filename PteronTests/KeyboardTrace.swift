import UIKit
@testable import Pteron

/// Says why a pane has no keyboard when a test expects it to: every condition the pane checks
/// before it takes the keyboard, what UIKit answers when the terminal asks now, and what happened
/// to the app, its windows, the keyboard and the main thread since the test began, with times.
@MainActor
final class KeyboardTrace {
    private let start = CACurrentMediaTime()
    private(set) var lines: [String] = []
    private var observers: [NSObjectProtocol] = []
    private var watch: DispatchSourceTimer?

    /// A main thread held for longer than this is written down.
    nonisolated private static let stall: CFTimeInterval = 0.5

    init() {
        let names: [Notification.Name] = [
            UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
            UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification,
            UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification,
            UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification,
        ]
        for name in names {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let object = note.object.map { "\(type(of: $0))" } ?? ""
                MainActor.assumeIsolated { self?.mark("\(name.rawValue) \(object)") }
            })
        }
        // One question at a time from another thread: how long the main thread took to answer.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "keyboard-trace"))
        timer.schedule(deadline: .now(), repeating: 0.1)
        // Sendable: it runs on the timer's queue, not on the main actor it is written in.
        timer.setEventHandler { @Sendable [weak self] in
            let asked = CACurrentMediaTime()
            DispatchQueue.main.sync {
                let took = CACurrentMediaTime() - asked
                guard took > Self.stall else { return }
                MainActor.assumeIsolated { self?.mark(String(format: "the main thread was held for %.1f s", took)) }
            }
        }
        timer.resume()
        watch = timer
    }

    func stop() {
        watch?.cancel()
        watch = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    func mark(_ what: String) {
        lines.append(String(format: "%.2f %@", CACurrentMediaTime() - start, what))
    }

    /// The terminals whose keyboard the system took, and that have not had it since.
    private var systemTook: Set<ObjectIdentifier> = []

    /// Writes down each time the host's terminal gets or loses the keyboard, and who took it.
    func follow(_ host: TerminalHost) {
        let hook = host.term.keyboardFocusHook
        let id = ObjectIdentifier(host.term)
        host.term.keyboardFocusHook = { [weak self] focused in
            if focused {
                self?.systemTook.remove(id)
                self?.mark("the terminal has the keyboard")
            } else {
                let callers = Self.callers()
                if callers.contains("_UIRemoteKeyboards queue_failedConnection:") { self?.systemTook.insert(id) }
                self?.mark("the terminal lost the keyboard, by " + callers)
            }
            hook?(focused)
        }
    }

    /// The host's terminal has the keyboard, or had it until UIKit lost its connection to the
    /// system's keyboard process and took it from whoever held it. A simulator that is starved
    /// for seconds does that, sometimes within the same stall in which the pane took the
    /// keyboard, so a test never sees it there. A keyboard lost in any other way doesn't count,
    /// nor one the system took before the wait began (`waitBegins`).
    func tookKeyboard(_ host: TerminalHost) -> Bool {
        host.term.isFirstResponder || systemTook.contains(ObjectIdentifier(host.term))
    }

    func waitBegins() { systemTook = [] }

    /// The functions that led here, the nearest first.
    private static func callers() -> String {
        Thread.callStackSymbols.dropFirst(3).prefix(10).map { line in
            line.split(separator: " ").dropFirst(3).prefix(2).filter { $0 != "+" }.joined(separator: " ")
        }.joined(separator: " < ")
    }

    /// Asks the terminal to take the keyboard as its last step, so call it only for a failure.
    func report(_ host: TerminalHost) -> String {
        let app = UIApplication.shared
        let holder = UIResponder.rexCurrentFirstResponder()
        var now = [
            "app state \(app.applicationState.rawValue)", "active pane \(host.isActive)", "in a window \(host.window != nil)",
            "key window \(host.window?.isKeyWindow == true)", "covered \(host.covered)", "locked \(host.locked)",
            "guide \(host.underGuide)", "drawer \(host.drawerTookKeyboard)", "tint \(host.tintAdjustmentMode.rawValue)",
            "sheet \(KeyboardFocusPolicy.sheetUp(in: host.window))", "resigned under a cover \(host.resignedUnderCover)",
            "hidden by the user \(host.userHidKeyboard)", "first responder \(holder.map { "\(type(of: $0))" } ?? "none")",
            "holder \(KeyboardFocusPolicy.holder(holder, own: host.term))", "can take it \(host.term.canBecomeFirstResponder)",
        ]
        for w in app.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) {
            now.append("window \(type(of: w)) key \(w.isKeyWindow) hidden \(w.isHidden) level \(w.windowLevel.rawValue)")
        }
        mark("reported")
        let was = host.term.isFirstResponder
        let took = host.term.becomeFirstResponder()
        now.append("had it \(was), asked now \(took), has it \(host.term.isFirstResponder)")
        return "no keyboard: " + now.joined(separator: "; ") + " | " + lines.joined(separator: " | ")
    }
}
