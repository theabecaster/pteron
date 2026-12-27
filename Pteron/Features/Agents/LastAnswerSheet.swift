import RexKit
import SwiftUI

/// An agent's last answer, and before the first one of a computer the question that allows it
/// (docs/last-answer.md).
struct LastAnswerSheet: View {
    let model: LastAnswer
    let server: ServerConnection
    let prefs: Prefs
    /// Nil where no agent is known to be in front of the pane.
    let onReply: ((String?) -> Void)?
    let onPane: () -> Void
    let onClose: () -> Void
    @Environment(\.dynamicTypeSize) private var size
    @State private var made: AnswerLayout.Made?
    @State private var link: AnswerLink?
    @State private var selection = AnswerSelection()

    /// What the text is made from.
    private struct Source: Equatable {
        var text: AnswerText?
        var style: AnswerStyle
    }

    private var text: AnswerText? {
        if case .shown(let text, _) = model.phase { text } else { nil }
    }

    var body: some View {
        let theme = prefs.theme
        let style = AnswerStyle(theme: theme, size: size)
        NavigationStack {
            content(theme, style)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .noticeHost(theme: theme)
                .background(theme.chrome.sidebar)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) { SheetTitle(title: model.agent, detail: model.detail, theme: theme) }
                    ToolbarItem(placement: .confirmationAction) { Button("Done", action: onClose) }
                }
        }
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onChange(of: model.standing) { _, _ in model.standingChanged() }
        .onChange(of: model.phase) { _, phase in
            // VoiceOver moves to what the sheet shows now.
            switch phase {
            case .permission, .allowing(tab: nil), .allowed, .failed, .onlyInPane, .movedOn: UIAccessibility.post(notification: .screenChanged, argument: nil)
            default: break
            }
        }
        .task(id: Source(text: text, style: style)) {
            guard let text else {
                made = nil
                return
            }
            guard let next = await AnswerLayout.made(text, style) else { return }
            let isFirst = made == nil
            guard !isFirst || model.isStillItsTurn() else { return }
            made = next
            if isFirst { UIAccessibility.post(notification: .screenChanged, argument: nil) }
        }
        .alert(link.map { $0.host.map { "Open \($0)?" } ?? "This link works on \(model.computer) only." } ?? "",
               isPresented: Binding { link != nil } set: { if !$0 { link = nil } }, presenting: link) { l in
            if l.host != nil { Button("Open") { UIApplication.shared.open(l.url) } }
            Button("Copy Link") { UIPasteboard.general.string = l.url.absoluteString }
            Button("Cancel", role: .cancel) {}
        } message: { l in
            Text(verbatim: l.address)
        }
    }

    @ViewBuilder
    private func content(_ theme: TermTheme, _ style: AnswerStyle) -> some View {
        switch model.phase {
        case .permission(let problem):
            AnswerQuestion(computer: model.computer, problem: problem, theme: theme, onAllow: model.allow, onNotNow: onClose)
        case .allowing(let tab):
            AllowPane(server: server, tab: tab, text: AnswerCopy.allowing(model.computer), theme: theme, onNotNow: onClose)
        case .allowed:
            StatusLine(glyph: "checkmark.circle", text: AnswerCopy.notNext, theme: theme, button: ("Show Pane", onPane))
        case .reading, .closed:
            SlowSpinner()
        case .failed(let why):
            StatusLine(glyph: "arrow.clockwise", text: why, theme: theme, button: ("Try Again", model.read))
        case .onlyInPane(let why):
            StatusLine(glyph: "terminal", text: why, theme: theme, button: ("Show Pane", onPane))
        case .movedOn:
            StatusLine(glyph: "arrow.forward.circle", text: AnswerCopy.movedOn, theme: theme, button: ("Show Pane", onPane))
        case .shown(let text, let cut):
            if let made {
                AnswerTextView(text: made, style: style, selection: selection, onLink: { link = AnswerLink($0) },
                               onReply: onReply.map { reply in { reply($0) } })
                    .safeAreaInset(edge: .bottom, spacing: 0) { bar(text, cut: cut, theme) }
            } else {
                SlowSpinner()
            }
        }
    }

    private func bar(_ text: AnswerText, cut: Bool, _ theme: TermTheme) -> some View {
        VStack(spacing: 0) {
            theme.chrome.divider.frame(height: 1)
            if cut {
                Text(AnswerCopy.cut)
                    .font(.footnote)
                    .foregroundStyle(theme.chrome.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top], 16)
            }
            // Beside each other, or under each other where large text doesn't leave the room.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { buttons(text) }
                VStack(spacing: 4) { buttons(text) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .background(theme.chrome.sidebar)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    @ViewBuilder
    private func buttons(_ text: AnswerText) -> some View {
        button("Copy", "doc.on.doc") {
            UIPasteboard.general.string = text.raw
            Haptic.tap()
            Notice.shared.show("Copied.", style: .neutral)
        }
        if let onReply { button("Reply", "arrowshape.turn.up.left") { onReply(selection.text) } }
        button("Show Pane", "terminal", action: onPane)
    }

    private func button(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.callout)
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }
}

/// "Read Answers From <computer>?", once for each computer.
private struct AnswerQuestion: View {
    let computer: String
    let problem: String?
    let theme: TermTheme
    let onAllow: () -> Void
    let onNotNow: () -> Void

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 14) {
                    Text(AnswerCopy.askTitle(computer)).font(.title3.weight(.semibold)).foregroundStyle(theme.fg)
                        .accessibilityAddTraits(.isHeader)
                    Text(AnswerCopy.ask).font(.callout).foregroundStyle(theme.chrome.secondary)
                    if let problem { Text(problem).font(.callout).foregroundStyle(theme.chrome.blocked) }
                    Button(action: onAllow) {
                        Text("Allow").fontWeight(.semibold)
                            .foregroundStyle(theme.bg)
                            .frame(maxWidth: 280, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 8)
                    Button("Not Now", action: onNotNow).frame(minHeight: 44)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// The tab of the computer in which Allow runs, live, while it does. It takes no touches, so nothing
/// can be typed into it.
private struct AllowPane: View {
    let server: ServerConnection
    let tab: AllowTab?
    let text: String
    let theme: TermTheme
    let onNotNow: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).accessibilityLabel("Allowing")
                Text(text).font(.callout).foregroundStyle(theme.chrome.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ZStack {
                theme.bg
                if let tab {
                    SetupDetailsTerminal.Mirror(server: server, sessionID: tab.session, blockID: tab.block, theme: theme)
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(shape)
            .overlay(shape.stroke(theme.chrome.divider, lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("The tab on the computer")
            Button("Not Now", action: onNotNow).frame(minHeight: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }
}

/// Last Answer in the pane menu and in the menu of an agent's row, only where the pane's agent has
/// finished and its computer can tell. Its own view, so only it follows the pane.
struct LastAnswerMenuItem: View {
    static let symbol = "text.quote"

    let server: ServerConnection
    let sessionID: String
    let block: String
    let action: () -> Void

    var body: some View {
        if server.answerPlace(session: sessionID, block: block) != nil {
            Button(action: action) { Label(AnswerCopy.title, systemImage: Self.symbol) }
        }
    }
}
