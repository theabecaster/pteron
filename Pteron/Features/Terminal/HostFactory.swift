import Foundation
import RexKit

/// Makes the terminal of a pane with everything of the app it needs, for a view that shows it
/// (`PaneHostView`) or before there is one (`TerminalHostPool.openAhead`).
@MainActor
struct HostFactory {
    let server: ServerConnection
    let sessionID: String
    let blockID: String
    weak var model: AppModel?
    weak var pool: TerminalHostPool?
    let prefs: Prefs
    let theme: TermTheme
    /// The window it is made in, for as long as no window shows it (`TerminalHost.windowPanes`).
    weak var appWindow: WindowModel?

    /// `ahead`: for a pane nobody looks at yet (`TerminalHost.isAhead`).
    func make(ahead: Bool) -> TerminalHost {
        let block = server.blockInfo(session: sessionID, block: blockID)
        let stream = TerminalStream(control: server.control, sessionID: sessionID, blockID: blockID, creator: block?.creator ?? "",
                                    echoGate: server.echoGate, syncCalls: server.syncCalls)
        stream.showsNotices(computer: server.config.name, keymap: server.keymap)
        // Where the server moves tabs, a close may be another client's move (docs/terminal.md,
        // A tab that moves).
        stream.closesMayBeMoves = { [weak server] in server?.capabilities.paneSupport.has(.transferTab) == true }
        let host = TerminalHost(stream: stream, sizing: prefs.sizing, face: model?.fonts.face, waitsForFont: model?.fonts.waiting ?? false,
                                fontSize: prefs.fontSize, theme: theme, ahead: ahead)
        host.keymap = server.keymap
        // Nobody knows while the connection is down, except that cellular is slow.
        host.early.linkIsSlow = { [weak server] in
            guard let control = server?.control else { return nil }
            if control.linkIsSlow { return true }
            // Quick answers on cellular say nothing of how much it carries: the pane sees whether its history is late.
            return control.state == .connected && !control.onExpensivePath ? false : nil
        }
        // Read when the pane checks its fit (`TerminalHost.checkFit`), never per frame.
        // Through the session the stream goes through now: a tab can move to another session.
        host.blockOwner = { [weak server, weak stream, blockID] in
            guard let stream else { return nil }
            return server?.views[stream.sessionID]?.windowContaining(block: blockID)?.block(blockID)?.owner
        }
        // The connection log's lines about this pane go the way the connection's own notes do.
        host.note = { [weak server] in server?.control.onNote?($0) }
        // For as long as the host lives: a parked pane still hears who has it. Again after its
        // tab moved (`TerminalHost.moved(to:)`): one observer for the pane, never two.
        let observe: @MainActor (TerminalHost) -> Void = { [weak server, blockID] host in
            guard let server else { return }
            server.ownerChanges.observe(block: blockID) { [weak host] change in
                guard let host else { return false }
                host.ownerChanged(change)
                return true
            }
            // Nobody types there yet. Its first showing observes again (`TerminalHost.shownFirst`).
            guard !host.isAhead else { return }
            // The keyboard's aids follow the program in front (`TypingAids`), told only when they change.
            host.term.wantTypingAids(TypingAids.for(server.currentMeta(blockID)))
            server.typingAids.observe(block: blockID) { [weak host] aids in
                guard let host else { return false }
                host.term.wantTypingAids(aids)
                return true
            }
        }
        observe(host)
        host.reobserve = { [weak server, weak host, blockID] in
            guard let server, let host else { return }
            server.ownerChanges.forget(block: blockID)
            server.typingAids.forget(block: blockID)
            observe(host)
        }
        // Read for each key while predicted echo is on (a slow link), never otherwise.
        host.echoContext = { [weak server, blockID] in server?.echoContext(blockID) ?? (nil, false, nil) }
        // Read when compose opens: what its empty field says.
        host.composeContext = { [weak server, blockID] in
            let meta = server?.meta[blockID]
            return (agent: meta?.agentKind, program: meta?.foreground, pwd: meta?.pwd)
        }
        host.composeAgent = { [weak server, blockID] in server?.agent(in: blockID) }
        if let pool {
            host.composeSlot = pool.composeSlots.slot(for: .init(server: server.id, session: sessionID, block: blockID))
            // The key the pane has at the tap: its tab may have moved.
            host.onQuote = { [weak model, weak pool, weak host] text in
                guard let host, let key = pool?.key(of: host) else { return }
                model?.compose.add(DraftItem(pieces: [.quote(text)]), to: key, show: .open)
            }
        }
        if let model { host.messages = PaneMessages(model: model, server: server, sessionID: sessionID, blockID: blockID) }
        // A file viewer or a plugin's pane has no program to send a file to: no attach key, no drops.
        if block?.isShell != false { host.files = PaneFiles(server: server, sessionID: sessionID, blockID: blockID) }
        // The window that shows the pane, which may be another than the one it was made in.
        let place: @MainActor () -> WindowModel? = { [weak host, weak appWindow] in host?.windowPanes?.appWindow ?? appWindow }
        if block?.isShell == false {
            host.blockActions = PaneBlockActions(server: server, sessionID: sessionID, blockID: blockID) { [weak stream, id = server.id, sessionID, blockID] a in
                // Through the session the stream goes through now, as above.
                let sessionID = stream?.sessionID ?? sessionID
                place()?.palette.runServer(id, name: a.name, args: nil, title: a.title,
                                             target: GoToTarget(serverID: id, sessionID: sessionID, windowID: "", blockID: blockID))
            }
        }
        host.share = PaneShare(server: server, sessionID: sessionID, blockID: blockID)
        host.changes = PaneChanges(server: server, sessionID: sessionID, blockID: blockID, compose: model?.compose)
        host.ports = PanePorts(server: server, sessionID: sessionID, blockID: blockID)
        host.ports?.typed = { [weak model] text, browser in model?.ports.go(text, from: browser) }
        #if DEBUG
        host.ports?.testModel = model
        #endif
        host.ports?.shared = { [weak model, weak server, blockID] link in
            guard let model, let server else { return nil }
            return await model.ports.existingShare(server, block: blockID, link)
        }
        host.ports?.outside = { [weak model, weak server, blockID] port in
            guard let model, let server else { return nil }
            return model.ports.outside(server, block: blockID, port: port)
        }
        host.ports?.markup = { [weak model, weak server, blockID] in
            guard let model, let server else { return nil }
            return model.ports.markup(server, block: blockID)
        }
        host.onUse = { [weak model] in
            model?.awake.acted()
            model?.ahead?.touched()
            // The key bar and the software keyboard are no touch in the window.
            place()?.used()
        }
        host.onInView = { [weak model, id = server.id, blockID] on in
            model?.awake.pane(.init(server: id, block: blockID), inView: on)
        }
        // App-level commands from this pane (hardware keyboard shortcuts, two-finger tap). A pane off
        // screen keeps it, for a late answer that asks for one: it holds no view, and the window weakly.
        host.onCommand = { place()?.perform($0) }
        host.onServerRun = { [weak server, blockID] name, title in
            guard let center = place()?.palette, let server else { return nil }
            return center.keyRun(server, block: blockID, action: name, title: title)
        }
        host.beforeServerRun = { [weak server] in
            if let center = place()?.palette, let server { await center.clearTheWay(server) }
        }
        return host
    }
}
