import SwiftUI

/// One command that a computer wants to run as root, and the two buttons that answer it
/// (docs/root-commands.md). The whole command stands above them, so a long one has to be scrolled past.
struct RootSheet: View {
    let look: RootLook
    let prefs: Prefs
    /// The computer is still in the app. Observed: the sheet goes with it.
    let isThere: () -> Bool
    let onClose: () -> Void
    @AccessibilityFocusState private var onHeadline: Bool

    var body: some View {
        let theme = prefs.theme
        NavigationStack {
            content(theme)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .noticeHost(theme: theme)
                .background(theme.chrome.sidebar)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close", action: onClose) }
                    ToolbarItem(placement: .principal) { SheetTitle(title: look.computer, detail: "", theme: theme) }
                }
        }
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onChange(of: isThere(), initial: true) { _, there in
            guard !there else { return }
            look.stop()
            onClose()
        }
        .onChange(of: look.phase) { old, phase in
            switch phase {
            case .asking(_, let problem?): UIAccessibility.post(notification: .announcement, argument: problem)
            // Back from Face ID: VoiceOver stays where it was.
            case .asking: if case .reading = old { onHeadline = true }
            case .proving, .reading, .closed: break
            default: UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
        }
    }

    @ViewBuilder
    private func content(_ theme: TermTheme) -> some View {
        switch look.phase {
        case .reading, .closed:
            SlowSpinner()
        case .unreached:
            StatusLine(glyph: "arrow.clockwise", text: RootCopy.unreached(look.computer), theme: theme, button: ("Try Again", look.tryAgain))
        case .asking(let request, let problem):
            command(request, problem: problem, theme)
        case .proving(let request):
            command(request, problem: nil, theme).disabled(true)
        case .sent:
            VStack(spacing: 12) {
                ProgressView()
                Text(RootCopy.sent).font(.callout).foregroundStyle(theme.chrome.secondary)
            }
            .accessibilityElement(children: .combine)
        case .denying:
            SlowSpinner()
        case .ended(let end):
            StatusLine(glyph: end.symbol, text: end.text(look.computer), theme: theme)
        }
    }

    /// Without a sentence there is no Approve, and nothing about what it would mean.
    private func command(_ request: RootRequest, problem: String?, _ theme: TermTheme) -> some View {
        let sentence = RootCommand.sentence(request)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: RootCopy.title(look.computer))
                    .font(.title3.weight(.semibold)).foregroundStyle(theme.fg)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($onHeadline)
                Text(verbatim: sentence ?? RootCopy.unexplained)
                    .foregroundStyle(theme.fg)
                    .fixedSize(horizontal: false, vertical: true)
                CodeText(text: request.line, label: "Command", spoken: request.line, theme: theme).modifier(RootBox(theme: theme))
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(RootCopy.facts(request), id: \.label) { fact in
                        Text("\(Text(fact.label + ":").foregroundStyle(theme.chrome.secondary)) \(Text(verbatim: fact.value).foregroundStyle(theme.fg))")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.callout)
                if sentence != nil {
                    Text("\(Text(verbatim: RootCopy.warning(look.computer)).fontWeight(.semibold).foregroundStyle(theme.fg)) \(Text(RootCopy.rest))")
                        .font(.callout).foregroundStyle(theme.chrome.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let problem {
                    Text(verbatim: problem).font(.callout).foregroundStyle(theme.chrome.blocked).fixedSize(horizontal: false, vertical: true)
                }
                VStack(spacing: 10) {
                    if sentence != nil {
                        Button(action: look.approve) { RootWide(title: RootCopy.approve, strong: true).onAccent(theme) }.buttonStyle(.borderedProminent)
                    }
                    Button(action: look.deny) { RootWide(title: RootCopy.deny) }.buttonStyle(.bordered)
                }
                .padding(.top, 8)
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(20)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in look.moved() }
            .frame(maxWidth: .infinity)
        }
    }
}

struct RootWide: View {
    let title: String
    var strong = false

    var body: some View {
        Text(verbatim: title).fontWeight(strong ? .semibold : .regular)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 34)
    }
}

struct RootBox: ViewModifier {
    let theme: TermTheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bg, in: shape)
            .overlay(shape.stroke(theme.chrome.divider, lineWidth: 1))
    }
}
