import RexKit
import SafariServices
import UIKit

/// A sign-in page a program on the computer asked to open, which ends by sending the browser to
/// a port on that computer (`OpenLink.Callback`): the page opens inside the app, and while it is
/// up this phone listens on the same port of its own loopback and passes what comes there on
/// through a dial tunnel (`PortForward`).
///
/// In the app and not in the system's browser, because iOS suspends an app that isn't in front:
/// nothing would answer when the page comes back. `SFSafariViewController` keeps the app in
/// front, and sign-in pages that refuse web views accept it. A trip to another app for a code
/// stops the listener, and the return starts it again (`PortForward.becameActive`).
///
/// The listener goes once the callback has been passed on and nothing more came for `quiet`,
/// after `limit` whatever happened, or with the page, whichever is first.
@MainActor
final class LinkSignIn {
    static let quiet: TimeInterval = 10
    static let limit: TimeInterval = 300

    private let forward: PortForward
    private var opened: PortForward.Forward?
    private var quietTask: Task<Void, Never>?
    private var limitTask: Task<Void, Never>?
    /// The callback reached the computer.
    private(set) var served = false
    private(set) var expired = false

    var sleep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    var notify: @MainActor (String) -> Void = { Notice.shared.show($0, style: .neutral) }
    /// Shows the page; false when there is nothing to show it from. Tests put their own here.
    var present: @MainActor (URL, @escaping @MainActor () -> Void) async -> Bool

    /// `appWindow`: the window the page comes up in. Its `UIWindow` is asked for only then: the
    /// system may have built the scene anew while the listener started.
    init(forward: PortForward, in appWindow: WindowModel?) {
        self.forward = forward
        present = { [weak appWindow] in await SignInBrowser.present($0, over: appWindow?.uiWindow, onClose: $1) }
    }

    func start(_ link: OpenLink, target: PortForward.Target, on server: any TunnelServer) async {
        do {
            _ = try await forward.open(target, on: server, exactly: true)
        } catch {
            return notify("Couldn't open \(link.shown). The sign-in needs port \(target.port), which is in use on this \(DeviceWord.current).")
        }
        guard let f = forward.forward, f.target == target else { return }
        opened = f
        f.onServed = { [weak self] in self?.passedOn() }
        // Holds this object, so the listener ends in time whatever became of the page.
        limitTask = Task { [self, sleep] in
            do { try await sleep(Self.limit) } catch { return }
            expired = !served
            stop()
        }
        guard await present(link.url, { self.closed(link) }) else {
            stop()
            return notify("Couldn't open \(link.shown). Try again.")
        }
    }

    private func passedOn() {
        served = true
        quietTask?.cancel()
        quietTask = Task { [weak self, sleep] in
            while true {
                do { try await sleep(Self.quiet) } catch { return }
                guard let self, let f = self.opened else { return }
                // A page still loading from the computer keeps it.
                if f.active == 0 { return self.stop() }
            }
        }
    }

    /// Nothing listens any more. The page stays: it says how the sign-in went.
    private func stop() {
        quietTask?.cancel()
        limitTask?.cancel()
        guard let f = opened else { return }
        opened = nil
        forward.close(f)
    }

    private func closed(_ link: OpenLink) {
        stop()
        if expired { notify("The sign-in at \(link.shown) took too long. Start it again on the computer.") }
    }
}

/// The system's in-app browser in a sheet, with its own address and Done. Presented as it is,
/// which is the only way the system supports. It tells when it has gone, however it went: Done,
/// or the app closing its sheets to show a pane from a notification.
@MainActor
final class SignInBrowser: SFSafariViewController {
    private var onClose: (@MainActor () -> Void)?
    /// The pane's view that held the keyboard when the page came up.
    private weak var keyboardHolder: UIResponder?

    static func present(_ url: URL, over window: UIWindow?, onClose: @escaping @MainActor () -> Void) async -> Bool {
        guard var top = window?.rootViewController else { return false }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        // UIKit drops a page presented while a sheet is still on its way out.
        for _ in 0..<20 where top.presentedViewController != nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let browser = SignInBrowser(url: url, configuration: Configuration())
        browser.onClose = onClose
        browser.keyboardHolder = UIResponder.rexCurrentFirstResponder()
        browser.modalPresentationStyle = .pageSheet
        // A stray swipe down would lose a half-finished sign-in; Done closes it.
        browser.isModalInPresentation = true
        top.present(browser, animated: true)
        return top.presentedViewController === browser
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil, let onClose else { return }
        self.onClose = nil
        onClose()
        if let keyboardHolder { PreviewBrowser.giveKeyboardBack(to: keyboardHolder, tries: 20) }
    }
}
