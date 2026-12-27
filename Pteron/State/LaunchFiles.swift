import Foundation

/// What the person's own launches keep: the drafts, the recent messages and the results seen. A
/// test launch must neither read nor change them. `-sample` is one here though it writes the
/// widgets' snapshot (`GlanceWriter.Mode`): it shows the sample computer alone, so to it every
/// real computer looks removed. That argument exists in Debug builds only; a person who adds
/// the sample computer in the app has it beside their own, in a launch of their own.
@MainActor
struct LaunchFiles {
    var defaults: UserDefaults = .standard
    var testHost = PteronApp.isTestHost
    /// The folder of the drafts and the recent messages.
    var drafts = DraftStore.standardFolder
    var results = SeenResultsStore.standardFile

    var areKept: Bool {
        #if DEBUG
        if AppModel.sample(in: defaults) != nil { return false }
        #endif
        return GlanceWriter.Mode.current(defaults: defaults, testHost: testHost) == .live(only: nil)
    }
}
