import Observation
import RexKit
import SwiftUI

/// One opening of the palette: its scope and target, the query, the rows and the selection, or
/// a question on screen. Made by `GoToCenter.open`, gone at `close`.
///
/// The rows come from a copy of the servers' state taken at open (`GoToSource`), searched off
/// the main actor (`GoToSearcher`). While it is open, a change to the servers' sessions, tabs,
/// phases or agents rebuilds the copy, at most every 250 ms; a title or directory change doesn't.
@MainActor
@Observable
final class GoToModel {
    /// One row as drawn: a snapshot, so a row redraws only when its own content changes.
    struct Row: Identifiable, Equatable, GoToSelectable {
        enum Badge: Equatable {
            case window(UUID, String, String)
            case block(UUID, String)
            /// A session's agents' top state, from the copy: drawn in a slot that is always
            /// there, empty when idle or not known.
            case session(state: String?)
        }

        var id: GoToItemID
        /// A quiet header above this row (empty query only).
        var header: String?
        var title: String
        /// Matched characters of the title, as character offsets.
        var ranges: [Range<Int>] = []
        var subtitle: String
        var symbol: String
        var keyLabel: String?
        var dimmed = false
        var destructive = false
        var badge: Badge?
        /// A question's item that can be checked (`multiple`): whether it is.
        var checked: Bool?
        /// A question item's text for the row's far end.
        var detail: String?
        /// What VoiceOver says first: Tab, Pane, Session, Command.
        var kind: String

        var isDimmed: Bool { dimmed }
    }

    private(set) var scope: GoToScope
    private(set) var target: GoToTarget?
    /// Where the panel's top goes, in global coordinates: 8 pt below the title bar as it was at
    /// open. Nil: below the status bar.
    let anchor: CGFloat?
    /// The field's committed text (never marked text being composed).
    private(set) var query = ""
    /// Bumped when the field must show `fieldText` (a scope switch by `>`, a question's value).
    private(set) var fieldVersion = 0
    private(set) var fieldText = ""
    private(set) var rows: [Row] = []
    var selected: GoToItemID?
    private(set) var prompt: PalettePrompt?
    /// A question's checked items (`multiple`).
    var checked: Set<String> = []
    /// One quiet line under the rows: no servers, or a server still connecting.
    private(set) var note: String?
    /// The keyboard's frame (screen coordinates), for the panel's height.
    var keyboardFrame: CGRect = .null
    /// Counts rebuilds, for tests.
    @ObservationIgnored private(set) var rebuilds = 0

    @ObservationIgnored private(set) var runs: [GoToItemID: GoToRun] = [:]
    /// What the rows of a typed address run (`addressRows`).
    @ObservationIgnored private(set) var typedRuns: [GoToItemID: GoToRun] = [:]
    @ObservationIgnored private var items: [GoToItem] = []
    @ObservationIgnored private let searcher = GoToSearcher()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var rebuildPending = false
    @ObservationIgnored private(set) var closed = false
    /// The query went to `.commands` by its leading `>`; Backspace on empty goes back.
    @ObservationIgnored private(set) var byChevron = false
    @ObservationIgnored private weak var center: GoToCenter?
    @ObservationIgnored weak var field: PaletteField?
    /// How long the rebuild after a change waits; tests shorten it.
    @ObservationIgnored var throttle: Duration = .milliseconds(250)

    init(scope: GoToScope, target: GoToTarget?, center: GoToCenter?, anchor: CGFloat?) {
        self.scope = scope
        self.target = target
        self.center = center
        self.anchor = anchor
    }

    private var appWindow: WindowModel? { center?.appWindow }
    private var model: AppModel? { appWindow?.app }

    // MARK: Lifetime

    /// Copies what it lists, shows the empty query's rows at once, and builds the index off
    /// the main actor. A query typed meanwhile waits for the index.
    func start() {
        rebuild(first: true)
    }

    /// The tab's saved text came over the pane this was opened on: no row acts on it any more.
    func dropTarget() {
        guard target != nil else { return }
        target = nil
        rebuild()
    }

