import RexKit
import SwiftUI

/// New Task: a folder, an agent and the first message on one screen (docs/new-task.md). Shown by
/// `WindowModel.showNewTask()`.
struct NewTaskSheet: View {
    let task: NewTaskModel
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow
    @Environment(Prefs.self) private var prefs
    private static let messageRow = "message"
    @ScaledMetric(relativeTo: .body) private var messageHeight: CGFloat = 120

    var body: some View {
        let theme = prefs.theme, note = task.note
        NavigationStack {
            ScrollViewReader { list in
                SettingsList(theme: theme) {
                    Section {
                        choices(theme)
                    }
                    .disabled(task.busy)
                    .settingsRows(theme)
                    Section {
                        NewTaskField(text: Binding(get: { task.message }, set: { task.message = $0 }), editable: !task.busy,
                                     theme: theme, onCommandReturn: { task.start() })
                            // The note takes its lower part, so the text stays where it is.
                            .frame(height: min(messageHeight, 220) * (note == nil ? 1 : 0.55))
                            .listRowInsets(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10))
                            .id(Self.messageRow)
                    }
                    .settingsRows(theme)
                }
                // Over the keyboard, never under it: this is where the sheet says why Start didn't work.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let note {
                        Text(verbatim: note)
                            .font(.footnote)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .foregroundStyle(theme.chrome.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 32)
                            .padding(.vertical, 6)
                            .background(theme.chrome.sidebar)
                    }
                }
                // With large text or in a short window the keyboard and the note leave little room:
                // it goes to the message. Where that is in view nothing moves.
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    list.scrollTo(Self.messageRow)
                }
                .onChange(of: note) { _, _ in list.scrollTo(Self.messageRow) }
            }
            .navigationTitle("New Task")
            .navigationBarTitleDisplayMode(.inline)
            .settingsBar(theme)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // With the tab made there is nothing left to cancel.
                    Button(task.step == .made(late: true) ? "Close" : "Cancel") { appWindow.closeNewTask(discarding: true) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if task.busy {
                        ProgressView().accessibilityLabel("Starting")
                    } else {
                        Button("Start") { task.start() }
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(!task.canStart)
                    }
                }
            }
        }
        // A swipe down never loses what was written: Cancel does that.
        .interactiveDismissDisabled(!task.message.isEmpty || task.busy)
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    @ViewBuilder private func choices(_ theme: TermTheme) -> some View {
        // Always there: the message goes to this computer.
        let servers = task.servers
        if servers.contains(where: { $0 !== task.server }) {
            NewTaskChoice(title: "Computer", value: task.server?.config.name ?? "Choose", theme: theme) {
                ForEach(servers) { s in
                    ComputerMenuItem(server: s, title: s.config.name, chosen: s === task.server) { task.choose(s) }
                }
                .onAppear { model.push.refreshLoads(servers.map(\.id)) }
            }
            .readsLoads(of: servers)
        } else {
            LabeledContent("Computer") {
                Text(verbatim: task.server?.config.name ?? "None").foregroundStyle(theme.chrome.secondary)
            }
        }
        if task.server != nil { place(theme) }
    }

    /// Where on the computer, and which agent.
    @ViewBuilder private func place(_ theme: TermTheme) -> some View {
        NewTaskChoice(title: "Folder", value: task.folder.map(task.label) ?? (task.findingFolder ? "Finding…" : "Choose"),
                      isPath: true, theme: theme) {
            ForEach(task.folders, id: \.self) { path in
                pick(task.label(.path(path)), chosen: task.folder == .path(path)) { task.choose(.path(path)) }
            }
            pick(task.label(.home), chosen: task.folder.map(task.label) == task.label(.home)) { task.choose(.home) }
        }
        let agents = task.agents
        if agents.count > 1 {
            NewTaskChoice(title: "Agent", value: task.agent.map(ComposePlaceholder.name) ?? "Choose", theme: theme) {
                ForEach(agents, id: \.self) { a in
                    pick(ComposePlaceholder.name(a), chosen: a == task.agent) { task.choose(a) }
                }
            }
        } else {
            LabeledContent("Agent") {
                Text(task.agent.map(ComposePlaceholder.name) ?? (task.findingAgents ? "Finding…" : "None"))
                    .foregroundStyle(theme.chrome.secondary)
            }
        }
    }

    private func pick(_ title: String, chosen: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if chosen { Label(title, systemImage: "checkmark") } else { Text(verbatim: title) }
        }
    }
}

