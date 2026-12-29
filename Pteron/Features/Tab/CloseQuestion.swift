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
        /// The computer hasn't been read on this connection yet, or there is no connection.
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
    /// The question about `target`, as it is put up now with `words`.
    func closeQuestion(_ sid: String, _ target: CloseQuestion.Target, says words: CloseQuestion.Words) -> CloseQuestion {
        CloseQuestion(session: sid, target: target, serial: connectionSerial,
                      facts: .init(words: words, panes: closeFacts(sid, target)?.panes ?? []))
    }

    /// Whether the answer to `q` may close what it asked about. When it may not, a notice says why.
    func mayClose(_ q: CloseQuestion) -> Bool {
        guard let refusal = q.refusal(now: closeFacts(q.session, q.target), serial: connectionSerial, read: agentStatesKnown) else {
            return true
        }
        let what = "close the \(q.target.noun)", name = config.name
        let connected = control.state == .connected
        let text = switch refusal {
        case .changed: Messages.closeChanged(q.target.noun)
        case _ where !connected: Messages.couldNot(what, RexError.unsent("not connected"), computer: name)
        case .dropped: Messages.couldNot(what, RexError.local("connection lost"), computer: name)
        case .unread: Messages.closeUnread(what, computer: name)
        }
        Notice.shared.show(text)
        return false
    }

    /// What a question about `target` would say now. Nil when it, or the one that stays, is gone.
    private func closeFacts(_ sid: String, _ target: CloseQuestion.Target) -> CloseQuestion.Facts? {
        guard let entry = sessions.first(where: { $0.id == sid }) else { return nil }
        let view = views[sid]
        func several(_ count: Int, _ blocks: [BlockInfo]) -> CloseQuestion.Facts {
            let ids = Set(blocks.map(\.id))
            return .init(words: .several(count, agent: ids.contains { meta[$0]?.hasAgent == true }), panes: ids)
        }
        switch target {
        case .session:
            return .init(words: .session(name: entry.label), panes: Set((view?.windows ?? []).flatMap(\.allBlocks).map(\.id)))
        case .tab(let id):
            guard let w = view?.window(id) else { return nil }
            return .init(words: .tab(CloseTabAsk(panes: w.allBlocks.count, agent: windowHasAgent(w))), panes: Set(w.allBlocks.map(\.id)))
        case .tabs(let ids, let kept):
            guard let view, view.window(kept) != nil else { return nil }
            let tabs = ids.compactMap { view.window($0) }
            return several(tabs.count, tabs.flatMap(\.allBlocks))
        case .pane(let id):
            guard let b = view?.windows.lazy.compactMap({ $0.block(id) }).first else { return nil }
            return several(1, [b])
        case .panes(let ids, let kept, let tab):
            guard let w = view?.window(tab), w.block(kept) != nil else { return nil }
            let panes = ids.compactMap { w.block($0) }
            return several(panes.count, panes)
        }
    }
}
