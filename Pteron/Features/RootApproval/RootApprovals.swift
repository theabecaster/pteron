import SwiftUI
import UIKit

/// Shows a command that waits for root in a sheet over whatever is up: only after a tap, one at a time, and
/// away when the app locks. Owned by `WindowModel`: a sheet belongs to one window, and a computer has a sheet in
/// one window only.
@MainActor
final class RootApprovals {
    private weak var appWindow: WindowModel?
    private var app: AppModel? { appWindow?.app }
    private weak var sheet: UIViewController?
    private(set) weak var shown: RootLook?
    private weak var server: ServerConnection?
    /// What to show once the sheet that is up has gone.
    private var next: (() -> Void)?
    /// A request that came while the sheet had one of its own. It is told of once that one has ended.
    private(set) var waiting: (server: ServerConnection, since: ContinuousClock.Instant)?
    /// Where the sheet hears of its window's moments. Tests have their own.
    var moments = NotificationCenter.default
    /// Longer than any request waits.
    static let longest = Duration.seconds(RootWire.longestWait)

    init(appWindow: WindowModel) { self.appWindow = appWindow }

    /// The notification was tapped, or Show in the notice: what waits there now.
    func open(_ server: ServerConnection) {
        guard let app, let appWindow else { return }
        if let shown, sheet != nil {
            switch shown.phase {
            case _ where shown.isAnswering: return waiting = (server, .now)
            case .reading where self.server === server: return
            default: break
            }
        }
        // The person is here now, so the sheet that asks the same in another window goes. One whose answer is on
        // its way stays, and tells there of what waits after it.
        if let other = Self.asking(server, in: app), other !== self {
            guard other.shown?.isAnswering == false else { return other.waiting = (server, .now) }
            other.giveUp()
        }
        present(server, name: app.root.name(server.id, own: server.config.name) ?? server.config.name,
                .live(app.root, server.id, isInFront: { [weak appWindow] in await Self.isInFront(appWindow) }))
    }

    /// The window whose sheet has a command of this computer that isn't over.
    private static func asking(_ server: ServerConnection, in app: AppModel) -> RootApprovals? {
        app.windows.map(\.root).first { $0.sheet != nil && $0.server === server && $0.shown?.isSettled == false }
    }

    /// Its request is shown in another window now. Nothing here can be tapped any more, also while the sheet
    /// is on its way out.
    private func giveUp() {
        next = nil
        // Whatever waits there now shows in that window.
        if waiting?.server === server { waiting = nil }
        shown?.close()
        if let sheet { LastAnswers.dismiss(sheet, animated: true) }
    }

    /// A request came while the app is in front: a short notice, never the sheet, and nothing at all from a
    /// computer that this phone isn't paired with.
    func told(_ server: ServerConnection) {
        guard let app, app.root.pairings[server.id] != nil else { return }
        let place = Self.asking(server, in: app) ?? self
        place.waiting = (server, .now)
        place.tellWaiting()
    }

    private func tellWaiting() {
        guard let (server, since) = waiting, sheet == nil || shown?.isSettled != false else { return }
        waiting = nil
        guard ContinuousClock.now - since < Self.longest, let name = app?.root.name(server.id, own: server.config.name) else { return }
        Notice.shared.show(RootCopy.asks(name), style: .neutral, action: Notice.Action(title: "Show", settles: 0.7) { [weak self, weak server] in
            if let server { self?.open(server) }
        }, in: appWindow)
    }

