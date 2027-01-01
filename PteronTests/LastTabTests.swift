import RexKit
import XCTest
@testable import Pteron

/// The tab last on screen on disk (`LastTabStore`), and what a launch shows of it (`SavedTabs`).
@MainActor
final class LastTabTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("tab.json") }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 24 * 3600
    private let desk = UUID(), attic = UUID()
    private let deskURL = "https://desk-rex.tail1234.ts.net", atticURL = "ssh://dev@attic.local"

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("LastTabTests-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try? FileManager.default.removeItem(at: folder)
    }

    private func tab(_ server: UUID, _ address: String, date: Date, text: String = "a screen") -> SavedTab {
        SavedTab(selection: Selection(serverID: server, sessionID: "work", windowID: "w1"), address: address, active: "bw1", title: "zsh",
                 canvas: CGSize(width: 390, height: 700), reach: 34, look: .init(font: "", size: 12), date: date,
                 panes: [.init(block: "bw1", rect: CGRect(x: 0, y: 0, width: 0.5, height: 1), text: text, cols: 40, rows: 20)])
    }

    private func titles(_ server: UUID, _ address: String, date: Date) -> SavedTitles {
        SavedTitles(server: server, address: address, date: date, sessions: [.init(id: "work", title: "work", tabs: ["zsh", "logs"])])
    }

    private func computers(_ serial: Int, _ addresses: [UUID: String]? = nil) -> LastTabStore.Computers {
        .init(serial: serial, addresses: addresses ?? [desk: deskURL, attic: atticURL])
    }

    /// What a new launch reads.
    private func onDisk(_ at: Date? = nil) async -> LastTabStore.Record? {
        await LastTabStore(folder: folder).load(computers(1), now: at ?? now)
    }

    // MARK: The file

    func testWhatIsSavedIsThereForTheNextLaunchAndLeftOutOfBackups() async throws {
        let empty = await onDisk()
        XCTAssertEqual(empty, .init())
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "a read makes nothing")
        let saved = tab(desk, deskURL, date: now), names = [titles(desk, deskURL, date: now), titles(attic, atticURL, date: now)]
        await LastTabStore(folder: folder).save(.saved(saved), titles: names, computers(1), now: now)
        let read = await onDisk()
        XCTAssertEqual(read, .init(tab: saved, titles: names))
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testWithNothingNewerTheFileKeepsWhatItHasWithItsDate() async {
        let store = LastTabStore(folder: folder), saved = tab(desk, deskURL, date: now), old = titles(attic, atticURL, date: now)
        await store.save(.saved(saved), titles: [old, titles(desk, deskURL, date: now)], computers(1), now: now)
        let later = titles(desk, deskURL, date: now + day)
        await store.save(.keep, titles: [later], computers(2), now: now + day)
        let read = await onDisk(now + day)
        XCTAssertEqual(read?.tab, saved)
        XCTAssertEqual(read.map { Set($0.titles.map(\.date)) }, [now, now + day])
        XCTAssertEqual(read?.titles.first { $0.server == attic }, old)
    }

    func testARemovedComputerIsGoneAlsoFromASaveUnderWay() async {
        for change in [[attic: atticURL], [desk: "https://other.tail1234.ts.net", attic: atticURL]] {
            let store = LastTabStore(folder: folder)
            let names = [titles(desk, deskURL, date: now), titles(attic, atticURL, date: now)]
            await store.save(.saved(tab(desk, deskURL, date: now)), titles: names, computers(1), now: now)
            await store.keep(computers(3, change), now: now)
            // It was collected before the change and comes after it.
            await store.save(.saved(tab(desk, deskURL, date: now)), titles: names, computers(2), now: now)
            let read = await onDisk()
            XCTAssertNil(read?.tab)
            XCTAssertEqual(read?.titles.map(\.server), [attic])
            // The next save knows the change, whatever it was given.
            await store.save(.saved(tab(desk, deskURL, date: now)), titles: names, computers(4, change), now: now)
            let again = await onDisk()
            XCTAssertNil(again?.tab)
            XCTAssertEqual(again?.titles.map(\.server), [attic])
        }
        await LastTabStore(folder: folder).keep(computers(1, [:]), now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing left, no file")
    }

    func testEachPartGoesAfterItsOwnSevenDays() async {
        let store = LastTabStore(folder: folder)
        await store.save(.saved(tab(attic, atticURL, date: now)), titles: [titles(attic, atticURL, date: now)], computers(1), now: now)
        for n in 1...8 {
            let at = now + day * Double(n)
            await store.save(.keep, titles: [titles(desk, deskURL, date: at)], computers(n + 1), now: at)
            let read = await onDisk(at)
            XCTAssertEqual(read?.tab != nil, n <= 7, "day \(n)")
            XCTAssertEqual(read?.titles.count, n <= 7 ? 2 : 1, "day \(n)")
        }
    }

    func testAFileOfAnotherVersionOrADamagedOneGoes() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for text in [#"{"version": 2, "titles": []}"#, #"{"version": 1}"#, "{", ""] {
            try Data(text.utf8).write(to: file)
            let read = await onDisk()
            XCTAssertEqual(read, .init(), text)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), text)
        }
    }

    /// As on a locked phone.
    func testAFileThatCannotBeReadNowStays() async throws {
        let saved = tab(desk, deskURL, date: now)
        await LastTabStore(folder: folder).save(.saved(saved), titles: [], computers(1), now: now)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let store = LastTabStore(folder: folder)
        let locked = await store.load(computers(1), now: now)
        XCTAssertNil(locked)
        await store.save(.keep, titles: [titles(attic, atticURL, date: now)], computers(2), now: now)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let read = await store.load(computers(3), now: now)
        XCTAssertEqual(read, .init(tab: saved), "not written over, and read the next time")
        // A computer that goes meanwhile takes all of it along.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        await LastTabStore(folder: folder).keep(computers(1, [:]), now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: What a launch shows

    private struct Launch {
        let app: AppModel
        let server: ServerConnection
        let saved: SavedTab
    }

    /// A launch whose computer hasn't answered, with `w1` the tab viewed last.
    private func launch(last: String = "w1") throws -> Launch {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "LastTabTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: deskURL), prefs: prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(s)
        prefs.lastSelection = Selection(serverID: s.id, sessionID: "work", windowID: last)
        return Launch(app: app, server: s, saved: tab(s.id, deskURL, date: Date()))
    }

    private func answer(_ l: Launch, tabs: [String]) {
        l.server.sessions = [SessionEntry(id: "work", label: "work")]
        l.server.views["work"] = CloseNextTests.view("work", tabs)
        l.server.phase = .online
        l.server.synced = true
    }

    func testTheLastTabShowsOnceTheSplashOpensWhicheverComesFirst() throws {
        for fileFirst in [true, false] {
            let l = try launch(), w = l.app.front
            if fileFirst { w.savedTabs.offer(l.saved) } else { w.savedTabs.splashOpens() }
            XCTAssertNil(w.saved)
            if fileFirst { w.savedTabs.splashOpens() } else { w.savedTabs.offer(l.saved) }
            XCTAssertEqual(w.saved?.tab, l.saved)
            // Nothing of it is in what the app knows of the computer, and nothing is picked.
            XCTAssertNil(w.selection)
            XCTAssertTrue(l.server.views.isEmpty && l.server.sessions.isEmpty)
            // The computer answers and the launch opens the tab: it stays until the pane is live.
            answer(l, tabs: ["w1", "w2"])
            w.selection = l.saved.selection
            w.savedTabs.look()
            XCTAssertNotNil(w.saved)
            // Another tab instead.
            w.selection = Selection(serverID: l.server.id, sessionID: "work", windowID: "w2")
            w.savedTabs.look()
            XCTAssertNil(w.saved)
        }
    }

    func testAComputerThatIsDownKeepsItOnScreen() throws {
        let l = try launch(), w = l.app.front
        w.savedTabs.offer(l.saved)
        w.savedTabs.splashOpens()
        l.server.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        w.savedTabs.look()
        XCTAssertNotNil(w.saved)
        XCTAssertFalse(w.savedTabs.card)
        // Back, and the last session was closed meanwhile: nothing opens in its place.
        answer(l, tabs: ["w9"])
        w.savedTabs.look()
        XCTAssertNil(w.saved)
    }

    /// The list came and the session's own read failed: that is no proof that the tab closed.
    func testASessionThatCouldNotBeReadKeepsItOnScreen() throws {
        let l = try launch(), w = l.app.front
        w.savedTabs.offer(l.saved)
        w.savedTabs.splashOpens()
        l.server.sessions = [SessionEntry(id: "work", label: "work")]
        l.server.phase = .online
        l.server.synced = true
        w.savedTabs.look()
        XCTAssertNotNil(w.saved)
        l.server.sessions = [SessionEntry(id: "play", label: "play")]
        w.savedTabs.look()
        XCTAssertNil(w.saved)
    }

    func testARemovedOrChangedComputerTakesItAway() throws {
        let removed = try launch()
        removed.app.front.savedTabs.offer(removed.saved)
        removed.app.front.savedTabs.splashOpens()
        XCTAssertNotNil(removed.app.front.saved)
        removed.app.servers = []
        removed.app.front.savedTabs.look()
        XCTAssertNil(removed.app.front.saved)

        let l = try launch()
        var other = l.saved
        other.address = "https://other.tail1234.ts.net"
        l.app.front.savedTabs.offer(other)
        l.app.front.savedTabs.splashOpens()
        XCTAssertNil(l.app.front.saved)
    }

    func testNothingShowsWhereTheLaunchOpensAnotherTabOrIsReady() async throws {
        // Another tab was viewed last.
        let other = try launch(last: "w2")
        other.app.front.savedTabs.offer(other.saved)
        other.app.front.savedTabs.splashOpens()
        XCTAssertNil(other.app.front.saved)

        // A tapped notification has opened another one.
        let tapped = try launch()
        answer(tapped, tabs: ["w1", "w2"])
        tapped.app.front.selection = Selection(serverID: tapped.server.id, sessionID: "work", windowID: "w2")
        tapped.app.prefs.lastSelection = tapped.saved.selection
        tapped.app.front.savedTabs.offer(tapped.saved)
        tapped.app.front.savedTabs.splashOpens()
        XCTAssertNil(tapped.app.front.saved)

        // The pane has its screen by the time the splash opens: no view, then or later.
        let ready = try launch()
        answer(ready, tabs: ["w1"])
        ready.app.front.selection = ready.saved.selection
        let host = TerminalHost(stream: TerminalStream(control: ready.server.control, sessionID: "work", blockID: "bw1"), sizing: .mirror,
                                fontSize: 12, theme: ThemeStore.fallback)
        defer { host.evict() }
        host.streamSnapshot("live")
        ready.app.pool.add(host, for: .init(server: ready.server.id, session: "work", block: "bw1"))
        let came = await eventually { host.hasScreen }
        XCTAssertTrue(came)
        ready.app.front.savedTabs.offer(ready.saved)
        ready.app.front.savedTabs.splashOpens()
        ready.app.front.savedTabs.look()
        XCTAssertNil(ready.app.front.saved)
    }

    /// It is as old as it was: a day of launches without the computer makes it no newer.
    func testLeavingWithItOnScreenSavesItAsItIs() throws {
        let l = try launch(), w = l.app.front
        guard case .keep = w.savedTabs.leaving() else { return XCTFail("no tab, nothing newer") }
        w.savedTabs.offer(l.saved)
        w.savedTabs.splashOpens()
        guard case .saved(let tab) = w.savedTabs.leaving() else { return XCTFail("the tab on screen") }
        XCTAssertEqual(tab, l.saved)
        w.saved = nil
        // The tab opened, and its pane never had a live screen.
        answer(l, tabs: ["w1"])
        w.selection = l.saved.selection
        guard case .keep = w.savedTabs.leaving() else { return XCTFail("nothing newer") }
    }

    func testTheNamesSavedAreTheSidebars() throws {
        let l = try launch()
        answer(l, tabs: ["w1", "w2"])
        let names = SavedTitles(l.server, date: now)
        XCTAssertEqual(names.address, deskURL)
        XCTAssertEqual(names.sessions.map(\.title), ["work"])
        XCTAssertEqual(names.sessions.first?.tabs, l.server.views["work"]?.windows.map { WindowTitle.of($0, server: l.server) })
    }

    /// Until the computer says which sessions it has, and not under another address.
    func testTheSidebarHasTheNamesOnlyUntilTheComputerAnswers() async throws {
        let l = try launch(), at = Date()
        await LastTabStore(folder: folder).save(.keep, titles: [titles(l.server.id, deskURL, date: at)],
                                                .init(serial: 1, addresses: [l.server.id: deskURL]), now: at)
        let lastTab = LastTabFile(store: LastTabStore(folder: folder))
        XCTAssertEqual(lastTab.sessions(of: l.server), [])
        lastTab.load(for: l.app.front, l.app.servers)
        let came = await eventually { !lastTab.sessions(of: l.server).isEmpty }
        XCTAssertTrue(came)
        XCTAssertEqual(lastTab.sessions(of: l.server).first?.tabs, ["zsh", "logs"])
        let moved = ServerConnection(config: ServerConfig(id: l.server.id, name: "desk", url: "https://other.tail1234.ts.net"),
                                     prefs: l.app.prefs, notifier: l.app.notifier, deviceID: "a1b2c3d4")
        XCTAssertEqual(lastTab.sessions(of: moved), [])
        answer(l, tabs: ["w1"])
        XCTAssertEqual(lastTab.sessions(of: l.server), [])
    }

    /// An app that stayed in memory: a return a week later has no names left, there or in the file, and
    /// offers no tab again. A removed computer's go at once.
    func testNamesGoFromMemoryAfterSevenDaysAndWithTheirComputer() async throws {
        for removed in [false, true] {
            let l = try launch(), at = Date(), w = l.app.front
            await LastTabStore(folder: folder).save(.saved(l.saved), titles: [titles(l.server.id, deskURL, date: at)],
                                                    .init(serial: 1, addresses: [l.server.id: deskURL]), now: at)
            let lastTab = LastTabFile(store: LastTabStore(folder: folder))
            lastTab.load(for: w, l.app.servers)
            let came = await eventually { !lastTab.sessions(of: l.server).isEmpty }
            XCTAssertTrue(came)
            w.savedTabs.splashOpens()
            XCTAssertNotNil(w.saved)
            w.saved = nil
            if removed {
                lastTab.keep([])
                XCTAssertEqual(lastTab.sessions(of: l.server), [])
            } else {
                lastTab.load(for: w, l.app.servers, now: at + 6 * day)
                try? await Task.sleep(for: .milliseconds(100))
                XCTAssertFalse(lastTab.sessions(of: l.server).isEmpty)
                lastTab.load(for: w, l.app.servers, now: at + 8 * day)
            }
            let gone = await eventually { lastTab.sessions(of: l.server).isEmpty && !FileManager.default.fileExists(atPath: self.file.path) }
            XCTAssertTrue(gone, "removed: \(removed)")
            XCTAssertNil(w.saved, "offered once")
        }
    }

    func testATextOlderThanSevenDaysGoesFromTheScreen() throws {
        let l = try launch(), w = l.app.front
        l.server.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        var old = l.saved
        for (age, stays) in [(6.9, true), (7.1, false)] {
            old.date = Date() - age * day
            w.saved = .init(tab: old)
            w.savedTabs.look()
            XCTAssertEqual(w.saved != nil, stays, "\(age) days")
        }
    }

    func testTheSplashSaysOnceThatItOpens() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.isHidden = false
        defer { window.isHidden = true }
        let splash = LaunchSplashView(frame: window.bounds)
        window.addSubview(splash)
        splash.layoutIfNeeded()
        var steps: [String] = []
        splash.run(content: nil, live: nil, opens: { steps.append("opens") }) { steps.append("done") }
        XCTAssertEqual(steps, [])
        let done = await eventually { steps.contains("done") }
        XCTAssertTrue(done)
        XCTAssertEqual(steps, ["opens", "done"])
    }
}
