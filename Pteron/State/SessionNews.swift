import RexKit

/// What became of single sessions while a question about them is out: a sync, a list, or one session's view.
/// An answer may be older than any of it: a session that went meanwhile doesn't come back with it, one that
/// came stays, and of two views the newer one counts. Nothing is kept while no question is out.
struct SessionNews {
    /// The marks of the questions that are out.
    private var out: [Int] = []
    private var count = 0
    private var came: [String: Int] = [:]
    private var went: [String: Int] = [:]
    private var read: [String: (view: SessionView, at: Int)] = [:]

    /// A question leaves. What is noted after the mark it gets is news to its answer; `answered` ends it.
    mutating func ask() -> Int {
        out.append(count)
        return count
    }

    /// What is older than every question still out goes.
    mutating func answered(_ mark: Int) {
        if let i = out.firstIndex(of: mark) { out.remove(at: i) }
        let oldest = out.min() ?? count
        came = came.filter { $0.value > oldest }
        went = went.filter { $0.value > oldest }
        read = read.filter { $0.value.at > oldest }
    }

    /// A session was made, or Undo Close brought it back.
    mutating func noteCame(_ id: String) { note { $0.came[id] = $1 } }

    mutating func noteWent(_ id: String) {
        note {
            $0.went[id] = $1
            $0.read[id] = nil
        }
    }

    /// A view as the server gave it.
    mutating func noteRead(_ view: SessionView) {
        if let old = read[view.sessionID], old.view.revision > view.revision { return }
        note { $0.read[view.sessionID] = (view, $1) }
    }

    private mutating func note(_ body: (inout SessionNews, Int) -> Void) {
        guard !out.isEmpty else { return }
        count += 1
        let mark = count
        body(&self, mark)
    }

    /// The session went after `mark`, whether or not it is back: a view asked for before is of what closed.
    func hasGone(_ id: String, since mark: Int) -> Bool { went[id, default: 0] > mark }

    /// The sessions a list asked for at `mark` names, without those that went and with those of `now` that came since.
    func sessions(_ listed: [SessionEntry], now: [SessionEntry], since mark: Int) -> [SessionEntry] {
        let ids = Set(listed.map(\.id))
        func isBack(_ id: String) -> Bool { came[id, default: 0] > max(mark, went[id, default: 0]) }
        return listed.filter { !hasGone($0.id, since: mark) || isBack($0.id) } + now.filter { !ids.contains($0.id) && isBack($0.id) }
    }

    /// The views asked for at `mark`, each replaced by a newer one read since.
    func views(_ asked: [String: SessionView], since mark: Int) -> [String: SessionView] {
        asked.filter { !hasGone($0.key, since: mark) }
            .merging(read.filter { $0.value.at > mark }.mapValues { $0.view }) { $1.revision > $0.revision ? $1 : $0 }
    }
}
