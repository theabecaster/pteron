import RexKit
import SwiftUI

/// A pane's way to the changes in its folder (docs/changes.md): the sheet, and the keyboard it
/// takes and gives back.
@MainActor
final class PaneChanges {
    let server: ServerConnection
    var sessionID: String
    let blockID: String
    weak var view: TerminalHost?
    private weak var sheet: UIViewController?
    /// What the sheet shows, while it is up.
    private(set) weak var model: ChangesModel?

    init(server: ServerConnection, sessionID: String, blockID: String) {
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
        let record = KeyboardRecord.capture(view)
        let model = ChangesModel(computer: server.config.name, channel: server.changes,
                                 pane: { [weak self, sessionID, blockID] in (self?.sessionID ?? sessionID, blockID) },
                                 facts: { [weak server, blockID] in
                                     .init(online: server?.phase == .online, paneOpen: server?.meta[blockID]?.exited != true)
                                 })
        var close: () -> Void = {}
        let sheet = PaneSheet(rootView: ChangesScreen(model: model, prefs: server.prefs) { close() })
        close = { [weak sheet] in sheet?.dismiss(animated: true) }
        sheet.modalPresentationStyle = .pageSheet
        sheet.sheetPresentationController?.detents = [.large()]
        sheet.onGone = { [weak view] in
            model.stop()
            view?.retakeKeyboard(record)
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
