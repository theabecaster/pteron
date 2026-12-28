import RexKit
import SwiftUI

/// Shows what an agent asks in a sheet over whatever is up, one at a time, only when the person asked for
/// it, and takes it away when the app locks. Owned by `WindowModel`.
@MainActor
final class AgentChoices {
    private unowned let appWindow: WindowModel
    private var app: AppModel { appWindow.app }
    private weak var sheet: UIViewController?
    private(set) weak var shown: ChoiceLook?
    /// What to show once the sheet that is up has gone.
    private var next: (() -> Void)?

    init(appWindow: WindowModel) { self.appWindow = appWindow }

    /// From the menu of a pane or an agent's row. `host`: the pane's terminal, to give its keyboard back.
    func open(_ server: ServerConnection, session: String, block: String, host: TerminalHost? = nil) {
        guard server.offersAnswer(session: session, block: block) else { return }
        open(server, .pane(session: session, block: block), session: session, block: block, host: host)
    }

    /// From a notification: that very request, whatever else its pane asks by now.
    func open(_ server: ServerConnection, ask: String, session: String, block: String) {
        open(server, .ask(ask), session: session, block: block)
    }

    private func open(_ server: ServerConnection, _ query: ChoiceQuery, session: String, block: String, host: TerminalHost? = nil) {
        let id = server.id
        let isThere = { [weak app, weak server] in app?.servers.contains { $0 === server } == true }
        let parts = ChoiceLook.Parts(
            // A notification came because it was allowed. If that is over, Beacon says so.
            isAllowed: { [weak server] in
                if case .ask = query { return nil }
                return server?.push?.agentAccess(id)?.answersRequests
            },
            offer: { [weak server] in server?.push?.agentAccess(id)?.offer ?? .all },
            allow: { [weak app, weak server] offer, opened in
                guard let app, let server else { return .failed }
                return await app.helperSetup.allowAgents(offer, on: server, opened: opened)
            },
            read: { [weak server] query in ChoiceRead(await server?.push?.choices(id, query), for: query) },
            answer: { [weak app] choice, answer, mayLeave in
                guard let app else { return .unreached }
                return await app.choiceAnswers.answer(answer, to: choice, on: id, mayLeave: { isThere() && mayLeave() }) { [push = app.push] in
                    await push.answerChoice(id, choice: $0, action: $1, answer: $2, mayLeave: $3)
                }
            },
            isThere: isThere)
        present(server, query, session: session, block: block, parts, host: host)
    }

    func present(_ server: ServerConnection, _ query: ChoiceQuery, session: String, block: String, _ parts: ChoiceLook.Parts,
                 agent known: String? = nil, host: TerminalHost? = nil) {
        guard !app.lock.hides else { return }
        if let sheet {
            // The same one stays. Another never takes its place on the sheet: that goes, and a new one comes.
            guard shown?.query != query else { return }
            next = { [weak self, weak server] in
                guard let server else { return }
                self?.present(server, query, session: session, block: block, parts, agent: known)
            }
            return LastAnswers.dismiss(sheet, animated: true)
        }
        guard var top = appWindow.uiWindow?.rootViewController else { return }
        while let up = top.presentedViewController, !up.isBeingDismissed { top = up }
        let view = server.views[session]
        let tab = view?.windowContaining(block: block).map { WindowTitle.of($0, server: server) }
        let app = server.meta[block]?.topRecord?.status.app
        let look = ChoiceLook(query: query, agent: known ?? app.map(AgentAccess.name) ?? "Agent",
                              detail: tab.map { "\($0) on \(server.config.name)" } ?? server.config.name, computer: server.config.name, parts: parts)
        let keyboard = host.map(KeyboardRecord.capture)
        /// What follows once the sheet is gone.
        var then: () -> Void = {}
        var close: () -> Void = {}
        look.onSent = {
            then = { Notice.shared.show(ChoiceCopy.sent, style: .neutral) }
            close()
        }
        look.onLate = { [weak model = self.app, computer = look.computer] end in
            model?.lock.whenOpen(.outcome) { Self.say(end, computer) }
        }
        let showPane = { [weak appWindow, weak server] in
            then = {
                guard let appWindow, let server else { return }
                _ = appWindow.openPane(server, session: server.session(holding: block) ?? session, window: nil, block: block)
            }
            close()
        }
        let sheet = ChoiceSheetController(rootView: ChoiceSheet(look: look, server: server, prefs: server.prefs, onPane: showPane, onClose: { close() }))
        close = { [weak sheet] in sheet.map { LastAnswers.dismiss($0, animated: true) } }
        sheet.onUp = { [weak look] in look?.cameUp() }
        sheet.modalPresentationStyle = .pageSheet
        sheet.sheetPresentationController?.detents = [.large()]
        sheet.onGone = { [weak self, weak host] in
            look.close()
            if let keyboard, self?.app.lock.hides == false { host?.retakeKeyboard(keyboard) }
            then()
            self?.sheet = nil
            let next = self?.next
            self?.next = nil
            next?()
        }
        self.sheet = sheet
        shown = look
        top.present(sheet, animated: true)
        look.start()
    }

    private static func say(_ end: ChoiceEnd, _ computer: String) {
        switch end {
        case .sent: Notice.shared.show(ChoiceCopy.sent, style: .neutral)
        case .ended: Notice.shared.show(ChoiceCopy.ended, style: .neutral)
        case .unsure: Notice.shared.show(ChoiceCopy.unsure)
        case .unreached, .notAllowed, .onlyInPane: Notice.shared.show(ChoiceCopy.notSent)
        }
    }

    /// The app is locked: the request goes, and its sheet, before anyone looks again.
    func locked() {
        next = nil
        shown?.stop()
        if let sheet { LastAnswers.dismiss(sheet, animated: false) }
    }
}

/// Tells when the sheet is all the way up.
final class ChoiceSheetController: UIHostingController<ChoiceSheet> {
    var onUp: (() -> Void)?
    var onGone: (() -> Void)?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onUp?()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        let gone = onGone
        onGone = nil
        gone?()
    }
}

/// Answer in the pane menu and in the menu of an agent's row, only where the pane's agent waits with
/// something that can be answered from here. Its own view, so only it follows the pane.
struct ChoiceMenuItem: View {
    static let symbol = "checkmark.bubble"

    let server: ServerConnection
    let sessionID: String
    let block: String
    let action: () -> Void

    var body: some View {
        if server.offersAnswer(session: sessionID, block: block) {
            Button(action: action) { Label(ChoiceCopy.menuTitle, systemImage: Self.symbol) }
        }
    }
}
