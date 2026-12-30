import Foundation
import CoreGraphics

/// A node of a window's layout tree. Every node carries its normalized rect [x, y, w, h].
public indirect enum LayoutNode: Equatable, Sendable {
    case block(id: String, rect: CGRect)
    case split(id: String, direction: String, ratio: Double, before: LayoutNode, after: LayoutNode, rect: CGRect)

    public static func parse(_ o: JSONObject?) -> LayoutNode? {
        guard let o else { return nil }
        let rect = Self.rect(o["rect"])
        if let b = o.str("block_id") { return .block(id: b, rect: rect) }
        if let s = o.obj("split"),
           let before = parse(s.obj("before")),
           let after = parse(s.obj("after")) {
            return .split(id: s.str("split_id") ?? "", direction: s.str("direction") ?? "horizontal",
                          ratio: s.dbl("ratio") ?? 0.5, before: before, after: after, rect: rect)
        }
        return nil
    }

    public static func rect(_ any: Any?) -> CGRect {
        guard let a = any as? [Any], a.count == 4 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let n = a.map { ($0 as? NSNumber)?.doubleValue ?? 0 }
        return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }

    /// Four finite numbers that make a rect with some area, else nil: no fallback.
    public static func strictRect(_ any: Any?) -> CGRect? {
        guard let a = any as? [Any], a.count == 4 else { return nil }
        let n = a.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard n.count == 4, n.allSatisfy(\.isFinite), n[2] > 0, n[3] > 0 else { return nil }
        return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }

    public var rect: CGRect {
        switch self {
        case .block(_, let r): return r
        case .split(_, _, _, _, _, let r): return r
        }
    }

    /// Leaves in reading order.
    public var leaves: [(id: String, rect: CGRect)] {
        switch self {
        case .block(let id, let r): return [(id, r)]
        case .split(_, _, _, let b, let a, _): return b.leaves + a.leaves
        }
    }

    /// Splits with their divider geometry (for drawing and dragging).
    public var splits: [(id: String, direction: String, ratio: Double, rect: CGRect, beforeFirst: String, afterFirst: String)] {
        switch self {
        case .block: return []
        case .split(let id, let dir, let ratio, let b, let a, let r):
            let me = (id: id, direction: dir, ratio: ratio, rect: r,
                      beforeFirst: b.leaves.last?.id ?? "", afterFirst: a.leaves.first?.id ?? "")
            return [me] + b.splits + a.splits
        }
    }
}

public struct BlockInfo: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var creator: String
    public var flavor: String
    public var hostID: String?
    public var owner: String?
    /// The kinds of user interface the block presents, from revision 47 (`RexAPI.blockUI`). Nil
    /// when the server names none.
    public var ui: [String]?

    public init(_ o: JSONObject) {
        id = o.str("block_id") ?? ""
        label = o.str("label") ?? ""
        creator = o.str("creator_name") ?? ""
        flavor = o.str("flavor") ?? ""
        hostID = o.str("host_id")
        owner = o.str("owner")
        ui = (o["ui"] as? [Any])?.compactMap { $0 as? String }
        if ui?.isEmpty == true { ui = nil }
    }
    /// The terminal creator made it: a shell or a command, which can run an agent, take files
    /// and list ports.
    public var isTerminal: Bool { creator == BlockCall.terminalCreator }
    /// As `isTerminal`, and true too when the server names no creator.
    public var isShell: Bool { BlockCall.isShell(creator: creator) }

    /// Blocks of other creators known to serve a terminal's stream and methods, for servers from
    /// before `ui`.
    static let terminalFlavors: Set<String> = ["com.superlogical.viewer.file", "com.superlogical.fs.browser"]

    /// Whether the pane can be drawn as a terminal: a shell, Rex's file viewer and file browser,
    /// a plugin's pane. `ui` decides where the server sends it. `serverSaysUI`: the connection is
    /// at `RexAPI.blockUI` or later, so a block of another creator without `ui` has nothing to
    /// draw. On an older one the flavor decides.
    public func drawsAsTerminal(serverSaysUI: Bool) -> Bool {
        if let ui { return ui.contains("terminal") }
        return isShell || (!serverSaysUI && Self.terminalFlavors.contains(flavor))
    }
}

