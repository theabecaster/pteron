import SwiftUI
import UIKit

/// When a working agent on screen keeps the screen on. The rule alone, on a clock passed in.
///
/// Only a person renews the time (`acted`): the app came to the front, they showed a tab or a
/// pane, or they used the pane. An agent that starts again never does, so a phone left on a
/// table locks at most `limit` after it was last used, however many jobs run on it.
struct AgentAwake {
    /// The longest the screen stays on after the person last acted, the tail included.
    static let limit: TimeInterval = 15 * 60
    /// How long the screen stays on after the agent stops, so it doesn't go dark on the answer.
    static let tail: TimeInterval = 60

    struct Input: Equatable {
        /// The app is active, in front.
        var active = false
        var lowPower = false
        /// An agent the person can see is working, as far as its computer's states are known.
        var working = false
    }

    private var input = Input()
    private var actedAt: TimeInterval?
    /// When the agent stopped while it kept the screen on.
    private var stoppedAt: TimeInterval?

    mutating func acted(now: TimeInterval) { actedAt = now }

    mutating func update(_ new: Input, now: TimeInterval) {
        if input.working, !new.working, end(now: now) != nil { stoppedAt = now }
        // Leaving the app and Low Power Mode end it at once: no tail is left for later.
        if new.working || !new.active || new.lowPower { stoppedAt = nil }
        input = new
    }

    /// When the screen may sleep again; nil when it may now.
    func end(now: TimeInterval) -> TimeInterval? {
        guard input.active, !input.lowPower, let actedAt else { return nil }
        var end = actedAt + Self.limit
        if !input.working {
            guard let stoppedAt else { return nil }
            end = min(end, stoppedAt + Self.tail)
        }
        return now < end ? end : nil
    }
}

/// The one owner of the system's idle timer: the screen stays on while any reason holds. Only
/// the benchmark's probe sets the timer beside it (`PerfProbe`).
@MainActor
@Observable
final class ScreenAwake {
    enum Reason {
        /// The agent board shows (`BoardAwake`).
        case board
        /// A working agent on screen (`AgentAwake`).
        case agent
    }

    /// The panes of the tab on screen that are in view (`VisiblePanes.inTab`).
    struct Panes: Equatable {
        var tab: Selection
        var blocks: Set<String>
    }

    /// Written by `WindowScreen`, read by `AwakeWatcher`.
    var panes: Panes?

    @ObservationIgnored private var reasons: Set<Reason> = []
    @ObservationIgnored private var agent = AgentAwake()
    /// The app has been away, or was just launched: the next time it is active, it came to the
    /// front. Control Center and a system alert only make it inactive, which is no such trip.
    @ObservationIgnored private var away = true
    @ObservationIgnored private var wake: Task<Void, Never>?
    @ObservationIgnored private let clock: () -> TimeInterval
    @ObservationIgnored private let write: (Bool) -> Void

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         write: @escaping (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }) {
        self.clock = clock
        self.write = write
    }

    func want(_ reason: Reason, _ on: Bool) {
        let was = !reasons.isEmpty
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        if reasons.isEmpty == was { write(!was) }
    }

    /// The person did something: the time starts again. Called for every key typed, so while the
    /// screen is kept on it only notes the time, which `refresh` reads when the old one is up.
    func acted() {
        agent.acted(now: clock())
        if !reasons.contains(.agent) { refresh() }
    }

    func update(phase: ScenePhase, lowPower: Bool, working: Bool) {
        if phase == .background { away = true }
        if phase == .active, away {
            away = false
            agent.acted(now: clock())
        }
        agent.update(.init(active: phase == .active, lowPower: lowPower, working: working), now: clock())
        refresh()
    }

    private func refresh() {
        wake?.cancel()
        wake = nil
        let now = clock(), end = agent.end(now: now)
        want(.agent, end != nil)
        guard let end else { return }
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(end - now + 0.05))
            if !Task.isCancelled { self?.refresh() }
        }
    }
}

/// Tells `ScreenAwake` whether an agent the person can see is working. A view of no size, once,
/// in RootView. It reads only what is already coalesced, so a title or a progress number never
/// runs it.
struct AwakeWatcher: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    /// The sidebar's drawer lies over the tab.
    let drawer: Bool

    private struct Key: Equatable {
        var phase: ScenePhase
        var lowPower: Bool
        var working: Bool
    }

    /// Whether a pane in view holds a working agent, on a real computer whose agent states are
    /// known and read since the latest connect. Not while something of the app covers the tab.
    static func working(_ model: AppModel) -> Bool {
        guard !model.boardShown, !model.showSettings, !model.showPairing, !model.agentsShown, model.portsShown == nil,
              model.goTo == nil, model.guide == nil,
              let panes = model.awake.panes, panes.tab == model.selection,
              let server = model.server(panes.tab.serverID), !server.isSample, server.agentStatesKnown else { return false }
        let unread = server.unreadStates
        return server.agentKeys.contains {
            $0.state == "working" && $0.sessionID == panes.tab.sessionID && $0.windowID == panes.tab.windowID
                && panes.blocks.contains($0.blockID) && !unread.contains($0.blockID)
        }
    }

    var body: some View {
        let key = Key(phase: phase, lowPower: lowPower, working: !drawer && Self.working(model))
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: key, initial: true) { _, k in
                model.awake.update(phase: k.phase, lowPower: k.lowPower, working: k.working)
            }
            // Posted on any thread.
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in
                lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
    }
}
