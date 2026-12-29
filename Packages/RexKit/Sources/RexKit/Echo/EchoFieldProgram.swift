import Foundation

// Predicted echo in an agent's own message field (docs/terminal.md, Predicted echo). Where the
// field is on the screen is the app's to say (`EchoGrid.field`); here is how its program shows the
// cursor, and what the predictor knows about a screen that is drawn in synchronized updates.

/// Where a typed key may be a guess.
public enum EchoPlace: Equatable, Sendable {
    /// A shell's prompt.
    case prompt
    /// The main message field of an agent in front.
    case field(AgentKind)
}

/// An agent's main message field as it stands on the screen, with the cursor in it.
public struct EchoField: Equatable, Sendable {
    /// The row with the field's mark, in the first column.
    public var markRow: Int
    /// The first character of its text, nil when it is empty.
    public var first: UInt32?
    /// It is empty and shows a hint, which the first key takes away.
    public var hinted: Bool
    /// The screen says that vim's INSERT mode is on.
    public var inserts: Bool

    public init(markRow: Int, first: UInt32? = nil, hinted: Bool = false, inserts: Bool = false) {
        self.markRow = markRow
        self.first = first
        self.hinted = hinted
        self.inserts = inserts
    }
}

/// The synchronized updates (mode 2026) seen on a screen. Between two of them the screen is
/// finished: what a program wants shown, and not a part of it.
public struct EchoUpdates: Equatable, Sendable {
    /// Updates that ended.
    public private(set) var ended = 0
    /// The last thing seen is the end of an update.
    public private(set) var isFinished = false

    public init() {}

    public mutating func begin() { isFinished = false }
    public mutating func end() {
        ended += 1
        isFinished = true
    }
    /// The screen changed in another way, or an update was not waited for: only the end of the next one
    /// finishes it.
    public mutating func lose() { isFinished = false }
}

/// How the programs whose field is known show their cursor on a finished screen.
public enum EchoFieldProgram {
    public enum Cursor: Equatable, Sendable {
        /// The terminal's own.
        case shown
        /// The program hides the terminal's cursor and paints its cell inverse; the colour is the
        /// painted cell's, `.default` the theme's foreground.
        case painted(EchoColor)
    }

    public static func isKnown(_ agent: AgentKind) -> Bool { agent == .claude || agent == .codex }

    /// The cursor of `agent`'s field, or nil when it shows none: then nothing is guessed. Codex's
    /// lists look like its field, and only the hidden cursor tells them apart. Claude Code
    /// paints its own, unless the person set it to use the terminal's.
    public static func cursor(_ agent: AgentKind, _ grid: some EchoGrid) -> Cursor? {
        switch agent {
        case .codex:
            return grid.cursorVisible ? .shown : nil
        case .claude:
            let cell = grid.cell(grid.cursorX, grid.cursorY)
            if grid.cursorVisible { return cell.inverse ? nil : .shown }
            return cell.inverse ? .painted(cell.fg) : nil
        default:
            return nil
        }
    }
}
