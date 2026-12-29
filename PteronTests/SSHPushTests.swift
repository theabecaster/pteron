import Foundation
import GlanceModel
@testable import RexKit
import Testing
@testable import Pteron

/// Pushes from computers added with SSH: the name the app gives such a computer's Beacon, and that a tap, a
/// button and the clearing up find that computer by it and no other.
@MainActor
struct SSHPushTests {
    typealias Base = NotificationActionsTests

    private static let studio = "6B29FC40-CA47-1067-B31D-00DD010662DA"
    private static let attic = "0E984725-C51C-4BF4-9960-E1C80E27ABA0"
    /// What a Beacon before 0.13.0 calls a server without Tailscale.
    private static let socket = "unix:/home/alex/.local/state/rex/run/server.sock"

    /// What a Beacon logged in a dry run over an SSH connection to a Rex without Tailscale.
    private static let payload = """
        {"aps":{"alert":{"body":"Which database?","subtitle":"zz-test","title":"Claude · Window 6ebab37a"},"category":"AGENT_BLOCKED_ACT",
        "interruption-level":"time-sensitive","sound":"default","thread-id":"pteron-computer:\(studio)"},
        "block_id":"block:01a2bfc1-a404-736c-a296-9cdd33c22589","fp":"43fba78fce6f63a3","server":"pteron-computer:\(studio)",
        "session_id":"session:01a2bfad-d9ee-75cd-b50a-001bed674f6b","window_id":"window:01a2bfc1-a40b-7750-88d2-b92d6ebab37a"}
        """

    /// Two accounts on one computer: only their ids tell them apart.
    private static let servers = [PushAction.Server(id: attic, url: "ssh://sam@studio.local", hostName: "studio.example.ts.net"),
                                  PushAction.Server(id: studio, url: "ssh://alex@studio.local", hostName: "studio.example.ts.net")]

    private static func info(_ server: String) -> [String: String] { Base.info.merging(["server": server]) { $1 } }

    // MARK: The name

