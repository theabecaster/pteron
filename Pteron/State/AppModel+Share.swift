import GlanceModel
import notify
import RexKit
import SwiftUI
import UIKit

/// Share to Pteron, the app's side (docs/architecture.md): which agents the share sheet lists,
/// where an item's agent is now, and the list to pick another from.
extension AppModel {
    func connectShare() {
        share.machines = { [weak self] in
            // The sample computer's agents are made up: nothing real goes to them.
            (self?.servers ?? []).filter { !$0.isSample }.map(Self.shareMachine)
        }
        share.recent = { [weak self] in (self?.recentTabs ?? []).map(\.windowID) }
        share.place = { [weak self] in self?.sharePlace($0) ?? .unknown }
        share.show = { [weak self] key in
            guard let self, let server = self.server(key.server) else { return false }
            return self.openPane(server, session: key.session, window: nil, block: key.block)
        }
        share.ask = { [weak self] in self?.pickAgent(for: $0) }
        guard GlanceWriter.Mode.current() == .live(only: nil) else { return }
        // Shared beside the app (iPad, the open Duo): it doesn't come to the front then.
        var token: Int32 = 0
        notify_register_dispatch(ShareBox.addedNote, &token, .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // In the background the return looks.
                if let self, UIApplication.shared.applicationState != .background { self.share.look() }
            }
        }
    }

    static func shareMachine(_ s: ServerConnection) -> ShareTargets.Machine {
        let id = s.id.uuidString, name = s.config.name
        guard s.agentStatesKnown else { return .init(id: id, name: name, rows: nil) }
        let now = Date()
        return .init(id: id, name: name, rows: s.currentAgentKeys().filter { !$0.exited }.map { key -> ShareTargets.Row in
            let view = s.views[key.sessionID]
            let place = [view?.label ?? "", view?.window(key.windowID).map { WindowTitle.of($0, server: s) } ?? ""]
            return ShareTargets.Row(server: id, serverName: name, session: key.sessionID, window: key.windowID, block: key.blockID,
                                    kind: key.kind?.rawValue, symbol: key.kind?.symbol ?? "cpu",
                                    name: key.kind?.displayName ?? s.currentMeta(key.blockID)?.topStatus?.app ?? "Program",
                                    place: place.filter { !$0.isEmpty }.joined(separator: " › "), seen: now)
        })
    }

    /// The same agent in the same pane, wherever its tab is now, by a full read on this
    /// connection. Another program there gets nothing: a shell would run what an agent reads.
    func sharePlace(_ row: ShareTargets.Row) -> ShareIntake.Place {
        guard let id = UUID(uuidString: row.server), let server = server(id) else { return .removed }
        guard server.programsKnown, server.agentsCurrent, !server.unreadStates.contains(row.block),
              let place = Self.draftPlace(server) else { return .unknown }
        guard let session = place.session(row.block) else { return place.whole ? .gone(.paneClosed) : .unknown }
        guard let meta = server.currentMeta(row.block), meta.hasAgent, !meta.exited, meta.agentKind?.rawValue == row.kind else { return .gone(.agentEnded) }
        return .here(.init(server: id, session: session, block: row.block))
    }

    /// Send To, for an item whose agent is gone: the agents of the same computer.
    private func pickAgent(for item: SharedItem) {
        guard let id = UUID(uuidString: item.target.server), let server = server(id),
              var top = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                  .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        weak var sheet: DraftTargetScreen?
        let list = DraftTargetList(
            server: server, theme: prefs.theme,
            agents: { [weak self] in self?.ports.draftTargets(server, port: item.target.block) ?? [] },
            isNew: { [weak self] in self?.results.isNew($0, on: server) ?? false },
            choose: { [weak self] agent in
                guard let self, self.ports.isThere(agent, on: server),
                      let row = Self.shareMachine(server).rows?.first(where: { $0.block == agent.key.blockID }) else { return false }
                sheet?.dismiss(animated: true) { self.share.send(item.id, to: row) }
                return true
            },
            cancel: { sheet?.dismiss(animated: true) },
            delete: (item.files.count == 1 ? "Delete \(item.files[0].name)" : "Delete What You Shared", { [weak self] in
                self?.share.delete(item.id)
                sheet?.dismiss(animated: true)
            }))
        let host = DraftTargetScreen(rootView: AnyView(list.environment(self).environment(prefs)))
        host.sheetPresentationController?.detents = [.medium(), .large()]
        sheet = host
        top.present(host, animated: true)
    }
}
