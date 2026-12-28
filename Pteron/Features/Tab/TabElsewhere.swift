import SwiftUI

/// In the tab's place while another window of the app shows it: a pane has one size on its computer,
/// so a tab is live in one window at a time (`TabHolder`). Show Here moves it to this one.
struct TabElsewhere: View {
    static let text = "This tab is open in another window."
    static let show = "Show Here"

    @Environment(\.colorScheme) private var scheme
    @Environment(Prefs.self) private var prefs
    @Environment(\.verticalSizeClass) private var vSize
    @Environment(\.verticalBarEdge) private var barEdge
    /// Tab mode: what the strip's session chip and waiting pill run.
    var strip: StripRoutes?
    let onShow: () -> Void

    var body: some View {
        let theme = prefs.theme(for: scheme)
        VStack(spacing: 0) {
            if prefs.navigation == .tabs {
                TabStrip(target: nil, bar: barEdge != nil, height: vSize == .compact ? 34 : 44, theme: theme,
                         actions: StripActions(jump: { strip?.jump($0) }, sessions: { strip?.run($0) }), routes: strip) {
                    EmptyView()
                }
            }
            VStack(spacing: 14) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(theme.chrome.mark)
                    .accessibilityHidden(true)
                Text(Self.text)
                    .font(.subheadline)
                    .foregroundStyle(theme.chrome.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 30)
                Button(Self.show, action: onShow)
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.bg.ignoresSafeArea())
        }
        .background(theme.chrome.canvas.ignoresSafeArea())
    }
}
