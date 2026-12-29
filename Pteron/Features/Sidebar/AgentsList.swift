import GlanceModel
import GlanceUI
import SwiftUI
import RexKit

/// Agents mode, like the Rex Mac app's activity sidebar: every agent on every machine, grouped by
/// machine, the ones waiting for you first. Machines don't fold here, so a waiting agent never hides.
///
/// The list reads only `agentKeys`, which change when an agent comes, goes or changes state. Each
/// row is equatable and its label reads its own block's box, so a title or status line change in
/// one pane re-renders that row alone, and nothing re-sorts. It also reads each row's report,
/// which changes only when a question or a state does, and whether it is new (`SeenResults`).
struct AgentsList: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow
    let theme: TermTheme
    var onSelect: (Selection) -> Void
    /// Opens New Task. Nil: over the app as it is; the Agents sheet closes itself first.
    var onNewTask: (() -> Void)?
    @State private var actions = SidebarActions()
    @ScaledMetric(relativeTo: .headline) private var machineGapScaled: CGFloat = 18
    private var machineGap: CGFloat { min(machineGapScaled, 30) }

    var body: some View {
        actions.onSelect = onSelect
        let since = PhoneState.shared.waitingSince
        let groups = model.servers.map { s in
            (server: s, keys: AgentOrder.sorted(s.agentKeys, state: \.state, id: \.blockID, since: since))
        }
        .filter { !$0.keys.isEmpty }
        let selection = appWindow.selection
        return List {
            ForEach(Array(groups.enumerated()), id: \.element.server.id) { i, g in
                MachineHeader(server: g.server, windows: [], sessionCount: g.server.sessions.count, collapsed: false, foldable: false, theme: theme) {}
                    .padding(.top, i == 0 ? 4 : machineGap)
                    .modifier(SidebarRowStyle(theme: theme))
                ForEach(g.keys.map { ReportedAgent(key: $0, report: g.server.reports.value($0.blockID)) }) { row in
                    let key = row.key
                    let selected = selection == Selection(serverID: g.server.id, sessionID: key.sessionID, windowID: key.windowID)
                        && (model.focusedPane[key.windowID].map { $0 == key.blockID } ?? true)
                    AgentRow(server: g.server, key: key, dim: g.server.phase.problem != nil,
                             isNew: model.results.isNew(key, on: g.server), theme: theme, actions: actions)
                        .equatable()
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            // No confirmation, unlike the watch's: the swipe is already a deliberate
                            // second step, the row shows which agent it is, and Esc only interrupts,
                            // as the Interrupt key does on the Mac. Both act on the report this
                            // row shows, and type nothing for another.
                            if let report = row.report {
                                if AgentInterrupt.key(for: key.provenKind, working: !report.waits) != nil {
                                    Button { AgentRow.act(.interrupt, g.server, key, report, model) } label: {
                                        Label("Interrupt", systemImage: "escape")
                                    }
                                    .tint(theme.systemTint(theme.chrome.error))
                                }
                                if report.waits {
                                    Button { AgentRow.act(.enter, g.server, key, report, model) } label: { Label("Enter", systemImage: "return") }
                                        .tint(theme.systemTint(theme.chrome.blocked))
                                }
                            }
                            Button { AgentRow.open(g.server, key, appWindow, actions) } label: {
                                Label("Show", systemImage: "arrow.up.forward.square")
                            }
                            .tint(theme.systemTint(theme.accent))
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .modifier(SidebarRowStyle(theme: theme, selected: selected,
                                                  selectionLeading: SidebarMetrics.sessionLeading - 10))
                }
            }
            if groups.isEmpty {
                Text("No agents are running. Agents such as Claude Code and Codex show up here, with whether they're working or waiting for you.")
                    .font(.footnote)
                    .foregroundStyle(theme.chrome.secondary)
                    .padding(.horizontal, SidebarMetrics.pad)
                    .padding(.vertical, 12)
                    .modifier(SidebarRowStyle(theme: theme))
                if model.startsTasks {
                    Button(TabAction.newTask.title) { if let onNewTask { onNewTask() } else { appWindow.perform(.newTask) } }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.accent)
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, SidebarMetrics.pad)
                        .modifier(SidebarRowStyle(theme: theme))
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 30)
        .refreshable { await model.refresh() }
    }
}

/// A row of the list: an agent and the report it shows. The report is part of its identity, so
/// a new one makes a new row, and a swipe left open on the old one closes with it.
struct ReportedAgent: Identifiable {
    struct ID: Hashable {
        var block: String
        var report: AgentReport?
    }

    var key: AgentKey
    var report: AgentReport?
    var id: ID { ID(block: key.blockID, report: report) }
}

