import Foundation
import RexKit

/// Starting an agent in a new tab, and what is read on the computer for that (docs/new-task.md).
extension ServerConnection {
    /// New Task is offered: connected, and new shells here take a program and a folder.
    var startsTasks: Bool {
        #if DEBUG
        // `-showNewTask` (testing): the sample computer offers it too.
        if isSample, UserDefaults.standard.string(forKey: "showNewTask") != nil { return phase == .online }
        #endif
        return phase == .online && ["command", "cwd"].allSatisfy {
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
    /// the PATH. Nothing is typed. The tab isn't made the active one: that is for whoever shows
    /// it. It is in no view yet (`finds`).
    func startTask(session sid: String?, folder: String?, command: [String]) async throws -> StartedTask {
        var options: JSONObject = ["command": command]
        if let folder { options["cwd"] = folder }
        if capabilities.hasOption("interactive", flavor: PaneFolder.shellFlavor, host: capabilities.hostID) {
            options["interactive"] = true
        }
        let layout: JSONObject = ["block": ["flavor": PaneFolder.shellFlavor, "options": options] as JSONObject]
        let session: String?, made: JSONObject?
        let asked = sessionNews.ask()
        defer { sessionNews.answered(asked) }
        if let sid {
            made = try await control.call("session.new_window", ["session_id": sid, "layout": layout, "focus": false])
            session = sid
        } else {
            let r = try await control.call("session.create", ["initial_windows": [["layout": layout]]])
            made = r.arr("initial_windows").first
            session = r.str("session_id")
        }
        guard let session, let window = made?.str("window_id"),
              let block = (made?["block_ids"] as? [Any])?.first as? String else { throw RexError.local("no tab in the answer") }
        if sid == nil { sessionMade(session, label: "", since: asked) }
        return StartedTask(session: session, window: window, block: block)
    }

    /// Whether the tab a task was given is there, read now: the session's view then holds it.
    /// False when it is gone: its program ended first. Nil: no answer yet.
    func finds(_ made: StartedTask, within limit: Duration = .seconds(5)) async -> Bool? {
        await Poll.answer(within: limit) { [self] in
            if views[made.session] == nil { await attach(made.session) }
            if views[made.session]?.window(made.window) != nil { return true }
            do {
                let view = try await readView(made.session)
                guard view.window(made.window) != nil else { return false }
                // Without the attach its panes could show nothing.
                guard views[made.session] != nil else { return nil }
                apply(view: view)
                return views[made.session]?.window(made.window) != nil ? true : nil
            } catch {
                return Messages.Failure(error) == .gone ? false : nil
            }
        }
    }

    // MARK: Folders

    /// The most panes asked for their folder when the sheet opens.
    static let folderReads = 24

    struct ShellPane: Sendable {
        var session: String
        var block: String
    }

    /// Shell panes on the server's own computer, in the sidebar's order.
    private var localShells: [ShellPane] {
        let hidden = hiddenSessions()
        return orderedSessions.filter { !hidden.contains($0.id) }.flatMap { s in
            orderedWindowIDs(s.id).flatMap { views[s.id]?.window($0)?.allBlocks ?? [] }
                .filter { $0.isShell && isLocal($0) }.map { ShellPane(session: s.id, block: $0.id) }
        }
    }

    /// Reads the folders of the open panes, `first`'s before the others', each pane once. `read`
    /// gets each answer with its place among them; nothing is kept here. No more are asked once
    /// `wanted` says no.
    func readFolders(first: String?, wanted: @escaping @MainActor () -> Bool,
                     read: @escaping @MainActor (_ place: Int, _ pane: ShellPane, _ path: String?) -> Void) async {
        var panes = localShells
        if let i = panes.firstIndex(where: { $0.block == first }) {
            let pane = panes.remove(at: i)
            panes.insert(pane, at: 0)
        }
        panes = Array(panes.prefix(Self.folderReads))
        await taskReads.each(Array(panes.indices)) { [control, panes] i in
            guard wanted() else { return }
            let process = try? await control.blockCall("com.superlogical.terminal.process", session: panes[i].session, block: panes[i].block)
            read(i, panes[i], process.flatMap(PaneFolder.choose))
        }
    }

    enum FolderCheck: Sendable, Equatable {
        case there
        /// Why a task can't start in it, in words.
        case no(String)
    }

    /// Whether `path` is a folder now. Asked just before the start, since Rex opens the home
    /// folder in place of one that is gone: only a listing that worked says yes. A pane that
    /// can't be asked any more leaves it to the next, three at most.
    func checkFolder(_ path: String, within limit: Duration = .seconds(5)) async -> FolderCheck {
        let name = config.name
        let unknown = FolderCheck.no("Couldn't check that folder on \(name). Open a tab there and try again, or choose Home Folder.")
        let panes = localShells.prefix(3)
        guard has(.listDir, host: capabilities.hostID) == true, !panes.isEmpty else { return unknown }
        let answer: FolderCheck? = await Poll.answer(within: limit) { [control] in
            for pane in panes {
                do {
                    let lister = DirLister(control: control, sessionID: pane.session, blockID: pane.block)
                    switch try await lister.list(path: path, limit: 1).status {
                    case .ok: return .there
                    case .missing: return .no("That folder is gone. Choose another.")
                    case .notDir: return .no("That isn't a folder now. Choose another.")
                    case .denied: return .no("Rex can't open that folder. Choose another.")
                    case .other: return unknown
                    }
                } catch DirFailure.lost {
                    return .no(Messages.notSent(name))
                } catch {
                    continue
                }
            }
            return unknown
        }
        return answer ?? .no("\(Messages.capitalized(name)) didn't answer, so nothing was started. Try again.")
    }

    // MARK: Agents

    private var agentsKey: String { PathRecents.key(server: id, host: nil) }

    /// The agent `block` runs on this computer itself, not through ssh or a container.
    func localAgent(session: String, block: String) -> AgentKind? {
        guard let b = blockInfo(session: session, block: block), isLocal(b), let m = currentMeta(block),
              let program = m.foreground, !ProcessNames.isRemoteWrapper(program) else { return nil }
        return m.provenKind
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
        prefs.taskAgents = PathRecents.adding(agent.rawValue, key: agentsKey, to: prefs.taskAgents, servers: servers,
                                              limit: AgentKind.allCases.count)
        if let folder {
            prefs.taskFolders = PathRecents.adding(folder, key: agentsKey, to: prefs.taskFolders, servers: servers)
        }
    }

    var taskFolders: [String] { prefs.taskFolders[agentsKey] ?? [] }

    /// The look for agents on this connection. It finds their programs by name and runs nothing.
    /// Nil where it can't: no shell pane, Windows, and once an agent is known on cellular, where the lists cost
    /// data, or on a slow link.
    func agentLook() -> AgentLook? {
        if let look = lastAgentLook, look.serial == connectionSerial { return look }
        guard TaskMessage.isUnix(platform), !(control.onExpensivePath || control.linkIsSlow) || knownAgents.isEmpty, !localShells.isEmpty,
              has(.listDir, host: capabilities.hostID) == true else { return nil }
        let look = AgentLook(serial: connectionSerial)
        lastAgentLook = look
        return look
    }

    /// Asks for the folders of `look` that nobody asked for yet, while `wanted`.
    func ask(_ look: AgentLook, wanted: @escaping @MainActor () -> Bool) async {
        await taskReads.each(look.left) { [weak self] path in
            guard let self, wanted(), look.serial == self.connectionSerial, look.left.contains(path), !look.out.contains(path),
                  let pane = self.localShells.first else { return }
            look.out.insert(path)
            let page = try? await DirLister(control: self.control, sessionID: pane.session, blockID: pane.block).list(path: path)
            look.out.remove(path)
            if let page { look.add(page, of: path) }
        }
    }
}

/// What the folders programs are installed in hold, on one connection. The sheets opened on it
/// share it: a folder that answered isn't asked again, nor one whose answer is still out.
@MainActor
final class AgentLook {
    nonisolated static let folders = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.opencode/bin"]

    let serial: Int
    private(set) var agents: Set<AgentKind> = []
    private(set) var home: String?
    /// The folders without an answer yet, and those of them that are being asked.
    private(set) var left = AgentLook.folders
    fileprivate(set) var out: Set<String> = []
    /// Tells the sheet that is up.
    var changed: (@MainActor () -> Void)?

    init(serial: Int) { self.serial = serial }

    fileprivate func add(_ page: DirPage, of path: String) {
        left.removeAll { $0 == path }
        if home == nil, !page.home.isEmpty { home = page.home }
        let files = Set(page.entries.filter(\.isFile).map(\.name))
        agents.formUnion(AgentKind.allCases.filter { files.contains(TaskAgent.program($0)) })
        changed?()
    }
}
