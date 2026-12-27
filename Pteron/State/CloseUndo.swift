import RexKit

/// Which close the Undo notice may bring back. The server's Undo Close names no close: it reopens
/// this client's newest one. So the notice stands only while the close it names is known to be
/// that one, and goes as soon as it may not be. One per computer. Pure.
struct CloseUndo {
    struct Token: Equatable {
        fileprivate var number: Int
        fileprivate var connection: Int
    }

    private var made = 0
    private var newest: Token?
    private var blocks: Set<String> = []

    /// A close is about to be sent, of these blocks: no earlier one is the newest any more.
    /// `connection`: the server keeps the closes of one connection only.
    mutating func begin(blocks: Set<String>, connection: Int) -> Token {
        made += 1
        let token = Token(number: made, connection: connection)
        newest = token
        self.blocks = blocks
        return token
    }

    /// Nothing can be named any more: an undo went out, or the connection changed.
    mutating func retire() {
        newest = nil
        blocks = []
    }

    /// The server freed a block. It keeps the blocks of a close that can be undone, so one of the
    /// newest close's means that close can't be, or not whole. True when it was one of those.
    mutating func freed(_ block: String) -> Bool {
        guard blocks.contains(block) else { return false }
        retire()
        return true
    }

    func isNewest(_ token: Token, connection: Int) -> Bool { newest == token && token.connection == connection }

    /// Whether the server is sure to keep what closes. It keeps nothing for a client that isn't
    /// attached to the session, and closes a pane that is still starting at once. A pane counts
    /// as started once its program is known. Of several panes one is enough: the tab or session
    /// is kept with it.
    static func keeps(attached: Bool, panes: [BlockMeta?]) -> Bool {
        attached && panes.contains { $0.map { !$0.exited && $0.foregroundPID != nil } ?? false }
    }
}
