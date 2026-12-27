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

    /// The pane on screen when the sheet opened.
    struct Origin {
        var server: UUID
        var session: String
        var block: String?
    }

    /// How long the folder of the pane on screen is waited for. After that the person picks one.
    static let folderWait: Duration = .seconds(3)
    /// After this long without an answer the sheet says so.
    @ObservationIgnored var slowAfter: Duration = .seconds(10)

    private(set) var server: ServerConnection
    private(set) var folder: Folder?
    private(set) var agent: AgentKind?
    var message = "" { didSet { if message != oldValue { problem = nil } } }
    /// The pane's folder is being read, and Start waits for it.
    private(set) var findingFolder = false
    /// The computer is being looked at for agents, and none is known yet.
    private(set) var findingAgents = false
    private(set) var starting = false
    /// Why the last Start didn't work, or that it has had no answer yet.
    private(set) var problem: String?

    private var recent: [String] = []
    private var open: [TaskFolders.Open] = []
    private var home: String?
    private var known: [AgentKind] = []

    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private let origin: Origin?
    /// Counts the computers shown: an answer about an earlier one is dropped.
    @ObservationIgnored private var turn = 0
    /// The sheet has gone.
    @ObservationIgnored private var closed = false
    /// The request that makes the tab left this phone.
    @ObservationIgnored private var sent = false
    /// The start under way, for tests to wait for.
    @ObservationIgnored private(set) var run: Task<Void, Never>?

    init(model: AppModel, server: ServerConnection, origin: Origin?) {
        self.model = model
        self.server = server
        self.origin = origin
        load()
    }

    // MARK: What can be chosen

    var servers: [ServerConnection] { model.servers.filter(\.startsTasks) }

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

    func choose(_ s: ServerConnection) {
        guard s !== server, !starting else { return }
        server = s
        load()
    }

    func choose(_ f: Folder) {
        guard !starting else { return }
        findingFolder = false
        folder = f
        problem = nil
    }

    func choose(_ a: AgentKind) {
        guard !starting else { return }
        agent = a
        problem = nil
    }

    // MARK: Reading the computer

    private func load() {
        turn += 1
        let turn = turn, server = server
        problem = nil
        folder = nil
        agent = nil
        open = []
        home = server.agentLook?.found.home
        recent = server.taskFolders
        server.rememberAgents()
        known = server.knownAgents
        if message.isEmpty, let back = model.tasks.takeUnsent(for: server.id) { message = back }

        let here = origin.flatMap { $0.server == server.id ? $0 : nil }
        if let here, let block = here.block {
            agent = server.localAgent(session: here.session, block: block)
        }
        agent = agent ?? known.first
        if let here, let block = here.block, let b = server.blockInfo(session: here.session, block: block),
           b.isShell, server.isLocal(b) {
            findingFolder = true
            Task {
                let path = await server.folder(of: block, in: here.session, within: Self.folderWait)
                guard turn == self.turn, findingFolder else { return }
                findingFolder = false
                // With no answer the person picks: Home Folder could be the wrong one.
                if let path { folder = .path(path) }
            }
        } else {
            findingFolder = false
            folder = recent.first.map { .path($0) } ?? .home
        }
        Task {
            let open = await server.openFolders()
            if turn == self.turn { self.open = open }
        }
        findingAgents = known.isEmpty
        Task {
            let look = await server.lookForAgents()
            guard turn == self.turn else { return }
            findingAgents = false
            guard let look else { return }
            home = look.home ?? home
            known += AgentKind.allCases.filter { look.agents.contains($0) && !known.contains($0) }
            agent = agent ?? known.first
        }
    }

    // MARK: What the sheet says

    /// The message goes along with the launch, rather than waiting in Compose.
    private var argument: String? {
        guard let agent, TaskAgent.takesMessage(agent) else { return nil }
        return TaskMessage.argument(message, platform: server.platform, folder: path)
    }

    private var path: String? {
        if case .path(let path) = folder { return path }
        return nil
    }

    private var hasMessage: Bool { !TaskMessage.clean(message).isEmpty }

    /// The line under the message, only when there is something to say.
    var note: String? {
        if let problem { return problem }
        if server.phase != .online { return Messages.offline(server.config.name) }
        guard let agent else {
            return findingAgents ? nil : "No agents found on \(server.config.name). Start one in a tab once and it shows up here."
        }
        guard hasMessage, argument == nil else { return nil }
        return "\(ComposePlaceholder.name(agent)) opens first. Your message waits in Compose."
    }

    var canStart: Bool {
        !starting && !closed && server.phase == .online && folder != nil && !findingFolder && agent != nil && hasMessage
    }

    // MARK: Start

    /// Starts the agent, once: a second tap does nothing, and a request that left is never
    /// repeated. The sheet closes when the tab is there; until then the message stays in it.
    func start() {
        guard canStart, let agent else { return }
        starting = true
        problem = nil
        let server = server, path = path, message = TaskMessage.clean(message)
        let argument = argument
        let slow = Task { [slowAfter] in
            try? await Task.sleep(for: slowAfter)
            guard !Task.isCancelled else { return }
            problem = "\(Messages.capitalized(server.config.name)) hasn't answered yet. Check the tabs before trying again."
        }
        run = Task {
            defer { slow.cancel() }
            var gone: String?
            if let path { gone = await server.folderProblem(path) }
            // The sheet went before anything was sent: nothing starts behind the person's back.
            guard !closed else { return }
            if let gone { return failed(gone, message) }
            sent = true
            let shown = model.selection
            // Read now: the views may have changed since the sheet opened.
            let on = origin.flatMap { $0.server == server.id ? $0.session : nil }
            let open = open.filter { o in server.sessions.contains { $0.id == o.session } }
            let session = TaskFolders.session(for: path, open: open, shown: on.flatMap { sid in
                server.sessions.contains { $0.id == sid } ? sid : nil
            })
            do {
                let made = try await server.startTask(session: session, folder: path,
                                                      command: TaskAgent.command(for: agent, message: argument))
                server.rememberTask(folder: path, agent: agent)
                model.taskStarted(made, on: server, message: message, passed: argument != nil,
                                  show: { [self] in !closed && model.selection == shown })
            } catch {
                failed(Self.reason(error, computer: server.config.name), message)
            }
        }
    }

    private func failed(_ why: String, _ message: String) {
        starting = false
        sent = false
        if closed { model.tasks.keep(message, for: server.id) } else { problem = why }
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
        guard !discarding, !sent else { return }
        model.tasks.keep(TaskMessage.clean(message), for: server.id)
    }
}

