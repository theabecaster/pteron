import UIKit
import XCTest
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
        for name in [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.gained("a text field") }
            })
        }
        for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let view = note.object as? UIView  // Posted and used on the main thread.
                MainActor.assumeIsolated { self?.lost(view, host: nil) }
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

    /// The view the system took the keyboard from, until something has the keyboard again.
    private weak var taken: UIView?
    private weak var takenHost: TerminalHost?

    /// Writes down each time the host's terminal gets or loses the keyboard, and who took it.
    /// Text fields need no following: they post a notification.
    func follow(_ host: TerminalHost) {
        let hook = host.term.keyboardFocusHook
        host.term.keyboardFocusHook = { [weak self, weak host] focused in
            if focused { self?.gained("the terminal") } else { self?.lost(host?.term, host: host) }
            hook?(focused)
        }
    }

    private func gained(_ who: String) {
        taken = nil
        takenHost = nil
        mark("\(who) has the keyboard")
    }

    private func lost(_ view: UIView?, host: TerminalHost?) {
        let stack = Self.stack()
        if Self.bySystem(stack) {
            taken = view
            takenHost = host
        }
        let callers = stack.drop { !$0.function.contains("resignFirstResponder") }.prefix(10).map(\.function)
        mark("\(host == nil ? "a text field" : "the terminal") lost the keyboard, by " + callers.joined(separator: " < "))
    }

    /// Call at the end of every wait, before the test looks at who has the keyboard. UIKit takes
    /// the keyboard from whoever holds it when its connection to the system's keyboard process
    /// fails, which a simulator starved for seconds does, sometimes within the same stall in
    /// which the pane took it. The test is about what the app does, so whoever the system took it
    /// from gets it back here. Nobody gets a keyboard they did not have: one that any code of the
    /// app gave up, or that never came, stays away. Where it can't be given back the test is
    /// skipped, with a line in the log that starts with `KEYBOARD SKIP`.
    func giveBack() async throws {
        var tries = 0
        while let view = taken, !view.isFirstResponder {
            // Another pane is the active one by now, or the view is gone.
            guard view.window != nil, takenHost?.isActive != false else {
                taken = nil
                return
            }
            tries += 1
            guard tries <= 40, view.canBecomeFirstResponder, view.tintAdjustmentMode != .dimmed else {
                print("KEYBOARD SKIP: \(lines.joined(separator: " | "))")
                throw XCTSkip("the system took the keyboard and gave it to nobody again")
            }
            mark("the system had taken it: given back")
            _ = view.becomeFirstResponder()
            for _ in 0..<4 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
            if tries > 4 { try await Task.sleep(for: .milliseconds(100)) }
        }
    }

    private struct Frame {
        /// The function is in the app or its tests.
        let ours: Bool
        let function: String
    }

    /// The functions that led here, the nearest first.
    private static func stack() -> [Frame] {
        // The app's binary, its debug library and the tests all start with the executable's name.
        let app = Bundle.main.executableURL?.lastPathComponent ?? "no executable"
        return Thread.callStackSymbols.map { line in
            let parts = line.split(separator: " ")
            return Frame(ours: parts.dropFirst().first?.hasPrefix(app) == true,
                         function: parts.dropFirst(3).prefix(2).filter { $0 != "+" }.joined(separator: " "))
        }
    }

    /// UIKit's client of the keyboard process asked the view itself to resign, with no code of
    /// the app in between. Under another name in a later iOS a test would fail, not hide a loss.
    private static func bySystem(_ stack: [Frame]) -> Bool {
        guard let system = stack.firstIndex(where: { $0.function.contains("_UIRemoteKeyboards") }),
              let resign = stack[..<system].lastIndex(where: { $0.function.contains("resignFirstResponder") }) else { return false }
        return !stack[(resign + 1)..<system].contains(where: \.ours)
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