public struct LayerInfo: Identifiable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var bounds: CGRect
    /// The server sent `bounds` as four numbers with some area. A floating layer without them
    /// can't be placed, so it isn't drawn.
    public var hasBounds: Bool
    public var layout: LayoutNode?
    public var blocks: [BlockInfo]
    public var minimized: Bool

    public init(_ o: JSONObject) {
        blocks = o.arr("blocks").map(BlockInfo.init)
        // An older server may send no ID. One made from the layer's first block stays the same
        // when the layers' order changes, so a raise never rebuilds a pane.
        id = o.str("layer_id") ?? "layer:" + (blocks.first?.id ?? "empty")
        kind = o.str("kind") ?? "tiled"
        let placed = LayoutNode.strictRect(o["bounds"])
        bounds = placed ?? LayoutNode.rect(o["bounds"])
        hasBounds = placed != nil
        layout = LayoutNode.parse(o.obj("layout"))
        // A state the app doesn't know is drawn as normal.
        minimized = (o.str("state") ?? "") == "minimized"
    }

    /// Every layer but a window's tiled one floats, a kind the app doesn't know too.
    public var isFloating: Bool { kind != "tiled" }
    public var isMinimized: Bool { minimized }
    /// A floating layer the app draws: normal, placed, and holding panes.
    public var isDrawnFloat: Bool { !minimized && hasBounds && !(layout?.leaves.isEmpty ?? true) }
}