    /// Closed: nothing more runs.
    func finish() { closed = true }

    private func rebuild(first: Bool = false) {
        // A question keeps the rows it came with, and the palette closes after it.
        guard !closed, prompt == nil, let appWindow else { return }
        let model = appWindow.app
        if !first { rebuilds += 1 }
        var copy = GoToSource.Copy()
        let waitingItems = Waiting.all(model.servers)
        GoToSource.places(model.servers, target: target, waiting: Set(waitingItems.map(\.id)), into: &copy, scope: .anything)
        var pane = GoToPaneState()
        if let t = target, let b = t.blockID,
           let host = center?.pool.host(for: TerminalHostPool.Key(server: t.serverID, session: t.sessionID, block: b)) {
            pane = GoToPaneState(hasSelection: host.hasSelection, findOpen: host.findOpen)
        }
        GoToCommands.add(model.servers, target: target, waitingCount: NextAgent.stops(appWindow, waitingOnScreen: true).count,
                         nextAgent: !NextAgent.stops(appWindow).isEmpty,
                         windows: appWindow.offersNewWindow, navigation: model.prefs.navigation, pane: pane,
                         history: NavAvailability(back: appWindow.canNavigate(back: true), forward: appWindow.canNavigate(back: false)),
                         into: &copy)
        if first { held = center?.outside.held }
        if let held { addHeld(held, several: model.servers.count > 1, to: &copy) }
        items = copy.items
        runs = copy.runs
        // A waiting agent's row: its pane's, where its tab lists panes, else its tab's.
        waiting = waitingItems.map { w in
            let k = w.key
            let split = w.server.views[k.sessionID]?.window(k.windowID).map { PaneScope.arrangeable(window: $0).count > 1 } ?? false
            return split ? .pane(w.server.id, k.sessionID, k.windowID, k.blockID) : .tab(w.server.id, k.sessionID, k.windowID)
        }
        if model.servers.isEmpty {
            note = Messages.noComputers
        } else if !copy.connecting.isEmpty {
            note = copy.connecting.map { "\($0) is connecting" }.joined(separator: ", ")
        } else {
            note = nil
        }
        let snapshot = items, before = loading
        loading = Task { [searcher] in
            await before?.value
            await searcher.load(snapshot)
        }
        if first { prune(synced: copy.synced) }
        refresh()
        track()
    }

    @ObservationIgnored private var waiting: [GoToItemID] = []
    /// The index being built; a search waits for it.
    @ObservationIgnored private var loading: Task<Void, Never>?

    /// Drops recents a connected server no longer has, once the index can say which it has.
    private func prune(synced: Set<UUID>) {
        guard let model, !synced.isEmpty else { return }
        let ids = model.prefs.goToRecents.compactMap(\.itemID)
        let index = loading
        Task { [weak self, searcher] in
            await index?.value
            let present = await searcher.present(ids)
            guard let self, let model = self.model else { return }
            let pruned = GoToRecents.prune(model.prefs.goToRecents, synced: synced, present: present)
            if pruned != model.prefs.goToRecents { model.prefs.goToRecents = pruned }
        }
    }

    /// Watches only what changes the list: servers, their phase, sessions, tabs, agents and ports,
    /// and whether their agents' states are known (`ServerConnection.agentStatesKnown`,
    /// `unreadStates`), which can change with the agents as they were. Titles and directories live in the metadata
    /// boxes, which the copy reads outside this. A result that was seen counts too (Next Agent).
    private func track() {
        guard let appWindow else { return }
        withObservationTracking {
            for s in appWindow.app.servers {
                _ = s.phase
                _ = s.synced
                _ = s.waking
                _ = s.statesLoaded
                _ = s.unreadStates
                _ = s.sessions
                _ = s.views
                _ = s.agentKeys
                _ = s.portRows
            }
            _ = NextAgent.stops(appWindow, waitingOnScreen: true)
        } onChange: { [weak self] in
            Task { @MainActor in self?.changed() }
        }
    }

