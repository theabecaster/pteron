import RexKit
import SwiftUI

/// Which results a person has seen on this phone, for one computer.
struct ComputerResults: Codable, Equatable {
    /// The reports seen, by pane, the last ones last.
    var seen: [String: [ResultRef]] = [:]
    /// Panes whose records couldn't be read when the computer was first known: what the first read
    /// of each finds was there before, and counts as seen.
    var pending: Set<String> = []
}

/// The rules of the dot, without the app.
enum ResultRules {
    /// How long a pane has to be in view before its result counts as seen: this many steps in a
    /// row, with a look at the screen at both ends of each, one second in all.
    static let steps = 4
    static let step: Duration = .milliseconds(250)
    /// How many reports are kept for a pane. One that several programs report to shows the result
    /// of one and then of another, and neither is new twice: each program's last two are kept, the
    /// one its row shows and the newest that says the same.
    static let kept = 16
    static let keptOfRecord = 2

    static func isNew(_ result: ResultRef, block: String, in known: ComputerResults?) -> Bool {
        guard let known, !known.pending.contains(block) else { return false }
        return known.seen[block]?.contains(result) != true
    }

    static func see(_ results: [ResultRef], block: String, in known: inout ComputerResults) {
        var all = (known.seen[block] ?? []).filter { !results.contains($0) } + results
        for record in Set(results.map(\.record)) {
            let old = all.filter { $0.record == record }.dropLast(keptOfRecord)
            all.removeAll { old.contains($0) }
        }
        known.seen[block] = Array(all.suffix(kept))
    }

    /// After a read of a computer's agents. The first one ever is where its dots begin: everything
    /// it finds counts as seen. `results`: what each pane shows now, for the panes that were read;
    /// `unread`: the panes that weren't.
    static func read(_ known: ComputerResults?, results: [String: [ResultRef]], unread: Set<String>) -> ComputerResults {
        guard var next = known else {
            var first = ComputerResults(pending: unread)
            for (block, r) in results where !unread.contains(block) { see(r, block: block, in: &first) }
            return first
        }
        for block in next.pending where !unread.contains(block) {
            next.pending.remove(block)
            if let r = results[block] { see(r, block: block, in: &next) }
        }
        return next
    }

    static func without(_ panes: Set<String>, _ known: ComputerResults) -> ComputerResults {
        ComputerResults(seen: known.seen.filter { !panes.contains($0.key) }, pending: known.pending.subtracting(panes))
    }

    /// The panes the computer no longer has, the last to go last: `before` in its order, without
    /// those that are back, then the new ones.
    static func gone(_ before: [String], known: ComputerResults, panes: Set<String>) -> [String] {
        let away = Set(known.seen.keys).union(known.pending).subtracting(panes)
        let still = before.filter(away.contains)
        return still + away.subtracting(still).sorted()
    }
}

/// Which finished and failed agents the person hasn't looked at since: the dot in the Agents list
/// and on the board, and where Next Agent goes (docs/sidebar.md, New results).
///
/// It keeps the reports that were seen, not the ones that weren't: Rex holds each agent's last
/// report while the app is closed, so what is new needs no one to remember it. Owned by
/// `AppModel`. Ids and times only, never an agent's words.
@MainActor
@Observable
final class SeenResults {
    typealias Pane = ScreenAwake.Pane

    /// A result on screen that isn't seen yet.
    struct Look: Hashable {
        var pane: Pane
        var result: ResultRef
    }

    /// What the looks need of the app. `AppModel` sets them, tests their own.
    struct Screen {
        /// Runs the body once the pane shows its program's current screen; never, if it doesn't.
        var whenCurrent: (Pane, @escaping @MainActor () -> Void) -> Void = { _, _ in }
        /// Moves whenever that screen may have been out of date; nil while it is.
        var current: (Pane) -> Int? = { _ in nil }
        /// The look still holds: the pane is in view and shows that result.
        var holds: (Look) -> Bool = { _ in false }
    }

