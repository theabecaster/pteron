import SwiftUI

/// Setting up root commands for one computer, a step at a time (docs/root-commands.md, Setup). The app shows
/// what to run there and runs nothing itself.
struct RootSetupSheet: View {
    let setup: RootSetup
    let theme: TermTheme
    @Environment(\.dismiss) private var dismiss
    @State private var forgets = false

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) { page }
                        .frame(maxWidth: 480, alignment: .leading)
                        .padding(24)
                        .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: isCentered ? .center : .top)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(theme.chrome.sidebar)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isOver ? "Done" : "Cancel") { dismiss() }.foregroundStyle(theme.accent)
                }
            }
        }
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        // The computer may be paired by then: only a tap leaves these steps.
        .interactiveDismissDisabled(isDeciding)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in setup.left() }
        .onAppear { setup.opened() }
        .onDisappear { setup.close() }
        .onChange(of: setup.phase) { UIAccessibility.post(notification: .screenChanged, argument: nil) }
        .alert(RootSetupCopy.forgetTitle(setup.computer), isPresented: $forgets) {
            Button("Forget", role: .destructive, action: setup.forget)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: RootSetupCopy.forgetMessage(setup.computer))
        }
    }

    private var isOver: Bool {
        switch setup.phase {
        case .paired, .refused: true
        default: false
        }
    }

    private var isDeciding: Bool {
        switch setup.phase {
        case .digits, .question: true
        default: false
        }
    }

    private var isCentered: Bool {
        switch setup.phase {
        case .confirming, .digits, .question: true
        default: false
        }
    }

    @ViewBuilder
    private var page: some View {
        let computer = setup.computer
        switch setup.phase {
        case .about(let problem, let another):
            title(RootSetupCopy.title)
            ForEach(RootSetupCopy.about(computer, setup.methodName), id: \.self) { text($0) }
            if setup.notificationsAreOff {
                warning(RootSetupCopy.off(computer))
            } else {
                if let problem { warning(problem) }
                if another {
                    text(RootSetupCopy.another(computer))
                    line(nil, RootProgram.remove)
                }
                strong("Continue", setup.start)
            }
        case .waiting:
            title(RootSetupCopy.runTitle(computer))
            text(RootSetupCopy.plainTerminal)
            if let lines = setup.lines {
                line("1", lines.download)
                line("2", lines.install)
                text(RootSetupCopy.check)
                text(RootSetupCopy.thenPair)
                line("3", RootProgram.pair)
            }
            text(RootSetupCopy.digits)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                text(RootSetupCopy.waiting(computer))
            }
            .accessibilityElement(children: .combine)
        case .confirming(let isAsking, let problem):
            title(RootSetupCopy.title)
            text(RootSetupCopy.answered(computer))
            if let problem { warning(problem) }
            strong(RootSetupCopy.proof(setup.methodName), setup.confirm).disabled(isAsking)
        case .digits(let code):
            title(RootSetupCopy.typeThis(computer))
            digits(code)
        case .question(let code):
            digits(code)
            title(RootSetupCopy.question(computer))
            strong("Yes", setup.yes)
            Button(action: setup.no) { RootWide(title: "No") }.buttonStyle(.bordered)
        case .refused:
            title(RootSetupCopy.title)
            text(RootSetupCopy.refused(computer))
            line(nil, RootProgram.remove)
        case .paired(let problem):
            title(RootSetupCopy.paired(computer))
            if let problem { warning(problem) }
            text(RootSetupCopy.tellAgents)
            line(nil, RootSetupCopy.instructions)
            if setup.notificationsAreOff {
                warning(RootSetupCopy.off(computer))
            } else if setup.lines != nil {
                Button(action: setup.start) { RootWide(title: "Pair Again") }.buttonStyle(.bordered).padding(.top, 8)
            }
            Button(role: .destructive) { forgets = true } label: { RootWide(title: "Forget…") }.buttonStyle(.bordered)
            text(RootSetupCopy.remove).font(.footnote).padding(.top, 8)
            line(nil, RootProgram.remove)
        }
    }

    private func title(_ words: String) -> some View {
        Text(verbatim: words).font(.title2.weight(.semibold)).foregroundStyle(theme.fg)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    /// The names of programs in our own words are set as code.
    private func text(_ words: String) -> some View {
        words.split(separator: "`", omittingEmptySubsequences: false).enumerated()
            .reduce(Text(verbatim: "")) { all, part in
                Text("\(all)\(Text(verbatim: String(part.element)).fontDesign(part.offset.isMultiple(of: 2) ? nil : .monospaced))")
            }
            .foregroundStyle(theme.chrome.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ words: String) -> some View {
        Text(verbatim: words).font(.callout).foregroundStyle(theme.chrome.blocked).fixedSize(horizontal: false, vertical: true)
    }

    private func strong(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { RootWide(title: title, strong: true).onAccent(theme) }.buttonStyle(.borderedProminent).padding(.top, 8)
    }

    private func digits(_ code: String) -> some View {
        Text(verbatim: code)
            .font(.system(.largeTitle, design: .monospaced).weight(.semibold)).foregroundStyle(theme.fg)
            .minimumScaleFactor(0.5).lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            // One at a time, as they are typed.
            .accessibilityLabel(code.map(String.init).joined(separator: " "))
    }

    /// Text to take to the computer, whole, with its two ways there.
    private func line(_ number: String?, _ code: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let number { Text(verbatim: "\(number).").font(.footnote.weight(.semibold)).foregroundStyle(theme.chrome.secondary).accessibilityHidden(true) }
            CodeText(text: code, label: number.map { "Line \($0)" } ?? "Text", spoken: code, theme: theme)
            HStack(spacing: 20) {
                RootCopyButton(text: code)
                ShareLink(item: code) { Label("Share", systemImage: "square.and.arrow.up").frame(minHeight: 44) }
            }
            .font(.callout.weight(.medium))
            .buttonStyle(.borderless)
            .padding(.bottom, -8)
        }
        .modifier(RootBox(theme: theme))
    }
}

private struct RootCopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            Haptic.selection()
            copied = true
            UIAccessibility.post(notification: .announcement, argument: "Copied")
        } label: {
            Label("Copy", systemImage: copied ? "checkmark" : "doc.on.doc").frame(minHeight: 44)
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}
