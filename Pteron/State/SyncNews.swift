import RexKit

/// What was heard of single sessions while a sync was out, by events and by reads of one session.
/// The sync's own answer may be older than any of it, so what the app ends up with is put together here:
/// a session that went doesn't come back, one that came stays, and of two views the newer one counts.
struct SyncNews {
    private var heard: [String: SessionView] = [:]
    private var added: Set<String> = []
    private(set) var gone: Set<String> = []

    /// A session was made, or Undo Close brought it back.
    mutating func came(_ id: String) {
        added.insert(id)
        gone.remove(id)
    }

    mutating func went(_ id: String) {
        gone.insert(id)
        added.remove(id)
        heard[id] = nil
    }

    /// A view as the server gave it.
    mutating func read(_ view: SessionView) {
        // An answer that was on its way when the session went.
        guard !gone.contains(view.sessionID) else { return }
        if let old = heard[view.sessionID], old.revision > view.revision { return }
        heard[view.sessionID] = view
    }

    /// The sessions the sync listed, with those of `now` that came after its answer behind them.
    func sessions(_ listed: [SessionEntry], now: [SessionEntry]) -> [SessionEntry] {
        let ids = Set(listed.map(\.id))
        return listed.filter { !gone.contains($0.id) }
            + now.filter { !ids.contains($0.id) && (added.contains($0.id) || heard[$0.id] != nil) }
    }

    /// The views the sync read, each replaced by a newer one.
    func views(_ read: [String: SessionView]) -> [String: SessionView] {
        read.filter { !gone.contains($0.key) }.merging(heard) { $1.revision > $0.revision ? $1 : $0 }
    }
}
