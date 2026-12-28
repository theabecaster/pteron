import Foundation
import RexKit

/// The Lua and block actions this phone ran, so a question one of them asks (`rex.ui`) can be
/// told from a question another app's run asks. The server names only the action, never the
/// client, so the record is what decides. Pure, so it is tested.
struct PaletteOrigins {
    struct Run: Equatable {
        var id: Int
        var serverID: UUID
        /// The pane it runs on; nil for a run with no pane.
        var blockID: String?
        var action: String
        /// The title to show for it.
        var title: String
        /// When its request left, and the connection it went out on
        /// (`ServerConnection.connectionSerial`). Nil while it waits: no question is its own yet.
        var sent: Sent?
        /// Its `client.action` hasn't answered yet.
        var inFlight = true
        /// How long after it left a prompt still counts as its own.
        var window = PaletteOrigins.window
        /// This phone answered a prompt from this run (an action that asks twice).
        var answered = false
        /// How much had been typed on this phone when it was asked for (`GoToCenter.typedCount`).
        var typed: Int?

        struct Sent: Equatable {
            var serial: Int
            var at: Date
        }
    }

    /// How long after a run leaves a prompt counts as its own.
    static let window: TimeInterval = 10
    /// The same for a run whose card covers the app until it ends (`RunActionModel`): as long as
    /// Rex lets an action take.
    static let cardWindow: TimeInterval = 30

    private(set) var runs: [Run] = []
    private var next = 0

    /// A run was asked for. Returns its id, for `left` and `ended`.
    mutating func started(server: UUID, block: String?, action: String, title: String, window: TimeInterval = Self.window) -> Int {
        next += 1
        // One that ended can't own a prompt any more.
        runs.removeAll { !$0.inFlight }
        runs.append(Run(id: next, serverID: server, blockID: block, action: action, title: title, window: window))
        if runs.count > 32 { runs.removeFirst(runs.count - 32) }
        return next
    }

    /// Its request leaves this phone, on this connection.
    mutating func left(_ id: Int, serial: Int, at date: Date) {
        guard let i = runs.firstIndex(where: { $0.id == id }) else { return }
        runs[i].sent = Run.Sent(serial: serial, at: date)
    }

    /// The run's `client.action` answered (or failed).
    mutating func ended(_ id: Int) {
        guard let i = runs.firstIndex(where: { $0.id == id }) else { return }
        runs[i].inFlight = false
    }

    mutating func noteTyped(_ id: Int, _ count: Int) {
        guard let i = runs.firstIndex(where: { $0.id == id }) else { return }
        runs[i].typed = count
    }

    /// This phone answered a prompt of run `id`; the run may ask again.
    mutating func answered(_ id: Int) {
        guard let i = runs.firstIndex(where: { $0.id == id }) else { return }
        runs[i].answered = true
    }

    /// The run a prompt belongs to: same server, connection and action, on the pane that asks
    /// where the server names it, its `client.action` gone out and still waiting, and that within
    /// the window (or answered from here since). Of several, the one that left last. A prompt with
    /// no action, or of a kind the app can't show, is never the phone's.
    func owner(of p: PromptRequest, server: UUID, now: Date) -> Run? {
        guard p.isKnownKind, let action = p.action else { return nil }
        return runs.filter { r in
            guard let sent = r.sent, r.inFlight, r.serverID == server, sent.serial == p.connectionSerial,
                  r.action == action, p.blockID == nil || p.blockID == r.blockID else { return false }
            return r.answered || now.timeIntervalSince(sent.at) <= r.window
        }.max { ($0.sent?.at ?? .distantPast, $0.id) < ($1.sent?.at ?? .distantPast, $1.id) }
    }
}

/// One question on screen, read from its event: what the palette's prompt state draws.
struct PalettePrompt: Identifiable {
    struct Item: Identifiable, Equatable {
        var id: String
        var title: String
        var subtitle: String?
        var detail: String?
        var symbol: String
    }

    enum Kind: Equatable {
        case input(placeholder: String?, value: String?)
        case pick(items: [Item], multiple: Bool, allowOther: Bool, selected: Set<String>)
    }

    enum Source: Equatable {
        /// A run of this phone (`PaletteOrigins.Run.id`).
        case ownRun(Int)
        /// This action, run by someone else (`OutsideQuestion`).
        case elsewhere(String)
    }

    /// Each connection counts its own `call_id`s: two computers may use one at a time, and a
    /// computer uses it again on its next connection.
    var id: String { Self.id(callID, server: serverID, serial: serial) }
    static func id(_ callID: String, server: UUID, serial: Int) -> String { "\(server.uuidString) \(serial) \(callID)" }
    var callID: String
    var serverID: UUID
    var serial: Int
    var source: Source
    var isElsewhere: Bool { if case .elsewhere = source { true } else { false } }
    var title: String
    /// The action's title, as the keymap lists it: the heading's subtitle.
    var actionTitle: String
    var confirm: String?
    var kind: Kind
    /// When to stop showing it, from its arrival.
    var deadline: Date

