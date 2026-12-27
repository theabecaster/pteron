import GlanceModel
import GlanceUI
import SwiftUI
import WidgetKit

/// One Rex action and the computer it runs on, dimmed once it is no longer there.
struct ActionWidgetView: View {
    /// Nil until one is chosen.
    let pin: ActionList.Pin?
    let style: GlanceStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(style.fullColor ? style.colors.accent : .primary)
                .widgetAccentable()
                .accessibilityHidden(true)
            Spacer(minLength: 4)
            if let pin {
                Text(pin.link.title)
                    .font(GlanceType.headline(small: false))
                    .foregroundStyle(style.fg)
                    .lineLimit(3)
                    .minimumScaleFactor(0.7)
                    .privacySensitive()
                Text(pin.computer ?? ActionList.Pin.gone)
                    .font(GlanceType.name)
                    .foregroundStyle(style.secondary)
                    .lineLimit(1)
                    .privacySensitive()
            } else {
                Text("Rex Action")
                    .font(GlanceType.headline(small: false))
                    .foregroundStyle(style.fg)
                    .minimumScaleFactor(0.7)
                Text("Touch and hold to choose one")
                    .font(GlanceType.name)
                    .foregroundStyle(style.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .opacity(pin != nil && pin?.computer == nil ? style.dim : 1)
        .dynamicTypeSize(...GlanceType.largestText)
        .accessibilityElement(children: .combine)
    }
}
