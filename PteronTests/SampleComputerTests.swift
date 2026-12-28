import Foundation
import GlanceModel
@_spi(Sample) import RexKit
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// The sample computer in the app (docs/architecture.md, The sample computer): never saved as a
/// computer, never fed to push or Beacon, shown to the widgets and the watch like any computer,
/// gone with everything that named it on Remove, and reached by its code without a check.
@MainActor
@Suite(.serialized) struct SampleComputerTests {
    private func prefs() throws -> (Prefs, UserDefaults) {
        let suite = "sample-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (Prefs(defaults: defaults), defaults)
    }

    /// A model as the app builds it, with nothing started until `start` asks.
    private func model(_ prefs: Prefs, start: Bool = false) -> AppModel {
        let m = AppModel(prefs: prefs, connect: true)
        if !start { m.startServer = { _ in } }
        return m
    }

    /// Waits, a few seconds at most, for the sample computer to be online with its sessions read.
    private func synced(_ m: AppModel) async throws -> ServerConnection {
        for _ in 0..<200 {
            if let s = m.server(SampleComputer.id), s.phase == .online, s.synced, !s.sessions.isEmpty { return s }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("the sample computer never synced")
        throw CancellationError()
    }

    /// The sample runs no programs, so nothing offers to start one there.
    @Test func newTaskIsNotOffered() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        m.sceneVisible()
        let s = try await synced(m)
        _ = await Poll.until { s.capabilities.catalog }
        #expect(s.capabilities.hasOption("cwd", flavor: PaneFolder.shellFlavor, host: s.capabilities.hostID))
        #expect(!m.startsTasks)
        #expect(prefs.taskAgents.isEmpty)
    }

    // MARK: Hazard 1: never saved as a computer

    @Test func exploringAddsTheSampleWithoutSavingAComputer() throws {
        let (prefs, defaults) = try prefs()
        let m = model(prefs)
        #expect(m.front.guide == .welcome)
        m.exploreSample()
        #expect(prefs.servers.isEmpty)
        #expect(prefs.sampleComputer)
        #expect(m.servers.map(\.config) == [SampleComputer.config])
        #expect(m.hasSample)

        // Relaunch: the flag brings it back, still not saved, and the first run is not over.
        let again = Prefs(defaults: defaults)
        #expect(again.servers.isEmpty)
        #expect(again.sampleComputer)
        let m2 = model(again)
        #expect(m2.servers.map(\.id) == [SampleComputer.id])
        #expect(m2.front.guide == nil, "a launch with the sample opens on it")
        #expect(!again.onboardingDone)
    }

    @Test func theSampleComesAfterTheSavedComputers() throws {
        let (prefs, _) = try prefs()
        prefs.servers = [ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net")]
        prefs.sampleComputer = true
        let m = model(prefs)
        #expect(m.servers.map(\.config.name) == ["desk", SampleComputer.name])
        // Adding a real computer leaves the sample alone.
        #expect(m.addServer(ServerConfig(name: "laptop", url: "https://laptop-rex.tail1234.ts.net")))
        #expect(m.servers.map(\.config.name) == ["desk", "laptop", SampleComputer.name])
        #expect(prefs.servers.count == 2)
    }

    // MARK: Hazard 2: no network

    /// The sample's connection connects and syncs over its own sockets: its address
    /// (`.invalid`) never resolves, so any use of the network would fail.
    @Test func theSampleConnectsAndSyncsWithNoNetwork() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        m.sceneVisible()
        let s = try await synced(m)
        #expect(s.config.url == SampleRex.address)
        #expect(s.sessions.map(\.label) == SampleComputer.sessions)
        #expect(s.views[s.sessions[0].id]?.windows.map(\.label) == ["filters", "dev", "tests"])
        m.removeSample()
    }

    /// A new tab and a split on the sample open in the folder of the pane they start from, as on
    /// any computer. The shell moves out of its session's folder first: a new shell given no
    /// folder starts there.
    @Test func newShellsOnTheSampleOpenInThePanesFolder() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        defer { m.removeSample() }
        m.sceneVisible()
        let s = try await synced(m)
        for _ in 0..<200 where s.capabilities.catalog == nil { try await Task.sleep(for: .milliseconds(25)) }
        let sid = s.sessions[0].id
        let shell = try #require(s.views[sid]?.windows.first { $0.label == "dev" }?.orderedBlockIDs.last)
        #expect(await s.folder(of: shell, in: sid) == "/Users/sample/code/web-app")
        _ = try await s.control.blockCall("com.superlogical.terminal.write", session: sid, block: shell,
                                          args: ["data": "cd ~/notes\r"])
        #expect(await s.folder(of: shell, in: sid) == "/Users/sample/notes")

