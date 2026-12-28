import RexKit
import SwiftUI
import UIKit

/// Mark Up Page's way from the browser to an agent's draft (docs/terminal.md, Mark Up Page). It
/// only adds to a draft; the person sends it from Compose.
extension PortActions {
    /// The open browser's Mark Up Page, for a page of a pane's port.
    func markup(_ server: ServerConnection, block: String) -> PreviewBrowser.Markup {
        PreviewBrowser.Markup(
            offered: { [weak self, weak server] in
                guard let self, let server else { return false }
                return !self.draftTargets(server, port: block).isEmpty
            },
            send: { [weak self, weak server] page, screen, browser in
                guard let self, let server else { return }
                self.pickAgent(for: page, server, port: block, over: screen, from: browser)
            })
    }

    /// The computer's agents, the likeliest one for a page of `port`'s pane first (`AgentGuess`).
    func draftTargets(_ server: ServerConnection, port: String) -> [DraftTarget] {
        let keys = server.currentAgentKeys().filter { !$0.exited }
        func place(_ block: String, _ session: String, _ tab: String) -> AgentGuess.Place {
            // Another computer's folder of the same name is another folder.
            let local = server.blockInfo(session: session, block: block).map(server.isLocal) ?? false
            return .init(block: block, session: session, tab: tab, folder: local ? server.currentMeta(block)?.pwd : nil)
        }
        let session = server.session(holding: port) ?? ""
        let tab = server.views[session]?.windowContaining(block: port)?.id ?? ""
        let recent = (model?.recentTabs ?? []).filter { $0.serverID == server.id }.map(\.windowID)
        let order = AgentGuess.order(keys.map { place($0.blockID, $0.sessionID, $0.windowID) },
                                     port: place(port, session, tab), recent: recent)
        // The run its row shows, like the row itself.
        return order.compactMap { p in keys.first { $0.blockID == p.block } }
            .map { DraftTarget(key: $0, front: FrontProgram(server.meta[$0.blockID])) }
    }

    /// Send To. `browser` is nil once the page is closed: the list is back because the agent
    /// picked there couldn't take the page after all.
    private func pickAgent(for page: MarkedPage, _ server: ServerConnection, port: String, over screen: UIViewController,
                           from browser: PreviewBrowser?) {
        guard let model else { return }
        weak var sheet: DraftTargetScreen?
        let list = DraftTargetList(
            server: server, theme: model.prefs.theme,
            agents: { [weak self] in self?.draftTargets(server, port: port) ?? [] },
            isNew: { [weak model] in model?.results.isNew($0, on: server) ?? false },
            choose: { [weak self, weak browser, weak screen] agent in
                guard let self, let sheet else { return false }
                guard self.isThere(agent, on: server) else { return false }
                sheet.onGone = nil
                // Only then, when the draft is the next thing on screen: the agent is looked at again.
                let below = browser?.presentingViewController ?? screen
                let then: () -> Void = { [weak self, weak below] in
                    guard let self, !self.addToDraft(page, of: agent, on: server) else { return }
                    // The picture is still here, for another agent.
                    if let below { self.pickAgent(for: page, server, port: port, over: below, from: nil) }
                }
                if let browser { browser.close(returningKeyboard: false, then: then) } else { sheet.dismiss(animated: true, completion: then) }
                return true
            },
            cancel: { sheet?.dismiss(animated: true) })
        let host = DraftTargetScreen(rootView: AnyView(list.environment(model).environment(model.prefs)))
        host.sheetPresentationController?.detents = [.medium(), .large()]
        host.onGone = { [weak screen] in (screen as? PageMarkup)?.resume() }
        sheet = host
        #if DEBUG
        host.pickFirst = { if let first = list.agents().first { NSLog("PORTS_TEST picked %@", "\(list.choose(first))") } }
        #endif
        screen.present(host, animated: true)
    }

    /// That very run of the agent is in its pane, by the newest word of it. If not, or if that
    /// isn't known now, a notice says so.
    func isThere(_ agent: DraftTarget, on server: ServerConnection) -> Bool {
        let now = server.currentMeta(agent.key.blockID), why: String
        if model?.server(server.id) !== server || !server.programsKnown {
            why = Messages.notReached(server.config.name)
        } else if server.session(holding: agent.key.blockID) == nil {
            why = Messages.agentPaneClosed
        } else if now?.hasAgent != true || now?.exited == true || now?.agentKind != agent.key.kind || FrontProgram(now) != agent.front {
            why = Messages.agentNotRunning
        } else {
            return true
        }
        Notice.shared.show(why, style: .neutral)
        return false
    }

    /// Opens the agent's pane and adds the page to its draft, with Compose open on it. False when
    /// it can't take the page: nothing was added, and a notice says why.
    func addToDraft(_ page: MarkedPage, of agent: DraftTarget, on server: ServerConnection) -> Bool {
        guard isThere(agent, on: server) else { return false }
        let block = agent.key.blockID
        guard let model, let session = server.session(holding: block),
              model.window(holding: block, tab: nil, on: server).openPane(server, session: session, window: nil, block: block) else {
            Notice.shared.show(Messages.agentPaneClosed, style: .neutral)
            return false
        }
        guard let file = try? FileStaging.stage(data: page.png, as: "page.png") else {
            Notice.shared.show("Couldn't save the picture on this \(DeviceWord.current).")
            return false
        }
        // The blank line is where the person says what is wrong.
        let item = DraftItem(pieces: [.text(page.address + "\n\n"), .file(file)])
        guard model.compose.add(item, to: .init(server: server.id, session: session, block: block), show: .open) else {
            FileStaging.discard([file])
            return false
        }
        return true
    }
}
