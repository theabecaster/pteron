import Foundation
import RexKit

/// A close question as it was asked: what it closes, on which connection, and the facts its words
/// said. Its answer closes something only while all of that still holds
/// (docs/architecture.md, Close questions).
struct CloseQuestion: Equatable {
    enum Target: Equatable {
        case session
        case tab(String)
        /// Close Other Tabs: exactly these tabs, beside the one that stays.
        case tabs([String], keeping: String)
        case pane(String)
        /// Close Other Panes: exactly these panes of `tab`, beside the one that stays.
        case panes([String], keeping: String, tab: String)

        /// "Couldn't close the tab."
        var noun: String {
            switch self {
            case .session: "session"
            case .tab: "tab"
            case .tabs: "tabs"
            case .pane: "pane"
            case .panes: "panes"
            }
        }
    }

    /// What the question says. Nothing else that changes makes it untrue: a tab's title isn't here.
    enum Words: Equatable {
        case session(name: String)
        case tab(CloseTabAsk)
        /// Panes or other tabs: how many, and whether an agent runs in one of them.
        case several(Int, agent: Bool)
    }

    struct Facts: Equatable {
        var words: Words
        /// Every pane that would close.
        var panes: Set<String>
        /// No agent is known in them, and one of them couldn't be asked.
        var agentsUnread = false
    }

    /// Why an answer closes nothing.
    enum Refusal: Equatable {
        /// It was asked on an earlier connection.
        case dropped
        /// What the computer holds now isn't known: it hasn't been read on this connection, or
        /// not since it changed, or there is no connection.
        case unread
        /// What it asked about is gone, or its words are no longer true.
        case changed
    }

    var session: String
    var target: Target
    /// The connection it was asked on (`ServerConnection.connectionSerial`).
    var serial: Int
    var facts: Facts

    /// Nil: the answer may close what was asked about.
    /// - Parameters:
    ///   - now: the same facts as they are now, nil when the target is gone.
    ///   - read: the tabs and agents have been read on the present connection, and the session's
    ///     layout since its last change.
    func refusal(now: Facts?, serial: Int, read: Bool) -> Refusal? {
        guard serial == self.serial else { return .dropped }
        guard read, now?.agentsUnread != true else { return .unread }
        // A pane that closed meanwhile matters only where the words count it.
        guard let now, now.words == facts.words, now.panes.isSubset(of: facts.panes) else { return .changed }
        return nil
    }
}

extension ServerConnection {
    /// How long an answer waits for a read that is under way, such as the layout after an event.
    private static let closeWait: Duration = .seconds(3)

    /// The question about `target`, as it is put up now with `words`, by default those true now.
    func closeQuestion(_ sid: String, _ target: CloseQuestion.Target, says words: CloseQuestion.Words? = nil) -> CloseQuestion {
        let now = closeFacts(sid, target)
        return CloseQuestion(session: sid, target: target, serial: connectionSerial,
                             facts: .init(words: words ?? now?.words ?? .several(0, agent: false), panes: now?.panes ?? []))
    }

    /// Whether the answer to `q` may close what it asked about. What isn't known while the
    /// computer is connected is waited for, a moment at most. When it may not, a notice says why.
    /// - Parameter begun: some of what was asked about has closed already.
    func mayClose(_ q: CloseQuestion, begun: Bool = false) async -> Bool {
        var refusal = closeRefusal(q)
        if refusal == .unread, control.state == .connected {
            readForClose(q)
            let end = ContinuousClock.now + Self.closeWait
            while refusal == .unread, control.state == .connected, ContinuousClock.now < end {
                try? await Task.sleep(for: .milliseconds(20))
                refusal = closeRefusal(q)
            }
        }
        guard let refusal else { return true }
        let what = begun ? "close all the \(q.target.noun)" : "close the \(q.target.noun)", name = config.name
        let connected = control.state == .connected
        let text = switch refusal {
        case .changed: Messages.closeChanged(q.target.noun, begun: begun)
        case _ where !connected: Messages.couldNot(what, RexError.unsent("not connected"), computer: name)
        case .dropped: Messages.couldNot(what, RexError.local("connection lost"), computer: name)
        case .unread: Messages.closeUnread(what, computer: name)
        }
        Notice.shared.show(text)
        return false
    }

