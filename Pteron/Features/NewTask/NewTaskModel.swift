import Foundation
import RexKit

/// The New Task sheet while it is up (docs/new-task.md): the computer, the folder, the agent and
/// the first message, and the one start. What the person sees chosen changes only by their hand,
/// once it is filled in.
@MainActor
@Observable
final class NewTaskModel: Identifiable {
    enum Folder: Hashable {
        case home
        case path(String)
    }

    /// The tab on screen when the sheet opened.
    struct Origin {
        var server: UUID
        var session: String
        var block: String?
    }

    /// Where a start is. The message is in the sheet until `made`, then in the new pane's Compose.
    enum Step: Equatable {
        case editing
        /// The folder is being checked: nothing was sent.
        case checking
        /// The request that makes the tab left this phone.
        case sent
        /// The tab was made. `late`: the computer hasn't shown it yet.
        case made(late: Bool)
    }

    /// How long the folder of the pane on screen is waited for. After that the person picks one.
    static let folderWait: Duration = .seconds(3)
    /// How long the panes' folders and the agents are waited for. What comes later still counts.
    @ObservationIgnored private let readWait: Duration
    /// After this long without an answer the sheet says so.
    @ObservationIgnored var slowAfter: Duration = .seconds(10)

    /// Nil until the person picks one: the tab on screen is on a computer that can't start a task.
    private(set) var server: ServerConnection?
    private(set) var folder: Folder?
    private(set) var agent: AgentKind?
    var message = "" { didSet { if message != oldValue { problem = nil } } }
    /// The pane's folder is being read, and Start waits for it.
    private(set) var findingFolder = false
    /// The computer is being looked at for agents, and none is known yet.
    private(set) var findingAgents = false
    private(set) var step = Step.editing
    /// Why the last Start didn't work, or that it has had no answer yet.
    private(set) var problem: String?

    private var recent: [String] = []
    private var open: [TaskFolders.Open] = []
    private var home: String?
    private var known: [AgentKind] = []
    /// Every folder programs are installed in was read.
    private var looked = false

    @ObservationIgnored private weak var appWindow: WindowModel?
    @ObservationIgnored private let origin: Origin?
    /// Counts the computers shown: an answer about an earlier one is dropped.
    @ObservationIgnored private var turn = 0
    /// The read of the panes' folders, and the connection it is made on.
    @ObservationIgnored private var scan: (serial: Int, task: Task<Void, Never>)?
    /// What that read has found so far, by the panes' places.
    @ObservationIgnored private var found: [Int: TaskFolders.Open] = [:]
    /// The look for agents, which also says where the home folder is.
    @ObservationIgnored private var look: Task<Void, Never>?
    /// The sheet has gone.
    @ObservationIgnored private var closed = false
    /// The start under way, for tests to wait for.
    @ObservationIgnored private(set) var run: Task<Void, Never>?

    init(appWindow: WindowModel, server: ServerConnection?, origin: Origin?, readWait: Duration = .seconds(5)) {
        self.readWait = readWait
        self.appWindow = appWindow
        self.server = server
        self.origin = origin
        load()
    }

    // MARK: What can be chosen

    var servers: [ServerConnection] { appWindow?.app.servers.filter(\.startsTasks) ?? [] }

    /// The folders listed, the chosen one always among them.
    var folders: [String] {
        let listed = TaskFolders.list(recent: recent, open: open, home: home)
        guard case .path(let path) = folder, path != home, !listed.contains(path) else { return listed }
        return [path] + listed
    }

    var agents: [AgentKind] { AgentKind.allCases.filter { known.contains($0) || $0 == agent } }

    func label(_ folder: Folder) -> String {
        switch folder {
        case .home: "Home Folder"
        case .path(let path): path == home ? "Home Folder" : TaskFolders.label(path, home: home)
        }
    }

    var busy: Bool { step != .editing }

    func choose(_ s: ServerConnection) {
        guard s !== server, !busy else { return }
        server = s
        load()
    }

    func choose(_ f: Folder) {
        guard !busy else { return }
        findingFolder = false
        folder = f
        problem = nil
    }

    func choose(_ a: AgentKind) {
        guard !busy else { return }
        agent = a
        problem = nil
    }

