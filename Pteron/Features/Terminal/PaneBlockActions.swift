import Observation
import RexKit
import SwiftUI
import UIKit

/// What a pane that isn't a shell can do by its own creator's list (`BlockAction`): the key bar's
/// Actions key, and Actions ▸ in the pane menu. The names are its author's; a pick runs on this
/// pane, by its id, and never as a key typed into it, which would act on whatever has the
/// pane's selection by then.
@MainActor
final class PaneBlockActions {
    /// More rows than a menu is good for; the palette lists them all.
    static let most = 60

    let server: ServerConnection
    let sessionID: String
    let blockID: String
    private let perform: (BlockAction) -> Void
    /// The list came or changed: the key bar shows or drops its key.
    var onChange: (() -> Void)?
    /// When the last one was picked (`TerminalHost.paneCopied`).
    private(set) var lastRun: Date?

    init(server: ServerConnection, sessionID: String, blockID: String, perform: @escaping (BlockAction) -> Void) {
        self.server = server
        self.sessionID = sessionID
        self.blockID = blockID
        self.perform = perform
        watch()
    }

    /// Kept over a reconnect, as the list is, so the key doesn't come and go with the connection.
    var actions: [BlockAction] { server.blockActions(server.blockInfo(session: sessionID, block: blockID)) }

    func run(_ a: BlockAction) {
        lastRun = Date()
        perform(a)
    }

    private func watch() {
        withObservationTracking {
            _ = actions
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watch()
                self.onChange?()
            }
        }
    }

    // MARK: The menu

    /// The actions by category, each with its header when there is more than one.
    static func sections(_ actions: [BlockAction]) -> [(title: String, actions: [BlockAction])] {
        var out: [(title: String, actions: [BlockAction])] = []
        for a in actions.prefix(most) {
            if out.last?.title == a.category ?? "" {
                out[out.count - 1].actions.append(a)
            } else {
                out.append((a.category ?? "", [a]))
            }
        }
        return out
    }

    /// Built each time it opens, so an action that is gone isn't in it.
    func menu() -> UIMenu {
        let sections = Self.sections(actions)
        return UIMenu(children: sections.map { s in
            UIMenu(title: sections.count > 1 ? s.title : "", options: .displayInline, children: s.actions.map { a in
                UIAction(title: a.title, subtitle: a.details) { [weak self] _ in self?.run(a) }
            })
        })
    }
}

extension ServerConnection {
    /// What a pane can do besides being typed into. None for a shell, whose Clear Terminal has its
    /// own row, and for a pane the app doesn't draw.
    func blockActions(_ block: BlockInfo?) -> [BlockAction] {
        guard let block, !block.isShell, drawsAsTerminal(block) else { return [] }
        return capabilities.catalog?.actions(creator: block.creator, host: block.hostID,
                                             asks: capabilities.serverRevision >= RexAPI.paneQuestions) ?? []
    }
}

/// Actions ▸ in the pane menu: the key bar's list, for when the keyboard is hidden.
struct PaneActionsMenuItem: View {
    let server: ServerConnection
    let sessionID: String
    let block: String
    let onRun: (BlockAction) -> Void

    var body: some View {
        let sections = PaneBlockActions.sections(server.blockActions(server.blockInfo(session: sessionID, block: block)))
        if !sections.isEmpty {
            Menu {
                ForEach(sections, id: \.title) { s in
                    Section(sections.count > 1 ? s.title : "") {
                        ForEach(s.actions, id: \.name) { a in
                            Button { onRun(a) } label: {
                                Text(a.title)
                                if let d = a.details { Text(d) }
                            }
                        }
                    }
                }
            } label: {
                Label("Actions", systemImage: "list.bullet")
            }
        }
    }
}