    /// A throttle, not a debounce: the first change schedules the rebuild, later ones ride it.
    private func changed() {
        guard !closed, !rebuildPending else { return }
        rebuildPending = true
        Task { [weak self, throttle] in
            try? await Task.sleep(for: throttle)
            guard let self else { return }
            self.rebuildPending = false
            self.rebuild()
        }
    }

    // MARK: Query and scope

    /// The field's committed text changed.
    func setQuery(_ text: String) {
        guard prompt == nil else {
            query = text
            promptRows()
            return
        }
        if scope == .anything, text.hasPrefix(">") {
            byChevron = true
            scope = .commands
            let rest = String(text.dropFirst())
            setField(rest)
            query = rest
            refresh()
            return
        }
        query = text
        refresh()
    }

    /// Backspace in an empty field: out of `.commands` when `>` took it there.
    func backspaceOnEmpty() {
        guard prompt == nil, byChevron, scope == .commands else { return }
        byChevron = false
        scope = .anything
        refresh()
    }

    /// Another palette key while open: the scope changes, the text stays.
    func switchScope(_ s: GoToScope) {
        guard s != scope else { return }
        byChevron = false
        scope = s
        refresh()
    }

    /// The clear button: an empty field, the same scope.
    func clear() {
        setField("")
        setQuery("")
    }

    private func setField(_ text: String) {
        fieldText = text
        fieldVersion += 1
    }

