import RexKit
import SwiftUI

/// Where Next Agent goes: the agent waiting longest, then the one that failed, then the one that
/// finished, the oldest first and only results that are new (`SeenResults`). Never to a pane that
/// is on screen already. Jump to Waiting is the same, but for a waiting agent on screen, which it
/// goes to as well (`waitingOnScreen`).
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
            whole = String(at[..<dot]) + String(at[digits.endIndex...])
        }
        return ISO8601DateFormatter().date(from: whole)?.addingTimeInterval(part)
    }

    /// Every stop there is, the next one first. It reads what the Agents list reads and the tabs'
    /// layout, so a view that calls it draws again only when one of them changes or a result is seen.
    static func stops(_ appWindow: WindowModel, waitingOnScreen: Bool = false) -> [Waiting.Item] {
        let model = appWindow.app, since = model.firstSeenWaiting()
        var found: [(item: Waiting.Item, stop: Stop)] = []
        for s in model.servers where s.agentStatesKnown {
            for k in s.agentKeys where !k.exited && !s.unreadStates.contains(k.blockID) && AppModel.mayJump(to: k, on: s) {
                guard canShow(k, on: s) else { continue }
                let here = isHere(k, on: s, appWindow)
                let stop: Stop
                if k.state == "blocked" {
                    if here, !waitingOnScreen { continue }
                    stop = Stop(why: .waits, since: since[k.blockID])
                } else if !here, let r = k.result, model.results.isNew(k, on: s) {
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

    /// The pane has a place the app can show: not one in a floating window that is minimized, or
    /// has no place, where the server can't bring it back.
    private static func canShow(_ k: AgentKey, on s: ServerConnection) -> Bool {
        guard let w = s.views[k.sessionID]?.window(k.windowID), w.block(k.blockID) != nil else { return false }
        return !w.isHidden(k.blockID) || (w.isMinimized(k.blockID) && s.capabilities.paneSupport.has(.restore))
    }

    /// On screen, or the pane the person is in already, though a floating window lies over it:
    /// going there would change nothing.
    private static func isHere(_ k: AgentKey, on s: ServerConnection, _ appWindow: WindowModel) -> Bool {
        guard let shown = appWindow.shownPanes, shown.tab == appWindow.selection, shown.tab.serverID == s.id,
              shown.blocks.contains(k.blockID) else { return false }
        guard shown.covered.contains(k.blockID) else { return true }
        return s.views[k.sessionID]?.window(k.windowID)
            .flatMap { ActivePane.of($0, phone: appWindow.app.focusedPane[$0.id]) } == k.blockID
    }

    /// Where a tap goes now: the first stop whose pane is known to be there still and, as last
    /// heard, still says what the stop stands for. The list may be a moment behind.
    static func pick(_ appWindow: WindowModel, waitingOnScreen: Bool = false) -> Waiting.Item? {
        stops(appWindow, waitingOnScreen: waitingOnScreen).first { item in
            let k = item.key
            guard item.server.layoutKnown(k.sessionID), !item.server.transferring.contains(k.blockID),
                  let meta = item.server.currentMeta(k.blockID), !meta.exited else { return false }
            return meta.topStatus?.state == k.state && meta.result == k.result
        }
    }
}

/// Next Agent in the pane menu, only while there is one. A view of its own, so the title bar
/// doesn't draw again when an agent changes state.
struct NextAgentMenuItem: View {
    @Environment(WindowModel.self) private var appWindow

    var body: some View {
        if !NextAgent.stops(appWindow).isEmpty {
            Button { appWindow.perform(.nextAgent) } label: { Label("Next Agent", systemImage: "arrow.forward.circle") }
        }
    }
}