        let tab = try #require(await s.newWindow(sid, from: shell))
        let inTab = try #require(await Poll.until { s.views[sid]?.window(tab)?.orderedBlockIDs.first })
        #expect(await s.folder(of: inTab, in: sid) == "/Users/sample/notes")

        let split = try #require(await s.split(sid, anchor: shell, vertical: true))
        _ = try #require(await Poll.until { s.blockInfo(session: sid, block: split) })
        #expect(await s.folder(of: split, in: sid) == "/Users/sample/notes")
    }

    /// The sample names no system the app knows: the sidebar draws the plain computer glyph,
    /// not a Mac's, and nothing made for a system (Beacon) is offered.
    @Test func theSampleIsAComputerOfNoKnownSystem() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        m.sceneVisible()
        let s = try await synced(m)
        for _ in 0..<200 where s.platform == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(s.platform == "unknown")
        #expect(MachineGlyph.symbol(platform: s.platform) == "desktopcomputer")
        #expect(!HelperOffer.installable(platform: s.platform))
        m.removeSample()
    }

    /// The dev tab's two panes show side by side where Rex's layout keeps both legible, as for
    /// any computer (`SplitGeometry.legible`): an 11-inch iPad upright beside the sidebar and
    /// the Duo's open screen. A phone's narrow screen shows one at a time.
    @Test func theDevTabSplitsWhereBothPanesStayLegible() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        m.sceneVisible()
        let s = try await synced(m)
        let dev = try #require(s.views[s.sessions[0].id]?.windows.first { $0.label == "dev" })
        let rects = try #require(dev.layout).leaves.map(\.rect)
        #expect(rects.count == 2)
        let font = Prefs.defaultFontSize
        let iPad = CGSize(width: 834 - SidebarWidth.standard, height: 1100)
        // The open Duo's window (`DuoSimulation.postures`, unfolded) less its trailing inset.
        let duoOpen = CGSize(width: 951 - 84 - SidebarWidth.standard, height: 640)
        let folded = CGSize(width: 420, height: 800)
        #expect(SplitGeometry.legible(rects, canvas: iPad, fontSize: font))
        #expect(SplitGeometry.legible(rects, canvas: duoOpen, fontSize: font))
        #expect(!SplitGeometry.legible(rects, canvas: folded, fontSize: font))
        m.removeSample()
    }

    /// Closing a tab or a pane of the sample offers Undo, and its button brings it back.
    @Test func aCloseInTheSampleCanBeUndoneFromItsNotice() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        m.sceneVisible()
        let s = try await synced(m)
        defer { Notice.shared.dismiss(); m.removeSample() }
        let sid = s.sessions[0].id
        let dev = try #require(s.views[sid]?.windows.first { $0.label == "dev" })
        let pane = try #require(dev.allBlocks.first?.id)
        func holds() -> Bool { s.views[sid]?.windows.contains { $0.allBlocks.contains { $0.id == pane } } ?? false }
        func wait(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
            return condition()
        }
        #expect(try await wait { s.currentMeta(pane)?.foregroundPID != nil })
        for tab in [true, false] {
            if tab { await s.closeWindow(sid, dev.id) } else { await s.closeBlock(sid, pane) }
            // The view without it comes after every event of the close.
            #expect(try await wait { !holds() })
            #expect(Notice.shared.message == (tab ? "Tab closed." : "Pane closed."))
            #expect(Notice.shared.actionTitle == "Undo")
            Notice.shared.runAction()
            #expect(try await wait { holds() })
        }
    }

    /// Agents mode names an agent by the app it reports, then the pane's title: the sample's
    /// read as a name and a task, never "agent" twice.
    @Test func theSamplesAgentsReadAsANameAndATask() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        m.sceneVisible()
        let s = try await synced(m)
        var rows: [(app: String?, title: String?)] = []
        for _ in 0..<200 {
            let blocks = s.views.values.flatMap { $0.windows.flatMap(\.allBlocks) }
            rows = blocks.compactMap { b in s.meta[b.id].flatMap { meta in meta.topStatus.map { ($0.app, meta.title) } } }
            if rows.count == 3, rows.allSatisfy({ $0.title != nil }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.app == "Agent" })
        #expect(Set(rows.compactMap(\.title)) == ["Due-date filter", "Token expiry", "Flaky date tests"])
        m.removeSample()
    }

    /// The pairing card's sessions are the sample's own.
    @Test func theCardNamesTheSamplesSessions() {
        var labels: [String] = []
        for t in SampleRex().sessions where !labels.contains(t.sessionLabel) { labels.append(t.sessionLabel) }
        #expect(labels == SampleComputer.sessions)
        let copy = IdentityCopy.of(SampleComputer.identity, sample: true)
        #expect(copy.place == SampleComputer.place)
        #expect(copy.helper == nil, "no Beacon line for the sample")
        #expect(copy.addTitle == "Add & Open")
        #expect(IdentityCopy.of(nil, sample: false).place == nil)
    }

    /// The sample's host list offers no computer to add.
    @Test func theSamplesHostsAreNeverOfferedForAdding() {
        let hosts = [HostEntry(id: "h1", label: "sample", endpoints: []), HostEntry(id: "h2", label: "attic", endpoints: ["ssh://attic"])]
        #expect(KnownHost.unsaved([(SampleComputer.config, hosts)]).isEmpty)
        let desk = ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net")
        #expect(KnownHost.unsaved([(desk, hosts)]).map(\.label) == ["sample", "attic"])
    }

    // MARK: Hazard 3: no push, no Beacon; the widgets and the watch see it

    @Test func pushAndBeaconNeverSeeTheSample() throws {
        let (prefs, _) = try prefs()
        prefs.servers = [ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net")]
        prefs.sampleComputer = true
        let m = model(prefs)
        #expect(m.servers.count == 2)
        #expect(m.push.servers().map(\.config.name) == ["desk"])
        #expect(m.helperSetup.servers().map(\.config.name) == ["desk"])
        // Notification Settings lists the push registrar's computers.
        #expect(m.push.computers.map(\.name) == ["desk"])
        let sample = try #require(m.server(SampleComputer.id))
        #expect(sample.push == nil)
        #expect(sample.isSample)
        #expect(m.server(m.servers[0].id)?.isSample == false)
    }

    @Test func theWidgetsSeeTheSampleUntilItIsRemoved() throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs)
        #expect(m.glance.source().map(\.name) == [SampleComputer.name])
        #expect(m.glance.source().map(\.id) == [SampleComputer.id.uuidString])
        m.removeSample()
        #expect(m.glance.source().isEmpty)
        #expect(m.servers.isEmpty)
        #expect(!prefs.sampleComputer)
    }

    // MARK: Hazard 13: the watch acts on the sample, and on a removed one does nothing

    @Test func theWatchAnswersTheSamplesWaitingAgent() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        m.sceneVisible()
        _ = try await synced(m)
        // The agent that needs permission, as the snapshot lists it.
        var wait: GlanceInput.Wait?
        for _ in 0..<200 {
            wait = m.glance.source().first?.waiting.first { $0.why == "permission" }
            if wait != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let w = try #require(wait)
        #expect(w.kind == nil, "no product's agent is named")
        let target = WatchAction.Target(server: SampleComputer.id.uuidString, session: w.session, block: w.block,
                                        record: w.record, fp: w.fp ?? "")
        let action = WatchAction(id: UUID().uuidString, kind: .enter, target: target)
        let actions = GlanceActions()
        actions.enabled = { true }
        actions.channel = { [weak m] in m?.actionChannel(to: $0) }
        #expect(await actions.handle(action) == .sent)

        m.removeSample()
        #expect(m.actionChannel(to: action.target) == nil, "a removed sample is no computer of the app's")
        let late = WatchAction(id: UUID().uuidString, kind: .enter, target: target)
        #expect(await actions.handle(late) != .sent)
        #expect(m.sampleRex == nil)
    }

    // MARK: Hazard 5: no stale selection

    @Test func removeClearsTheSamplesTabsAndNeverRemembersThem() throws {
        let (prefs, _) = try prefs()
        let desk = ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net")
        prefs.servers = [desk]
        prefs.sampleComputer = true
        let m = model(prefs)
        let real = Selection(serverID: desk.id, sessionID: "session:1", windowID: "window:1")
        m.front.selection = real
        #expect(prefs.lastSelection == real)
        let sample = Selection(serverID: SampleComputer.id, sessionID: "session:1", windowID: "window:2")
        m.front.selection = sample
        #expect(prefs.lastSelection == real, "the sample's tab is never remembered")
        #expect(prefs.recentTabs == [real])
        #expect(m.recentTabs.contains(sample))

        m.removeSample()
        #expect(m.front.selection == nil)
        #expect(!m.recentTabs.contains { $0.serverID == SampleComputer.id })
        #expect(prefs.lastSelection == real)
        #expect(m.servers.map(\.config) == [desk])
    }

    // MARK: Hazard 6: the first run

    @Test func exploringClosesTheGuideButNotTheFirstRun() throws {
        let (prefs, _) = try prefs()
        let m = model(prefs)
        #expect(m.front.guide == .welcome)
        m.exploreSample()
        #expect(m.front.guide == nil)
        #expect(!prefs.onboardingDone)
        m.removeSample()
        // The empty state again, with Pair via QR Code and Setup Guide.
        #expect(m.servers.isEmpty)
        #expect(EmptyStateCopy.decide([], tabs: false) == .noComputer)
        #expect(!prefs.onboardingDone)
    }

    @Test func theGuidesLinkExploresAndDropsAWaitingScan() {
        final class Record { var explored = 0, paired = 0 }
        let r = Record()
        let flow = OnboardingModel(start: .welcome, effects: .init(pair: { r.paired += 1 }, explore: { r.explored += 1 }))
        flow.havePairingCode()
        #expect(flow.scanWhenConnected)
        flow.exploreSample()
        #expect(r.explored == 1)
        #expect(!flow.scanWhenConnected)
        flow.checklistChanged(onTailnet: true, covered: false)
        #expect(r.paired == 0, "the scanner doesn't open over the sample later")
    }

    // MARK: Hazard 14: the sample's code

    @Test func theCodeIsTheSamplesOnly() throws {
        #expect(SampleComputer.isCode("rexduo://sample"))
        #expect(SampleComputer.isCode("  REXDUO://Sample\n"))
        #expect(!SampleComputer.isCode("rexduo://sample/x"))
        #expect(!SampleComputer.isCode("https://sample.invalid"))
        #expect(PairingCode.address(from: SampleComputer.code) == nil, "no real computer's address")
        #expect(ServerConfig.url(from: SampleComputer.code) == nil)
        // Real codes and addresses read as before.
        #expect(PairingCode.address(from: "https://devbox-rex.tail1234.ts.net")?.absoluteString == "https://devbox-rex.tail1234.ts.net")
        #expect(PairingCode.address(from: "rexduo://pair") == nil)
    }

    @MainActor
    private final class Rig {
        var probed: [URL] = []
        var added: [ServerConfig] = []
        var existing: [ServerConfig] = []
        var samples = 0
        var hasSample = false
        private(set) var model: PairingModel!

        init() {
            model = PairingModel(
                servers: { [] },
                probe: { url in
                    self.probed.append(url)
                    return .reachable(nil)
                },
                onExisting: { self.existing.append($0) },
                onAdd: { self.added.append($0) },
                // Off the tailnet: the sample needs none.
                onTailnet: { false },
                sampleAdded: { self.hasSample },
                onSample: { self.samples += 1 })
        }
    }

    @Test func scanningTheCodeShowsTheSampleWithNoCheck() throws {
        let rig = Rig()
        #expect(rig.model.scanned("rexduo://sample"))
        let url = try #require(URL(string: SampleRex.address))
        #expect(rig.model.step == .found(url, SampleComputer.identity))
        #expect(rig.model.sample)
        #expect(rig.model.name == SampleComputer.name)
        #expect(rig.probed.isEmpty)
        rig.model.add()
        #expect(rig.samples == 1)
        #expect(rig.added.isEmpty, "nothing is saved")
        #expect(rig.model.isFinished)
    }

    @Test func typingTheCodeShowsTheSampleToo() {
        let rig = Rig()
        rig.model.startSample()
        #expect(rig.model.sample)
        #expect(rig.probed.isEmpty)
        rig.model.add()
        #expect(rig.samples == 1)
        #expect(rig.added.isEmpty)
    }

    @Test func theCodeOfASampleAlreadyThereShowsIt() {
        let rig = Rig()
        rig.hasSample = true
        #expect(rig.model.scanned("rexduo://sample"))
        #expect(rig.model.step == .done)
        #expect(rig.existing == [SampleComputer.config])
        #expect(rig.samples == 0)
    }

    @Test func backToTheCameraForgetsTheSample() async throws {
        let rig = Rig()
        #expect(rig.model.scanned("rexduo://sample"))
        rig.model.rescan()
        #expect(!rig.model.sample)
        #expect(rig.model.scanned("https://devbox-rex.tail1234.ts.net"))
        for _ in 0..<50 where rig.probed.isEmpty { await Task.yield() }
        #expect(rig.probed.count == 1)
    }

    // MARK: Watch-out: localhost links

    /// What the sample's agents had done at the start is no news; one that finishes while its pane
    /// isn't on screen gets the dot, in the sidebar and on the board as the app draws them. The
    /// pictures go to the test host's temporary folder, as `new-results-….png`.
    @Test func anAgentThatFinishesUnseenGetsTheDot() async throws {
        let (prefs, _) = try prefs()
        prefs.sampleComputer = true
        let m = model(prefs, start: true)
        defer { m.removeSample() }
        m.sceneVisible()
        let s = try await synced(m)
        func new() -> [AgentKey] { s.agentKeys.filter { m.results.isNew($0, on: s) } }
        try #require(await Poll.until { s.agentStatesKnown && m.results.computers[s.id] != nil ? true : nil } != nil)
        #expect(s.agentKeys.contains { $0.state == "done" && $0.result != nil })
        #expect(new().isEmpty)

        let asks = try #require(s.agentKeys.first { $0.why == "permission" })
        _ = try await s.control.blockCall("com.superlogical.terminal.write", session: asks.sessionID, block: asks.blockID,
                                          args: ["data": "1"])
        try #require(await Poll.until { new().map(\.blockID) == [asks.blockID] ? true : nil } != nil)
        #expect(s.agentKeys.filter { $0.state == "done" }.count == 2, "the other one was done before")

        #expect(BoardSource.machines([s], since: [:], results: m.results)[0].agents.filter(\.isNew).map(\.blockID) == [asks.blockID])

        for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            m.prefs.systemScheme = scheme
            let theme = m.prefs.theme(for: scheme)
            let sidebar = SidebarView(mode: .constant(.agents), onSelect: { _ in }).environment(m).environment(m.front).environment(m.prefs)
                .background(theme.chrome.sidebar)
            let board = AgentBoardView(machines: BoardSource.machines([s], since: [:], results: m.results), theme: theme,
                                       onOpen: { _ in }, onMore: {})
            for (view, window) in [("sidebar", Hosted.window(sidebar)), ("board", Hosted.window(board, size: CGSize(width: 874, height: 402)))] {
                defer { window.isHidden = true }
                window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
                try await Task.sleep(for: .seconds(1))
                let picture = UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                try picture.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("new-results-\(view)-\(name).png"))
            }
        }
    }

    /// A tapped `localhost` link in a sample pane dials nothing and leaves the app for nothing:
    /// a notice says the sample has no pages.
    @Test func aSamplePanesLocalhostLinkOnlySaysSo() throws {
        let (prefs, _) = try prefs()
        let rex = SampleRex()
        let control = RexControl(sample: rex, client: ServerConnection.client(deviceID: "a1b2c3d4"))
        let s = ServerConnection(config: SampleComputer.config, prefs: prefs, notifier: AgentNotifier(),
                                 deviceID: "a1b2c3d4", control: control)
        let tab = try #require(rex.find(session: "web-app", tab: "dev"))
        let ports = PanePorts(server: s, sessionID: tab.sessionID, blockID: tab.blockIDs[0])
        var told: [String] = []
        var elsewhere: [URL] = []
        ports.notify = { told.append($0) }
        ports.openElsewhere = { url, done in
            elsewhere.append(url)
            done(true)
        }
        for link in ["http://localhost:5173/", "http://127.0.0.1:3000", "http://10.0.0.4:5173"] {
            let url = try #require(URL(string: link))
            #expect(ports.route(url, asked: false) == .sample)
            ports.open(url, asked: false)
        }
        #expect(told == Array(repeating: SampleComputer.noPages, count: 3))
        #expect(elsewhere.isEmpty)
        // Any other link opens as before.
        let web = try #require(URL(string: "https://example.com"))
        #expect(ports.route(web, asked: false) == .elsewhere)
        rex.stopAll()
    }
}
