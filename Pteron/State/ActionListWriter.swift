import Foundation
import GlanceModel

/// Writes `ActionList`, the actions a control, a widget or a shortcut can be given: when a
/// computer's list was read, when a computer was removed, and as the app leaves. The only writer
/// of the file, which it touches only off the main thread and only when it would say something else.
@MainActor
final class ActionListWriter {
    var computers: @MainActor () -> [ActionList.Computer] = { [] }
    var palette: @MainActor () -> GlanceSnapshot.Palette = { .standard }
    /// Require Face ID is on: no name goes into the file.
    var redacts: @MainActor () -> Bool = { false }

    private let file: ActionListFile?
    private let reload: @MainActor () -> Void
    private var again = false
    private var writing: Task<Void, Never>?

    /// `store` nil: it writes nothing, as in a test launch.
    init(store: (@Sendable () -> GlanceStore?)?, reload: @escaping @MainActor () -> Void) {
        file = store.map(ActionListFile.init)
        self.reload = reload
    }

    var isOn: Bool { file != nil }

    /// The list may be another one. What it says is taken when its turn comes, so of a burst the
    /// last state is written.
    func changed() {
        guard let file else { return }
        again = true
        guard writing == nil else { return }
        writing = Task {
            while again {
                again = false
                if await file.update(computers(), palette: palette(), redacted: redacts()) { reload() }
            }
            writing = nil
        }
    }

    func flush() async {
        changed()
        await writing?.value
    }
}

private actor ActionListFile {
    private let find: @Sendable () -> GlanceStore?
    /// The last list with its names, for a computer that is offline when they may show again. Only
    /// here: while they may not, the file has none.
    private var named: ActionList?

    init(find: @escaping @Sendable () -> GlanceStore?) { self.find = find }

    /// True when the file says something new.
    func update(_ computers: [ActionList.Computer], palette: GlanceSnapshot.Palette, redacted: Bool) -> Bool {
        guard let store = find() else { return false }
        let old = store.actions(), all = ActionList(computers: computers, palette: palette, previous: named ?? old)
        let new = redacted ? all.redacted() : all
        if new == old {
            named = all
            return false
        }
        guard old != nil || redacted || !new.rows.isEmpty else { return false }
        // The names from before must not stay where the list can't be written. Without one none is
        // shown either.
        let done = (try? store.write(new)) != nil || redacted && (try? store.removeActions()) != nil
        if done { named = all }
        return done
    }
}
