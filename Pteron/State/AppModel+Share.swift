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
        share.place = { [weak self] in self?.sharePlace($0, picked: $1) ?? .unknown }
        share.redacts = { [prefs] in prefs.requireFaceID }
        share.whenOpen = { [lock] in lock.whenOpen(.share, $0) }
        share.show = { [weak self] key in
            guard let self, let server = self.server(key.server) else { return false }
            return self.window(holding: key.block, tab: nil, on: server).openPane(server, session: key.session, window: nil, block: key.block)
        }
        share.ask = { [weak self] in self?.pickAgent(for: $0) }
        guard share.isOn else { return }
        // Shared beside the app (iPad, the open Duo): it doesn't come to the front then.
        var token: Int32 = 0
        notify_register_dispatch(ShareBox.addedNote, &token, .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // In the background the return looks.
                if let self, UIApplication.shared.applicationState != .background { self.share.look() }
            }
        }
    }

    /// A name, a place or an agent the share sheet lists may have changed. In a launch the system
    /// made in the background nothing is known, and the list stays as it is.
    func shareListMayHaveChanged() {
        if mayConnect { share.agentsChanged() }
    }

    static func shareMachine(_ s: ServerConnection) -> ShareTargets.Machine {
        let id = s.id.uuidString, name = s.config.name
        guard s.agentStatesKnown else { return .init(id: id, name: name, rows: nil) }
        let now = Date()
        var rows = s.currentAgentKeys().compactMap { key -> ShareTargets.Row? in
            let meta = s.currentMeta(key.blockID), view = s.views[key.sessionID]
            guard !key.exited, !shellInFront(meta) else { return nil }
            let place = [view?.label ?? "", WindowTitle.still(view?.window(key.windowID).map { WindowTitle.of($0, server: s) })]
            return ShareTargets.Row(server: id, serverName: name, session: key.sessionID, window: key.windowID, block: key.blockID,
                                    kind: key.kind?.rawValue, symbol: key.kind?.symbol ?? "cpu",
                                    name: shareName(meta, key.kind),
                                    place: place.filter { !$0.isEmpty }.joined(separator: " › "),
                                    pid: meta?.foregroundPID, program: meta?.foreground, seen: now)
        }
        // Two of one name in a tab: the pane's title tells them apart, as in the sidebar, or else
        // the pane's place, as in the menus.
        for twins in Dictionary(grouping: rows.indices, by: { [rows[$0].window, rows[$0].name] }).values where twins.count > 1 {
            let titles = twins.map { WindowTitle.condense(WindowTitle.still(s.currentMeta(rows[$0].block)?.title)) }
            for (i, title) in zip(twins, titles) {
                let panes = s.views[rows[i].session]?.window(rows[i].window)?.orderedBlockIDs ?? []
                let own = !title.isEmpty && titles.count(where: { $0 == title }) == 1
                rows[i].place += " › " + (own ? title : "Pane \((panes.firstIndex(of: rows[i].block) ?? 0) + 1)")
            }
        }
        return .init(id: id, name: name, rows: rows)
    }

    private static func shareName(_ meta: BlockMeta?, _ kind: AgentKind?) -> String {
        kind?.displayName ?? meta?.topStatus?.app ?? "Program"
    }

    /// A shell would run what an agent reads, whatever title or status an agent left behind.
    private static func shellInFront(_ meta: BlockMeta?) -> Bool { meta?.foreground.map(ProcessNames.isShell) ?? false }

    /// That very run of the agent (`FrontProgram`) in the same pane, wherever its tab is now, by a
    /// full read on this connection. In doubt the person picks. `picked`: they just did, from what
    /// ran here, so a computer that names no process is as good as it gets.
    func sharePlace(_ row: ShareTargets.Row, picked: Bool = false) -> ShareIntake.Place {
        guard let id = UUID(uuidString: row.server), let server = server(id) else { return .removed }
        guard server.programsKnown, server.agentsCurrent, !server.unreadStates.contains(row.block),
              !server.transferring.contains(row.block), let place = Self.draftPlace(server) else { return .unknown }
        guard let session = place.session(row.block) else {
            // It may be on its way to another session.
            return place.whole && place.sessions.allSatisfy(server.layoutKnown) ? .gone(.paneClosed) : .unknown
        }
        // A pane that closed stays in its session's view until that is read again.
        guard server.layoutKnown(session) else { return .unknown }
        // An event for the pane was dropped and it is read again: `agentsKnown` comes after that.
        let known = server.knownMeta[row.block]?.contains(.foreground) == true
        guard known || !server.isReadingMeta(row.block) else { return .unknown }
        guard let meta = server.currentMeta(row.block), meta.hasAgent, !meta.exited, !Self.shellInFront(meta),
              meta.agentKind?.rawValue == row.kind else { return .gone(.agentEnded) }
        guard known, picked || (row.pid != nil && meta.foregroundPID != nil) else { return .gone(.unsure) }
        guard FrontProgram(meta) == FrontProgram(row),
              // Without a process its name is all that tells one unknown agent from another.
              row.pid != nil || Self.shareName(meta, meta.agentKind) == row.name else { return .gone(.agentEnded) }
        return .here(.init(server: id, session: session, block: row.block))
    }

    /// Send To, for an item whose agent is gone: the agents of the same computer. For one that never
    /// had an agent, the person picks the computer first where there are several.
    private func pickAgent(for item: SharedItem) {
        guard var top = front.uiWindow?.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        if let target = item.target {
            if let id = UUID(uuidString: target.server), let server = server(id) { pickAgent(for: item, on: server, over: top) }
            return
        }
        let computers = servers.filter { !$0.isSample && $0.agentStatesKnown }
        guard !computers.isEmpty else { return Notice.shared.show(Messages.sharedNobody, style: .neutral) }
        if computers.count == 1 { return pickAgent(for: item, on: computers[0], over: top) }
        let ask = UIAlertController(title: "Send To", message: nil, preferredStyle: .alert)
        for s in computers {
            ask.addAction(UIAlertAction(title: s.config.name, style: .default) { [weak self, weak top] _ in
                if let self, let top { self.pickAgent(for: item, on: s, over: top) }
            })
        }
        ask.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        top.present(ask, animated: true)
    }

    private func pickAgent(for item: SharedItem, on server: ServerConnection, over top: UIViewController) {
        weak var sheet: DraftTargetScreen?
        let list = DraftTargetList(
            server: server, theme: prefs.theme,
            agents: { [weak self] in self?.ports.draftTargets(server, port: item.target?.block ?? "") ?? [] },
            isNew: { [weak self] in self?.results.isNew($0, on: server) ?? false },
            choose: { [weak self] agent in
                guard let self, let screen = sheet, !screen.saving else { return true }
                guard self.ports.isThere(agent, on: server) else { return false }
                // Connected again, and its agents aren't all read yet.
                guard let rows = Self.shareMachine(server).rows else {
                    Notice.shared.show(Messages.notReached(server.config.name), style: .neutral)
                    return false
                }
                guard let row = rows.first(where: { $0.block == agent.key.blockID }) else {
                    Notice.shared.show(Messages.agentNotRunning, style: .neutral)
                    return false
                }
                screen.saving = true
                Task {
                    // The list goes only once the choice is on disk.
                    if await self.share.pick(row, for: item.id) { screen.dismiss(animated: true) }
                    screen.saving = false
                }
                return true
            },
            cancel: { sheet?.dismiss(animated: true) },
            delete: (item.files.count == 1 ? "Delete \(item.files[0].name)" : "Delete What You Shared", { [weak self] in
                guard let self, let screen = sheet, !screen.saving else { return }
                screen.saving = true
                Task {
                    if await self.share.delete(item.id) { screen.dismiss(animated: true) }
                    screen.saving = false
                }
            }))
        let host = DraftTargetScreen(rootView: AnyView(list.environment(self).environment(prefs)))
        host.sheetPresentationController?.detents = [.medium(), .large()]
        sheet = host
        top.present(host, animated: true)
    }
}

private extension FrontProgram {
    /// The one in front when the row was made.
    init(_ row: ShareTargets.Row) {
        var meta = BlockMeta()
        meta.foregroundPID = row.pid
        meta.foreground = row.program
        self.init(meta)
    }
}
