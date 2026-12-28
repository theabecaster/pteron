import RexKit
import SwiftUI

/// A pane's way to the changes in its folder (docs/changes.md): the sheet, and the keyboard it
/// takes and gives back.
@MainActor
final class PaneChanges {
    let server: ServerConnection
    var sessionID: String
    let blockID: String
    private let compose: ComposeIntake?
    weak var view: TerminalHost?
    private weak var sheet: UIViewController?
    /// What the sheet shows, while it is up.
    private(set) weak var model: ChangesModel?

    init(server: ServerConnection, sessionID: String, blockID: String, compose: ComposeIntake?) {
        self.compose = compose
        self.server = server
        self.sessionID = sessionID
        self.blockID = blockID
    }

    /// Shows the changes over the pane. False when it can't.
    @discardableResult
    func open() -> Bool {
        guard server.showsChanges(session: sessionID, block: blockID), sheet == nil, let view,
              var top = view.window?.rootViewController else { return false }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let handBack = view.lendKeyboard(), place = PanePlace(view)
        // The key the pane has at that moment: its tab may move while the sheet is up.
        let key = { [weak self, id = server.id, sessionID, blockID] in
            TerminalHostPool.Key(server: id, session: self?.sessionID ?? sessionID, block: blockID)
        }
        let review = compose?.slots.slot(for: key()).review ?? ChangesReview()
        let model = ChangesModel(computer: server.config.name, channel: server.changes, review: review,
                                 pane: { [weak self, sessionID, blockID] in (self?.sessionID ?? sessionID, blockID) },
                                 facts: { [weak server, blockID] in
                                     .init(online: server?.phase == .online, paneOpen: server?.meta[blockID]?.exited != true,
                                           agentKnown: server?.agentStatesKnown == true, agent: server?.agent(in: blockID))
                                 })
        var close: () -> Void = {}
        let sheet = PaneSheet(rootView: ChangesScreen(model: model, prefs: server.prefs) { close() })
        close = { [weak sheet] in sheet?.dismiss(animated: true) }
        sheet.modalPresentationStyle = .pageSheet
        sheet.sheetPresentationController?.detents = [.large()]
        var added: DraftItem?
        model.copy = { UIPasteboard.general.string = $0 }
        model.say = { Notice.shared.show($0, style: .neutral) }
        model.add = { [weak compose, weak sheet] text, agent in
            guard let compose else { return .notReady }
            let item = DraftItem(pieces: [.text(text)])
            let handed = compose.add(item, for: agent, to: key())
            if handed == .added {
                added = item
                sheet?.dismiss(animated: true)
            }
            return handed
        }
        sheet.onGone = { [weak compose] in
            model.stop()
            handBack()
            // The same item: it is in the draft already, so this only opens Compose.
            if let added, place.holds { compose?.add(added, to: key(), show: .open) }
        }
        self.sheet = sheet
        self.model = model
        top.present(sheet, animated: true)
        return true
    }
}

/// The pane menu's Changes row, where the pane's changes can be read. Its own view, so only it
/// follows the pane's program.
struct ChangesMenuItem: View {
    static let title = "Changes…"
    static let symbol = "plus.forwardslash.minus"

    let server: ServerConnection
    let sessionID: String
    let block: String
    let action: () -> Void

    var body: some View {
        if server.showsChanges(session: sessionID, block: block) {
            Button(action: action) { Label(Self.title, systemImage: Self.symbol) }
        }
    }
}