    @ObservationIgnored private(set) var computers: [UUID: ComputerResults] = [:]
    /// Moves when a dot may come or go: what the lists observe instead of `computers`, so an agent
    /// that says the same again draws nothing.
    private var generation = 0
    /// The panes in view. They show no dot: the person is looking.
    private(set) var inView: Set<Pane> = []

    @ObservationIgnored var screen = Screen()
    @ObservationIgnored var servers: () -> [ServerConnection] = { [] }
    @ObservationIgnored private let store: SeenResultsStore?
    @ObservationIgnored private let sleep: @MainActor (Duration) async -> Void
    /// The wait before a write.
    @ObservationIgnored private let settle: @MainActor (Duration) async -> Void
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var loaded: Bool
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// The write that waits is one that can (`lateDelay`).
    @ObservationIgnored private var savesLate = false
    @ObservationIgnored private var unsaved = false
    static let saveDelay: Duration = .seconds(1)
    /// For what no one would miss: the newer time of a result already seen, which some agents
    /// report every few seconds, and panes that are gone.
    static let lateDelay: Duration = .seconds(300)
    /// The newest report of a result that was said again, for the pane that goes on showing the
    /// first: by pane and record, as each of a pane's programs repeats its own.
    @ObservationIgnored private var repeats: [Pane: [String: (shown: ResultRef, newest: ResultRef)]] = [:]
    /// Panes a computer no longer has, the last to go last. What was seen of the last few is kept:
    /// one that Undo brings back, or that is on its way to another session, has nothing new to say.
    @ObservationIgnored private var gone: [UUID: [String]] = [:]
    static let keptGone = 50
    @ObservationIgnored private var looks: [Look: UUID] = [:]

    /// `store` nil keeps what was seen for as long as the app runs (tests and test launches).
    init(store: SeenResultsStore? = nil,
         sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         settle: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.store = store
        self.sleep = sleep
        self.settle = settle
        loaded = store == nil
    }

    // MARK: Reading

    /// Whether an agent's row shows the dot. While a connection is made again the last known
    /// agents stand, and so do their dots; without one there are none.
    func isNew(_ key: AgentKey, on server: ServerConnection) -> Bool {
        isUnseen(key, on: server) && !inView.contains(Pane(server: server.id, block: key.blockID))
    }

    private func isUnseen(_ key: AgentKey, on server: ServerConnection) -> Bool {
        guard let result = key.result, !key.exited, server.phase == .online, server.synced,
              !server.unreadStates.contains(key.blockID) else { return false }
        _ = generation
        return ResultRules.isNew(result, block: key.blockID, in: computers[server.id])
    }

    // MARK: The computers

    /// A computer's agents were read, or one of them changed (`ServerConnection.agentsKnown`).
    func read(_ server: ServerConnection) {
        guard loaded, server.agentsCurrent else { return }
        var results: [String: [ResultRef]] = [:]
        for k in server.agentKeys {
            if let r = k.result { results[k.blockID] = reports(of: r, in: Pane(server: server.id, block: k.blockID)) }
        }
        let next = ResultRules.read(computers[server.id], results: results, unread: server.unreadStates)
        if next != computers[server.id] {
            computers[server.id] = next
            generation += 1
            changed()
        }
        prune(server)
    }

    /// Lets go of the panes that closed, but for the last few. No dot changes with it.
    private func prune(_ server: ServerConnection) {
        // A session that isn't read yet: its panes would look gone.
        guard let known = computers[server.id], server.sessions.allSatisfy({ server.views[$0.id] != nil }) else { return }
        let panes = Set(server.views.values.flatMap { $0.windows.flatMap(\.allBlocks).map(\.id) })
        let away = ResultRules.gone(gone[server.id] ?? [], known: known, panes: panes)
        let kept = Array(away.suffix(Self.keptGone))
        gone[server.id] = kept
        repeats = repeats.filter { $0.key.server != server.id || panes.contains($0.key.block) || kept.contains($0.key.block) }
        guard away.count > kept.count else { return }
        computers[server.id] = ResultRules.without(Set(away.dropLast(Self.keptGone)), known)
        changed(late: true)
    }