    // MARK: Reading the computer

    private func load() {
        turn += 1
        let turn = turn
        problem = nil
        folder = nil
        agent = nil
        open = []
        home = nil
        recent = []
        known = []
        looked = false
        findingFolder = false
        findingAgents = false
        look = nil
        if message.isEmpty, let back = appWindow?.app.tasks.takeUnsent(for: server?.id) { message = back }
        guard let server else { return }
        recent = server.taskFolders
        server.rememberAgents()
        known = server.knownAgents

        let here = origin.flatMap { $0.server == server.id ? $0 : nil }
        if let here, let block = here.block {
            agent = server.localAgent(session: here.session, block: block)
        }
        agent = agent ?? known.first
        if let here, let block = here.block, let b = server.blockInfo(session: here.session, block: block),
           b.isShell, server.isLocal(b) {
            findingFolder = true
            Task { [weak self] in
                try? await Task.sleep(for: Self.folderWait)
                // With no answer the person picks: Home Folder could be the wrong one.
                if let self, turn == self.turn { self.findingFolder = false }
            }
        } else {
            folder = recent.first.map { .path($0) } ?? .home
        }
        // First, so the folder of the pane on screen is the first thing asked for.
        readFolders()
        lookForAgents()
    }

    /// Reads the open panes' folders, that of the pane on screen first.
    private func readFolders() {
        guard let server else { return }
        let turn = turn, serial = server.connectionSerial, wait = readWait
        let block = origin.flatMap { $0.server == server.id ? $0.block : nil }
        found = [:]
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !self.closed && turn == self.turn && serial == server.connectionSerial
        }
        let read: @MainActor (Int, ServerConnection.ShellPane, String?) -> Void = { [weak self] place, pane, path in
            guard let self, current() else { return }
            if pane.block == block, self.findingFolder {
                self.findingFolder = false
                if let path { self.folder = .path(path) }
            }
            guard let path else { return }
            self.found[place] = .init(session: pane.session, path: path)
            self.open = self.found.sorted { $0.key < $1.key }.map(\.value)
        }
        let task = Task {
            _ = await Poll.answer(within: wait) {
                await server.readFolders(first: block, wanted: current, read: read)
                return true
            }
        }
        scan = (serial, task)
    }

    private func lookForAgents() {
        guard let server, let look = server.agentLook() else { return }
        let turn = turn, wait = readWait
        let current: @MainActor () -> Bool = { [weak self] in self.map { !$0.closed && turn == $0.turn } ?? false }
        let heard: @MainActor () -> Void = { [weak self, weak look] in
            guard let self, let look, current() else { return }
            self.home = look.home ?? self.home
            self.looked = look.left.isEmpty
            self.known += AgentKind.allCases.filter { look.agents.contains($0) && !self.known.contains($0) }
            // One that came with the first folder isn't replaced by a later one's.
            self.agent = self.agent ?? self.known.first
            self.findingAgents = self.known.isEmpty && !self.looked && self.findingAgents
        }
        findingAgents = true
        look.changed = heard
        heard()
        self.look = Task { [weak self] in
            _ = await Poll.answer(within: wait) {
                await server.ask(look, wanted: current)
                // A sheet before this one may have asked, with the answers still to come.
                while !look.out.isEmpty, current() { try? await Task.sleep(for: .milliseconds(100)) }
                return true
            }
            if let self, current() { self.findingAgents = false }
        }
    }

    // MARK: What the sheet says

    /// The message goes along with the launch, rather than waiting in Compose.
    private var argument: String? {
        guard let agent, TaskAgent.takesMessage(agent) else { return nil }
        return TaskMessage.argument(message, platform: server?.platform, folder: path)
    }

    private var path: String? {
        if case .path(let path) = folder { return path }
        return nil
    }

    private var hasMessage: Bool { !TaskMessage.isBlank(message) }

    /// The line under the message, only when there is something to say.
    var note: String? {
        guard let server else {
            let shown = origin.flatMap { appWindow?.app.server($0.server)?.config.name }
            return (shown.map { "\(Messages.capitalized($0)) can't start a task now. " } ?? "") + "Choose the computer to start it on."
        }
        let name = server.config.name
        if step == .made(late: true) { return "Created on \(name), not shown yet. It opens by itself when \(name) answers." }
        if let problem { return problem }
        if busy { return nil }
        if server.phase != .online { return Messages.offline(name) }
        if server.capabilities.catalog != nil, !server.startsTasks { return Messages.rexTooOld(name) }
        guard let agent else {
            if findingAgents { return nil }
            return (looked ? "No agents found on \(name)." : "Couldn't check which agents \(name) has.")
                + " Start one in a tab once and it shows up here."
        }
        guard hasMessage, argument == nil else { return nil }
        return "\(ComposePlaceholder.name(agent)) opens first. Your message waits in Compose."
    }

    var canStart: Bool {
        !busy && !closed && server?.startsTasks == true && folder != nil && !findingFolder && agent != nil && hasMessage
    }

    // MARK: Start

    /// Starts the agent, once: a second tap does nothing, and a request that left is never
    /// repeated. The sheet closes when the tab is there.
    func start() {
        guard canStart, let server, let agent, let appWindow else { return }
        step = .checking
        problem = nil
        let path = path, message = TaskMessage.clean(message)
        let serial = server.connectionSerial, shown = appWindow.selection, slowAfter = slowAfter
        run = Task { [self] in
            if let path, case .no(let why) = await server.checkFolder(path) { return failed(why) }
            // The session is picked from every folder read, not from those read so far.
            if scan?.serial != server.connectionSerial { readFolders() }
            await scan?.task.value
            if path == nil, home == nil { await look?.value }
            // The sheet went before anything was sent: nothing starts behind the person's back.
            guard !closed else { return }
            // What the computer can do was known of another connection, maybe of another version.
            guard server.connectionSerial == serial, server.startsTasks, server.capabilities.isCurrent else {
                return failed("The connection to \(server.config.name) changed, so nothing was started. Try again.")
            }
            let argument = self.argument
            let on = origin.flatMap { $0.server == server.id ? $0.session : nil }
            let sessions = Set(server.sessions.map(\.id))
            let session = TaskFolders.session(for: path, home: home, open: open.filter { sessions.contains($0.session) },
                                              shown: on.flatMap { sessions.contains($0) ? $0 : nil })
            step = .sent
            let slow = Task { [weak self] in
                try? await Task.sleep(for: slowAfter)
                guard let self, !Task.isCancelled, self.step == .sent else { return }
                self.problem = "\(Messages.capitalized(server.config.name)) hasn't answered yet. Check the tabs before trying again."
            }
            defer { slow.cancel() }
            do {
                let made = try await server.startTask(session: session, folder: path,
                                                      command: TaskAgent.command(for: agent, message: argument))
                server.rememberTask(folder: path, agent: agent)
                self.appWindow?.app.taskStarted(made, on: server, message: message, passed: argument != nil)
                problem = nil
                step = .made(late: false)
                await follow(made, on: server, from: shown)
            } catch {
                failed(Self.reason(error, computer: server.config.name))
            }
        }
    }

    /// The tab wasn't made, or may not have been.
    private func failed(_ why: String) {
        let sent = step == .sent
        step = .editing
        if !closed { problem = why } else if sent { appWindow?.app.tasks.keep(TaskMessage.clean(message), for: server?.id) }
    }

    /// Waits for the made tab to show, over a lost connection too, and ends the sheet. It only
    /// reads. With the sheet gone it goes on, so the message of a tab that never shows comes back.
    private func follow(_ made: ServerConnection.StartedTask, on server: ServerConnection, from shown: Selection?,
                        again wait: Duration = .seconds(2)) async {
        switch await server.finds(made) {
        case true?: arrived(made, on: server, from: shown)
        case false?: gone(made, on: server)
        case nil:
            step = .made(late: true)
            guard server.control.state == .connected else {
                // Holds this model until then: the message depends on it.
                return server.control.observeConnected { [self] in
                    run = Task { await self.follow(made, on: server, from: shown) }
                    return false
                }
            }
            try? await Task.sleep(for: wait)
            guard appWindow?.app.servers.contains(where: { $0 === server }) == true else { return }
            await follow(made, on: server, from: shown, again: min(wait * 2, .seconds(30)))
        }
    }

    /// The tab is in its session's view. The sheet has done its work whatever is on screen; the
    /// tab shows unless the person closed the sheet or is somewhere else by now. A tab that
    /// closed under the sheet is not somewhere else.
    private func arrived(_ made: ServerConnection.StartedTask, on server: ServerConnection, from shown: Selection?) {
        guard !closed, let appWindow else { return }
        let stays = appWindow.selection == shown || shown.map { s in
            appWindow.app.server(s.serverID)?.views[s.sessionID]?.window(s.windowID) == nil
        } ?? true
        appWindow.closeNewTask(discarding: true)
        guard stays else { return }
        // Showing it makes it the session's active tab, as for any tab.
        appWindow.openRequest = OpenRequest(selection: Selection(serverID: server.id, sessionID: made.session, windowID: made.window))
    }

    /// The tab closed before the app ever saw it.
    private func gone(_ made: ServerConnection.StartedTask, on server: ServerConnection) {
        guard let model = appWindow?.app else { return }
        model.tasks.closed(server: server.id, block: made.block, unseen: true)
        guard !closed else { return }
        if let back = model.tasks.takeUnsent(for: server.id) { message = back }
        step = .editing
        problem = "\(agent.map(ComposePlaceholder.name) ?? "The agent") ended right after it started, and its tab closed. Your message is still here."
    }

    /// Why the tab wasn't made, or may not have been.
    static func reason(_ error: Error, computer name: String) -> String {
        if (error as? RexError)?.code == "conflict" {
            return "\(Messages.capitalized(name)) has no room for another tab. Close one, then try again."
        }
        switch Messages.Failure(error) {
        case .dropped: return "The connection dropped. Check the tabs before trying again."
        case .gone: return "That session closed. Try again."
        case .notSent, .tooOld, .refused: return Messages.reason(error, computer: name)
        }
    }

    /// The sheet went. Cancel drops the message; anything else that closed it (a tapped push)
    /// keeps it for the next sheet, unless a start holds it, which answers for it itself.
    func close(discarding: Bool) {
        guard !closed else { return }
        closed = true
        guard !discarding, step == .editing || step == .checking, hasMessage else { return }
        appWindow?.app.tasks.keep(TaskMessage.clean(message), for: server?.id)
    }
}