/// One agent. Tap, or Return on a focused row, opens its tab with its pane in view.
struct AgentRow: View, Equatable {
    let server: ServerConnection
    let key: AgentKey
    let dim: Bool
    /// It finished or failed since the person last looked.
    let isNew: Bool
    let theme: TermTheme
    let actions: SidebarActions
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.server === b.server && a.key == b.key && a.dim == b.dim && a.isNew == b.isNew && a.theme.id == b.theme.id && a.actions === b.actions
    }

    var body: some View {
        Button { Self.open(server, key, appWindow, actions) } label: {
            AgentRowLabel(server: server, key: key, isNew: isNew, theme: theme)
                .padding(.leading, SidebarMetrics.sessionLeading - SidebarMetrics.pad)
                .padding(.horizontal, SidebarMetrics.pad)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if key.state == "done" {
                LastAnswerMenuItem(server: server, sessionID: key.sessionID, block: key.blockID) {
                    appWindow.answers.open(server, session: key.sessionID, block: key.blockID)
                }
            } else if key.state == "blocked" {
                ChoiceMenuItem(server: server, sessionID: key.sessionID, block: key.blockID) {
                    appWindow.choices.open(server, session: key.sessionID, block: key.blockID)
                }
            }
        }
        .onKeyPress(.return) {
            Self.open(server, key, appWindow, actions)
            return .handled
        }
        .opacity(dim ? 0.45 : 1)
    }

    /// Opens the agent's tab with its pane in view.
    static func open(_ server: ServerConnection, _ key: AgentKey, _ appWindow: WindowModel, _ actions: SidebarActions) {
        appWindow.select(server, session: key.sessionID, window: key.windowID, block: key.blockID)
        Task { await server.focus(key.sessionID, block: key.blockID) }
        actions.onSelect(Selection(serverID: server.id, sessionID: key.sessionID, windowID: key.windowID))
    }

    /// Enter answers the agent, Interrupt stops it, while its report is still the one shown.
    static func act(_ kind: WatchAction.Kind, _ server: ServerConnection, _ key: AgentKey, _ report: AgentReport, _ model: AppModel) {
        if kind == .interrupt { Haptic.interrupt() } else { Haptic.tap() }
        Task { await model.act(kind, on: key, showing: report, server: server) }
    }
}

/// One agent: its tile, name and state, then the pane's title, its status line and where it runs.
/// Reads its own block's box, like `TabRowLabel`.
struct AgentRowLabel: View {
    let server: ServerConnection
    let key: AgentKey
    let isNew: Bool
    let theme: TermTheme
    /// The state pill's glyph follows its text's Dynamic Type size.
    @ScaledMetric(relativeTo: .caption2) private var pillGlyph: CGFloat = 10

    var body: some View {
        let meta = server.meta[key.blockID]
        let status = meta?.topStatus
        let kind = meta?.agentKind ?? key.kind
        HStack(alignment: .top, spacing: 9) {
            ZStack {
                TabRowLabel.tile(kind).fill(TabRowLabel.tint(kind, theme).opacity(0.9))
                AgentGlyph.image(agent: kind, fallback: "cpu")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(theme.bg)
            }
            .frame(width: 18, height: 18)
            .padding(.top, 1)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    // The name keeps its width while the state can shrink to its glyph; only then
                    // does the name truncate.
                    Text(kind?.displayName ?? status?.app ?? "Program")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    if let status, ProgramStatus.isResult(status.state) { ResultDot(shown: isNew, theme: theme) }
                    stateLabel(status)
                }
                Text(WindowTitle.condense(meta?.title ?? "shell"))
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(theme.chrome.secondary)
                if let t = status?.text, !t.isEmpty {
                    Text(t).font(.caption).lineLimit(2).foregroundStyle(theme.text(0.8))
                }
                if !place.isEmpty {
                    Text(place).font(.caption2).lineLimit(1).foregroundStyle(theme.chrome.tertiary)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    /// Where it runs, as the sidebar names the tab: "session › tab".
    private var place: String {
        guard let v = server.views[key.sessionID] else { return "" }
        return [v.label, v.window(key.windowID).map { WindowTitle.of($0, server: server) } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " › ")
    }

    /// An agent's state in words. The agent board says it the same way.
    nonisolated static func stateText(_ s: ProgramStatus?) -> String {
        switch s?.state ?? "idle" {
        case "working": return "Working" + (s?.progress.map { " \($0)%" } ?? "")
        case "blocked": return WatchScreen.words(why: s?.waitingFor)
        case "done": return "Done"
        case "error": return "Error"
        default: return "Idle"
        }
    }

    /// The state in words, or, where they don't fit, the row glyph (and progress) in the same pill.
    private func stateLabel(_ s: ProgramStatus?) -> some View {
        let state = s?.state ?? "idle"
        let progress = s?.progress.map { "\($0)%" }
        let text = Self.stateText(s)
        let color: Color = {
            switch state {
            case "working": return theme.chrome.working
            case "blocked": return theme.chrome.blocked
            case "done": return theme.chrome.done
            case "error": return theme.chrome.error
            default: return theme.chrome.tertiary
            }
        }()
        // Idle has no glyph, so it keeps its one short word.
        let glyph = state == "working" || state == "blocked" || state == "done" || state == "error"
        return ViewThatFits(in: .horizontal) {
            statePill(Text(text).monospacedDigit(), color)
            if glyph {
                statePill(HStack(spacing: 3) {
                    StatusBadge(state: state, theme: theme, size: pillGlyph)
                    if let progress { Text(progress).monospacedDigit() }
                }, color)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isNew ? text + ", New" : text)
    }

    private func statePill(_ content: some View, _ color: Color) -> some View {
        content
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(theme.chrome.pill(color, 0.18)))
            .foregroundStyle(color)
            .fixedSize()
    }
}