extension AppModel {
    /// New Task is offered: a connected computer can start one.
    var startsTasks: Bool { servers.contains(where: \.startsTasks) }

    /// Opens New Task on the pane on screen's computer, else on the first that can start one.
    /// Does nothing while another sheet, the scanner or an install is up.
    func showNewTask() {
        let target = palette.currentTarget()
        guard newTask == nil, !showSettings, !showPairing, !agentsShown, portsShown == nil, helperSetup.active == nil,
              let server = servers.first(where: { $0.id == target?.serverID && $0.startsTasks }) ?? servers.first(where: \.startsTasks)
        else {
            Haptic.bump()
            return
        }
        newTask = NewTaskModel(model: self, server: server, origin: target.map {
            .init(server: $0.serverID, session: $0.sessionID, block: $0.blockID)
        })
    }

    /// Puts the sheet away. `discarding`: Cancel.
    func closeNewTask(discarding: Bool = false) {
        guard let task = newTask else { return }
        newTask = nil
        task.close(discarding: discarding)
    }

    /// A task's tab was made: its message goes into the pane's Compose before the pane shows,
    /// and the tab comes on screen, if the person is still where they started it.
    func taskStarted(_ made: ServerConnection.StartedTask, on server: ServerConnection, message: String, passed: Bool,
                     show: @escaping @MainActor () -> Bool) {
        let key = TerminalHostPool.Key(server: server.id, session: made.session, block: made.block)
        tasks.started(message, passed: passed, server: server.id, block: made.block,
                      slot: palette.pool?.composeSlots.slot(for: key) ?? ComposeSlot())
        // What the pane said before its request was answered.
        if let meta = server.currentMeta(made.block) { tasks.heard(server: server.id, block: made.block, meta) }
        let shows = show()
        if shows { closeNewTask(discarding: true) }
        let selected = selection
        Task {
            if server.views[made.session] == nil { await server.attach(made.session) }
            let view = await Poll.until(timeout: 10) { server.views[made.session].flatMap { $0.window(made.window) } }
            if view != nil {
                // Never over a tab or a sheet the person opened meanwhile.
                guard shows, selection == selected, newTask == nil, !showSettings, !showPairing, !agentsShown else { return }
                openRequest = OpenRequest(selection: Selection(serverID: server.id, sessionID: made.session, windowID: made.window))
            } else if let r = try? await server.control.call("session.view", ["session_id": made.session]),
                      SessionView(r.obj("view") ?? r).windowContaining(block: made.block) == nil {
                // It ended before the app ever saw it.
                tasks.closed(server: server.id, block: made.block)
            }
        }
    }
}