    /// An agent said the result its pane shows again (`ServerConnection.resultRepeated`). Seen
    /// before, it stays seen, also when the pane is next read and gives the newer time.
    func repeated(_ pane: Pane, shown: ResultRef, newest: ResultRef) {
        repeats[pane, default: [:]][shown.record] = (shown, newest)
        guard var known = computers[pane.server], known.seen[pane.block]?.contains(shown) == true else { return }
        ResultRules.see([shown, newest], block: pane.block, in: &known)
        computers[pane.server] = known
        changed(late: true)
    }

    private func reports(of result: ResultRef, in pane: Pane) -> [ResultRef] {
        guard let r = repeats[pane]?[result.record], r.shown == result else { return [result] }
        return [result, r.newest]
    }

    private func see(_ look: Look) {
        guard var known = computers[look.pane.server] else { return }
        ResultRules.see(reports(of: look.result, in: look.pane), block: look.pane.block, in: &known)
        computers[look.pane.server] = known
        generation += 1
        changed()
    }

    /// The app's computers changed: what was kept for one that is gone goes with it.
    func keep(_ ids: Set<UUID>) {
        repeats = repeats.filter { ids.contains($0.key.server) }
        gone = gone.filter { ids.contains($0.key) }
        guard computers.keys.contains(where: { !ids.contains($0) }) else { return }
        computers = computers.filter { ids.contains($0.key) }
        generation += 1
        changed()
    }

    // MARK: Looking

    /// The results in view that aren't seen yet. Called by `ResultLooker`'s body, and once more
    /// when a look's time is up.
    func due(in panes: Set<Pane>, on servers: [ServerConnection]) -> Set<Look> {
        var out: Set<Look> = []
        for s in servers where s.agentStatesKnown && panes.contains(where: { $0.server == s.id }) {
            for k in s.agentKeys where isUnseen(k, on: s) {
                let pane = Pane(server: s.id, block: k.blockID)
                if panes.contains(pane), let r = k.result { out.insert(Look(pane: pane, result: r)) }
            }
        }
        return out
    }

    /// What is in view now, and what of it is new. Each new result gets a second of its own; one
    /// that left the screen, was covered or changed meanwhile loses it.
    func look(_ panes: Set<Pane>, due: Set<Look>) {
        if inView != panes { inView = panes }
        looks = looks.filter { due.contains($0.key) }
        for l in due where looks[l] == nil {
            let token = UUID()
            looks[l] = token
            wait(l, token)
        }
    }

    /// The second starts once the pane shows the current screen, at least half of it, and starts
    /// over when a step finds that it no longer does or was out of date meanwhile.
    private func wait(_ look: Look, _ token: UUID) {
        screen.whenCurrent(look.pane) { [weak self] in
            guard let self, self.looks[look] == token else { return }
            let began = self.screen.current(look.pane), held = self.screen.holds(look)
            Task { [weak self, sleep = self.sleep] in
                for _ in 0..<(held ? ResultRules.steps : 1) {
                    // A pane that stays covered is looked at once a second, not at every step.
                    await sleep(held ? ResultRules.step : ResultRules.step * ResultRules.steps)
                    guard let self, self.looks[look] == token else { return }
                    guard held, let began, self.screen.current(look.pane) == began, self.screen.holds(look) else {
                        return self.wait(look, token)
                    }
                }
                guard let self else { return }
                self.looks[look] = nil
                self.see(look)
            }
        }
    }

