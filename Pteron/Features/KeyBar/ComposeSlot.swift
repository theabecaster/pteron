import Foundation

/// One pane's compose: whether it is open and the draft. In memory only, for as long as the app
/// runs: `TerminalHostPool` keeps one per pane (`ComposeSlots`), so a draft outlives a parked or
/// evicted host and goes with the pane's session or computer.
@MainActor
final class ComposeSlot {
    var open = false { didSet { dropDelivered() } }
    var text = ""
    /// The message the pane's agent was started with and has taken (`PendingTasks`), until its
    /// copy here is dropped.
    private var delivered: String?

    /// The agent has `message`: its copy goes, so it isn't sent a second time. Not while compose
    /// is open, and never once it was edited.
    func wasDelivered(_ message: String) {
        delivered = message
        dropDelivered()
    }

    private func dropDelivered() {
        guard !open, let message = delivered else { return }
        delivered = nil
        if text == message { text = "" }
    }
}

/// The panes' compose slots, by pane. Owned by `TerminalHostPool`.
@MainActor
final class ComposeSlots {
    private var slots: [TerminalHostPool.Key: ComposeSlot] = [:]

    /// The pane's slot, made on first use.
    func slot(for key: TerminalHostPool.Key) -> ComposeSlot {
        if let s = slots[key] { return s }
        let s = ComposeSlot()
        slots[key] = s
        return s
    }

    /// Lets go of the slots of panes that are gone: `gone` says which.
    func drop(where gone: (TerminalHostPool.Key) -> Bool) {
        slots = slots.filter { !gone($0.key) }
    }

    /// A pane's tab moved to another session: its slot, and the draft in it, go along.
    func rekey(_ old: TerminalHostPool.Key, to new: TerminalHostPool.Key) {
        guard let s = slots.removeValue(forKey: old) else { return }
        slots[new] = s
    }

    var count: Int { slots.count }
}
