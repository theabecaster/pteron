import SwiftUI
import UIKit

/// Shows a command that waits for root in a sheet over whatever is up: only after a tap, one at a time, and
/// away when the app locks. Owned by `WindowModel`.
@MainActor
final class RootApprovals {
    private unowned let appWindow: WindowModel
    private var app: AppModel { appWindow.app }
    private weak var sheet: UIViewController?
    private(set) weak var shown: RootLook?
    private weak var server: ServerConnection?
    /// What to show once the sheet that is up has gone.
    private var next: (() -> Void)?
    /// A request that came while the sheet had one of its own. It is told of once that one has ended.
    private(set) var waiting: (server: ServerConnection, since: ContinuousClock.Instant)?
    /// Longer than any request waits.
    static let longest = Duration.seconds(RootWire.longestWait)

    init(appWindow: WindowModel) { self.appWindow = appWindow }

    /// The notification was tapped, or Show in the notice: what waits there now.
    func open(_ server: ServerConnection) {
        if let shown, sheet != nil {
            switch shown.phase {
            // An answer is on its way: nothing takes its sheet.
            case .proving, .sent, .denying: return waiting = (server, .now)
            case .reading where self.server === server: return
            default: break
            }
        }
        present(server, name: app.root.name(server.id, own: server.config.name) ?? server.config.name, .live(app.root, server.id, isInFront: Self.isInFront))
    }

    /// A request came while the app is in front: a short notice, never the sheet, and nothing at all from a
    /// computer that this phone isn't paired with.
    func told(_ server: ServerConnection) {
        guard app.root.pairings[server.id] != nil else { return }
        waiting = (server, .now)
        tellWaiting()
    }

    private func tellWaiting() {
        guard let (server, since) = waiting, sheet == nil || shown?.isSettled != false else { return }
        waiting = nil
        guard ContinuousClock.now - since < Self.longest, let name = app.root.name(server.id, own: server.config.name) else { return }
        Notice.shared.show(RootCopy.asks(name), style: .neutral, action: Notice.Action(title: "Show", settles: 0.7) { [weak self, weak server] in
            if let server { self?.open(server) }
        }, in: appWindow)
    }

    func present(_ server: ServerConnection, name: String, _ parts: RootLook.Parts, began: ((RootLook) -> Void)? = nil) {
        guard !app.lock.hides else { return }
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
        let sheet = RootSheetController(look: look, prefs: server.prefs, isThere: isThere) { close() }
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

    /// iOS's own panel takes a moment to go. Whatever else keeps the app from the front (a call, the
    /// switcher, Control Center) stays longer.
    static func isInFront() async -> Bool {
        for _ in 0..<30 {
            if UIApplication.shared.applicationState == .active { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

/// The sheet's own controller. It tells when the sheet is all the way up, takes Face ID's question down when
/// the app leaves, and hides the command before iOS takes its picture for the app switcher.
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

    init(look: RootLook, prefs: Prefs, isThere: @escaping () -> Bool, onClose: @escaping () -> Void) {
        self.look = look
        self.prefs = prefs
        super.init(rootView: RootSheet(look: look, prefs: prefs, isThere: isThere, onClose: onClose))
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(resigned), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(left), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(cameBack), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("made in code") }

    /// Face ID's own panel comes over the command, which stays readable beside it.
    @objc private func resigned() { if !look.isProving { hide() } }

    @objc private func left() {
        look.left()
        hide()
    }

    @objc private func cameBack() {
        cover.isHidden = true
        look.moved()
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