    /// Why the answer to `q` may close nothing at this moment.
    func closeRefusal(_ q: CloseQuestion) -> CloseQuestion.Refusal? {
        let sid = q.session
        // A session that isn't listed is gone: there is nothing of it to read.
        let read = views[sid] != nil && layoutKnown(sid) || !sessions.contains { $0.id == sid }
        return q.refusal(now: closeFacts(sid, q.target), serial: connectionSerial, read: agentStatesKnown && read)
    }

    /// Asks again for what the answer to `q` needs and nothing is reading, as after a read that failed.
    private func readForClose(_ q: CloseQuestion) {
        guard agentsCurrent else {
            if !syncing, !waking { scheduleResync(after: 0) }
            return
        }
        if views[q.session] == nil || !layoutKnown(q.session), viewReads == 0 { refreshView(q.session) }
        for b in views[q.session]?.windows.flatMap(\.allBlocks) ?? [] where q.facts.panes.contains(b.id) && statusesUnread(b) {
            rereadStatuses(q.session, b.id, isNew: true)
        }
    }

    /// Whether an agent runs in the pane isn't known: its status records weren't read. A plain
    /// shell's were, and there are none; another creator's pane runs no program.
    private func statusesUnread(_ b: BlockInfo) -> Bool {
        b.isShell && knownMeta[b.id]?.contains(.statuses) != true
    }

    /// The tab is in its session, not on its way to another or kept on screen after it left
    /// (`TabTransfer`, `LeavingTab`, `TabArrival`).
    private func stays(_ wid: String, in sid: String) -> Bool {
        leaving[wid] == nil && transfers[wid] == nil && (arrivals[wid].map { $0.to == sid } ?? true)
    }

    /// What a question about `target` would say now. Nil when it, or the one that stays, is gone.
    private func closeFacts(_ sid: String, _ target: CloseQuestion.Target) -> CloseQuestion.Facts? {
        guard let entry = sessions.first(where: { $0.id == sid }), let view = views[sid] else { return nil }
        func facts(_ blocks: [BlockInfo], _ words: (_ agent: Bool) -> CloseQuestion.Words) -> CloseQuestion.Facts {
            let agent = blocks.contains { holdsAgent($0.id) }
            return .init(words: words(agent), panes: Set(blocks.map(\.id)), agentsUnread: !agent && blocks.contains(where: statusesUnread))
        }
        func tab(_ id: String) -> WindowInfo? { stays(id, in: sid) ? view.window(id) : nil }
        switch target {
        case .session:
            return .init(words: .session(name: entry.label), panes: Set(view.windows.flatMap(\.allBlocks).map(\.id)))
        case .tab(let id):
            guard let blocks = tab(id)?.allBlocks else { return nil }
            return facts(blocks) { .tab(CloseTabAsk(panes: blocks.count, agent: $0)) }
        case .tabs(let ids, let kept):
            guard tab(kept) != nil else { return nil }
            let asked = Set(ids)
            let tabs = view.windows.filter { asked.contains($0.id) && stays($0.id, in: sid) }
            return facts(tabs.flatMap(\.allBlocks)) { .several(tabs.count, agent: $0) }
        case .pane(let id):
            guard let b = view.windows.lazy.compactMap({ $0.block(id) }).first else { return nil }
            return facts([b]) { .several(1, agent: $0) }
        case .panes(let ids, let kept, let wid):
            guard let blocks = tab(wid)?.allBlocks, blocks.contains(where: { $0.id == kept }) else { return nil }
            let asked = Set(ids)
            let panes = blocks.filter { asked.contains($0.id) }
            return facts(panes) { .several(panes.count, agent: $0) }
        }
    }
}
