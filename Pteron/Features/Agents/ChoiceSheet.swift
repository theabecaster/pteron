import RexKit
import SwiftUI

/// What an agent asks and the buttons that answer it (docs/agent-choices.md). Everything the request holds
/// stands above the buttons, whole, so a long command has to be scrolled past to reach Allow.
struct ChoiceSheet: View {
    @Bindable var look: ChoiceLook
    let server: ServerConnection
    let prefs: Prefs
    let onPane: () -> Void
    let onClose: () -> Void
    @AccessibilityFocusState private var onHeadline: Bool

    var body: some View {
        let theme = prefs.theme
        let agent = look.choice.map { AgentAccess.name($0.agent) } ?? look.agent
        NavigationStack {
            content(theme, agent)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .noticeHost(theme: theme)
                .background(theme.chrome.sidebar)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close", action: onClose) }
                    ToolbarItem(placement: .principal) { SheetTitle(title: agent, detail: look.tab, computer: look.computer, theme: theme) }
                    ToolbarItem(placement: .primaryAction) { Button("Show Pane", action: onPane) }
                }
        }
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onChange(of: look.isThere, initial: true) { _, there in
            guard !there else { return }
            look.stop()
            onClose()
        }
        .onChange(of: look.phase) { old, phase in
            // VoiceOver moves to what the sheet shows now: a request's own line, else the first there is.
            switch phase {
            case .asking: onHeadline = true
            case .sending, .reading, .closed, .allowing(tab: .some): break
            default: UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
        }
    }

    @ViewBuilder
    private func content(_ theme: TermTheme, _ agent: String) -> some View {
        switch look.phase {
        case .permission(let problem):
            AgentAccessQuestion(offer: look.offer, computer: look.computer, problem: problem, theme: theme, onAllow: look.allow, onNotNow: onClose)
        case .allowing(let tab):
            AllowPane(server: server, tab: tab, text: AccessCopy.allowing(look.computer), theme: theme, onNotNow: onClose)
        case .allowed(let note):
            StatusLine(glyph: "checkmark.circle", text: note.map(AccessCopy.allowed(note:)) ?? ChoiceCopy.next, theme: theme, button: ("Show Pane", onPane))
        case .reading, .closed:
            SlowSpinner()
        case .unread:
            StatusLine(glyph: "arrow.clockwise", text: ChoiceCopy.unreached(look.computer), theme: theme, button: ("Try Again", look.tryAgain))
        case .answered:
            StatusLine(glyph: "checkmark.circle", text: ChoiceCopy.answered, theme: theme, button: ("Show Pane", onPane))
        case .ended:
            StatusLine(glyph: "terminal", text: ChoiceCopy.ended, theme: theme, button: ("Show Pane", onPane))
        case .unsure:
            StatusLine(glyph: "questionmark.circle", text: ChoiceCopy.unsure, theme: theme, button: ("Show Pane", onPane))
        case .onlyInPane:
            StatusLine(glyph: "terminal", text: ChoiceCopy.onlyInPane, theme: theme, button: ("Show Pane", onPane))
        case .asking(let choice), .sending(let choice), .unsent(let choice, _):
            request(choice, theme, agent)
        }
    }

    private struct Extent: Equatable {
        var width: CGFloat
        var height: CGFloat
    }

    private func request(_ choice: AgentChoice, _ theme: TermTheme, _ agent: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: choice.kind == .question ? ChoiceCopy.hasQuestion(agent) : choice.headline)
                    .font(.title3.weight(.semibold)).foregroundStyle(theme.fg)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($onHeadline)
                ForEach(Array(choice.findings.enumerated()), id: \.offset) { _, finding in
                    Label { Text(verbatim: finding.text) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .font(.callout.weight(.medium)).foregroundStyle(theme.chrome.blocked)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Warning: \(finding.text)")
                }
                ForEach(Array(ChoicePart.parts(of: choice).enumerated()), id: \.offset) { _, part in
                    ChoicePartView(part: part, agent: agent, theme: theme)
                }
                ForEach(choice.questions, id: \.id) { q in
                    QuestionView(question: q, form: $look.form, theme: theme, isWhole: choice.whole)
                }
                if !choice.whole {
                    Text(ChoiceCopy.partly).font(.callout).foregroundStyle(theme.chrome.blocked)
                }
                buttons(choice, theme).padding(.top, 8)
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            // A question's height follows the person's own typing.
            .onGeometryChange(for: Extent.self) { [isQuestion = choice.kind == .question] in
                Extent(width: $0.size.width, height: isQuestion ? 0 : $0.size.height)
            } action: { _ in look.moved() }
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .disabled(isSending)
    }

    private var isSending: Bool { if case .sending = look.phase { true } else { false } }

