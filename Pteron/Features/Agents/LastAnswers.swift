import RexKit
import SwiftUI

/// Shows an agent's last answer in a sheet over whatever is up, one at a time, and takes it away when
/// the app locks. Owned by `WindowModel`.
@MainActor
final class LastAnswers {
    private weak var appWindow: WindowModel?
    private weak var sheet: UIViewController?
    private(set) weak var shown: LastAnswer?

    init(appWindow: WindowModel) { self.appWindow = appWindow }

    /// `host`: the pane's terminal, where the tap was in its own menu, to give its keyboard back.
    func open(_ server: ServerConnection, session: String, block: String, host: TerminalHost? = nil) {
        guard let place = server.answerPlace(session: session, block: block) else { return }
        let parts = LastAnswer.Parts(
            isAllowed: { [weak server] in server.flatMap { $0.push?.agentAccess($0.id)?.readsAnswers } == true },
            ask: { [weak server] in await server?.push?.lastAnswer(server?.id ?? UUID(), $0) },
            offer: { [weak server] in server.flatMap { $0.push?.agentAccess($0.id)?.offer } ?? .answers },
            allow: { [weak app = appWindow?.app, weak server] offer, opened in
                guard let app, let server else { return .failed }
                return await app.helperSetup.allowAgents(offer, on: server, opened: opened)
            },
            standing: { [weak app = appWindow?.app, weak server] in
                // The computer was removed, or its address changed: this one is nobody's any more.
                guard let app, let server, app.servers.contains(where: { $0 === server }) else { return .moved }
                return server.standing(of: $0)
            },
            connection: { [weak server] in server?.connectionSerial ?? -1 })
        present(server, place, parts, host: host)
    }

    /// `agent`: the program in front, which Reply is for.
    func present(_ server: ServerConnection, _ place: AnswerPlace, _ parts: LastAnswer.Parts, agent known: FrontProgram? = nil,
                 host: TerminalHost? = nil) {
        guard sheet == nil, let app = appWindow?.app, !app.lock.hides, var top = appWindow?.uiWindow?.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let view = server.views[place.session]
        let tab = view?.windowContaining(block: place.block).map { WindowTitle.of($0, server: server) }
        let model = LastAnswer(place: place, agent: AgentKind.fromApp(place.app)?.displayName ?? place.app,
                               detail: [server.config.name, view?.label, tab].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " › "),
                               computer: server.config.name, parts: parts)
        let handBack = host?.lendKeyboard()
        let agent = known ?? server.agent(in: place.block)
        /// What follows once the sheet is gone.
        var then: () -> Void = {}
        var close: () -> Void = {}
        let showPane = { [weak appWindow, weak server] (compose: Bool) in
            guard let appWindow, let server else { return }
            _ = appWindow.openPane(server, session: server.session(holding: place.block) ?? place.session, window: nil, block: place.block, compose: compose)
        }
        model.toPane = { why in
            then = {
                showPane(false)
                if let why { Notice.shared.show(why, style: .neutral) }
            }
            close()
        }
        let reply = agent.map { agent in
            { [weak self, weak server] (text: String?) in
                guard let self, let server, self.quote(text, for: agent, server, place, known: known != nil) else { return }
                then = { showPane(true) }
                close()
            }
        }
        let sheet = PaneSheet(rootView: LastAnswerSheet(model: model, server: server, prefs: server.prefs, onReply: reply,
                                                        onPane: { [weak model] in model?.toPane(nil) }, onClose: { close() }))
        close = { [weak sheet] in sheet.map { Self.dismiss($0, animated: true) } }
        sheet.modalPresentationStyle = .pageSheet
        sheet.sheetPresentationController?.detents = [.large()]
        sheet.onGone = { [weak app] in
            model.close()
            // Never over the lock's cover.
            if app?.lock.hides == false { handBack?() }
            then()
        }
        self.sheet = sheet
        shown = model
        top.present(sheet, animated: true)
        model.start()
    }

    /// Puts what was selected into the agent's message, if it is still the one that answered. False
    /// when it isn't, or the message is another's. A notice says so.
    private func quote(_ text: String?, for agent: FrontProgram, _ server: ServerConnection, _ place: AnswerPlace, known: Bool) -> Bool {
        guard known || server.agent(in: place.block) == agent else {
            Notice.shared.show(AnswerCopy.movedOn)
            return false
        }
        guard let text, !text.allSatisfy(\.isWhitespace) else { return true }
        guard let app = appWindow?.app else { return false }
        let key = TerminalHostPool.Key(server: server.id, session: server.session(holding: place.block) ?? place.session, block: place.block)
        switch app.compose.add(DraftItem(pieces: [.quote(text)]), for: agent, to: key) {
        case .added: return true
        case .notReady: Notice.shared.show("Couldn't add the text. Try again in a moment.")
        case .otherAgent: Notice.shared.show(Messages.composeForAnother)
        }
        return false
    }

    /// The app is locked: the text goes, and its sheet, before anyone looks again.
    func locked() {
        shown?.close()
        if let sheet { Self.dismiss(sheet, animated: false) }
    }

    /// By the one that shows it, so a question about a link goes with it. A computer can refuse while the
    /// sheet still comes up, and UIKit takes no dismissal before it is there.
    static func dismiss(_ sheet: UIViewController, animated: Bool) {
        let go = { [weak sheet] in sheet?.presentingViewController?.dismiss(animated: animated) }
        if sheet.isBeingPresented, let coming = sheet.transitionCoordinator {
            coming.animate(alongsideTransition: nil) { _ in go() }
        } else {
            go()
        }
    }
}