    /// The person answered this result without opening the app: it is seen, also when that is all
    /// this launch was for. On disk when it returns.
    func answered(_ result: ResultRef, in pane: Pane) async {
        load()
        await loading?.value
        see(Look(pane: pane, result: result))
        await flush()
    }

    // MARK: On disk

    /// Reads what was seen, once, when the app first shows. Until then nothing is new.
    func load() {
        guard let store, !loaded, loading == nil else { return }
        loading = Task {
            let saved = await store.load()
            let servers = self.servers()
            computers = saved.filter { id, _ in servers.contains { $0.id == id } }
            loaded = true
            generation += 1
            for s in servers { read(s) }
        }
    }

    private func changed(late: Bool = false) {
        guard store != nil, loaded else { return }
        unsaved = true
        guard saving == nil || (savesLate && !late) else { return }
        saving?.cancel()
        savesLate = late
        saving = Task {
            await settle(late ? Self.lateDelay : Self.saveDelay)
            guard !Task.isCancelled else { return }
            saving = nil
            await flush()
        }
    }

    /// Writes what isn't on disk yet, now. The caller holds a background task meanwhile.
    func flush() async {
        saving?.cancel()
        saving = nil
        guard let store, unsaved else { return }
        unsaved = false
        // The sample computer starts anew at every launch.
        await store.save(computers.filter { !SampleComputer.isSample($0.key) })
    }
}

/// The file of the results seen, read and written off the main thread. One that can't be read
/// counts as none: every computer's dots then begin anew.
actor SeenResultsStore {
    static var standardFile: URL { URL.applicationSupportDirectory.appendingPathComponent("seen-results.json") }

    private let file: URL

    init(file: URL) { self.file = file }

    func load() -> [UUID: ComputerResults] {
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([String: ComputerResults].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: saved.compactMap { id, c in UUID(uuidString: id).map { ($0, c) } })
    }

    func save(_ computers: [UUID: ComputerResults]) {
        let saved = Dictionary(uniqueKeysWithValues: computers.map { ($0.key.uuidString, $0.value) })
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Tells `SeenResults` what is in view. A view of no size, once, in RootView. Like `AwakeWatcher`
/// it reads only what is already coalesced.
struct ResultLooker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase

    private struct Key: Equatable {
        var panes: Set<ScreenAwake.Pane>
        var due: Set<SeenResults.Look>
    }

    /// The panes of the tab on screen with nothing of the app over them, nor most of one under a
    /// floating window.
    static func panes(_ appWindow: WindowModel) -> Set<ScreenAwake.Pane> {
        guard let tab = appWindow.shownPanes, tab.tab == appWindow.selection else { return [] }
        return Set(tab.blocks.subtracting(tab.covered).map { ScreenAwake.Pane(server: tab.tab.serverID, block: $0) }).intersection(appWindow.app.awake.inView)
    }

    /// Those of all the app's windows on screen.
    static func panes(_ app: AppModel) -> Set<ScreenAwake.Pane> {
        app.windows.reduce(into: []) { if $1.onScreen { $0.formUnion(panes($1)) } }
    }

    var body: some View {
        let panes = phase == .active ? model.windows.reduce(into: Set<ScreenAwake.Pane>()) {
            if $1.onScreen, !$1.drawerUp { $0.formUnion(Self.panes($1)) }
        } : []
        let key = Key(panes: panes, due: model.results.due(in: panes, on: model.servers))
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: key, initial: true) { _, k in model.results.look(k.panes, due: k.due) }
    }
}

/// The dot itself, which keeps its room while there is none, so no text moves when it comes or goes.
struct ResultDot: View {
    static let size: CGFloat = 6
    let shown: Bool
    let theme: TermTheme

    var body: some View {
        Circle()
            .fill(theme.accent)
            .frame(width: Self.size, height: Self.size)
            .opacity(shown ? 1 : 0)
            // Never faded or moved by what changes around it.
            .transaction { $0.animation = nil }
            .accessibilityHidden(true)
    }
}
