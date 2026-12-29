import SwiftUI

/// The offline screen in one line, over a tab's saved text: what is wrong and the one thing to do. A
/// tap on what is wrong opens the whole screen.
struct OfflineBar: View {
    /// What the bar says and offers, from the computer's problem.
    struct Content: Equatable {
        enum Button: Equatable {
            case tryAgain
            /// In place of Try Again, where that can't help (`OfflineAction.instead`).
            case act(OfflineAction)
        }

        var title: String
        /// Nil with nothing to do: the computer is back and its sessions are loading.
        var button: Button?

        static func of(_ problem: ConnectionProblem.Kind?, computer: String, address: String) -> Content {
            guard let problem else { return Content(title: OfflineCopy.restoring.message, button: nil) }
            return Content(title: OfflineCopy.of(problem, server: computer, address: address).title,
                           button: OfflineAction.instead(of: problem).map { .act($0) } ?? .tryAgain)
        }
    }

    static let height: CGFloat = 44

    @Environment(WindowModel.self) private var appWindow
    let server: ServerConnection
    let theme: TermTheme
    let onDetails: () -> Void

    var body: some View {
        let content = Content.of(server.phase.problem?.kind, computer: server.config.name, address: server.config.url)
        HStack(spacing: 8) {
            Button(action: onDetails) {
                Text(content.title)
                    .foregroundStyle(theme.fg)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityHint("Shows what to check.")
            switch content.button {
            case .tryAgain?:
                action(server.retrying ? "Trying…" : "Try Again") {
                    Haptic.tap()
                    server.retryNow()
                }
                .disabled(server.retrying)
            case .act(let a)?:
                action(a.title) { a.perform(for: server, in: appWindow) }
            case nil:
                ProgressView().controlSize(.small).tint(theme.chrome.secondary)
            }
        }
        .buttonStyle(.plain)
        .font(.subheadline)
        .dynamicTypeSize(...TitleLine.typeLimit)
        .padding(.horizontal, 12)
        .frame(height: Self.height)
        .background(theme.chrome.canvas)
        .overlay(alignment: .bottom) { theme.chrome.divider.frame(height: 1) }
    }

    private func action(_ title: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title)
                .fontWeight(.medium)
                .foregroundStyle(theme.accent)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 44, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
    }
}
