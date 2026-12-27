import RexKit
import SwiftUI
import UIKit

/// Recent Messages for one pane (docs/terminal.md, Recent Messages). Set by `PaneView`.
struct PaneMessages {
    let list: RecentMessages
    /// The agent in front now, nil when that isn't known for certain (`agentInFront`).
    let agent: @MainActor () -> FrontProgram?
    /// A message arrived.
    let sent: @MainActor (String) -> Void
    /// Adds a message to the pane's draft. Nothing is sent.
    let add: @MainActor (String) -> Void
}

extension PaneMessages {
    init(model: AppModel, server: ServerConnection, sessionID: String, blockID: String) {
        self.init(list: model.messages, agent: { [weak server] in server?.agentInFront(blockID) },
                  sent: { [weak model, id = server.id] in model?.messages.sent($0, to: id) },
                  add: { [weak model, weak server] text in
            // The pane whose + was tapped, wherever its tab is now, and no other.
            guard let model, let server, model.server(server.id) === server,
                  let session = server.session(holding: blockID) ?? (server.synced ? nil : sessionID) else {
                return Notice.shared.show(Messages.paneClosed, style: .neutral)
            }
            model.compose.add(DraftItem(pieces: [.text(text)]), to: .init(server: server.id, session: session, block: blockID), show: .open)
        })
    }
}

/// One message on its way, until it is known whether it is listed. Made as Send is tapped, for
/// the agent in front then. Once it is excluded it stays so.
@MainActor
final class SentNote {
    private let text: String
    private let messages: PaneMessages?
    private let agent: FrontProgram?
    private var asked = false, excluded = false

    init(_ text: String, _ messages: PaneMessages?) {
        self.text = text
        self.messages = messages
        agent = messages?.agent()
    }

    /// A write of it is about to leave, or to be tried again: the same agent must be there each
    /// time. Agents ask for bracketed paste; a password prompt never does.
    func leaves(bracketedPaste: Bool) {
        asked = true
        if !bracketedPaste || agent == nil || messages?.agent() != agent { excluded = true }
    }

    /// Only one that arrived whole is listed.
    func ended(_ delivery: TerminalStream.Delivery) {
        if asked, !excluded, delivery == .delivered { messages?.sent(text) }
    }
}

extension TerminalHost {
    /// + shows for the messages too, from the moment there are any.
    func showsMessages() { keyBar.compose.hasMessages = messages?.list.log.isEmpty == false }

    /// Compose's +: the attach menu, then Recent Messages… while there are any.
    func composeMenu() -> UIMenu {
        let attach = files?.menu().children ?? []
        guard messages?.list.log.isEmpty == false else { return UIMenu(children: attach) }
        let row = UIAction(title: "Recent Messages…", image: UIImage(systemName: "clock.arrow.circlepath")) { [weak self] _ in
            self?.showRecentMessages()
        }
        return UIMenu(children: attach + [UIMenu(options: .displayInline, children: [row])])
    }

    /// The list, as a sheet. It takes the keyboard as any sheet does and gives it back when it goes;
    /// only then is the picked message added, at the end of this pane's draft.
    func showRecentMessages() {
        guard let messages, var top = window?.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        guard !(top is RecentMessagesScreen) else { return }
        messages.list.tidy()
        let record = KeyboardRecord.capture(self)
        var picked: String?
        weak var sheet: RecentMessagesScreen?
        let list = RecentMessagesList(messages: messages.list, theme: theme, pick: {
            picked = $0
            sheet?.dismiss(animated: true)
        }, done: { sheet?.dismiss(animated: true) })
        let screen = RecentMessagesScreen(rootView: list)
        screen.sheetPresentationController?.detents = [.medium(), .large()]
        screen.onGone = { [weak self] in
            if let self {
                // Another pane may be in front by now.
                if self.isActive { self.retakeKeyboard(record) }
                self.showDraft()
            }
            if let picked { messages.add(picked) }
        }
        sheet = screen
        top.present(screen, animated: true)
    }
}