    func present(_ server: ServerConnection, name: String, _ parts: RootLook.Parts, began: ((RootLook) -> Void)? = nil) {
        guard let app, let appWindow, !app.lock.hides else { return }
        if let sheet {
            // Another never takes its place on the sheet: that goes, and a new one comes.
            next = { [weak self, weak server] in
                guard let server else { return }
                self?.present(server, name: name, parts, began: began)
            }
            return LastAnswers.dismiss(sheet, animated: true)
        }
        guard var top = appWindow.uiWindow?.rootViewController else { return }
        while let up = top.presentedViewController, !up.isBeingDismissed { top = up }
        let look = RootLook(computer: name, parts: parts)
        look.onSettled = { [weak self] in self?.tellWaiting() }
        look.onLate = { [weak lock = app.lock] end in lock?.whenOpen(.outcome) { Notice.shared.show(end.text(name), style: .neutral) } }
        var close: () -> Void = {}
        let isThere = { [weak app, weak server] in app?.servers.contains { $0 === server } == true }
        let sheet = RootSheetController(look: look, prefs: server.prefs, moments: moments, isThere: isThere) { close() }
        close = { [weak sheet] in sheet.map { LastAnswers.dismiss($0, animated: true) } }
        sheet.modalPresentationStyle = .pageSheet
        sheet.sheetPresentationController?.detents = [.large()]
        sheet.onGone = { [weak self] in
            look.close()
            self?.sheet = nil
            let next = self?.next
            self?.next = nil
            if let next { next() } else { self?.tellWaiting() }
        }
        self.sheet = sheet
        self.server = server
        shown = look
        top.present(sheet, animated: true)
        look.start()
        began?(look)
    }

    /// The app is locked: the command goes, and its sheet, before anyone looks again.
    func locked() {
        next = nil
        waiting = nil
        shown?.stop()
        if let sheet { LastAnswers.dismiss(sheet, animated: false) }
    }

    /// The system closed the window. Its sheet may never hear that it went: Face ID's question goes, and an
    /// answer that is on its way goes on. What it still had to tell of is told in another window.
    func windowClosed() {
        next = nil
        shown?.close()
        guard let (server, since) = waiting, let app else { return }
        waiting = nil
        let front = app.front.root
        guard front !== self, front.waiting == nil else { return }
        front.waiting = (server, since)
        front.tellWaiting()
    }

    /// iOS's own panel takes a moment to go. Whatever else keeps the window from the front (a call, the
    /// switcher, Control Center) stays longer.
    static func isInFront(_ appWindow: WindowModel?) async -> Bool {
        for _ in 0..<30 {
            let scene = appWindow?.uiWindow?.windowScene
            if scene.map({ $0.activationState == .foregroundActive }) ?? (UIApplication.shared.applicationState == .active) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

/// The sheet's own controller. It tells when the sheet is all the way up, takes Face ID's question down when
/// its window leaves, and hides the command before iOS takes the window's picture for the app switcher. Each
/// window has its own moments: another one may stay in front.
final class RootSheetController: UIHostingController<RootSheet> {
    let look: RootLook
    var onGone: (() -> Void)?
    private(set) lazy var cover: UIView = {
        let cover = UIView(frame: view.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.isHidden = true
        view.addSubview(cover)
        return cover
    }()
    private let prefs: Prefs

    init(look: RootLook, prefs: Prefs, moments: NotificationCenter = .default, isThere: @escaping () -> Bool, onClose: @escaping () -> Void) {
        self.look = look
        self.prefs = prefs
        super.init(rootView: RootSheet(look: look, prefs: prefs, isThere: isThere, onClose: onClose))
        moments.addObserver(self, selector: #selector(resigned(_:)), name: UIScene.willDeactivateNotification, object: nil)
        moments.addObserver(self, selector: #selector(left(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        moments.addObserver(self, selector: #selector(cameBack(_:)), name: UIScene.didActivateNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("made in code") }

    /// Face ID's own panel comes over the command, which stays readable beside it.
    @objc private func resigned(_ n: Notification) { if isOurs(n), !look.isProving { hide() } }

    @objc private func left(_ n: Notification) {
        guard isOurs(n) else { return }
        look.left()
        hide()
    }

    @objc private func cameBack(_ n: Notification) {
        guard isOurs(n) else { return }
        cover.isHidden = true
        look.moved()
    }

    /// It is about this window's scene. Every one counts while the sheet is in none.
    private func isOurs(_ n: Notification) -> Bool {
        guard let scene = view.window?.windowScene else { return true }
        return n.object as? UIScene === scene
    }

    private func hide() {
        cover.backgroundColor = UIColor(prefs.theme.chrome.sidebar)
        view.bringSubviewToFront(cover)
        cover.isHidden = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        look.cameUp()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        let gone = onGone
        onGone = nil
        gone?()
    }
}
