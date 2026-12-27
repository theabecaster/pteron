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
    func draftTargets(_ server: ServerConnection, port: String) -> [AgentKey] {
        let keys = server.agentKeys.filter { $0.kind != nil && !$0.exited }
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
        return order.compactMap { p in keys.first { $0.blockID == p.block } }
    }

    private func pickAgent(for page: MarkedPage, _ server: ServerConnection, port: String, over screen: UIViewController,
                           from browser: PreviewBrowser) {
        guard let model else { return }
        weak var sheet: UIViewController?
        let list = DraftTargetList(
            server: server, theme: model.prefs.theme,
            agents: { [weak self] in self?.draftTargets(server, port: port) ?? [] },
            choose: { [weak self, weak browser] agent in
                guard let self, let browser, let item = self.addToDraft(page, of: agent, on: server) else { return false }
                browser.close(returningKeyboard: false) { [weak self] in self?.showDraft(item, of: agent, on: server) }
                return true
            },
            cancel: { sheet?.dismiss(animated: true) })
        let host = UIHostingController(rootView: list.environment(model).environment(model.prefs))
        host.sheetPresentationController?.detents = [.medium(), .large()]
        sheet = host
        #if DEBUG
        // `-portsTest` picks the first (testing, PortsTest.swift): no one can tap a list there.
        PortsTest.pick = { if let first = list.agents().first { NSLog("PORTS_TEST picked %@", "\(list.choose(first))") } }
        #endif
        screen.present(host, animated: true)
    }

    /// Adds the page to the draft of the agent as it was listed, before the browser closes. Nil
    /// when that very agent isn't in its pane any more, or the draft can't take the picture:
    /// nothing was added, and a notice says why.
    func addToDraft(_ page: MarkedPage, of agent: AgentKey, on server: ServerConnection) -> DraftItem? {
        guard let model, let session = server.session(holding: agent.blockID),
              server.currentAgentKeys().contains(where: { $0.blockID == agent.blockID && $0.kind == agent.kind && !$0.exited }) else {
            Notice.shared.show("That agent isn't running any more. Choose another.", style: .neutral)
            return nil
        }
        guard let file = try? FileStaging.stage(data: page.png, as: "page.png") else {
            Notice.shared.show("Couldn't save the picture on this \(DeviceWord.current).")
            return nil
        }
        // The blank line is where the person says what is wrong.
        let item = DraftItem(pieces: [.text(page.address + "\n\n"), .file(file)])
        guard model.compose.add(item, to: .init(server: server.id, session: session, block: agent.blockID), show: .quietly) else {
            FileStaging.discard([file])
            return nil
        }
        return item
    }

    /// The agent's pane, with its Compose open on the draft.
    private func showDraft(_ item: DraftItem, of agent: AgentKey, on server: ServerConnection) {
        guard let model, let session = server.session(holding: agent.blockID),
              model.openPane(server, session: session, window: nil, block: agent.blockID) else {
            return Notice.shared.show(Messages.paneClosed, style: .neutral)
        }
        // The same item: it is there already, and only opens.
        model.compose.add(item, to: .init(server: server.id, session: session, block: agent.blockID), show: .open)
    }
}