/// One row of the sheet: what is chosen, and a menu to change it.
private struct NewTaskChoice<Items: View>: View {
    let title: String
    let value: String
    /// A long path keeps its end, which tells folders apart. A name keeps its start.
    var isPath = false
    let theme: TermTheme
    @Environment(\.dynamicTypeSize) private var textSize
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            HStack(spacing: 8) {
                // With large text the value is under the title, as the system puts it in the other rows.
                let large = textSize.isAccessibilitySize
                let row = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
                row {
                    Text(title).foregroundStyle(theme.fg)
                    if !large { Spacer(minLength: 12) }
                    Text(verbatim: value)
                        .foregroundStyle(theme.chrome.secondary)
                        .lineLimit(large && !isPath ? nil : 1)
                        .truncationMode(isPath ? .head : .tail)
                        .multilineTextAlignment(.leading)
                }
                if large { Spacer(minLength: 0) }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
                    .foregroundStyle(theme.chrome.tertiary)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

/// The message: Compose's text field, with smart quotes and dashes off, so commands and paths
/// stay as typed. It takes the keyboard when the sheet comes up.
private struct NewTaskField: UIViewRepresentable {
    static let placeholder = "What should it do?"

    @Binding var text: String
    let editable: Bool
    let theme: TermTheme
    let onCommandReturn: () -> Void

    final class Field: ComposeField {
        let empty = UILabel()
        private var tookKeyboard = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, !tookKeyboard else { return }
            tookKeyboard = true
            DispatchQueue.main.async { [weak self] in _ = self?.becomeFirstResponder() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let inset = textContainerInset, pad = textContainer.lineFragmentPadding
            let width = bounds.width - inset.left - inset.right - 2 * pad
            empty.frame = CGRect(x: inset.left + pad, y: inset.top, width: max(width, 0),
                                 height: empty.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var changed: (String) -> Void = { _ in }

        func textViewDidChange(_ view: UITextView) {
            (view as? Field)?.empty.isHidden = !view.text.isEmpty
            changed(view.text)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.backgroundColor = .clear
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.delegate = context.coordinator
        field.accessibilityLabel = Self.placeholder
        field.empty.text = Self.placeholder
        field.empty.font = field.font
        field.empty.adjustsFontForContentSizeCategory = true
        field.empty.numberOfLines = 0
        field.empty.isAccessibilityElement = false
        field.addSubview(field.empty)
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        context.coordinator.changed = { text = $0 }
        field.onCommandReturn = onCommandReturn
        // Never while an input method composes: the text is the same then.
        if field.text != text { field.text = text }
        field.empty.isHidden = !text.isEmpty
        field.isEditable = editable
        field.textColor = UIColor(theme.fg)
        field.empty.textColor = UIColor(theme.chrome.tertiary)
        field.tintColor = UIColor(theme.accent)
    }
}

/// "New Task…" in a menu, only where a connected computer can start one. Its own view, so only
/// it reads what the computers can do.
struct NewTaskMenuItem: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow

    var body: some View {
        if model.startsTasks {
            Button { appWindow.perform(.newTask) } label: {
                Label(TabAction.newTask.title, systemImage: TabAction.newTask.symbol)
            }
        }
    }
}

#if DEBUG
/// `-showNewTask <message>` (testing): opens the sheet with that message once the tab on screen
/// has loaded, on any computer, the sample one too, with two agents listed.
struct NewTaskAtLaunch: ViewModifier {
    @Environment(WindowModel.self) private var appWindow
    @State private var opened = false

    func body(content: Content) -> some View {
        let message = UserDefaults.standard.string(forKey: "showNewTask")
        // Nothing is read without the argument.
        let server = message == nil || opened ? nil : appWindow.current.flatMap { $0.server.synced ? $0.server : nil }
        content.onChange(of: server?.id, initial: true) { _, _ in
            guard let server, let message, appWindow.palette.currentTarget() != nil else { return }
            opened = true
            if server.knownAgents.isEmpty { server.prefs.taskAgents[PathRecents.key(server: server.id, host: nil)] = ["claude", "cursor"] }
            appWindow.showNewTask()
            appWindow.newTask?.message = message
        }
    }
}
#endif