    init?(_ r: PromptRequest, serverID: UUID, source: Source, actionTitle: String) {
        let p = r.prompt
        // What is only shown; ids and a value to edit stay as they came.
        func shown(_ o: JSONObject, _ key: String, _ limit: Int) -> String? {
            let s = LabelText.clean(o.str(key) ?? "", limit: limit)
            return s.isEmpty ? nil : s
        }
        let kind: Kind
        switch r.kind {
        case "input":
            kind = .input(placeholder: shown(p, "placeholder", 200), value: p.str("value"))
        case "pick":
            let multiple = p.bool("multiple") ?? false
            let items = p.arr("items").compactMap { o -> Item? in
                guard let id = o.str("id"), !id.isEmpty else { return nil }
                return Item(id: id, title: shown(o, "title", 200) ?? LabelText.clean(id, limit: 200),
                            subtitle: shown(o, "subtitle", 200), detail: shown(o, "detail", 80),
                            symbol: Self.symbol(o.str("icon")))
            }
            let selected = multiple ? Set(p.arr("items").filter { $0.bool("selected") == true }.compactMap { $0.str("id") }) : []
            kind = .pick(items: items, multiple: multiple, allowOther: !multiple && p.bool("allow_other") == true, selected: selected)
        default:
            return nil
        }
        callID = r.callID
        self.serverID = serverID
        serial = r.connectionSerial
        self.source = source
        title = shown(p, "title", 1000) ?? LabelText.clean(actionTitle, limit: 1000)
        self.actionTitle = LabelText.clean(actionTitle, limit: 80)
        confirm = shown(p, "confirm", 40)
        self.kind = kind
        deadline = r.receivedAt.addingTimeInterval(Double(max(r.timeoutMS, 0)) / 1000)
    }

    /// The SF Symbol for an item's `icon`, a generic one for a name this build doesn't know.
    static func symbol(_ icon: String?) -> String {
        switch icon {
        case "document": "doc"
        case "folder": "folder"
        case "branch": "arrow.triangle.branch"
        case "terminal": "terminal"
        case "code": "chevron.left.forwardslash.chevron.right"
        case "server": "server.rack"
        case "database": "cylinder"
        case "package": "shippingbox"
        case "globe": "globe"
        case "link": "link"
        case "person": "person"
        case "tag": "tag"
        case "clock": "clock"
        case "star": "star"
        case "gear": "gearshape"
        case "plus": "plus"
        default: "circle"
        }
    }

    // MARK: Replies (`client.reply`)

    static func reply(_ callID: String, result: JSONObject) -> JSONObject { ["call_id": callID, "result": result] }
    static func text(_ callID: String, _ text: String) -> JSONObject { reply(callID, result: ["text": text]) }
    static func ids(_ callID: String, _ ids: [String]) -> JSONObject { reply(callID, result: ["ids": ids]) }
    static func cancel(_ callID: String) -> JSONObject { reply(callID, result: ["cancelled": true]) }
}

/// Prompts taken while another shows wait their turn; each keeps its own deadline.
struct PromptQueue {
    private(set) var shown: PalettePrompt?
    private(set) var waiting: [PalettePrompt] = []

    /// True when it shows now.
    mutating func add(_ p: PalettePrompt) -> Bool {
        guard shown != nil else { shown = p; return true }
        waiting.append(p)
        return false
    }

    /// Takes a prompt away (answered, ended, timed out). Returns the one to show next, if the
    /// shown one went and another waits whose time hasn't run out.
    mutating func remove(_ id: String, now: Date) -> PalettePrompt? {
        waiting.removeAll { $0.id == id }
        guard shown?.id == id else { return nil }
        shown = nil
        waiting.removeAll { $0.deadline <= now }
        guard !waiting.isEmpty else { return nil }
        shown = waiting.removeFirst()
        return shown
    }

    /// A new connection on `server`: its `call_id`s mean nothing now. Returns the prompts dropped.
    mutating func dropAll(server: UUID) -> [PalettePrompt] {
        var gone = waiting.filter { $0.serverID == server }
        waiting.removeAll { $0.serverID == server }
        if let s = shown, s.serverID == server { gone.insert(s, at: 0); shown = nil }
        return gone
    }

    /// Takes the one shown, else the first one waiting, out of the line; none shows then.
    mutating func take(now: Date) -> PalettePrompt? {
        defer { shown = nil }
        if let shown { return shown }
        waiting.removeAll { $0.deadline <= now }
        return waiting.isEmpty ? nil : waiting.removeFirst()
    }
}
