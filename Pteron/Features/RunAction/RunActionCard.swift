import GlanceModel
import RexKit
import SwiftUI

/// Shows `WindowModel.runAction` in a sheet, out of the way while its action asks a question.
struct RunActionSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { appWindow.runAction.flatMap { $0.aside ? nil : $0 } }, set: {
            // Swiped down, or put away for a tapped notification.
            if $0 == nil, let card = appWindow.runAction, !card.aside { card.close() }
        }), onDismiss: {
            appWindow.runAction?.dismissed()
            model.helperSetup.presentPending()
        }) { RunActionCard(card: $0) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in appWindow.runAction?.resigned() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in model.returnedToAction() }
        #if DEBUG
        .onAppear { if let state = UserDefaults.standard.string(forKey: "runActionDemo") { appWindow.runAction = .demo(state, in: appWindow) } }
        #endif
    }
}

/// The card: what would run and where, Run and Cancel, then what came of it.
struct RunActionCard: View {
    let card: RunActionModel
    /// Says it aloud with VoiceOver.
    var say: @MainActor (String) -> Void = Self.announce
    @Environment(AppModel.self) private var model
    @Environment(Prefs.self) private var prefs
    @Environment(\.scenePhase) private var phase
    @State private var height: CGFloat = 220
    @AccessibilityFocusState private var onHeading: Bool

    /// When "Deploy ran" starts to go: only in front of the person.
    private struct Lingering: Equatable {
        var step: RunActionModel.Step
        var active: Bool
    }

    var body: some View {
        let theme = prefs.theme, seen = phase == .active && !model.lock.hides
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) { words(theme) }
                    // Not on the buttons: a filled one has words of its own color.
                    .foregroundStyle(theme.fg)
                VStack(spacing: 4) { buttons(theme) }
            }
            .padding(.horizontal, 24)
            .padding(.top, 28)
            .padding(.bottom, 12)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(theme.chrome.sidebar.ignoresSafeArea())
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .presentationDetents([.height(height)])
        .onAppear { card.appeared() }
        .task(id: Lingering(step: card.step, active: seen)) {
            if seen { await card.linger() }
        }
        .onChange(of: card.step, initial: true) { _, _ in
            // Aloud it would tell what the lock's cover hides.
            model.lock.whenOpen(.spoken) {
                guard !card.isClosed, let spoken else { return }
                // Away from where Run was tapped, which may be a button for something else now.
                if card.step == .ready { onHeading = true }
                say(spoken)
            }
        }
        // How another run ended, whose card was closed.
        .noticeHost(theme: theme)
    }

    private static func announce(_ text: String) {
        var words = AttributedString(text)
        words.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(words).post()
    }

    /// What VoiceOver hears without being moved there.
    var spoken: String? {
        switch card.step {
        case .over(let outcome): outcome.words
        case .unreachable, .running: heading
        // It asks about something else than what was tapped or read.
        case .ready: card.note.map { [heading, $0, card.live?.action?.description].compactMap { $0 }.joined(separator: " ") }
        case .connecting: nil
        }
    }

    private var heading: String {
        let computer = card.computer
        return switch card.step {
        case .connecting, .ready: "Run \(card.title)\(computer.map { " on \($0)" } ?? "")?"
        case .running: "Running \(card.title)…"
        case .unreachable: Messages.actionUnreached(card.title, computer: computer ?? "")
        case .over(let outcome): outcome.text
        }
    }

    @ViewBuilder private func words(_ theme: TermTheme) -> some View {
        Text(verbatim: heading)
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($onHeading)
        if let note = card.note {
            Text(verbatim: note).font(.subheadline.weight(.medium)).foregroundStyle(theme.chrome.blocked)
        }
        switch card.step {
        case .ready:
            if let about = card.live?.action?.description {
                Text(verbatim: about).font(.subheadline).foregroundStyle(theme.chrome.secondary)
            }
        case .connecting:
            HStack(spacing: 8) {
                ProgressView()
                Text(verbatim: "Connecting to \(card.computer ?? "the computer")…").font(.subheadline).foregroundStyle(theme.chrome.secondary)
            }
            .accessibilityElement(children: .combine)
        case .running:
            HStack(spacing: 8) {
                ProgressView().accessibilityHidden(true)
                Text(verbatim: "on \(card.computer ?? "")").font(.subheadline).foregroundStyle(theme.chrome.secondary)
            }
        case .over(let outcome):
            if let detail = outcome.detail {
                Text(verbatim: detail).font(.subheadline).foregroundStyle(theme.chrome.secondary)
            }
        case .unreachable:
            EmptyView()
        }
    }

    @ViewBuilder private func buttons(_ theme: TermTheme) -> some View {
        switch card.step {
        case .connecting, .ready:
            // No key runs it: a Return on its way to the terminal must not.
            Button { card.run() } label: { wide("Run").onAccent(theme) }
                .buttonStyle(.borderedProminent)
                .disabled(!card.canRun)
            close("Cancel")
        case .unreachable:
            Button { card.tryAgain() } label: { wide("Try Again").onAccent(theme) }
                .buttonStyle(.borderedProminent)
            close("Cancel")
        case .running, .over:
            close("Close")
        }
    }

    private func wide(_ title: String) -> some View {
        Text(title).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 36)
    }

    private func close(_ title: String) -> some View {
        Button { card.close() } label: { Text(title).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .keyboardShortcut(.cancelAction)
    }
}

#if DEBUG
extension RunActionModel {
    /// `-runActionDemo <state>`: the card with a made-up action of a made-up computer, for
    /// screenshots. Nothing is asked of a computer and nothing runs.
    static func demo(_ state: String, in appWindow: WindowModel) -> RunActionModel {
        let runs = ["running", "ran", "failed", "unknown"].contains(state)
        let action = LuaAction(name: "deploy", title: "Deploy", description: "Builds the site and puts it online.",
                               category: "Work", keywords: nil, needsArguments: false)
        let link = ActionLink(server: "demo", name: "deploy", title: state == "renamed" ? "Publish" : "Deploy")
        var parts = Parts(
            computer: { Computer(name: "studio", connected: state != "connecting" && state != "unreachable") },
            reach: {},
            look: { .found(Live(action: action, version: "demo")) },
            run: { _ in
                switch state {
                case "ran": return .ran([])
                case "failed": return .failed(Messages.couldNot("run Deploy", RexError(code: "internal", message: ""), computer: "studio"))
                case "unknown": return .unknown
                default:
                    try? await Task.sleep(for: .seconds(600))
                    return .unknown
                }
            },
            tell: { _ in }, closed: { [weak appWindow] in appWindow?.runAction = nil }, active: { true })
        // Time stands still for "ran" and "connecting", and has run out for "unreachable".
        parts.clock.now = { state == "unreachable" ? Date().timeIntervalSince1970 * 1000 : 0 }
        parts.clock.sleep = { try? await Task.sleep(for: .seconds($0 == Self.lingers ? 600 : $0)) }
        let card = RunActionModel(link: link, parts: parts)
        if runs {
            Task {
                while !card.canRun { try? await Task.sleep(for: .milliseconds(50)) }
                card.run()
            }
        }
        return card
    }
}
#endif
