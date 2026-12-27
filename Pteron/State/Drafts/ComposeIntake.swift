import Foundation

/// The one way into a pane's draft for anything but the person's own typing: a quoted reply and
/// whatever else hands text to an agent. It only adds, at the end, and never sends. Owned by
/// `AppModel`, so sources without a pane on screen reach it too.
@MainActor
final class ComposeIntake {
    enum Show {
        /// The draft only.
        case quietly
        /// Compose opens with the keyboard, now or when the pane is on screen.
        case open
    }

    let slots = ComposeSlots()
    /// The panes' terminals. Set by `RootView`; without it a draft is added all the same.
    weak var pool: TerminalHostPool?
    /// The items added last, newest last.
    private(set) var taken: [UUID] = []
    static let takenLimit = 64

    /// Adds `item` to the pane's draft. An item it has already added changes nothing.
    func add(_ item: DraftItem, to key: TerminalHostPool.Key, show: Show) {
        let slot = slots.slot(for: key)
        let host = pool?.host(for: key)
        if !taken.contains(item.id) {
            taken = (taken + [item.id]).suffix(Self.takenLimit)
            let suffix = DraftInsert.suffix(for: item.pieces, after: slot.text)
            // In the field on screen in place: the cursor's text, undo and an input method stay.
            if let host { host.composeAppend(suffix) } else { slot.text += suffix }
        }
        guard show == .open else { return }
        if host?.showCompose() == true { return }
        // The pane is not on screen, or not the active one yet: Compose is open when it is, and
        // the keyboard comes if that is soon.
        slot.open = true
        pool?.owe(key, quiet: false)
    }
}
