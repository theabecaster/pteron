import GlanceModel
import SwiftUI

/// The top level's Require Face ID, named for what this device has. The switch moves only once
/// the person passed the check.
struct LockSection: View {
    let theme: TermTheme
    @Environment(AppModel.self) private var model
    @Environment(Prefs.self) private var prefs
    @Environment(\.scenePhase) private var phase
    @State private var on = false
    @State private var asking = false
    /// Read when the section shows and on each return: it may have changed in iOS Settings.
    @State private var method = LockMethod.faceID

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { on }, set: turn)) {
                Label(LockCopy.title(method), systemImage: method.symbol)
            }
            .disabled(asking || (method == .none && !on))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(lines, id: \.self) { SettingsFooter($0, theme) }
            }
        }
        .settingsRows(theme)
        .onChange(of: prefs.requireFaceID, initial: true) { _, now in on = now }
        .onChange(of: phase, initial: true) { _, _ in method = model.lock.method }
    }

    private var lines: [String] {
        if method == .none, !on { return [LockCopy.passcodeFirst] }
        var lines = [LockCopy.footer]
        if case .passcode(let refused?) = method { lines.append(LockCopy.refused(refused)) }
        let shown = model.push.stillShowingText
        return lines + LockCopy.stillShown(old: shown.old, away: shown.away)
    }

    private func turn(_ now: Bool) {
        on = now
        asking = true
        Task {
            _ = await model.requireFaceID(now)
            // Also back to where it was, when the check was cancelled.
            on = prefs.requireFaceID
            asking = false
        }
    }
}
