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
    }

    /// Why an answer closes nothing.
    enum Refusal: Equatable {
        /// It was asked on an earlier connection.
        case dropped
        /// What the computer holds isn't known: it hasn't been read on this connection, or there
        /// is no connection.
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
    ///   - read: the tabs and agents have been read on the present connection.
    func refusal(now: Facts?, serial: Int, read: Bool) -> Refusal? {
        guard serial == self.serial else { return .dropped }
        guard read else { return .unread }
        // A pane that closed meanwhile matters only where the words count it.
        guard let now, now.words == facts.words, now.panes.isSubset(of: facts.panes) else { return .changed }
        return nil
    }
}

extension ServerConnection {
    /// How long an answer waits for a read that is under way, such as the layout after an event.
    private static let closeWait: Duration = .seconds(3)

    /// The question about `target`, as it is put up now with `words`.
    func closeQuestion(_ sid: String, _ target: CloseQuestion.Target, says words: CloseQuestion.Words) -> CloseQuestion {
        CloseQuestion(session: sid, target: target, serial: connectionSerial,
                      facts: .init(words: words, panes: closeFacts(sid, target)?.panes ?? []))
    }

    /// Whether the answer to `q` may close what it asked about. A read of it that is under way is
    /// waited for, a moment at most; then what is known decides. When it may not, a notice says why.
    func mayClose(_ q: CloseQuestion) async -> Bool {
        let end = ContinuousClock.now + Self.closeWait
        while control.state == .connected, connectionSerial == q.serial, isReading(q), ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard let refusal = closeRefusal(q) else { return true }
        say(refusal, of: q)
        return false
    }

    /// Whether a series of closes that `q` allowed goes on to `wid`, by what is known already:
    /// the same connection, and no pane there that the question didn't hold.
    func mayGoOn(_ q: CloseQuestion, to wid: String) -> Bool {
        let refusal: CloseQuestion.Refusal
        if connectionSerial != q.serial {
            refusal = .dropped
        } else if views[q.session]?.window(wid)?.allBlocks.allSatisfy({ q.facts.panes.contains($0.id) }) == false {
            refusal = .changed
        } else {
            return true
        }
        say(refusal, of: q, begun: true)
        return false
    }

    /// - Parameter begun: some of what was asked about has closed already.
    private func say(_ refusal: CloseQuestion.Refusal, of q: CloseQuestion, begun: Bool = false) {
        let what = begun ? "close all the \(q.target.noun)" : "close the \(q.target.noun)", name = config.name
        let connected = control.state == .connected
        let text = switch refusal {
        case .changed: Messages.closeChanged(q.target.noun, begun: begun)
        case _ where !connected: Messages.couldNot(what, RexError.unsent("not connected"), computer: name)
        case .dropped: Messages.couldNot(what, RexError.local("connection lost"), computer: name)
        case .unread: Messages.closeUnread(what, computer: name)
        }
        Notice.shared.show(text)
    }

    /// Why the answer to `q` may close nothing at this moment.
    func closeRefusal(_ q: CloseQuestion) -> CloseQuestion.Refusal? {
        q.refusal(now: closeFacts(q.session, q.target), serial: connectionSerial, read: agentStatesKnown)
    }

    /// The agents, the session's layout or a pane that would close is being read.
    private func isReading(_ q: CloseQuestion) -> Bool {
        !agentStatesKnown || !agentsCurrent || !layoutKnown(q.session) && viewReads > 0
            || q.facts.panes.contains(where: isReadingMeta)
    }

    /// The tab is in its session, not on its way to another or kept on screen after it left
    /// (`TabTransfer`, `LeavingTab`, `TabArrival`).
    private func stays(_ wid: String, in sid: String) -> Bool {
        leaving[wid] == nil && transfers[wid] == nil && (arrivals[wid].map { $0.to == sid } ?? true)
    }

    /// What a question about `target` would say now. Nil when it, or the one that stays, is gone.
    private func closeFacts(_ sid: String, _ target: CloseQuestion.Target) -> CloseQuestion.Facts? {
        guard let entry = sessions.first(where: { $0.id == sid }) else { return nil }
        let windows = views[sid]?.windows ?? []
        func facts(_ blocks: [BlockInfo], _ words: (_ agent: Bool) -> CloseQuestion.Words) -> CloseQuestion.Facts {
            .init(words: words(blocks.contains { currentMeta($0.id)?.hasAgent == true }), panes: Set(blocks.map(\.id)))
        }
        func tab(_ id: String) -> WindowInfo? { windows.first { $0.id == id && stays(id, in: sid) } }
        switch target {
        case .session:
            // A tab on its way here would close too.
            guard !transfers.values.contains(where: { $0.to == sid }) else { return nil }
            return .init(words: .session(name: entry.label), panes: Set(windows.flatMap(\.allBlocks).map(\.id)))
        case .tab(let id):
            guard let blocks = tab(id)?.allBlocks else { return nil }
            return facts(blocks) { .tab(CloseTabAsk(panes: blocks.count, agent: $0)) }
        case .tabs(let ids, let kept):
            guard tab(kept) != nil else { return nil }
            let asked = Set(ids)
            let tabs = windows.filter { asked.contains($0.id) && stays($0.id, in: sid) }
            return facts(tabs.flatMap(\.allBlocks)) { .several(tabs.count, agent: $0) }
        case .pane(let id):
            guard let b = windows.first(where: { $0.block(id) != nil && stays($0.id, in: sid) })?.block(id) else { return nil }
            return facts([b]) { .several(1, agent: $0) }
        case .panes(let ids, let kept, let wid):
            guard let blocks = tab(wid)?.allBlocks, blocks.contains(where: { $0.id == kept }) else { return nil }
            let asked = Set(ids)
            let panes = blocks.filter { asked.contains($0.id) }
            return facts(panes) { .several(panes.count, agent: $0) }
        }
    }
}
