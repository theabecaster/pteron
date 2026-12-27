import RexKit
import SwiftUI

/// Where Next Agent goes: the agent waiting longest, then the one that failed, then the one that
/// finished, the oldest first and only results that are new (`SeenResults`). Never to a pane that
/// is on screen already.
@MainActor
enum NextAgent {
    struct Stop: Equatable {
        enum Why: Int { case waits, failed, finished }
        var why: Why
        var since: Date?
    }

    /// True when `a` comes before `b`. Those without a time come last, as they were found.
    nonisolated static func precedes(_ a: Stop, _ b: Stop) -> Bool {
        if a.why != b.why { return a.why.rawValue < b.why.rawValue }
        return (a.since ?? .distantFuture) < (b.since ?? .distantFuture)
    }

    /// A report's time. Rex on Windows writes seven digits of the second and the computer's offset.
    nonisolated static func date(_ at: String) -> Date? {
        var whole = at, part = 0.0
        if let dot = at.firstIndex(of: ".") {
            let digits = at[at.index(after: dot)...].prefix { $0.isASCII && $0.isNumber }
            part = Double("0." + digits) ?? 0
            whole = at[..<dot] + at[digits.endIndex...]
        }
        return ISO8601DateFormatter().date(from: whole)?.addingTimeInterval(part)
    }

    /// Every stop there is, the next one first. It reads what the Agents list reads, so a view
    /// that calls it draws again only when an agent changes state or a result is seen.
    static func stops(_ model: AppModel) -> [Waiting.Item] {
        let since = model.firstSeenWaiting()
        let shown = model.awake.panes.flatMap { $0.tab == model.selection ? $0 : nil }
        var found: [(item: Waiting.Item, stop: Stop)] = []
        for s in model.servers where s.agentStatesKnown {
            for k in s.agentKeys where !k.exited && !s.unreadStates.contains(k.blockID) && AppModel.mayJump(to: k, on: s) {
                if let shown, shown.tab.serverID == s.id, shown.blocks.contains(k.blockID) { continue }
                let stop: Stop
                if k.state == "blocked" {
                    stop = Stop(why: .waits, since: since[k.blockID])
                } else if let r = k.result, model.results.isNew(k, on: s) {
                    stop = Stop(why: k.state == "error" ? .failed : .finished, since: date(r.at))
                } else {
                    continue
                }
                found.append((Waiting.Item(server: s, key: k), stop))
            }
        }
        // `sorted` keeps equal ones in their order.
        return found.sorted { precedes($0.stop, $1.stop) }.map(\.item)
    }

    /// Where a tap goes now: the first stop whose pane is still there and, as last heard, still
    /// says what the stop stands for. The list may be a moment behind.
    static func pick(_ model: AppModel) -> Waiting.Item? {
        stops(model).first { item in
            let k = item.key
            guard item.server.views[k.sessionID]?.window(k.windowID)?.block(k.blockID) != nil,
                  let meta = item.server.currentMeta(k.blockID), !meta.exited else { return false }
            return meta.topStatus?.state == k.state && meta.result == k.result
        }
    }
}

/// Next Agent in the pane menu, only while there is one. A view of its own, so the title bar
/// doesn't draw again when an agent changes state.
struct NextAgentMenuItem: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if !NextAgent.stops(model).isEmpty {
            Button { model.perform(.nextAgent) } label: { Label("Next Agent", systemImage: "arrow.forward.circle") }
        }
    }
}
