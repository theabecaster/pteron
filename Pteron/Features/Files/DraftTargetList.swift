import RexKit
import SwiftUI

/// Send To: a computer's agents, the best guess first and checked, to pick whose draft something
/// goes into. A tap picks; nothing is sent. The rows stay as they were when it opened, so none
/// moves under a finger; a pick that is gone by then is turned down, and the list is read again.
struct DraftTargetList: View {
    let server: ServerConnection
    let theme: TermTheme
    /// The agents now, best guess first.
    let agents: () -> [AgentKey]
    /// False when the agent can't take it any more. A notice says why, on this sheet.
    let choose: (AgentKey) -> Bool
    let cancel: () -> Void
    @State private var shown: [AgentKey]

    init(server: ServerConnection, theme: TermTheme, agents: @escaping () -> [AgentKey],
         choose: @escaping (AgentKey) -> Bool, cancel: @escaping () -> Void) {
        self.server = server
        self.theme = theme
        self.agents = agents
        self.choose = choose
        self.cancel = cancel
        _shown = State(initialValue: agents())
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(shown) { key in
                    Button {
                        if !choose(key) { shown = agents() }
                    } label: {
                        HStack(spacing: 12) {
                            AgentRowLabel(server: server, key: key, theme: theme)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if key.id == shown.first?.id {
                                Image(systemName: "checkmark").foregroundStyle(theme.accent).accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(key.id == shown.first?.id ? .isSelected : [])
                }
                .settingsRows(theme)
                if shown.isEmpty {
                    Text("No agents are running on \(server.config.name).")
                        .foregroundStyle(theme.chrome.secondary)
                        .settingsRows(theme)
                }
            }
            .scrollContentBackground(.hidden)
            .settingsBar(theme)
            .navigationTitle("Send To")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        }
        .foregroundStyle(theme.fg)
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .noticeHost(theme: theme)
    }
}