    @ViewBuilder
    private func buttons(_ choice: AgentChoice, _ theme: TermTheme) -> some View {
        VStack(spacing: 10) {
            if case .unsent = look.phase {
                Text(verbatim: ChoiceCopy.unreached(look.computer)).font(.callout).foregroundStyle(theme.chrome.blocked)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: look.tryAgain) { wide("Try Again", strong: true).onAccent(theme) }.buttonStyle(.borderedProminent)
            } else if choice.kind == .question {
                if choice.whole {
                    let answer = look.form.answer(to: choice)
                    Button { if let answer { look.answer(answer) } } label: { wide("Send", strong: true).onAccent(theme) }
                        .buttonStyle(.borderedProminent)
                        .disabled(answer == nil)
                }
            } else {
                ForEach(Self.order(choice), id: \.id) { d in
                    // Beside a warning no button is put forward.
                    if d.role == .allow, choice.findings.isEmpty {
                        Button { look.answer(.decision(d.id)) } label: { wide(d.label, strong: true).onAccent(theme) }.buttonStyle(.borderedProminent)
                    } else {
                        Button { look.answer(.decision(d.id)) } label: { wide(d.label) }.buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    /// Allow Once, then what the agent would allow for longer, then its no. With a warning the no is first.
    static func order(_ choice: AgentChoice) -> [AgentChoice.Decision] {
        let roles: [AgentChoice.Decision.Role] = choice.findings.isEmpty ? [.allow, .allowAlways, .deny] : [.deny, .allow, .allowAlways]
        return roles.flatMap { role in choice.decisions.filter { $0.role == role } }
    }

    private func wide(_ title: String, strong: Bool = false) -> some View {
        Text(verbatim: title).fontWeight(strong ? .semibold : .regular)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 34)
    }
}

/// What a permission is about, in the order it is read: what would run or change, where, what else there is,
/// and last the agent's own words. Every detail of the request is in exactly one part, but for the one that says
/// a change is made in one place only, as any change is.
enum ChoicePart: Equatable {
    /// A command, a file or a host.
    case code(label: String, String)
    /// The lines that go and come.
    case change(String)
    /// The change is made wherever its lines are found.
    case everywhere
    case folder(String)
    case input(String)
    case reason(String)

    static func parts(of choice: AgentChoice) -> [ChoicePart] {
        func texts(_ name: AgentChoice.Detail.Name) -> [String] { choice.details.filter { $0.name == name }.map(\.text) }
        // Each change stays under the file it is for: a patch names several.
        var files: [ChoicePart] = []
        for detail in choice.details {
            if detail.name == .file { files.append(.code(label: "File", detail.text)) }
            guard detail.name == .change else { continue }
            if case .change(let before) = files.last { files[files.count - 1] = .change(before + "\n" + detail.text) } else { files.append(.change(detail.text)) }
        }
        // Only beside a change are these two known to mean this.
        let input: [ChoicePart] = texts(.input).compactMap { text in
            switch text {
            case "replace_all: false" where files.contains(where: \.isChange): nil
            case "replace_all: true" where files.contains(where: \.isChange): .everywhere
            default: .input(text)
            }
        }
        return texts(.command).map { .code(label: "Command", $0) } + files + texts(.host).map { .code(label: "Host", $0) }
            + texts(.folder).map(ChoicePart.folder) + input + texts(.reason).map(ChoicePart.reason)
    }

    private var isChange: Bool { if case .change = self { true } else { false } }

    /// A change for VoiceOver, which would read the marks as "hyphen" and "plus", or not at all.
    static func spoken(change: String) -> String {
        change.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.hasPrefix("-") ? "Removed: \(line.dropFirst())" : line.hasPrefix("+") ? "Added: \(line.dropFirst())" : String(line)
        }.joined(separator: "\n")
    }
}

private struct ChoicePartView: View {
    let part: ChoicePart
    let agent: String
    let theme: TermTheme

    var body: some View {
        switch part {
        case .code(let label, let text):
            CodeText(text: text, label: label, spoken: text, theme: theme).modifier(Box(theme: theme))
        case .change(let text):
            CodeText(text: text, label: "Change", spoken: ChoicePart.spoken(change: text), isChange: true, theme: theme).modifier(Box(theme: theme))
        case .everywhere:
            Text(verbatim: ChoiceCopy.everywhere).font(.callout).foregroundStyle(theme.fg).fixedSize(horizontal: false, vertical: true)
        case .folder(let folder):
            VStack(alignment: .leading, spacing: 2) {
                Text("In").font(.footnote).foregroundStyle(theme.chrome.secondary).accessibilityHidden(true)
                CodeText(text: folder, label: "In", spoken: folder, theme: theme)
            }
        case .input(let text):
            CodeText(text: text, label: "Also", spoken: text, theme: theme)
        case .reason(let text):
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: ChoiceCopy.says(agent)).font(.footnote.weight(.medium))
                Text(verbatim: text).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(theme.chrome.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(ChoiceCopy.says(agent)), \(text)")
        }
    }

    private struct Box: ViewModifier {
        let theme: TermTheme

        func body(content: Content) -> some View {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            content.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.bg, in: shape)
                .overlay(shape.stroke(theme.chrome.divider, lineWidth: 1))
        }
    }
}

/// Text in a fixed-width font that is never cut and never scrolls sideways: it breaks at any character, so
/// what a line holds is what is there. It can be selected. One element for VoiceOver, with every sign read
/// out: `rm -r a / b` and `rm -r a/b` must not sound alike.
struct CodeText: UIViewRepresentable {
    let text: String
    let label: String
    let spoken: String
    var isChange = false
    let theme: TermTheme
    @Environment(\.dynamicTypeSize) private var size

