import GlanceModel
import SwiftUI

/// A pane whose block can't be drawn as a terminal (`BlockInfo.drawsAsTerminal`): it says where to see it.
/// Taps and swipes do what they do on a terminal, so the pane is never a dead end.
struct NoTerminalPane: View {
    let onFocus: () -> Void
    let onSwipe: ((Int) -> Void)?

    @Environment(Prefs.self) private var prefs
    @Environment(\.colorScheme) private var scheme

    static let message = "This pane can't be shown in \(Brand.appName). Open it in Rex on your computer."

    var body: some View {
        let theme = prefs.theme(for: scheme)
        VStack(spacing: 14) {
            Image(systemName: "macwindow")
                .font(.system(size: 34))
                .foregroundStyle(theme.fg.opacity(0.85))
                .accessibilityHidden(true)
            Text(Self.message)
                .font(.subheadline)
                .foregroundStyle(theme.chrome.secondary)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: 320)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bg)
        .contentShape(Rectangle())
        .onTapGesture(perform: onFocus)
        .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
            let move = drag.translation
            guard abs(move.width) > 60, abs(move.width) > abs(move.height) * 1.5 else { return }
            onSwipe?(move.width < 0 ? 1 : -1)
        })
    }
}
