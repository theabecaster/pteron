import Foundation

/// A key, as a sample pane reads it from what was typed.
enum SampleKey: Equatable, Sendable {
    /// A printable character.
    case char(Character)
    case enter, backspace
    /// Control-C.
    case interrupt
    /// Control-L.
    case clearScreen
    /// Control-U.
    case clearLine
    /// Escape on its own.
    case escape

    /// The keys in typed text. Escape sequences (arrows, function keys, bracketed paste's
    /// markers) and other control characters are skipped; a pasted text's characters come as
    /// typed ones.
    static func parse(_ data: String) -> [SampleKey] {
        var keys: [SampleKey] = []
        let s = Array(data.unicodeScalars)
        var i = 0
        while i < s.count {
            let v = s[i].value
            switch v {
            case 0x0d, 0x0a: keys.append(.enter)
            case 0x7f, 0x08: keys.append(.backspace)
            case 0x03: keys.append(.interrupt)
            case 0x0c: keys.append(.clearScreen)
            case 0x15: keys.append(.clearLine)
            case 0x1b:
                guard i + 1 < s.count else { keys.append(.escape); break }
                let next = s[i + 1].value
                if next == 0x5b {  // CSI: parameters, then one final byte from 0x40 to 0x7e
                    i += 2
                    while i < s.count, !(0x40...0x7e).contains(s[i].value) { i += 1 }
                } else if next == 0x4f {  // SS3: one more byte
                    i += 2
                } else {
                    // Alt and a key: the key is skipped with it.
                    i += 1
                }
            case 0..<0x20:
                break
            default:
                keys.append(.char(Character(s[i])))
            }
            i += 1
        }
        return keys
    }
}

/// An agent's program status record, as `terminal.program_status` lists it.
struct SampleStatus: Equatable, Sendable {
    var state: String
    var msg: String
    /// What a blocked agent waits for: `question` or `permission`.
    var kind: String?

    static let recordID = "agent"
    /// The app id the sample's agents report: generic, so no product's mark shows for them.
    /// The app shows an agent it doesn't know by this name (Agents mode, the board, the watch),
    /// so it is written as a name.
    static let app = "Agent"

    /// The record as the server gives it. `at`: when this status was reported.
    func record(at: String) -> JSONObject {
        var r: JSONObject = ["id": Self.recordID, "state": state, "app": Self.app, "msg": msg, "updated_at": at]
        if let kind { r["kind"] = kind }
        return r
    }
}

/// What runs in a sample pane: it draws on the pane's screen and answers what is typed.
@MainActor
protocol SampleProgram: AnyObject {
    /// The foreground process's name (`terminal.process`).
    var process: String { get }
    /// The pane's title (`terminal.title`).
    var title: String { get }
    /// The agent's status; nil for a program that reports none.
    var status: SampleStatus? { get }
    /// Something moves on the screen or a script runs: the pane ticks while this is true and
    /// its data socket is open.
    var animating: Bool { get }
    /// Draws the first screen.
    func start(_ screen: SampleScreen)
    func input(_ keys: [SampleKey], _ screen: SampleScreen)
    /// One step of the animation, every `SamplePane.tick`.
    func tick(_ screen: SampleScreen)
    /// `terminal.clear`: the screen and its scrollback are cleared.
    func clear(_ screen: SampleScreen)
}

/// A line editor's state, shared by the shell and the agents.
struct SampleInputLine: Sendable {
    var text = ""
    static let limit = 400

    mutating func apply(_ key: SampleKey) {
        switch key {
        case .char(let c) where text.count < Self.limit: text.append(c)
        case .backspace: if !text.isEmpty { text.removeLast() }
        case .clearLine: text = ""
        default: break
        }
    }

    /// The text as markup: typed `‹` and `›` are shown as plain angle quotes.
    var markup: String { Self.escape(text) }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "‹", with: "<").replacingOccurrences(of: "›", with: ">")
    }
}
