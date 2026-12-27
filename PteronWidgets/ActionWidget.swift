import AppIntents
import GlanceModel
import GlanceUI
import SwiftUI
import WidgetKit

/// The Home Screen widget of one Rex action. A tap opens the app, which asks before it runs.
struct ActionWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: GlanceKind.action, intent: PickActionForWidget.self, provider: ActionProvider()) { entry in
            ActionWidgetEntryView(entry: entry)
        }
        .configurationDisplayName(ActionText.widget)
        .description(ActionText.description)
        .supportedFamilies([.systemSmall])
        .promptsForUserConfiguration()
    }
}

/// The words of the action's widget and control.
enum ActionText {
    static let widget = "Rex Action"
    static let control = "Run Rex Action"
    static var description: String { "Opens \(Brand.appName) and asks before it runs the action you choose." }
    static let symbol = "bolt.fill"
}

struct PickActionForWidget: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Rex Action"
    @Parameter(title: "Action") var action: ActionEntity?
}

struct PickActionForControl: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Run Rex Action"
    @Parameter(title: "Action") var action: ActionEntity?
}

struct ActionEntry: TimelineEntry {
    let date: Date
    /// Nil until one is chosen.
    let pin: ActionList.Pin?
    let palette: GlanceSnapshot.Palette
}

/// One entry, until the app asks for another when its list or its colors changed.
struct ActionProvider: AppIntentTimelineProvider {
    private func entry(_ pin: ActionList.Pin?) -> ActionEntry {
        ActionEntry(date: Date(), pin: pin, palette: GlanceStore.shared()?.actions()?.palette ?? .standard)
    }

    /// The gallery's: made up, never the person's.
    private var example: ActionList.Pin {
        ActionList.Pin(link: ActionLink(server: "example", name: "deploy", title: "Deploy"), computer: "studio")
    }

    func placeholder(in context: Context) -> ActionEntry { entry(example) }

    func snapshot(for configuration: PickActionForWidget, in context: Context) async -> ActionEntry {
        entry(context.isPreview ? configuration.action?.now ?? example : configuration.action?.now)
    }

    func timeline(for configuration: PickActionForWidget, in context: Context) async -> Timeline<ActionEntry> {
        Timeline(entries: [entry(configuration.action?.now)], policy: .never)
    }
}

private struct ActionWidgetEntryView: View {
    let entry: ActionEntry
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        let colors = GlanceColors.pick(entry.palette, system: scheme)
        ActionWidgetView(pin: entry.pin, style: GlanceStyle(colors: colors, mode: mode))
            .environment(\.colorScheme, colors.scheme)
            .containerBackground(for: .widget) { colors.canvas }
            .widgetURL(entry.pin?.link.url ?? DeepLink.open.url)
    }
}
