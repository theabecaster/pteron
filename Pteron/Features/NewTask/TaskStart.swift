import Foundation
import RexKit

/// Starting an agent in a new tab, and what is read on the computer for that (docs/new-task.md).
extension ServerConnection {
    /// New Task is offered: connected, and new shells here take a program and a folder.
    var startsTasks: Bool {
        phase == .online && ["command", "cwd"].allSatisfy {
            capabilities.hasOption($0, flavor: PaneFolder.shellFlavor, host: capabilities.hostID)
        }
    }

    /// Where a task's agent runs.
    struct StartedTask: Equatable {
        var session: String
        var window: String
        var block: String
    }

    /// Runs `command` in a new tab of `sid`, or of a new session, with one call that is never
    /// repeated. The person's shell reads its startup files first, so it finds what they put on
    /// the PATH. Nothing is typed. A new session still needs `attach`.
    func startTask(session sid: String?, folder: String?, command: [String]) async throws -> StartedTask {
        var options: JSONObject = ["command": command]
        if let folder { options["cwd"] = folder }
        if capabilities.hasOption("interactive", flavor: PaneFolder.shellFlavor, host: capabilities.hostID) {
            options["interactive"] = true
        }
        let layout: JSONObject = ["block": ["flavor": PaneFolder.shellFlavor, "options": options] as JSONObject]
        let session: String?, made: JSONObject?
        if let sid {
            made = try await control.call("session.new_window", ["session_id": sid, "layout": layout, "focus": true])
            session = sid
            refreshView(sid)
        } else {
            let r = try await control.call("session.create", ["initial_windows": [["layout": layout]]])
            made = r.arr("initial_windows").first
            session = r.str("session_id")
        }
        guard let session, let window = made?.str("window_id"),
              let block = (made?["block_ids"] as? [Any])?.first as? String else { throw RexError.local("no tab in the answer") }
        if !sessions.contains(where: { $0.id == session }) { sessions.append(SessionEntry(id: session, label: "")) }
        return StartedTask(session: session, window: window, block: block)
    }

    // MARK: Folders

    /// The most panes asked for their folder when the sheet opens, and how many at a time.
    static let folderReads = 24, foldersAtOnce = 4

    /// Shell panes on the server's own computer, in the sidebar's order.
    private var localShells: [(session: String, block: String)] {
        let hidden = hiddenSessions()
        return orderedSessions.filter { !hidden.contains($0.id) }.flatMap { s in
            orderedWindowIDs(s.id).flatMap { views[s.id]?.window($0)?.allBlocks ?? [] }
                .filter { $0.isShell && isLocal($0) }.map { (s.id, $0.id) }
        }
    }

    /// The folders of the open panes, read now and kept nowhere.
    func openFolders() async -> [TaskFolders.Open] {
        let panes = Array(localShells.prefix(Self.folderReads))
        var out: [TaskFolders.Open] = []
        for start in stride(from: 0, to: panes.count, by: Self.foldersAtOnce) {
            let some = panes[start..<min(start + Self.foldersAtOnce, panes.count)]
            let reads = some.map { p in Task { await folder(of: p.block, in: p.session) } }
            for (pane, read) in zip(some, reads) {
                if let path = await read.value { out.append(.init(session: pane.session, path: path)) }
            }
        }
        return out
    }

    /// Lists folders through a local shell pane; nil without one, or when this Rex can't.
    private var taskLister: DirLister? {
        guard has(.listDir, host: capabilities.hostID) == true, let pane = localShells.first else { return nil }
        return DirLister(control: control, sessionID: pane.session, blockID: pane.block)
    }

    /// Why a task can't start in `path`, in words. Asked just before the start, since Rex opens
    /// the home folder in place of one that is gone. Nil also when there is no way to ask.
    func folderProblem(_ path: String, within limit: Duration = .seconds(5)) async -> String? {
        guard let lister = taskLister else { return nil }
        let name = config.name
        let problem: String?? = await Poll.answer(within: limit) {
            do {
                switch try await lister.list(path: path, limit: 1).status {
                case .missing: return .some("That folder is gone. Choose another.")
                case .notDir: return .some("That isn't a folder now. Choose another.")
                case .denied: return .some("Rex can't open that folder. Choose another.")
                case .ok, .other: return .some(nil)
                }
            } catch DirFailure.lost {
                return .some(Messages.notSent(name))
            } catch {
                return .some(nil)
            }
        }
        return problem ?? "\(Messages.capitalized(name)) didn't answer, so nothing was started. Try again."
    }

    // MARK: Agents

    private var agentsKey: String { PathRecents.key(server: id, host: nil) }

    /// The agent `block` runs on this computer itself, not through ssh or a container.
    func localAgent(session: String, block: String) -> AgentKind? {
        guard let b = blockInfo(session: session, block: block), isLocal(b), let m = currentMeta(block),
              let program = m.foreground, !ProcessNames.isRemoteWrapper(program) else { return nil }
        return m.agentKind
    }

    /// The agents seen on this computer, the one a task used last first.
    var knownAgents: [AgentKind] { (prefs.taskAgents[agentsKey] ?? []).compactMap(AgentKind.init(rawValue:)) }

    /// Adds the agents that run here now to the ones seen.
    func rememberAgents() {
        guard !isSample else { return }
        var known = knownAgents
        for k in agentKeys {
            if let agent = localAgent(session: k.sessionID, block: k.blockID), !known.contains(agent) { known.append(agent) }
        }
        guard known.count != knownAgents.count else { return }
        prefs.taskAgents[agentsKey] = known.map(\.rawValue)
    }

    /// A task started: its folder and agent come first next time.
    func rememberTask(folder: String?, agent: AgentKind) {
        guard !isSample else { return }
        let servers = prefs.servers.map(\.id)
        prefs.taskAgents = PathRecents.adding(agent.rawValue, key: agentsKey, to: prefs.taskAgents, servers: servers)
        if let folder {
            prefs.taskFolders = PathRecents.adding(folder, key: agentsKey, to: prefs.taskFolders, servers: servers)
        }
    }

    var taskFolders: [String] { prefs.taskFolders[agentsKey] ?? [] }

    /// What one look at the folders programs are installed in found.
    struct AgentLook: Equatable {
        var agents: Set<AgentKind> = []
        var home: String?
    }
    static let programFolders = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.opencode/bin"]

    /// Looks for the agents' programs by name, once per connection. It runs nothing. On cellular
    /// it looks only when no agent is known.
    func lookForAgents() async -> AgentLook? {
        if let look = agentLook, look.serial == connectionSerial { return look.found }
        guard TaskMessage.isUnix(platform), !gatesSync || knownAgents.isEmpty, let lister = taskLister else { return nil }
        let serial = connectionSerial
        var look = AgentLook(), answered = false
        for pair in [Self.programFolders.prefix(2), Self.programFolders.suffix(2)] {
            let pages = pair.map { path in Task { try? await lister.list(path: path) } }
            for page in pages {
                guard let page = await page.value else { continue }
                answered = true
                if look.home == nil, !page.home.isEmpty { look.home = page.home }
                let files = Set(page.entries.filter(\.isFile).map(\.name))
                for agent in AgentKind.allCases where files.contains(TaskAgent.program(agent)) { look.agents.insert(agent) }
            }
        }
        guard answered, serial == connectionSerial else { return nil }
        agentLook = (serial, look)
        return look
    }
}
