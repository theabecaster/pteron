import Foundation
import GlanceModel
import RexKit
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// The first dial of a launch leaves in the scene's own turn, ahead of the window's first layout, and under the same
/// rules as before for which computer may be dialled, and when.
@MainActor
@Suite struct FirstDialTests {
    /// A control socket that keeps what it is asked and answers nothing.
    private final class Socket: ControlSocket, @unchecked Sendable {
        // `@unchecked`: the test and `RexControl` touch it on the main actor only.
        var maximumMessageSize = 0
        var state: URLSessionTask.State = .suspended
        let response: URLResponse? = nil
        let closeCode: URLSessionWebSocketTask.CloseCode = .invalid
        let closeReason: Data? = nil
        private(set) var asked: [String] = []
        private var sent: [@Sendable ((any Error)?) -> Void] = []
        private var receiver: (@Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void)?

        /// The computer has answered the upgrade, so the hello is out.
        func takesHello() { sent.last?(nil) }
        func welcomes() {
            let waits = receiver
            receiver = nil
            waits?(.success(.string(#"{"type":"welcome","protocol":"rex.control.v1","client":{"id":"client:test"}}"#)))
        }

        func resume() { asked.append("resume") }
        func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
            sent.append(completionHandler)
            guard case .string(let text) = message else { return }
            asked.append(JSONCodec.decode(Data(text.utf8))?.str("type") ?? "?")
        }
        func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void) { receiver = completionHandler }
        func sendPing(pongReceiveHandler: @escaping @Sendable ((any Error)?) -> Void) {}
        func cancel() { asked.append("cancel") }
        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { asked.append("close") }
    }

    /// A data socket that only opens.
    private final class DataSocket: StreamSocket {
        private(set) var closed = false
        private var receiver: CheckedContinuation<Data?, any Error>?

        func send(_ data: Data) async throws { Issue.record("no pane is up") }
        func receive() async throws -> Data? { try await withCheckedThrowingContinuation { receiver = $0 } }
        func close() {
            closed = true
            receiver?.resume(throwing: CancellationError())
            receiver = nil
        }
        func ping() async throws {}
        func abort() { close() }
        let closeCode = 0
    }

    private final class Transport: RexTransport {
        let supportsSpareDataSocket = true
        private(set) var data: [DataSocket] = []
        private(set) var sockets: [Socket] = []
        /// What was asked of each socket, in order.
        var asked: [[String]] { sockets.map(\.asked) }

        func controlSocket() -> any ControlSocket {
            sockets.append(Socket())
            return sockets[sockets.count - 1]
        }
        func dataSocket(_ subprotocol: String) -> any StreamSocket {
            data.append(DataSocket())
            return data[data.count - 1]
        }
        func tunnelSession(handshakeDeadline: @escaping @MainActor @Sendable () -> Double,
                           gate: @escaping @MainActor @Sendable () -> Bool) -> TunnelSession? { nil }
        func finish(closing: (any ControlSocket)?) {}
    }

    /// Two computers, the last tab on the first, whose sockets are the test's.
    private func model(cellular: Bool = false, lock: AppLock? = nil) throws -> (AppModel, [Transport]) {
        let suite = "FirstDialTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let m = AppModel(prefs: Prefs(defaults: defaults), connect: false, lock: lock)
        m.launchPathExpensive = { cellular }
        m.staggerSleep = { _ in try? await Task.sleep(for: .seconds(3600)) }
        let transports = [Transport(), Transport()]
        for (i, t) in transports.enumerated() {
            let control = RexControl(address: "https://c\(i).tail1234.ts.net", client: ClientInfo(name: "t", version: "0", label: "t"), transport: t)
            m.servers.append(ServerConnection(config: ServerConfig(name: "c\(i)", url: "https://c\(i).tail1234.ts.net"),
                                              prefs: m.prefs, notifier: m.notifier, deviceID: "a1b2c3d4", control: control))
        }
        m.prefs.lastSelection = Selection(serverID: m.servers[0].id, sessionID: "s", windowID: "w")
        return (m, transports)
    }

    private let dialled = [["resume", "hello"]]

