import RexKit
import SwiftUI
import UIKit

/// An agent as Send To lists it: the row, and which run of a program it is.
struct DraftTarget: Identifiable {
    var key: AgentKey
    var front: FrontProgram
    var id: String { key.id }
}

/// Send To on screen.
final class DraftTargetScreen: UIHostingController<AnyView> {
    /// It went away without a pick.
    var onGone: (() -> Void)?
    /// What was picked is being written down: another tap changes nothing.
    var saving = false
    #if DEBUG
    /// Takes the first agent, for `-portsTest`'s `pick` (testing, PortsTest.swift): no one can tap
    /// a list there. Held by the sheet alone, as what it would send is.
    var pickFirst: (() -> Void)?
    #endif

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed else { return }
        onGone?()
        onGone = nil
    }
}

/// Send To: a computer's agents, the best guess first and checked, to pick whose draft something
/// goes into. A tap picks; nothing is sent. The rows stay as they were when it opened, so none
/// moves under a finger; a pick that is gone by then is turned down, and the list is read again.
struct DraftTargetList: View {
    let server: ServerConnection
    let theme: TermTheme
    /// The agents now, best guess first.
    let agents: () -> [DraftTarget]
    /// Whether an agent's result hasn't been seen, for its dot, as in the sidebar.
    let isNew: (AgentKey) -> Bool
    /// False when the agent can't take it any more. A notice says why, on this sheet.
    let choose: (DraftTarget) -> Bool
    let cancel: () -> Void
    /// Lets go of what waits for an agent, where it waits: the button's words, and what it does.
    let delete: (title: String, run: () -> Void)?
    @State private var shown: [DraftTarget]

    init(server: ServerConnection, theme: TermTheme, agents: @escaping () -> [DraftTarget],
         isNew: @escaping (AgentKey) -> Bool, choose: @escaping (DraftTarget) -> Bool, cancel: @escaping () -> Void,
         delete: (title: String, run: () -> Void)? = nil) {
        self.server = server
        self.theme = theme
        self.agents = agents
        self.isNew = isNew
        self.choose = choose
        self.cancel = cancel
        self.delete = delete
        _shown = State(initialValue: agents())
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(shown) { target in
                    Button {
                        if !choose(target) { shown = agents() }
                    } label: {
                        HStack(spacing: 12) {
                            AgentRowLabel(server: server, key: target.key, isNew: isNew(target.key), theme: theme)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if target.id == shown.first?.id {
                                Image(systemName: "checkmark").foregroundStyle(theme.accent).accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(target.id == shown.first?.id ? .isSelected : [])
                }
                .settingsRows(theme)
                if shown.isEmpty {
                    Text("No agents are running on \(server.config.name).")
                        .foregroundStyle(theme.chrome.secondary)
                        .settingsRows(theme)
                }
                if let delete {
                    Section { Button(delete.title, role: .destructive, action: delete.run) }.settingsRows(theme)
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
