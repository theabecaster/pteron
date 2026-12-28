import GlanceModel
import SwiftUI

// The pages the top level of Settings opens. Each holds what was its section on the one long
// page before, unchanged, plus Appearance's Navigation row. A page title names the page, so a
// section header that would only repeat it is left out; Notifications keeps its own, as its
// screen was (docs/notifications.md).

/// Settings → Computers: the list, with swipe and long-press actions, and Add Computer. Edit shows
/// the handles that move the computers, and takes the rows' own actions away meanwhile: a menu
/// under a dragging finger would catch it, with Remove Computer in it.
struct ServersPage: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow
    @Environment(Prefs.self) private var prefs
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    let theme: TermTheme
    /// The computer over SSH whose removal waits for a yes.
    @State private var removing: ServerConfig?
    /// Sign In Again…, over this page.
    @State private var showPairing = false
    @State private var editMode = EditMode.inactive
    private var editing: Bool { editMode.isEditing }

    static let footer = "Each computer runs Rex. " + PairingCopy.showCode + " Then scan the code."

    var body: some View {
        let computers = model.movableComputers, movable = computers.count > 1
        SettingsList(theme: theme) {
            Section {
                ForEach(computers) { s in
                    serverRow(s)
                        .modifier(SidebarStepActions(enabled: movable) { d in
                            withAnimation { model.orderComputers(ComputerOrder.stepped(model.movableComputers.map(\.id), s.id, by: d)) }
                        })
                        .moveDisabled(!editing)
                }
                .onMove { from, to in
                    var ids = computers.map(\.id)
                    ids.move(fromOffsets: from, toOffset: to)
                    model.orderComputers(ids)
                }
                // The sample stays last.
                ForEach(model.servers.filter(\.isSample)) { s in serverRow(s) }
                NavigationLink(value: SettingsPage.addServer) {
                    Label("Add Computer", systemImage: "plus")
                }
                // The last one was removed: the sample is a way on from here too.
                if model.servers.isEmpty {
                    Button {
                        appWindow.showSettings = false
                        model.exploreSample()
                    } label: {
                        Label(ExploreSampleLink.title, systemImage: "play.desktopcomputer")
                    }
                    .accessibilityHint(ExploreSampleLink.hint)
                }
            } footer: {
                SettingsFooter(Self.footer, theme)
                    .accessibilityLabel(PairingCopy.spoken(Self.footer))
            }
            .settingsRows(theme)
        }
        .navigationTitle("Computers")
        .navigationBarTitleDisplayMode(.inline)
        .settingsBar(theme)
        .toolbar {
            if movable { ToolbarItem(placement: .topBarTrailing) { EditButton() } }
        }
        .environment(\.editMode, $editMode)
        // The button goes with the last computer there was to move past, so it can't end it.
        .onChange(of: movable) { _, movable in
            if !movable { withAnimation { editMode = .inactive } }
        }
        .noticeHost(theme: theme)
        .pairingCover(isPresented: $showPairing, appWindow: appWindow) {}
        .alert("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { config in
            Button("Remove", role: .destructive) { remove(config) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(Self.keyStays(on: $0.name, lineEnd: try? model.ssh.key.read().lineEnd(for: Brand.appName))) }
        // How each computer's Keep Awake stands is asked when the page opens or is back in front,
        // and when a computer or its Beacon is new.
        .onChange(of: looks, initial: true) { before, now in
            model.push.readComputers(now.filter { $0.value != before[$0.key] || before == now }.map(\.key))
        }
    }

    /// The connected computers, each with the count of what is new there. Empty while the app is
    /// not in front.
    private var looks: [UUID: Int] {
        guard phase == .active else { return [:] }
        let online = model.servers.filter { $0.phase == .online && !$0.isSample }
        return Dictionary(online.map { ($0.id, model.push.readings.looks[$0.id] ?? 0) }) { a, _ in a }
    }

    /// A connected computer's switch. Nil where its Beacon can't do it, or there is none.
    private func keepAwake(_ s: ServerConnection) -> KeepAwake? {
        s.phase == .online ? model.push.readings.keepAwake(s.id) : nil
    }

    private func setKeepAwake(_ s: ServerConnection, _ on: Bool) {
        let name = s.config.name, readings = model.push.readings
        Task {
            guard let change = await readings.setKeepAwake(s.id, on: on),
                  let text = Messages.keepAwake(change, on: on, computer: name) else { return }
            // With a button it stays long enough to read.
            Notice.shared.show(text, style: change == .done ? .neutral : .error, action: Notice.Action(title: "OK") {})
            AccessibilityNotification.Announcement(text).post()
        }
    }

    private func serverRow(_ s: ServerConnection) -> some View {
        // The sample computer is never saved, and Remove takes it away as well.
        let saved = s.isSample || prefs.servers.contains { $0.id == s.config.id }
        let remove = {
            if s.isSample {
                model.removeSample()
                return
            }
            // The key's line stays there, which the person has to know.
            if s.config.ssh != nil { removing = s.config } else { remove(s.config) }
        }
        let awake = keepAwake(s), changing = model.push.readings.changing.contains(s.id)
        return HStack(spacing: 10) {
            ServerDot(server: s, theme: theme)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.config.name).fontWeight(.medium).lineLimit(1)
                Text(s.isSample ? SampleComputer.place : ServerConfig.place(s.config.url))
                    .font(.caption)
                    .foregroundStyle(theme.chrome.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let line = awake?.line {
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(theme.chrome.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Beside the rest, the largest text would leave it a letter's width.
                if typeSize.isAccessibilitySize { status(s) }
            }
            Spacer(minLength: 8)
            // One line; the name and address truncate first.
            if !typeSize.isAccessibilitySize { status(s).fixedSize().layoutPriority(1) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityValue("Changing Keep Awake…", isEnabled: changing)
        .accessibilityActions {
            if let awake, !changing {
                Button("Turn \(awake.on ? "Off" : "On") \(Self.keepAwakeTitle)") { setKeepAwake(s, !awake.on) }
            }
        }
        .swipeActions {
            if saved, !editing {
                // Destructive, the list would take the row away before the question is answered.
                Button(role: s.config.ssh == nil ? .destructive : nil, action: remove) { Label("Remove", systemImage: "trash") }
                    .tint(.red)
            }
        }
        .contextMenu {
            if !editing {
                if s.offersReconnect {
                    Button { s.reconnect() } label: { Label("Reconnect", systemImage: "arrow.clockwise") }
                }
                if s.config.ssh != nil, s.phase != .online {
                    Button {
                        appWindow.sshStart = .init(again: s.config)
                        showPairing = true
                    } label: { Label("Sign In Again…", systemImage: "key") }
                }
                if let awake {
                    // The check mark is Beacon's word, so a tap alone never moves it.
                    Toggle(isOn: Binding(get: { awake.on }, set: { setKeepAwake(s, $0) })) {
                        Label(Self.keepAwakeTitle, systemImage: "cup.and.saucer")
                    }
                    .disabled(changing)
                }
                if saved {
                    Button(role: .destructive, action: remove) { Label("Remove Computer", systemImage: "trash") }
                }
            }
        }
    }

    private func remove(_ config: ServerConfig) {
        prefs.servers.removeAll { $0.id == config.id }
        model.rebuildServers()
    }

    /// `lineEnd`: nil when this device has no key, or it can't be read now.
    static func keyStays(on name: String, lineEnd: String?) -> String {
        guard let lineEnd else { return "This \(DeviceWord.current) forgets how to sign in to \(name)." }
        return "The key of this \(DeviceWord.current) stays on \(name). To take it away, delete the line that ends in \(lineEnd) from ~/.ssh/authorized_keys there."
    }

    static let keepAwakeTitle = "Keep Awake While Agents Work"

    private func status(_ s: ServerConnection) -> some View {
        Text(Self.status(s.phase))
            .font(.caption)
            .foregroundStyle(theme.chrome.secondary)
            .lineLimit(1)
    }

    private static func status(_ p: ServerConnection.Phase) -> String {
        switch p {
        case .online: return "Connected"
        case .connecting, .idle: return "Connecting…"
        case .offline(let p): return OfflineCopy.short(p.kind)
        }
    }
}

/// Settings → Appearance: the two themes, the text size and the font with their preview, and the
/// navigation.
struct AppearancePage: View {
    @Environment(AppModel.self) private var model
    @Environment(Prefs.self) private var prefs
    let theme: TermTheme

    var body: some View {
        @Bindable var p = prefs
        SettingsList(theme: theme) {
            Section {
                NavigationLink(value: SettingsPage.darkTheme) {
                    LabeledContent("Dark Theme", value: p.theme(id: p.darkThemeID).name)
                }
                NavigationLink(value: SettingsPage.lightTheme) {
                    LabeledContent("Light Theme", value: p.theme(id: p.lightThemeID).name)
                }
                Stepper(value: $p.fontSize, in: Prefs.fontSizes, step: 1) {
                    LabeledContent("Text Size", value: "\(p.fontSize.formatted()) pt")
                }
                .accessibilityValue("\(p.fontSize.formatted()) points")
                FontRows(theme: theme)
                Text("~/agents $ git log --oneline")
                    .font(Font(model.fonts.face?.font(size: p.fontSize) ?? RexFont.ui(p.fontSize) as CTFont))
                    .foregroundStyle(Color(hex: theme.foreground))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(theme.bg))
                    .accessibilityHidden(true)
            } footer: {
                SettingsFooter("Follows Light and Dark Mode. Pinch any pane to change it too.", theme)
            }
            .settingsRows(theme)

            Section {
                Picker(Self.navigationLabel, selection: $p.navigation) {
                    ForEach(NavigationStyle.allCases) { Text($0.title).tag($0) }
                }
            } footer: {
                SettingsFooter("Sidebar lists computers, sessions and tabs at the side. Tabs puts the session's tabs in a strip above the pane, as in the Rex app.", theme)
            }
            .settingsRows(theme)
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .settingsBar(theme)
        .noticeHost(theme: theme)
    }

    /// The Navigation row's title, which VoiceOver reads with the chosen style.
    static let navigationLabel = "Navigation"
}

/// Settings → Keyboard: the key bar's Layout and Shortcut Groups, and how the bar works.
struct KeyboardPage: View {
    @Environment(Prefs.self) private var prefs
    let theme: TermTheme

    static let footer = "⌘ opens the command palette. ✎ opens Compose, a text field for writing to the pane. "
        + "Tap ctrl, option or shift, then a key; double-tap to lock it. "
        + "⏎ stays at the end of the bar; hold it for a new line in an agent. "
        + "Drag ✥ to move through menus and history. Swipe the bar for more keys, "
        + "and tap a group's button to pick one of its shortcuts."

    var body: some View {
        let shown = prefs.keyBarSetup.groups.filter(\.shown).map(\.title)
        SettingsList(theme: theme) {
            Section {
                NavigationLink(value: SettingsPage.keyBarLayout) {
                    KeyBarPageRow(title: "Layout", subtitle: "Arrange and hide the built-in keys",
                                  symbol: "rectangle.on.rectangle", theme: theme)
                }
                NavigationLink(value: SettingsPage.shortcutGroups) {
                    KeyBarPageRow(title: "Shortcut Groups", subtitle: shown.isEmpty ? "None" : shown.joined(separator: ", "),
                                  symbol: "square.stack", theme: theme)
                }
            } header: {
                SettingsHeader("Key Bar", theme)
            } footer: {
                SettingsFooter(Self.footer, theme)
            }
            .settingsRows(theme)
        }
        .navigationTitle("Keyboard")
        .navigationBarTitleDisplayMode(.inline)
        .settingsBar(theme)
    }
}

/// Settings → Notifications: the section as it was on the long page, and the `-settingsScroll`
/// places on it.
struct NotificationsPage: View {
    @Environment(AppModel.self) private var model
    let theme: TermTheme

    var body: some View {
        ScrollViewReader { scroller in
            SettingsList(theme: theme) {
                NotificationSettingsSection(theme: theme)
            }
            .task {
                guard let anchor = SettingsAnchor.debugLaunch else { return }
                let push = model.push
                let target = SettingsAnchor.target(anchor, computers: push.master.showsComputers ? push.computers.count : 0)
                // The list lays itself out first, and the sheet arrives. A row the list has not
                // made yet can't be scrolled to, so the scroll is asked for a few times.
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    scroller.scrollTo(target.id, anchor: target.bottom ? .bottom : .top)
                }
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .settingsBar(theme)
    }
}

/// Settings → About: the version, the setup guide again, the licences, the privacy policy, and
/// Send Diagnostics.
struct AboutPage: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow
    @Environment(\.openURL) private var openURL
    let theme: TermTheme
    /// The file on its way to the share sheet.
    @State private var shared: DiagnosticsShare?
    /// The file is being written: a second tap makes no second one.
    @State private var preparing = false
    /// The task that writes the file, so leaving About ends it.
    @State private var writing: Task<Void, Never>?

    /// The privacy policy, in the public repository. App Review needs it reachable in the app.
    static let privacyPolicy = URL(string: "https://github.com/theabecaster/pteron/blob/main/PRIVACY.md")

    static let independence = "\(Brand.appName) is an independent app, not affiliated with Superlogical."

    static let diagnosticsFooter = "Shares a text file of connection events and crash reports. "
        + "It has no computer names or addresses, and it stays on this \(DeviceWord.current) unless you share it."

    var body: some View {
        SettingsList(theme: theme) {
            Section {
                LabeledContent("Version", value: SettingsView.version)
                // The first-run checklist again, for another computer or a second look.
                Button("Setup Guide") { appWindow.openGuide() }
                NavigationLink(value: SettingsPage.acknowledgements) { Text("Acknowledgements") }
                if let url = Self.privacyPolicy {
                    Button("Privacy Policy") { openURL(url) }
                        .accessibilityHint("Opens the privacy policy in the browser.")
                }
            } footer: {
                SettingsFooter(Self.independence, theme)
            }
            .settingsRows(theme)
            // Evidence for a problem after the fact. Nothing is made or sent until this is tapped,
            // and then only the system's share sheet opens: the user picks where it goes.
            Section {
                Button("Send Diagnostics") { sendDiagnostics() }
                    .disabled(preparing)
            } footer: {
                SettingsFooter(Self.diagnosticsFooter, theme)
            }
            .settingsRows(theme)
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        .settingsBar(theme)
        .sheet(item: $shared, onDismiss: { ConnectionDiagnostics.clearShareFile() }) { file in
            // The share sheet can end by itself (sent, or cancelled inside it): the row is
            // ready again either way, and the file goes with the sheet.
            DiagnosticsShareSheet(file: file.url) { shared = nil }
                .presentationDetents([.medium, .large])
        }
        // Leaving About while the file is being written: nothing is shown later, and nothing stays.
        .onDisappear {
            writing?.cancel()
            writing = nil
            if shared == nil { ConnectionDiagnostics.clearShareFile() }
        }
    }

    private func sendDiagnostics() {
        guard !preparing, shared == nil else { return }
        preparing = true
        let log = model.connectionLog, servers = model.prefs.servers
        writing = Task {
            defer { preparing = false }
            // The reports are files: read, and the shared file written, off the main actor.
            let reports = await Task.detached(priority: .userInitiated) { DiagnosticReports.standard.all() }.value
            let text = await ConnectionDiagnostics.report(log: log, servers: servers, reports: reports,
                                                          version: SettingsView.version)
            let written = await Task.detached(priority: .userInitiated) { try? ConnectionDiagnostics.writeShareFile(text) }.value
            // About was left meanwhile: no sheet shows later, and no file stays.
            if Task.isCancelled {
                ConnectionDiagnostics.clearShareFile()
                return
            }
            guard let url = written else {
                Notice.shared.show(Messages.diagnosticsNotWritten)
                return
            }
            shared = DiagnosticsShare(url: url)
        }
    }
}

/// The diagnostics file, for the sheet that shares it.
struct DiagnosticsShare: Identifiable {
    let id = UUID()
    let url: URL
}

/// The system's share sheet with the diagnostics file.
private struct DiagnosticsShareSheet: UIViewControllerRepresentable {
    let file: URL
    /// The share sheet is over, sent or not.
    let done: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in done() }
        }
        return sheet
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
