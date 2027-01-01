import SwiftUI

/// Every agent, in a sheet, for a layout without the sidebar: the sidebar's own `AgentsList`, so
/// the rows, their order, their swipe actions and the empty state are the Agents mode's. A tap on
/// an agent opens its pane and closes the sheet. Shown by `WindowModel.showAgents()`.
struct AgentsSheet: View {
    /// Holds New Task until this sheet has gone; whoever shows the sheet reports that.
    var wait = DismissalWait()
    @Environment(WindowModel.self) private var appWindow
    @Environment(Prefs.self) private var prefs

    var body: some View {
        let theme = prefs.theme
        NavigationStack {
            AgentsList(theme: theme, onSelect: { _ in Self.picked(appWindow) }, onNewTask: { [appWindow] in
                wait.hold { appWindow.perform(.newTask) }
                appWindow.agentsShown = false
            })
                .foregroundStyle(theme.fg)
                .navigationTitle("Agents")
                .navigationBarTitleDisplayMode(.inline)
                .settingsBar(theme)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { appWindow.agentsShown = false } }
                }
        }
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onAppear { appWindow.app.readEverythingNow() }
    }

    /// An agent was opened: the sheet goes, so its pane shows.
    static func picked(_ appWindow: WindowModel) {
        appWindow.agentsShown = false
    }
}