public struct WindowInfo: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var focusedBlockID: String?
    /// `zoomed_block_id` as the server sent it. Up to revision 20 the window's one zoomed block,
    /// drawn over the whole window. From revision 21 the focused block, if it is zoomed: the
    /// tiled zoom when it equals `tiled_zoomed_block_id`, else a floating layer's. Read the zoom
    /// through `tiledZoomedBlockID`, `floatZoomedBlockID` and `zoomsApart`, which mean the same
    /// at every revision.
    public var zoomedBlockID: String?
    /// The tiled layer's zoomed block: `tiled_zoomed_block_id` (revision 21), or before it
    /// `zoomed_block_id` when that block is a tiled one.
    public var tiledZoomedBlockID: String?
    /// The zoomed block of a floating layer, drawn over the whole window in front of every layer.
    public var floatZoomedBlockID: String?
    /// Revision 21 and later: the window has two zooms, and a tiled zoom is drawn behind the
    /// floating layers, which it outlives while one has focus. Before, the one zoom covers the
    /// window and ends as soon as focus leaves it. Told by `tiled_zoomed_block_id` being there:
    /// a server that has it sends it for each tiled zoom, and a window without one draws the same
    /// either way.
    public var zoomsApart: Bool
    public var layers: [LayerInfo]

    public init(_ o: JSONObject) {
        id = o.str("window_id") ?? ""
        label = o.str("label") ?? ""
        focusedBlockID = o.str("focused_block_id")
        zoomedBlockID = o.str("zoomed_block_id")
        layers = o.arr("layers").map(LayerInfo.init)
        let tiledZoom = o.str("tiled_zoomed_block_id")
        zoomsApart = tiledZoom != nil
        let floatingIDs = Set(layers.filter(\.isFloating).flatMap { $0.blocks.map(\.id) })
        if let z = zoomedBlockID, z != tiledZoom, floatingIDs.contains(z) {
            floatZoomedBlockID = z
            tiledZoomedBlockID = tiledZoom
        } else {
            floatZoomedBlockID = nil
            tiledZoomedBlockID = tiledZoom ?? zoomedBlockID
        }
    }

    /// Some block of the window is zoomed, on any layer.
    public var isZoomed: Bool { tiledZoomedBlockID != nil || floatZoomedBlockID != nil }

    /// The zoomed block drawn alone over the whole window: a floating layer's from revision 21,
    /// and before it whichever block was zoomed.
    public var zoomCoveringWindow: String? { zoomsApart ? floatZoomedBlockID : (floatZoomedBlockID ?? tiledZoomedBlockID) }

    /// From revision 21, the tiled zoom, drawn in the tiled layer's place behind the floating
    /// windows. Nil before, where a zoom covers the window (`zoomCoveringWindow`).
    public var tiledZoomUnderFloats: String? { zoomsApart ? tiledZoomedBlockID : nil }

    private var tiledIndex: Int? { layers.firstIndex { $0.kind == "tiled" } ?? (layers.isEmpty ? nil : 0) }
    public var tiled: LayerInfo? { tiledIndex.map { layers[$0] } }
    public var allBlocks: [BlockInfo] { layers.flatMap(\.blocks) }
    public var layout: LayoutNode? { tiled?.layout }
    /// Every block, the tiled panes first, then the floating layers' blocks, back to front,
    /// minimized ones included.
    public var orderedBlockIDs: [String] {
        var ids = layout?.leaves.map(\.id) ?? []
        for b in allBlocks where !ids.contains(b.id) { ids.append(b.id) }
        return ids
    }
    public func block(_ id: String) -> BlockInfo? { allBlocks.first { $0.id == id } }

    /// The floating layers, back to front: every layer but the tiled one.
    public var floating: [LayerInfo] {
        guard let t = tiledIndex else { return [] }
        return layers.enumerated().filter { $0.offset != t }.map(\.element)
    }

    /// The floating layers the app draws, back to front: normal, placed, with panes.
    public var visibleFloating: [LayerInfo] { floating.filter(\.isDrawnFloat) }

    /// The minimized floating layers that hold panes, back to front.
    public var minimizedFloating: [LayerInfo] { floating.filter { $0.minimized && !$0.blocks.isEmpty } }

    /// The panes in the order the phone pages through them: the tiled panes in reading order,
    /// then the drawn floating windows' panes, front first. A minimized float isn't in it. With no
    /// floating layer it is `orderedBlockIDs`.
    public var pageBlockIDs: [String] {
        let tiled = tiledPageIDs
        return tiled + floatPageIDs.filter { !tiled.contains($0) }
    }

    /// The tiled panes in reading order, the tiled layer's blocks without a place last.
    public var tiledPageIDs: [String] {
        var ids = layout?.leaves.map(\.id) ?? []
        for b in tiled?.blocks ?? [] where !ids.contains(b.id) { ids.append(b.id) }
        return ids
    }

    /// The drawn floating windows' panes, front first, each window's in reading order.
    public var floatPageIDs: [String] {
        var ids: [String] = []
        for layer in visibleFloating.reversed() {
            for id in (layer.layout?.leaves.map(\.id) ?? []) + layer.blocks.map(\.id) where !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    /// The floating layer that holds a block; nil for a tiled block.
    public func floatingLayer(of block: String) -> LayerInfo? {
        floating.first { $0.blocks.contains { $0.id == block } }
    }

    /// The block sits in a floating layer the app doesn't draw: minimized, or with no place.
    public func isHidden(_ block: String) -> Bool {
        guard let l = floatingLayer(of: block) else { return false }
        return !l.isDrawnFloat
    }

    /// The block sits in a minimized floating layer.
    public func isMinimized(_ block: String) -> Bool { floatingLayer(of: block)?.minimized ?? false }
}

public struct SessionView: Equatable, Sendable {
    public var revision: Int
    public var sessionID: String
    public var label: String
    public var activeWindowID: String?
    public var windows: [WindowInfo]

    public init(_ o: JSONObject) {
        revision = o.int("revision") ?? 0
        sessionID = o.str("session_id") ?? ""
        label = o.str("label") ?? ""
        activeWindowID = o.str("active_window_id")
        windows = o.arr("windows").map(WindowInfo.init)
    }

    public func window(_ id: String?) -> WindowInfo? {
        guard let id else { return nil }
        return windows.first { $0.id == id }
    }
    public var activeWindow: WindowInfo? { window(activeWindowID) ?? windows.first }
    public func windowContaining(block: String) -> WindowInfo? {
        windows.first { $0.allBlocks.contains { $0.id == block } }
    }
}

/// A program status record reported with OSC 7501 (agents such as Claude Code report these).
public struct ProgramStatus: Equatable, Sendable {
    public var state: String      // idle | working | done | blocked | error
    public var app: String?
    public var text: String?
    public var label: String?
    public var waitingFor: String?
    public var progress: Int?
    /// When the report of a blocked, done or error record arrived (`updated_at`): the server's own
    /// text, which names the report: which wait it is, or which result. It is compared for being
    /// the same text, and read as a time only to put results in order (`NextAgent`).
    /// Nil for a record in any other state, so a working agent that repeats itself is still the
    /// same status and redraws nothing, and when the server gives no time.
    public var reportedAt: String?
    /// The process that was in front when the record was reported. Nil when the server names none.
    public var owner: Owner?

    public struct Owner: Equatable, Sendable {
        public var pid: Int
        public var name: String

        public init(pid: Int, name: String) {
            self.pid = pid
            self.name = name
        }
    }

    public init(_ o: JSONObject) {
        state = o.str("state") ?? "idle"
        reportedAt = state == "blocked" || Self.isResult(state) ? o.str("updated_at").flatMap { $0.isEmpty ? nil : $0 } : nil
        if let by = o.obj("owner"), let pid = by.int("pid"), let name = by.str("name"), !name.isEmpty {
            owner = Owner(pid: pid, name: name)
        }
        app = o.str("effective_app") ?? o.str("app")
        text = o.str("msg")
        label = o.str("title")
        waitingFor = o.str("kind")
        progress = o.int("progress")
    }

    /// The agent came to an end of its own: it finished or failed.
    public static func isResult(_ state: String) -> Bool { state == "done" || state == "error" }

    /// Whether this reports the result `earlier` does, said again: the same state and words. True
    /// only of two reports known to follow each other with nothing between them.
    public func repeats(_ earlier: ProgramStatus) -> Bool {
        Self.isResult(state) && state == earlier.state && text == earlier.text && waitingFor == earlier.waitingFor
    }

    /// How urgent a state is: blocked 5, error 4, working 3, done 2, idle 1, any other (or none) 0.
    public static func rank(_ state: String?) -> Int {
        switch state {
        case "blocked": 5
        case "error": 4
        case "working": 3
        case "done": 2
        case "idle": 1
        default: 0
        }
    }
}

/// Live, per-block metadata gathered from events.
public struct BlockMeta: Equatable, Sendable {
    public var title: String?
    public var pwd: String?
    public var foreground: String?
    /// The foreground process's id: Stop for a port is offered only for this process (`PortStop`).
    public var foregroundPID: Int?
    public var statuses: [String: ProgramStatus] = [:]
    public var bellAt: Date?
    public var exited: Bool = false
    /// False for a pane another creator made (a file viewer): it runs no agent, whatever its title.
    public var isShell = true

    public init() {}

    /// The most important status among the records (blocked > error > working > done > idle).
    public var topStatus: ProgramStatus? { topRecord?.status }

    /// `topStatus` with its record's id. Among records of one rank the lowest id, so what a row
    /// shows and what an action on it is checked against are the same record every time.
    public var topRecord: (id: String, status: ProgramStatus)? {
        statuses.max {
            let a = ProgramStatus.rank($0.value.state), b = ProgramStatus.rank($1.value.state)
            return a == b ? $0.key > $1.key : a < b
        }.map { ($0.key, $0.value) }
    }

    /// What the pane waits for ("permission", "question", "auth"), when its top status is
    /// blocked and every blocked record names the same reason. Nil when none is blocked, when
    /// they name different reasons, or when one names none: no record is picked over another.
    public var waitingWhy: String? {
        let blocked = statuses.values.filter { $0.state == "blocked" }
        guard let why = blocked.first?.waitingFor else { return nil }
        return blocked.allSatisfy { $0.waitingFor == why } ? why : nil
    }

    /// The agent in this pane: by the OSC 7501 app it reports, then by its foreground program,
    /// then by a title in an agent's own format. A word in a path or a shell's title
    /// ("~/claude-notes") is never an agent.
    public var agentKind: AgentKind? {
        guard isShell else { return nil }
        return namedKind ?? titledKind
    }

    /// `agentKind` as far as a key may rest on it, or the list of a computer's agents: an agent
    /// whose name other things have too (`AgentKind.hasCommonName`) counts only by its status or its
    /// program. A shell in a folder `pi` has that title too, whatever runs in it.
    public var provenKind: AgentKind? {
        guard isShell else { return nil }
        return namedKind ?? titledKind.flatMap { $0.hasCommonName ? nil : $0 }
    }

    /// By the status record's app, then by the program in front.
    private var namedKind: AgentKind? {
        topStatus?.app.flatMap(AgentKind.fromApp) ?? foreground.flatMap(AgentKind.fromProgram)
    }

    private var titledKind: AgentKind? { title.flatMap(AgentKind.fromTitle) }

    /// An agent runs in this pane, of a kind the app knows or any other that reports its status:
    /// what a close asks about.
    public var hasAgent: Bool { agentKind != nil || topStatus != nil }
}

/// The key Interrupt types: it stops what the agent does and keeps the agent open.
public enum AgentInterrupt {
    public static let escape = "\u{1b}"
    public static let controlC = "\u{03}"

    /// Esc for the agents with a full-screen prompt: it stops a turn or turns a question down, and
    /// never quits one, where Ctrl-C is also their quit key. Ctrl-C for aider and for a program
    /// the app doesn't know, which may take Esc for a typed character. Pi works on after a Ctrl-C.
    ///
    /// Nil where no single key does it: OpenCode and Amp want Esc twice while they work, and the
    /// second could land on whatever came after the first. Qwen Code's Esc doesn't stop it while text
    /// stands in its field, and its Ctrl-C only closes a dialog that is open (`/settings`), and quits it
    /// within a second of another, which may come from the computer's own keyboard.
    public static func key(for kind: AgentKind?, working: Bool) -> String? {
        switch kind {
        case nil, .aider: controlC
        case .opencode, .amp, .qwen: working ? nil : escape
        case .claude, .codex, .gemini, .cursor, .pi: escape
        }
    }
}

public enum AgentKind: String, Sendable, CaseIterable {
    case claude, codex, gemini, opencode, amp, aider, cursor, pi, qwen

    /// Programs by their whole name, as the foreground process or an OSC 7501 app gives it.
    static let programs: [String: AgentKind] = [
        "claude": .claude, "claude-code": .claude, "codex": .codex, "codex-cli": .codex,
        "gemini": .gemini, "gemini-cli": .gemini, "opencode": .opencode, "amp": .amp,
        "aider": .aider, "aider-chat": .aider, "cursor-agent": .cursor,
        "pi": .pi, "pi-coding-agent": .pi, "qwen": .qwen, "qwen-code": .qwen,
    ]

    /// Its program has a name that folders, scripts and users often have too.
    var hasCommonName: Bool { self == .pi || self == .qwen }

    /// The agent a program is, by its whole name, without a script extension: "claude" and
    /// "cli.js" of `claude-code` are Claude, "claude-notes" is not. Neither is "pi.py" Pi: a script
    /// of that name, or of Qwen's, is somebody's own.
    public static func fromProgram(_ name: String) -> AgentKind? {
        // Asked for every typed key while predictions are on (docs/terminal.md, Predicted echo).
        if EchoForeground.isPlain(name) { return programs[name] }
        var l = name.trimmingCharacters(in: .whitespaces).lowercased()
        for ext in [".js", ".mjs", ".cjs", ".py", ".exe"] where l.hasSuffix(ext) {
            l.removeLast(ext.count)
            if ext != ".exe", let k = programs[l], k.hasCommonName, l == k.rawValue { return nil }
        }
        return programs[l]
    }

    /// The agent an OSC 7501 app names. Agents name themselves there, so their own longer names
    /// count too ("claude-code", "Claude Code", "gemini-cli"). Pi and Qwen Code by their whole names
    /// alone: "pi-hole" is another program.
    public static func fromApp(_ app: String) -> AgentKind? {
        if let k = fromProgram(app) { return k }
        let l = app.trimmingCharacters(in: .whitespaces).lowercased()
        for (id, kind) in [("claude", AgentKind.claude), ("codex", .codex), ("gemini", .gemini),
                           ("opencode", .opencode), ("aider", .aider), ("cursor-agent", .cursor), ("amp", .amp)]
        where l.hasPrefix(id + "-") || l.hasPrefix(id + " ") {
            return kind
        }
        return nil
    }

    /// Glyphs Claude Code puts before its title while it works ("✳ Claude Code", "✶ Fix tests").
    static let claudeTitleGlyphs: Set<Character> = ["✳", "✶", "✻", "✽", "✢"]

    /// The agent a title names: in a format the agent sets itself (checked in a pane with each
    /// one; docs/sidebar.md, Agents mode), or a command line that starts with the agent's own
    /// program, as a shell titles the pane while it runs one (`claude --resume`, `aider --model
    /// x`), which over ssh is all there is. A path, a shell's `user@host:path` title or a command
    /// that only mentions an agent (`vim CLAUDE.md`) never names one.
    public static func fromTitle(_ title: String) -> AgentKind? {
        let s = title.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, !isPathLike(s) else { return nil }
        if s == "Claude Code" || s.hasPrefix("Claude Code ") { return .claude }
        if let first = s.first, claudeTitleGlyphs.contains(first), s.dropFirst().first == " " { return .claude }
        // A braille spinner before "Claude Code" while it works.
        if let u = s.unicodeScalars.first, (0x2800...0x28FF).contains(u.value), s.contains("Claude Code") { return .claude }
        if s == "OpenCode" || s.hasPrefix("OpenCode ") || s.hasPrefix("OpenCode:") { return .opencode }
        if s == "Gemini CLI" || s.hasPrefix("Gemini CLI ") || s.hasPrefix("Gemini - ") { return .gemini }
        return fromCommandLine(s)
    }

    /// A command line whose first word is an agent's program, as typed: lowercase, no path.
    /// "Codex review notes" or "Claude's plan" are prose, not a command.
    static func fromCommandLine(_ s: String) -> AgentKind? {
        guard let first = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init),
              first == first.lowercased(), !first.contains("/") else { return nil }
        return fromProgram(first)
    }

    /// A path, or a shell's "user@host:path" title.
    static func isPathLike(_ s: String) -> Bool {
        if s.hasPrefix("/") || s.hasPrefix("~") || s.hasPrefix("./") { return true }
        guard let at = s.firstIndex(of: "@"), let colon = s[at...].firstIndex(of: ":") else { return false }
        return !s[..<at].contains(" ") && !s[at..<colon].contains(" ")
    }

    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .opencode: return "opencode"
        case .amp: return "Amp"
        case .aider: return "Aider"
        case .cursor: return "Cursor"
        case .pi: return "Pi"
        case .qwen: return "Qwen Code"
        }
    }

    public var symbol: String {
        switch self {
        case .claude: return "asterisk"
        case .codex: return "hexagon"
        case .gemini: return "sparkle"
        default: return "cpu"
        }
    }
}
