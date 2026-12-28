import UIKit

/// Who held a pane's keyboard before an app surface took it (find's field, later the palette, the
/// file browser, the share sheet), so the surface can give it back exactly: shown, quiet, to
/// nobody, or to the pane's own find field.
enum KeyboardRecord: Equatable {
    /// The pane's terminal, first responder, with the system keyboard and the key bar (or
    /// compose's field in that bar, which takes it again from the terminal).
    case shown
    /// The terminal, first responder with the empty input view: hardware keys, nothing shown.
    case quiet
    /// Nobody in the pane (the keyboard was down).
    case none
    /// The pane's find field: in the keyboard's accessory slot, or in the pane (`accessory` false).
    case ownFindField(accessory: Bool)

    /// What the pane holds now.
    @MainActor
    static func capture(_ host: TerminalHost) -> KeyboardRecord {
        if let field = host.findFieldHoldingKeyboard { return .ownFindField(accessory: field == .accessory) }
        // Compose's field: the terminal's keyboard, which hands it back to the field.
        if host.composeHoldsKeyboard { return .shown }
        guard host.term.isFirstResponder else { return .none }
        return host.keyboardQuiet ? .quiet : .shown
    }
}

/// A pane, and the window it was in when something about it began there: a sheet that takes its
/// keyboard, a question over it, a pick for it. Asked when that acts (`WindowModel.mayAct`). A pane in
/// no window of the app's (a replay, a test) may always be acted on.
@MainActor
struct PanePlace {
    private weak var window: WindowModel?
    private let block: String?

    init(_ host: TerminalHost?) {
        window = host?.windowPanes?.appWindow
        block = window == nil ? nil : host?.stream.blockID
    }

    init(_ block: String, in window: WindowModel?) {
        self.window = window
        self.block = block
    }

    /// `view`: the pane, or a view in it.
    init(of view: UIView?) {
        self.init(sequence(first: view, next: { $0?.superview }).lazy.compactMap { $0 as? TerminalHost }.first)
    }

    var holds: Bool {
        guard let block else { return true }
        return window?.mayAct(onBlock: block) == true
    }

    /// The same for what the person picked or confirmed: a notice says why nothing happens.
    func takes() -> Bool {
        if holds { return true }
        Notice.shared.show(TabElsewhere.text, style: .neutral, in: window)
        return false
    }
}

extension TerminalHost {
    /// Notes who has the pane's keyboard, for a sheet that is about to take it. What it returns gives it
    /// back, unless the pane is another window's by then.
    func lendKeyboard() -> @MainActor () -> Void {
        let record = KeyboardRecord.capture(self), place = PanePlace(self)
        return { [weak self] in if place.holds { self?.retakeKeyboard(record) } }
    }

    /// Gives the keyboard back as `record` says. A find field gets it back through the same
    /// hand-over find uses (never through the terminal). Nothing happens when the right responder
    /// already holds it, so a cover that already gave it back costs no second frame change.
    /// `quiet` overrides whether the terminal shows its keyboard (`.shown` / `.quiet`).
    ///
    /// While another window of the app is in use nothing is taken: the pane gets it when its own window
    /// is in use again.
    func retakeKeyboard(_ record: KeyboardRecord, quiet: Bool? = nil) {
        guard !waitsForWindow(with: record) else { return }
        guard record != KeyboardRecord.capture(self) || quiet.map({ $0 != keyboardQuiet }) == true else { return }
        switch record {
        case .shown, .quiet:
            let q = quiet ?? (record == .quiet)
            setKeyboardQuiet(q)
            if !term.isFirstResponder { _ = term.becomeFirstResponder() }
        case .none:
            resignFindField()
            // A field in the terminal's accessory slot that resigns gives first responder back
            // to the terminal (UIKit's own rule for input accessories): resign that too.
            if term.isFirstResponder { _ = term.resignFirstResponder() }
        case .ownFindField:
            focusFindField()
        }
    }
}
