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

    /// Writes down each time the host's terminal gets or loses the keyboard.
    func follow(_ host: TerminalHost) {
        let hook = host.term.keyboardFocusHook
        host.term.keyboardFocusHook = { [weak self] focused in
            self?.mark(focused ? "the terminal has the keyboard" : "the terminal lost the keyboard, by \(Self.callers())")
            hook?(focused)
        }
    }

    /// The functions that led here, the nearest first, without this file's own.
    private static func callers() -> String {
        Thread.callStackSymbols.dropFirst(3).prefix(24).map { line in
            line.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).prefix(2).joined(separator: " ")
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