    /// Nothing here waits: the socket is open and the hello sent before the main actor does anything else.
    @Test func theSceneSendsTheHelloInItsOwnTurn() throws {
        let (m, transports) = try model()
        m.sceneVisible()
        #expect(transports.map(\.asked) == [dialled, dialled])
        #expect(m.servers.map(\.phase) == [.connecting, .connecting])
        // Its later phases dial nothing more.
        m.sceneVisible()
        for s in m.servers { s.start() }
        #expect(transports.map(\.asked) == [dialled, dialled])
        for s in m.servers { s.stop() }
    }

    @Test func onCellularTheOthersKeepTheirTurn() throws {
        let (m, transports) = try model(cellular: true)
        m.sceneVisible()
        #expect(transports.map(\.asked) == [dialled, []])
        #expect(m.waitingToStart == [m.servers[1].id])
        for s in m.servers { s.stop() }
    }

    /// The first computer can't be reached at all, which it says inside the turn that starts it.
    @Test func aFirstDialThatFailsAtOnceLetsTheOthersStart() async throws {
        let (m, transports) = try model(cellular: true)
        m.staggerSleep = { _ in }
        let first = m.servers[0]
        first.linkChanged = { [weak m, weak first] in
            if let m, let first { m.leadReported(first.id, synced: first.synced, failed: first.control.failedNow, dormant: first.control.dormant) }
        }
        first.control.dropForTesting(unreachable: true)
        m.sceneVisible()
        #expect(first.control.failedNow)
        #expect(transports[1].asked == [], "not in the same turn")
        #expect(await eventually { transports[1].asked == dialled })
        for s in m.servers { s.stop() }
    }

    /// A launch in the background has no scene, whichever phases the system reports there.
    @Test func aLaunchInTheBackgroundDialsNothing() throws {
        let (m, transports) = try model()
        for step in ScenePhases.steps(for: .background, initial: true) where step == .sceneVisible { m.sceneVisible() }
        if ScenePhases.appearedCounts(inBackground: true) { m.sceneVisible() }
        #expect(transports.map(\.asked) == [[], []])
        // Then the person opens it.
        for step in ScenePhases.steps(for: .inactive, from: .background) where step == .sceneVisible { m.sceneVisible() }
        #expect(transports.map(\.asked) == [dialled, dialled])
        for s in m.servers { s.stop() }
    }

    /// Behind Require Face ID the connection is made all the same, as before, and the cover stays.
    @Test func aLockedLaunchDialsBehindItsCover() throws {
        let lock = AppLock(on: true, parts: AppLockTests.World().parts)
        let (m, transports) = try model(lock: lock)
        m.sceneVisible()
        #expect(lock.hides)
        #expect(transports.map(\.asked) == [dialled, dialled])
        for s in m.servers { s.stop() }
    }

    // MARK: The data socket of the launch's tab (docs/terminal.md, The early socket)

    /// A launch whose computers have both taken the hello, or are about to (`hello`).
    private func launched(hello: Bool = true) async throws -> (AppModel, [Transport]) {
        let (m, transports) = try model()
        m.sceneVisible()
        if hello { try await takeHello(transports) }
        return (m, transports)
    }

    private func takeHello(_ transports: [Transport]) async throws {
        for t in transports { t.sockets[0].takesHello() }
        for _ in 0..<5 { await mainTurn() }
    }

    @Test func onlyTheComputerOfTheTabViewedLastGetsADataSocketBesideItsWelcome() async throws {
        let (m, transports) = try await launched(hello: false)
        #expect(transports.map(\.data.count) == [0, 0], "nothing before the computer has answered")
        try await takeHello(transports)
        #expect(transports.map(\.data.count) == [1, 0])
        #expect(!transports[0].data[0].closed)
        // The launch's own tab, as its computer's sync shows it, changes nothing.
        m.front.selection = m.prefs.lastSelection
        #expect(!transports[0].data[0].closed)
        for s in m.servers { s.stop() }
        #expect(transports[0].data[0].closed)
    }

    enum Elsewhere: CaseIterable {
        case tab, pane, waiting, pair, sample, push, landing, removal, ownTab, noTab, noTabWithTheOtherAway
    }

