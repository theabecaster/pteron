import RexKit
import SwiftUI
import UIKit

/// Recent Messages for one pane (docs/terminal.md, Recent Messages). Set by `PaneView`.
struct PaneMessages {
    let list: RecentMessages
    /// The program in front is an agent now, as far as is known (`MessageRule`).
    let lists: @MainActor () -> Bool
    /// A message arrived.
    let sent: @MainActor (String) -> Void
    /// Adds a message to the pane's draft. Nothing is sent.
    let add: @MainActor (String) -> Void
}

/// One message on its way, until it is known whether it is listed.
@MainActor
final class SentNote {
    private let text: String
    private let messages: PaneMessages?
    private var listed = false

    init(_ text: String, _ messages: PaneMessages?) {
        self.text = text
        self.messages = messages
    }

    /// Its first byte leaves. Agents ask for bracketed paste; a password prompt never does.
    func leaves(bracketedPaste: Bool) { listed = bracketedPaste && messages?.lists() == true }

    /// Only one that arrived whole is listed.
    func ended(_ delivery: TerminalStream.Delivery) {
        if listed, delivery == .delivered { messages?.sent(text) }
    }
}

extension TerminalHost {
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