    /// Recomputes the rows for the query and scope: at once for an empty query, through the
    /// searcher otherwise. A result a newer query overtook is dropped.
    private func refresh() {
        generation += 1
        let gen = generation
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            apply(emptyRows())
            return
        }
        // A typed address lists the machines that listen there, first and at once.
        let typed = addressRows(q)
        let kept = rows.filter { !Self.isTyped($0.id) }
        if !typed.isEmpty || kept.count != rows.count { apply(typed + kept) }
        let boosts = GoToRecents.boosts(model?.prefs.goToRecents ?? [], now: Date())
        let scope = scope, index = loading
        Task { [weak self, searcher] in
            await index?.value
            let hits = await searcher.search(q, scope: scope, boosts: boosts)
            guard let self, !self.closed, gen == self.generation else { return }
            self.apply(typed + hits.compactMap { self.row($0) })
        }
    }

    private static func isTyped(_ id: GoToItemID) -> Bool {
        if case .other(let s) = id { return s.hasPrefix("address:") }
        return false
    }

    /// The rows of a typed address (`localhost:3000`, `:3000/admin`), in Go to Anything only:
    /// one for each connected machine that listens there, or one that says none does. Read from
    /// the port lists the app holds; no call is made.
    private func addressRows(_ q: String) -> [Row] {
        typedRuns = [:]
        guard let model else { return [] }
        let (rows, runs) = Self.addressRows(q, scope: scope) { model.ports.matches($0) }
        typedRuns = runs
        return rows
    }

    static func addressRows(_ q: String, scope: GoToScope,
                            matches: (PortAddress) -> [PortAddress.Match]) -> ([Row], [GoToItemID: GoToRun]) {
        guard scope == .anything, case .local(let address) = PortAddress.parse(q) else { return ([], [:]) }
        let found = matches(address)
        guard !found.isEmpty else {
            return ([Row(id: .other("address:none"), title: PortAddress.nothing(address), subtitle: "", symbol: "globe",
                         dimmed: true, kind: "Command")], [:])
        }
        var runs: [GoToItemID: GoToRun] = [:]
        let rows = found.map { m in
            let id = GoToItemID.other("address:\(m.id)")
            runs[id] = .address(serverID: m.serverID, row: m.row.id, address)
            return Row(id: id, title: m.title, subtitle: address.text, symbol: "globe", kind: "Command")
        }
        return (rows, runs)
    }

    /// The question that waited as the palette opened. One that comes or goes meanwhile changes
    /// no row: the ones below would move under a finger.
    @ObservationIgnored private var held: PalettePrompt?
    static let heldID = GoToItemID.command("question")

    /// The row that opens the question that waits.
    private func addHeld(_ p: PalettePrompt, several: Bool, to copy: inout GoToSource.Copy) {
        let action = LabelText.clean(p.actionTitle, limit: 80)
        let computer = several ? model?.server(p.serverID)?.config.name : nil
        copy.items.append(GoToItem(id: Self.heldID, kind: .command, title: OutsideQuestion.row(p),
                                   subtitle: [action, computer].compactMap { $0 }.joined(separator: " · "),
                                   fields: [.init(text: "question " + action, weight: 0.8)], order: 0, symbol: "questionmark.bubble"))
        copy.runs[Self.heldID] = .heldQuestion(p.id)
    }

    /// The empty query's rows, with the waiting question above them all.
    private func emptyRows() -> [Row] {
        let rows = listedRows()
        guard scope == .anything || scope == .commands, let i = items.firstIndex(where: { $0.id == Self.heldID }),
              let held = row(GoToHit(id: Self.heldID, index: i, ranges: [], shortID: nil)) else { return rows }
        return [held] + rows
    }

    private func listedRows() -> [Row] {
        // The question's item is the last one: the others keep their places.
        let items = items.last?.id == Self.heldID ? Array(items.dropLast()) : items
        let sections = GoToRanker.empty(items, scope: scope, waiting: waiting, recents: model?.prefs.goToRecents ?? [])
        var out: [Row] = []
        for s in sections {
            for (i, index) in s.indices.enumerated() {
                guard var r = row(GoToHit(id: items[index].id, index: index, ranges: [], shortID: nil)) else { continue }
                if i == 0 { r.header = s.header }
                out.append(r)
            }
        }
        return out
    }

    private func row(_ hit: GoToHit) -> Row? {
        // An answer from before a rebuild names an index the items no longer have.
        guard items.indices.contains(hit.index), items[hit.index].id == hit.id else { return nil }
        let item = items[hit.index]
        var sub = item.subtitle
        if let id = hit.shortID { sub += " · id \(id)" }
        let badge: Row.Badge? = switch item.id {
        case .tab(let s, let sid, let wid): .window(s, sid, wid)
        case .pane(let s, _, _, let bid): .block(s, bid)
        case .session: .session(state: item.state?.top)
        default: nil
        }
        let kind = switch item.kind {
        case .session: "Session"
        case .tab: "Tab"
        case .pane: "Pane"
        case .command: "Command"
        }
        return Row(id: item.id, title: item.title, ranges: hit.ranges, subtitle: item.dimmed ?? sub, symbol: item.symbol,
                   keyLabel: item.keyLabel, dimmed: item.dimmed != nil, destructive: item.destructive, badge: badge,
                   kind: kind)
    }

    /// New rows: the selection stays on its item while it is still listed.
    private func apply(_ new: [Row]) {
        if new != rows { rows = new }
        if let selected, new.contains(where: { $0.id == selected }) { return }
        // Return goes on running what it ran before a question came to wait above it.
        let first = new.first?.id == Self.heldID && new.count > 1 && query.isEmpty ? Array(new.dropFirst()) : new
        let picked = prompt == nil ? GoToRanker.selection(first, scope: scope) : new.first?.id
        if selected != picked { selected = picked }
    }

    // MARK: Moving and running

    /// ↑ ↓: the next row up or down; no wrap.
    func move(by d: Int) {
        guard !rows.isEmpty else { return }
        guard let cur = selected, let i = rows.firstIndex(where: { $0.id == cur }) else {
            selected = d > 0 ? rows.first?.id : rows.last?.id
            return
        }
        let j = min(max(i + d, 0), rows.count - 1)
        if j != i { selected = rows[j].id }
    }

    /// Return: runs the selected row, by its id, never by its place.
    func runSelected() {
        guard let id = selected else { return }
        run(id)
    }

    func run(_ id: GoToItemID) {
        if prompt != nil { pick(id); return }
        guard let r = rows.first(where: { $0.id == id }), !r.dimmed else { return }
        center?.run(id)
    }

    /// Esc or a tap outside. A question from elsewhere is only put aside.
    func dismiss() {
        guard let p = prompt else { center?.close(); return }
        if p.isElsewhere {
            center?.setAside(.init(text: query, checked: checked))
        } else {
            cancel()
        }
    }

    /// The Cancel button.
    func cancel() {
        guard settled else { return }
        center?.cancelPrompt()
    }

    // MARK: A question

    /// Whether the question has been there long enough for a tap or Return to be meant for it.
    private var settled: Bool { Date().timeIntervalSince(askedAt) >= center?.settles ?? 0 }
    @ObservationIgnored private var askedAt = Date.distantPast

    func showPrompt(_ p: PalettePrompt, draft: OutsideQuestion.Draft? = nil) {
        prompt = p
        // A search still running belongs to the list the question took the place of.
        generation += 1
        askedAt = Date()
        byChevron = false
        checked = []
        if case .pick(_, true, _, let selected) = p.kind { checked = selected }
        if case .input(_, let value) = p.kind {
            setField(value ?? "")
            query = value ?? ""
        } else {
            setField("")
            query = ""
        }
        if let draft {
            setField(draft.text)
            query = draft.text
            checked = draft.checked
        }
        selected = nil
        promptRows()
    }

    /// A pick's items as rows, filtered by the field; `allow_other` adds "Use “…”" first.
    private func promptRows() {
        guard let p = prompt else { return }
        guard case .pick(let items, let multiple, let allowOther, _) = p.kind else {
            if !rows.isEmpty { rows = [] }
            return
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        var out: [Row] = []
        if allowOther, !q.isEmpty {
            out.append(Row(id: .other("use-other"), title: "Use “\(q)”", subtitle: "", symbol: "text.cursor", kind: "Answer"))
        }
        var matcher = FuzzyMatcher()
        let words = FoldedText.query(q)
        var scored: [(Row, Double, Int)] = []
        for (i, item) in items.enumerated() {
            var score = 0.0
            var ranges: [Range<Int>] = []
            if !words.isEmpty {
                let t = FoldedText(item.title)
                var ok = true
                for w in words {
                    guard let m = matcher.score(w, in: t, ranges: true) else { ok = false; break }
                    score += m.score
                    ranges += m.ranges
                }
                guard ok else { continue }
            }
            let row = Row(id: .other("item:" + item.id), title: item.title,
                          ranges: FuzzyMatcher.ranges(ranges.sorted { $0.lowerBound < $1.lowerBound }.flatMap { Array($0) }),
                          subtitle: item.subtitle ?? "", symbol: item.symbol,
                          checked: multiple ? checked.contains(item.id) : nil, detail: item.detail, kind: "Choice")
            scored.append((row, score, i))
        }
        if !words.isEmpty { scored.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 } }
        out += scored.map(\.0)
        if out != rows { rows = out }
        if let selected, out.contains(where: { $0.id == selected }) { return }
        selected = out.first?.id
    }

    /// A tap or Return on a question's row.
    private func pick(_ id: GoToItemID) {
        guard settled, let p = prompt, case .other(let raw) = id else { return }
        if raw == "use-other" {
            center?.answer(PalettePrompt.text(p.callID, query))
            return
        }
        guard raw.hasPrefix("item:") else { return }
        let item = String(raw.dropFirst(5))
        guard case .pick(_, let multiple, _, _) = p.kind else { return }
        if multiple {
            if checked.contains(item) { checked.remove(item) } else { checked.insert(item) }
            promptRows()
        } else {
            center?.answer(PalettePrompt.ids(p.callID, [item]))
        }
    }

    /// Return in the field.
    func submit() {
        guard let p = prompt else { runSelected(); return }
        guard settled else { return }
        switch p.kind {
        case .input:
            center?.answer(PalettePrompt.text(p.callID, query))
        case .pick(let items, let multiple, _, _):
            if multiple {
                // In the items' order, every checked one; none is an answer too.
                center?.answer(PalettePrompt.ids(p.callID, items.map(\.id).filter(checked.contains)))
            } else if let s = selected {
                pick(s)
            }
        }
    }

    /// The confirm button: what Return does, and for `multiple` the checked items.
    func confirm() { submit() }
}