    /// Each leads the launch to another computer or to no tab, with the socket there already or still to come.
    @Test(arguments: Elsewhere.allCases, [true, false])
    func aLaunchThatGoesElsewhereNeedsNoDataSocket(_ way: Elsewhere, isThere: Bool) async throws {
        let (m, transports) = try await launched(hello: isThere)
        #expect(transports[0].data.count == (isThere ? 1 : 0))
        let other = m.servers[1], servers = m.servers
        var screen: UIWindow?
        switch way {
        case .tab: m.front.select(other, session: "s", window: "w")
        case .pane: m.openLink(PaneLink(server: other.id.uuidString, session: "s", window: "w", block: "b").url)
        case .waiting: m.openLink(DeepLink.waiting.url)
        case .pair: m.openLink(DeepLink.pair.url)
        case .sample: m.openLink(DeepLink.sample.url)
        case .push: await m.open(PushRoute(server: PushRoute.name(of: other.id.uuidString), sessionID: "s"), timeout: 0)
        case .landing: m.land(on: other.config)
        case .removal: m.rebuildServers()
        case .ownTab:
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            screen = UIWindow(windowScene: scene)
            m.windowList.allowed = { true }
            m.prefs.windowTabs[scene.session.persistentIdentifier] = Selection(serverID: other.id, sessionID: "s", windowID: "w")
            m.windowList.found(try #require(screen), for: m.front)
        case .noTab, .noTabWithTheOtherAway:
            m.servers[0].synced = true
            other.synced = way == .noTab
            m.front.autoSelect()
            #expect(m.front.selection == nil)
        }
        if isThere {
            #expect(transports[0].data[0].closed)
        } else {
            try await takeHello(transports)
        }
        #expect(transports.map(\.data.count) == [isThere ? 1 : 0, 0])
        screen?.windowScene = nil
        // Ends the landing's wait.
        m.front.selection = Selection(serverID: other.id, sessionID: "s", windowID: "w2")
        for s in servers { s.stop() }
    }

    /// The link came before the scene did.
    @Test func aLinkThatWaitsForTheSceneLeadsTheLaunchToo() async throws {
        let (m, transports) = try model()
        m.openLink(PaneLink(server: m.servers[1].id.uuidString, session: "s", window: "w", block: "b").url)
        m.sceneVisible()
        try await takeHello(transports)
        #expect(transports.map(\.data.count) == [0, 0])
        for s in m.servers { s.stop() }
    }

    /// The notification that started the app is tapped before or after its scene shows, and always before the
    /// delegate has the model (`attach`).
    @Test(arguments: [true, false])
    func aTappedNotificationThatStartedTheAppLeadsTheLaunchToo(beforeTheScene: Bool) async throws {
        let (m, transports) = try model()
        AppDelegate.launching(with: m)
        let delegate = AppDelegate()
        if !beforeTheScene { m.sceneVisible() }
        delegate.open(PushRoute(server: PushRoute.name(of: m.servers[1].id.uuidString), sessionID: "s"), scene: nil)
        m.sceneVisible()
        try await takeHello(transports)
        #expect(transports.map(\.data.count) == [0, 0])
        for s in m.servers { s.stop() }
    }

    /// These leave the launch its tab.
    @Test func aLinkToTheSameComputerOrToNoTabKeepsTheDataSocket() async throws {
        let (m, transports) = try await launched()
        let id = m.servers[0].id.uuidString
        m.openLink(PaneLink(server: id, session: "s", window: "w", block: "b").url)
        m.openLink(DeepLink.open.url)
        m.openLink(ActionLink(server: id, name: "a", title: nil).url)
        #expect(!transports[0].data[0].closed)
        for s in m.servers { s.stop() }
    }

    /// The connection of a removed computer stays for its clean-ups, the socket doesn't.
    @Test func aRemovedComputersDataSocketGoesBeforeItsGoodbye() async throws {
        let (m, transports) = try await launched()
        transports[0].sockets[0].welcomes()
        #expect(await eventually { m.servers[0].control.state == .connected })
        #expect(!transports[0].data[0].closed)
        let gone = m.servers[0]
        m.treeBlocks.ledger.mark(server: gone.id, session: "s")
        m.rebuildServers()
        #expect(transports[0].data[0].closed)
        #expect(gone.control.state == .connected, "its clean-up still runs")
        gone.stop()
        m.treeBlocks.ledger.forget(server: gone.id)
    }

    /// Removed in the turn that added it: what was opened is closed again, and nothing comes of it.
    @Test func aComputerStoppedInTheTurnThatStartedItIsLeftAlone() async throws {
        let (m, transports) = try model()
        let s = m.servers[0]
        s.start()
        s.stop()
        await mainTurn()
        #expect(transports[0].asked == [["resume", "hello", "close"]])
        #expect(s.phase == .idle)
        #expect(s.control.state == .idle)
    }
}