    final class View: UITextView {
        var spoken = ""
        override var accessibilityAttributedValue: NSAttributedString? {
            get { NSAttributedString(string: spoken, attributes: [.accessibilitySpeechPunctuation: true]) }
            set {}
        }
        override var accessibilityValue: String? {
            get { spoken }
            set {}
        }
        override var accessibilityTraits: UIAccessibilityTraits {
            get { .staticText }
            set {}
        }
    }

    func makeUIView(context: Context) -> View {
        let view = View()
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.isAccessibilityElement = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: View, context: Context) {
        view.spoken = spoken
        view.accessibilityLabel = label
        let next = attributed()
        if view.attributedText != next { view.attributedText = next }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: View, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: ceil(uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
    }

    private func attributed() -> NSAttributedString {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        // As it is written, whatever script it starts with.
        paragraph.baseWritingDirection = .leftToRight
        paragraph.alignment = .left
        let font = UIFontMetrics(forTextStyle: .callout).scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .regular), compatibleWith: traits)
        let all: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.uiFG, .paragraphStyle: paragraph]
        guard isChange else { return NSAttributedString(string: text, attributes: all) }
        let out = NSMutableAttributedString()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (i, line) in lines.enumerated() {
            var with = all
            // The marks say it, and the color only helps.
            if line.hasPrefix("-") { with[.backgroundColor] = UIColor(theme.chrome.error).withAlphaComponent(0.18) }
            if line.hasPrefix("+") { with[.backgroundColor] = UIColor(theme.chrome.done).withAlphaComponent(0.18) }
            out.append(NSAttributedString(string: String(line), attributes: with))
            if i < lines.count - 1 { out.append(NSAttributedString(string: "\n", attributes: all)) }
        }
        return out
    }
}

/// One question: its options, and a field where it takes the person's own words.
private struct QuestionView: View {
    let question: AgentChoice.Question
    @Binding var form: ChoiceForm
    let theme: TermTheme
    let isWhole: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !question.header.allSatisfy(\.isWhitespace) {
                Text(verbatim: question.header).font(.footnote.weight(.medium)).foregroundStyle(theme.chrome.secondary)
            }
            if !question.text.allSatisfy(\.isWhitespace) {
                Text(verbatim: question.text).font(.body.weight(.medium)).foregroundStyle(theme.fg).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(question.options, id: \.id) { option in
                Button { form.pick(option.id, question) } label: {
                    row(form.isPicked(option.id, question)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: option.label).foregroundStyle(theme.fg)
                            if !option.description.allSatisfy(\.isWhitespace) {
                                Text(verbatim: option.description).font(.callout).foregroundStyle(theme.chrome.secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(form.isPicked(option.id, question) ? .isSelected : [])
            }
            if question.other {
                let isOther = form.other.contains(question.id)
                // A field that grows has no first line to stand beside.
                row(isOther, .top) {
                    TextField("Another answer", text: Binding { form.text(question) } set: { form.write($0, question) },
                              prompt: Text("Another answer").foregroundStyle(theme.chrome.tertiary), axis: .vertical)
                        .lineLimit(1...8)
                        .foregroundStyle(theme.fg)
                }
                // The mark beside words that are there and not chosen.
                .onTapGesture { if !isOther, !form.text(question).allSatisfy(\.isWhitespace) { form.pickOther(question) } }
            }
        }
        .disabled(!isWhole)
    }

    private func row(_ isOn: Bool, _ alignment: VerticalAlignment = .firstTextBaseline, @ViewBuilder _ words: () -> some View) -> some View {
        HStack(alignment: alignment, spacing: 12) {
            Image(systemName: question.multiple ? (isOn ? "checkmark.square.fill" : "square") : (isOn ? "largecircle.fill.circle" : "circle"))
                .foregroundStyle(isOn ? theme.accent : theme.chrome.tertiary)
                .accessibilityHidden(true)
            words().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
