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
    var present: @MainActor (URL, @escaping @MainActor () -> Void) -> Bool = { SignInBrowser.present($0, onClose: $1) }

    init(forward: PortForward) { self.forward = forward }

    func start(_ link: OpenLink, target: PortForward.Target, on server: any TunnelServer) async {
        do {
            _ = try await forward.open(target, on: server, exactly: true)
        } catch {
            return notify("Couldn't open \(link.shown). The sign-in needs port \(target.port), which is in use on this \(DeviceWord.current).")
        }
        guard let f = forward.forward, f.target == target else { return }
        opened = f
        f.onServed = { [weak self] in self?.passedOn() }
        limitTask = Task { [weak self, sleep] in
            do { try await sleep(Self.limit) } catch { return }
            guard let self else { return }
            self.expired = !self.served
            self.stop()
        }
        guard present(link.url, { self.closed(link) }) else {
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

/// The sign-in page in a sheet: the system's in-app browser, with its own address and Done.
/// The sheet, not the browser, is what is presented, so every way it can go ends the sign-in.
@MainActor
final class SignInBrowser: UIViewController, SFSafariViewControllerDelegate {
    private let safari: SFSafariViewController
    private var onClose: (@MainActor () -> Void)?
    /// The pane's view that held the keyboard when the page came up.
    private weak var keyboardHolder: UIResponder?

    init(_ url: URL, onClose: @escaping @MainActor () -> Void) {
        safari = SFSafariViewController(url: url)
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
        // A stray swipe down would lose a half-finished sign-in; Done closes it.
        isModalInPresentation = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    static func present(_ url: URL, onClose: @escaping @MainActor () -> Void) -> Bool {
        guard var top = ScreenInspector.keyWindow?.rootViewController else { return false }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let browser = SignInBrowser(url, onClose: onClose)
        browser.keyboardHolder = UIResponder.rexCurrentFirstResponder()
        top.present(browser, animated: true)
        return true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        safari.delegate = self
        addChild(safari)
        safari.view.frame = view.bounds
        safari.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(safari.view)
        safari.didMove(toParent: self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil, let onClose else { return }
        self.onClose = nil
        onClose()
        if let keyboardHolder { PreviewBrowser.giveKeyboardBack(to: keyboardHolder, tries: 20) }
    }

    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        dismiss(animated: true)
    }
}