    @Test func aNameFitsTheComputerWithThatIDAlone() throws {
        let sent = try #require(try JSONSerialization.jsonObject(with: Data(Self.payload.utf8)) as? [AnyHashable: Any])
        let push = try #require(PushRoute(userInfo: sent))
        #expect(push.server == PushRoute.name(of: Self.studio) && push.sessionID == "session:01a2bfad-d9ee-75cd-b50a-001bed674f6b"
            && push.windowID == "window:01a2bfc1-a40b-7750-88d2-b92d6ebab37a" && push.blockID == "block:01a2bfc1-a404-736c-a296-9cdd33c22589")
        #expect(push.matches(id: Self.studio, serverURL: "ssh://alex@studio.local", hostName: nil))
        // Its address may have been changed since.
        #expect(push.matches(id: Self.studio, serverURL: "https://studio.example.ts.net", hostName: "studio.example.ts.net"))
        #expect(!push.matches(id: Self.attic, serverURL: "ssh://alex@studio.local", hostName: "studio.example.ts.net"))
        // Whatever an address is, a name is never compared with it.
        #expect(!push.matches(id: Self.attic, serverURL: push.server, hostName: push.server))
        for near in ["pteron-computer:", "pteron-computer:\(Self.studio) ", "pteron-computer:\(Self.studio)0", "pteron-computer:\(Self.studio.dropLast())", Self.studio] {
            #expect(!PushRoute(server: near, sessionID: "s").matches(id: Self.studio, serverURL: "ssh://alex@studio.local", hostName: nil), "\(near)")
        }
    }

    @Test func aSocketsPathNamesNoComputer() {
        for path in [Self.socket, "unix:///home/alex/server.sock", "npipe:////./pipe/rex"] {
            #expect(PushRoute.host(path) == nil && !PushRoute.isName(path), "\(path)")
            #expect(!PushRoute(server: path, sessionID: "s").matches(id: Self.studio, serverURL: "https://unix", hostName: "unix"), "\(path)")
        }
        #expect(PushRoute.host("unix.example.ts.net") == "unix.example.ts.net" && PushRoute.host("unix:8443") == "unix")
    }

    @Test func onlyAComputerOverSSHIsGivenAName() async {
        let w = PushWorld(), ssh = UUID(), tailnet = UUID()
        w.helpers.add(ssh, name: "Studio").isOverSSH = true
        w.helpers.add(tailnet, name: "Laptop")
        let r = w.reconciler()
        for id in [ssh, tailnet] { await r.run(id) }
        #expect(w.helpers[ssh].knownAs == ["pteron-computer:\(ssh.uuidString)"] && w.helpers[tailnet].knownAs == [nil])
        // A Beacon that was updated is another client, or comes with another connection.
        w.helpers[ssh].serial = 2
        await r.run(ssh)
        #expect(w.helpers[ssh].knownAs.count == 2 && w.helpers[ssh].knownAs[1] == w.helpers[ssh].knownAs[0])
        func args(_ name: String?) -> JSONObject {
            PushRegistration.arguments(gateway: "https://push.example", secret: "s", environment: "sandbox", deviceName: "n", deviceID: "abcd1234", knownAs: name)
        }
        #expect(args("x").str("known_as") == "x" && args(nil)["known_as"] == nil && args("x").count == args(nil).count + 1)
    }

    // MARK: The buttons

    /// Hazard 1. Typed into the wrong computer.
    @Test func aButtonAnswersOnTheNamedComputerOrNotAtAll() async {
        let name = PushRoute.name(of: Self.studio)
        #expect(PushAction.target(Self.info(name), servers: Self.servers)?.server == Self.studio)
        #expect(PushAction.target(Self.info(PushRoute.name(of: Self.attic)), servers: Self.servers)?.server == Self.attic)
        let rig = Base.Rig(servers: Self.servers)
        await rig.actions.handle(Base.response(info: Self.info(name)))
        #expect(rig.channel?.calls.contains("write") == true)
        // A computer that was removed, a socket's path, and the name two of them report: nothing is asked of any.
        for other in [PushRoute.name(of: UUID().uuidString), Self.socket, "https://studio.example.ts.net"] {
            #expect(PushAction.target(Self.info(other), servers: Self.servers) == nil, "\(other)")
            let rig = Base.Rig(servers: Self.servers)
            await rig.actions.handle(Base.response(info: Self.info(other)))
            #expect(rig.channel?.calls.isEmpty == true && rig.seen.removed.isEmpty && rig.seen.replaced.count == 1, "\(other)")
            // One computer alone is no reason to take it.
            #expect(PushAction.target(Self.info(other), servers: [PushAction.Server(id: Self.studio, url: "ssh://alex@studio.local", hostName: nil)]) == nil, "\(other)")
        }
    }

    /// The same for Deny and Allow Once, also for a request that only its notification can answer (`opens`).
    @Test func aRequestIsAnsweredOnTheNamedComputerOrNotAtAll() async throws {
        for opens in [nil, "pane"] {
            var info = ChoiceNotificationTests.info
            (info["server"], info["opens"]) = (PushRoute.name(of: Self.studio), opens)
            let w = ChoiceNotificationTests.World(servers: Self.servers)
            await w.rig.handle(ChoiceNotificationTests.response(info: info))
            #expect(w.asked == ["allow \(AgentChoiceTests.id) \(Self.studio) session:1 block:1a"] && w.left == 1)
            let route = try #require(PushRoute(userInfo: info))
            #expect(route.ask == (opens == nil ? AgentChoiceTests.id : nil))
            for other in [PushRoute.name(of: UUID().uuidString), Self.socket] {
                info["server"] = other
                let w = ChoiceNotificationTests.World(servers: Self.servers)
                await w.rig.handle(ChoiceNotificationTests.response(info: info))
                #expect(w.asked.isEmpty && w.left == 0 && w.rig.seen.replaced.map(\.body) == [NotificationCopy.choiceUnreached], "\(other)")
            }
        }
    }

    /// With the app closed the answer goes over a connection of its own: over SSH too, and not held up by the
    /// tunnel, which has nothing to do with it.
    @Test func theShortConnectionForAnAnswerGoesOverSSH() throws {
        let app = try app([ServerConfig(name: "Studio", url: "ssh://alex@127.0.0.1"), ServerConfig(name: "Den", url: "https://den.example.ts.net")])
        #expect(app.shortHelper(app.servers[0])?.control.sharesTailnet == false)
        #expect(app.shortHelper(app.servers[1])?.control.sharesTailnet == true)
    }

    // MARK: The clearing up

    @Test func aQuestionIsClearedByTheNamedComputersAgentsAlone() {
        func note(_ id: String, _ server: String, block: String = "block:a") -> NotificationTidy.Delivered {
            .init(identifier: id, category: PushAction.category, threadID: server, server: server, blockID: block)
        }
        func server(_ id: String, _ waiting: Set<String>?) -> NotificationTidy.Server {
            .init(id: id, url: "ssh://alex@studio.local", hostName: nil, waiting: waiting)
        }
        let notes = [note("studio", PushRoute.name(of: Self.studio)), note("attic", PushRoute.name(of: Self.attic)), note("path", Self.socket)]
        // The other one's agents say nothing of it, whichever of them is known.
        #expect(NotificationTidy.stale(notes, servers: [server(Self.studio, ["block:a"]), server(Self.attic, [])]) == ["attic"])
        #expect(NotificationTidy.stale(notes, servers: [server(Self.studio, nil), server(Self.attic, ["block:a"])]).isEmpty)
        #expect(NotificationTidy.stale(notes, servers: [server(Self.studio, []), server(Self.attic, nil)]) == ["studio"])
        // Removed, and maybe added again: gone at once, though the one that is left has yet to connect.
        #expect(NotificationTidy.stale(notes, servers: [server(Self.studio, nil)]) == ["attic"])
        #expect(NotificationTidy.stale(notes, servers: [server(UUID().uuidString, nil)]) == ["studio", "attic"])
        // Not one that names no pane.
        #expect(NotificationTidy.stale([note("none", PushRoute.name(of: UUID().uuidString), block: "")], servers: [server(Self.studio, [])]).isEmpty)
        // Words go with the computer they came from.
        #expect(NotificationTidy.wordy(notes, from: server(Self.attic, nil)) == ["attic"])
    }

    /// The draft goes with its computer, so the notification has the only copy of the person's words.
    @Test func aKeptReplyOutlastsItsComputer() {
        let id = PushAction.replyIdentifier(UUID())
        for from in [PushRoute.name(of: Self.studio), "https://gone.example.ts.net"] {
            let note = NotificationTidy.Delivered(identifier: id, category: PushAction.replyKept, threadID: from, server: from, blockID: "block:a")
            for waiting in [[], nil] as [Set<String>?] {
                let attic = NotificationTidy.Server(id: Self.attic, url: "ssh://sam@attic.local", hostName: nil, waiting: waiting, drafts: [], panes: ["block:a"])
                #expect(NotificationTidy.stale([note], servers: [attic]).isEmpty, "\(from)")
                #expect(NotificationTidy.stale([note], servers: []).isEmpty, "\(from)")
            }
        }
    }

    // MARK: The tap

    private func app(_ servers: [ServerConfig]) throws -> AppModel {
        let suite = "ssh-push-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let prefs = Prefs(defaults: defaults)
        prefs.servers = servers
        let app = AppModel(prefs: prefs, connect: true)
        app.startServer = { _ in }
        return app
    }

    private func holds(_ session: String, _ s: ServerConnection) {
        s.views[session] = CloseNextTests.view(session, ["w1", "w2"], blocks: ["w1": ["b1"], "w2": ["b2"]])
    }

    @Test func aTapOpensTheNamedComputerWhateverItsPlaceAndName() async throws {
        let app = try app(["Attic", "Studio", "Den"].map { ServerConfig(name: $0, url: "ssh://alex@\($0.lowercased()).local") })
        let studio = app.servers[1].id
        // Every one has such a session and pane, and only the id tells.
        for s in app.servers { holds("work", s) }
        let route = PushRoute(server: PushRoute.name(of: studio.uuidString), sessionID: "work", windowID: "w1", blockID: "b2")
        func opened() async -> Selection? {
            app.front.openRequest = nil
            return await app.open(route, timeout: 0) ? app.front.openRequest?.selection : nil
        }
        // The tab that holds the pane now, not the one it was in.
        #expect(await opened() == Selection(serverID: studio, sessionID: "work", windowID: "w2"))
        app.orderComputers([app.servers[2].id, app.servers[0].id, studio])
        #expect(await opened()?.serverID == studio)
        // Another takes its name, and it gets another one: a renamed computer connects anew, under its id.
        for (i, name) in [(0, "Studio"), (2, "Cellar")] { app.prefs.servers[i].name = name }
        app.rebuildServers()
        for s in app.servers { holds("work", s) }
        #expect(app.servers.map(\.config.name) == ["Studio", "Attic", "Cellar"])
        #expect(await opened()?.serverID == studio && app.source(of: route)?.config.name == "Cellar")
        #expect(app.source(of: route)?.id == studio)
        // Without it nothing opens, though the others have the session.
        app.prefs.servers.removeAll { $0.id == studio }
        app.rebuildServers()
        #expect(await opened() == nil)
    }

    @Test func aTapStartsItsComputerFirst() async throws {
        let app = try app(["Attic", "Studio", "Den"].map { ServerConfig(name: $0, url: "ssh://alex@\($0.lowercased()).local") })
        var started: [String] = []
        app.startServer = { started.append($0.config.name) }
        app.staggerSleep = { _ in try? await Task.sleep(for: .seconds(600)) }
        app.launchPathExpensive = { true }
        app.prefs.lastSelection = Selection(serverID: app.servers[0].id, sessionID: "s", windowID: "w")
        app.sceneVisible()
        #expect(started == ["Attic"])
        let route = PushRoute(server: PushRoute.name(of: app.servers[2].id.uuidString), sessionID: "work", blockID: "b1")
        #expect(await app.open(route, timeout: 0) == false)
        #expect(started == ["Attic", "Den"], "it waits its turn no longer")
        for s in app.servers { s.stop() }
    }

    /// A Beacon before 0.13.0: the one computer over SSH that has the session, and with none or two nothing.
    @Test func aTapWithASocketsPathOpensTheOneComputerThatHasTheSession() async throws {
        let app = try app([ServerConfig(name: "Den", url: "https://den.example.ts.net"), ServerConfig(name: "Attic", url: "ssh://alex@attic.local"),
                           ServerConfig(name: "Studio", url: "ssh://alex@studio.local")])
        let (den, attic, studio) = (app.servers[0], app.servers[1], app.servers[2])
        let route = PushRoute(server: Self.socket, sessionID: "work", blockID: "b1")
        // A computer on Tailscale would have been called by its address.
        holds("work", den)
        holds("play", attic)
        #expect(app.source(of: route) == nil)
        #expect(await app.open(route, timeout: 0) == false && app.front.openRequest == nil)
        holds("work", studio)
        #expect(app.source(of: route) === studio)
        #expect(await app.open(route, timeout: 0) && app.front.openRequest?.selection.serverID == studio.id)
        holds("work", attic)
        #expect(app.source(of: route) == nil)
        // Not for an address or a name that fits no computer.
        attic.views = [:]
        for other in ["https://gone.example.ts.net", PushRoute.name(of: UUID().uuidString)] {
            #expect(app.source(of: PushRoute(server: other, sessionID: "work")) == nil, "\(other)")
        }
    }
}