extension AppModel {
    /// New Task is offered: a connected computer can start one.
    var startsTasks: Bool { servers.contains(where: \.startsTasks) }

    /// A task's tab was made: its message goes into the pane's Compose, before the pane shows.
    func taskStarted(_ made: ServerConnection.StartedTask, on server: ServerConnection, message: String, passed: Bool) {
        let key = TerminalHostPool.Key(server: server.id, session: made.session, block: made.block)
        compose.add(DraftItem(pieces: [.text(message)]), to: key, show: .quietly)
        tasks.started(message, passed: passed, server: server.id, block: made.block, slot: compose.slots.slot(for: key))
        // What the pane said before its request was answered.
        if let meta = server.currentMeta(made.block) { tasks.heard(server: server.id, block: made.block, meta) }
    }
}

extension WindowModel {
    /// Opens New Task on the computer of the tab on screen. Where that one can't start a task the
    /// person picks another: it never goes to a computer they didn't have in view. Does nothing
    /// while another sheet, the scanner or an install is up.
    func showNewTask() {
        let able = app.servers.filter(\.startsTasks)
        guard newTask == nil, !showSettings, !showPairing, !agentsShown, portsShown == nil, app.helperSetup.active == nil,
              !able.isEmpty else {
            Haptic.bump()
            return
        }
        var origin = selection.map { NewTaskModel.Origin(server: $0.serverID, session: $0.sessionID) }
        if let target = palette.currentTarget() {
            origin = .init(server: target.serverID, session: target.sessionID, block: target.blockID)
        }
        let server = origin.map { o in able.first { $0.id == o.server } } ?? (able.count == 1 ? able[0] : nil)
        newTask = NewTaskModel(appWindow: self, server: server, origin: origin)
    }

    /// Puts the sheet away. `discarding`: Cancel.
    func closeNewTask(discarding: Bool = false) {
        guard let task = newTask else { return }
        newTask = nil
        task.close(discarding: discarding)
    }
}
