import AppIntents
import GlanceModel
import UIKit

extension OpenLinkIntent {
    /// The app's half of a control's intent (PteronWidgets/OpenLinkIntent.swift): the system has
    /// brought the app forward and runs the intent here. Opening the link's own URL sends it
    /// through `onOpenURL` like any other link, so there is one way in and nothing to inject.
    @MainActor
    func open(_ url: URL) async {
        let opened = await UIApplication.shared.open(url)
        #if DEBUG
        // Beside `OPEN_LINK <link> run`: the system didn't hand the URL back to the app.
        if !opened { NSLog("OPEN_LINK %@ refused", url.host() ?? "") }
        #else
        _ = opened
        #endif
    }
}

/// The shortcut "Run Rex Action", also for Siri and the Action button. It runs nothing: it opens the
/// same card as the control does, by the same link.
struct RunActionIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Rex Action"
    static let description = IntentDescription("Opens the app and asks before it runs one of your computers' Rex actions.")
    static let openAppWhenRun = true
    /// The system asks for the unlock before it opens an app. Said here too.
    static let authenticationPolicy = IntentAuthenticationPolicy.requiresAuthentication

    @Parameter(title: "Action") var action: ActionEntity

    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$action)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        let link = OpenLinkIntent(action: action.now.link)
        await link.open(link.url)
        return .result()
    }
}
