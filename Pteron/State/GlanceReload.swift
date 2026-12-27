import GlanceModel
import WidgetKit

/// Asks WidgetKit to draw the app's widgets again from the snapshot.
enum GlanceReload {
    @MainActor static func all() {
        WidgetCenter.shared.reloadTimelines(ofKind: GlanceKind.agents)
    }

    /// The widgets and the controls that were given a Rex action, once the list of them changed.
    @MainActor static func actions() {
        WidgetCenter.shared.reloadTimelines(ofKind: GlanceKind.action)
        ControlCenter.shared.reloadControls(ofKind: GlanceKind.actionControl)
    }
}
