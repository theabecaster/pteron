import RexKit
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// The order of the computers, changed in Settings: where a move lands, what shows it, and what it
/// leaves alone (every connection, the turns at launch, the tab on screen, the folds).
@MainActor
@Suite(.serialized) struct ComputerOrderTests {
    private let a = UUID(), b = UUID(), c = UUID()

    // MARK: Where a move lands

    @Test func oneStepStopsAtTheEnds() {
        #expect(ComputerOrder.stepped([a, b, c], c, by: -1) == [a, c, b])
        #expect(ComputerOrder.stepped([a, b, c], a, by: 1) == [b, a, c])
        #expect(ComputerOrder.stepped([a, b, c], a, by: -1) == [a, b, c])
        #expect(ComputerOrder.stepped([a, b, c], c, by: 1) == [a, b, c])
        #expect(ComputerOrder.stepped([a, b], c, by: 1) == [a, b])
    }

    @Test func anOrderFromBeforeAnAddOrARemovalKeepsEveryComputerOnce() {
        #expect(ComputerOrder.applied([c, a], to: [a, b, c], id: { $0 }) == [c, a, b])
        #expect(ComputerOrder.applied([c, b, a], to: [a, c], id: { $0 }) == [c, a])
    }

    // MARK: What a new order leaves alone

    @MainActor private final class Record { var names: [String] = [] }

    /// Three saved computers, the tab viewed last on the second, on cellular, every start recorded.
    private func launch(sample: Bool = false, suite: String = "computer-order-\(UUID().uuidString)") throws -> (AppModel, HeldTurns, Record) {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let prefs = Prefs(defaults: defaults)
        prefs.servers = ["desk", "laptop", "mini"].map { ServerConfig(name: $0, url: "http://127.0.0.1:1") }
        prefs.lastSelection = Selection(serverID: prefs.servers[1].id, sessionID: "s", windowID: "w")
        prefs.sampleComputer = sample
        let m = AppModel(prefs: prefs, connect: true)
        let record = Record(), turns = HeldTurns()
        m.startServer = { record.names.append($0.config.name) }
        m.staggerSleep = { _ in await turns.wait() }
        m.launchPathExpensive = { true }
        return (m, turns, record)
    }

    @MainActor private final class HeldTurns {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var count: Int { waiters.count }
        func wait() async { await withCheckedContinuation { waiters.append($0) } }
        func pass() { if !waiters.isEmpty { waiters.removeFirst().resume() } }
    }

    private func names(_ m: AppModel) -> [String] { m.servers.map(\.config.name) }

    @Test func aNewOrderKeepsEveryConnectionAndStartsNothing() async throws {
        let suite = "computer-order-\(UUID().uuidString)"
        let (m, turns, started) = try launch(suite: suite)
        m.launchPathExpensive = { false }
        m.sceneVisible()
        #expect(started.names == ["desk", "laptop", "mini"])
        let before = m.servers, serials = before.map(\.connectionSerial)
        m.front.selection = Selection(serverID: before[0].id, sessionID: "s", windowID: "w")
        m.prefs.sidebarCollapsed = [SidebarCollapse.machine(before[1].id)]

        m.orderComputers([before[2].id, before[0].id, before[1].id])
        #expect(names(m) == ["mini", "desk", "laptop"])
        #expect(m.prefs.servers.map(\.name) == ["mini", "desk", "laptop"], "saved")
        for (now, was) in zip(m.servers, [before[2], before[0], before[1]]) { #expect(now === was, "the same connection") }
        #expect(before.map(\.connectionSerial) == serials)
        #expect(started.names.count == 3, "nothing started again")
        #expect(turns.count == 0)
        #expect(m.front.selection?.serverID == before[0].id)
        #expect(m.prefs.sidebarCollapsed == [SidebarCollapse.machine(before[1].id)])
        // The next launch, or a computer added later, finds the same order.
        let next = Prefs(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(next.servers.map(\.name) == ["mini", "desk", "laptop"])
        for s in m.servers { s.stop() }
    }

    @Test func aComputerThatWaitsItsTurnStillStartsAfterAMove() async throws {
        let (m, turns, started) = try launch()
        m.sceneVisible()
        #expect(started.names == ["laptop"], "the tab's computer, wherever it is in the list")
        await eventually { turns.count == 1 }
        m.orderComputers([m.servers[2].id, m.servers[0].id, m.servers[1].id])
        #expect(started.names == ["laptop"])
        #expect(m.waitingToStart.count == 2, "nobody lost a turn")
        turns.pass()
        await eventually { started.names.count == 2 && turns.count == 1 }
        turns.pass()
        await eventually { started.names.count == 3 }
        #expect(started.names.sorted() == ["desk", "laptop", "mini"])
        #expect(m.waitingToStart.isEmpty)
        for s in m.servers { s.stop() }
    }

    @Test func theFirstComputerToStartIsTheTabsAndNotTheListsFirst() throws {
        let (m, _, started) = try launch()
        m.orderComputers([m.servers[2].id, m.servers[1].id, m.servers[0].id])
        #expect(started.names.isEmpty, "before the first scene nothing connects")
        m.sceneVisible()
        #expect(started.names == ["laptop"])
        for s in m.servers { s.stop() }
    }

    @Test func theSampleIsNotMovedAndAReaddedComputerIsLast() throws {
        let (m, _, _) = try launch(sample: true)
        let saved = m.movableComputers
        #expect(saved.count == 3 && m.servers.last?.isSample == true)
        m.orderComputers([SampleComputer.id, saved[2].id, saved[1].id, saved[0].id])
        #expect(names(m).dropLast() == ["mini", "laptop", "desk"])
        #expect(m.servers.last?.isSample == true)
        #expect(!m.prefs.servers.contains { SampleComputer.isSample($0.id) })

        m.prefs.servers.removeAll { $0.name == "mini" }
        m.rebuildServers()
        #expect(m.addServer(ServerConfig(name: "mini", url: "http://127.0.0.1:2")))
        #expect(m.movableComputers.map(\.config.name) == ["laptop", "desk", "mini"])
        for s in m.servers { s.stop() }
    }

    // MARK: The screens

    private func run(_ action: UIAccessibilityCustomAction) -> Bool {
        if let handler = action.actionHandler { return handler(action) }
        guard let target = action.target as? NSObject else { return false }
        _ = target.perform(action.selector, with: action)
        return true
    }

    /// The computers a screen lists, top to bottom.
    private func listed(_ window: UIWindow) -> [String] {
        var out: [String] = []
        for e in Hosted.accessibilityElements(in: window).sorted(by: { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY }) {
            guard let name = ["desk", "laptop", "mini"].first(where: { e.accessibilityLabel?.hasPrefix("\($0),") == true }), !out.contains(name) else { continue }
            out.append(name)
        }
        return out
    }

    private func action(_ title: String, on name: String, in window: UIWindow) async throws -> UIAccessibilityCustomAction {
        try await Hosted.eventually {
            Hosted.accessibilityElements(in: window).lazy.filter { $0.accessibilityLabel?.hasPrefix("\(name),") == true }
                .compactMap { $0.accessibilityCustomActions?.first { $0.name == title } }.first
        }
    }

    /// Move Up on a computer's row: the page and the sidebars of two windows show the new order.
    @Test func aMoveInSettingsShowsInTheSidebarOfEveryWindow() async throws {
        try #require(Hosted.setAccessibility(on: true), "the simulator's accessibility runtime")
        defer { _ = Hosted.setAccessibility(on: false) }
        let (m, _, _) = try launch()
        let other = WindowModel(app: m, later: true)
        func sidebar(_ w: WindowModel) -> UIWindow {
            Hosted.window(SidebarView(mode: .constant(.sessions), onSelect: { _ in }).environment(m).environment(w).environment(m.prefs))
        }
        let page = Hosted.window(NavigationStack { ServersPage(theme: ThemeStore.fallback) }
            .environment(m).environment(m.front).environment(m.prefs))
        let windows = [page, sidebar(m.front), sidebar(other)]
        defer { for w in windows { w.isHidden = true } }
        await eventually { windows.allSatisfy { listed($0) == ["desk", "laptop", "mini"] } }
        for w in windows { #expect(listed(w) == ["desk", "laptop", "mini"]) }

        let up = try await action("Move Up", on: "mini", in: page)
        #expect(run(up))
        #expect(names(m) == ["desk", "mini", "laptop"])
        await eventually { windows.allSatisfy { listed($0) == ["desk", "mini", "laptop"] } }
        for w in windows { #expect(listed(w) == ["desk", "mini", "laptop"]) }
        #expect(run(try await action("Move Down", on: "desk", in: page)))
        #expect(names(m) == ["mini", "desk", "laptop"])
    }

    /// Edit is there with two to move, and ends by itself when the second goes.
    @Test func editingEndsWithFewerThanTwoToMove() async throws {
        try #require(Hosted.setAccessibility(on: true), "the simulator's accessibility runtime")
        defer { _ = Hosted.setAccessibility(on: false) }
        let (m, _, _) = try launch(sample: true)
        let page = Hosted.window(NavigationStack { ServersPage(theme: ThemeStore.fallback) }
            .environment(m).environment(m.front).environment(m.prefs))
        defer { page.isHidden = true }
        func button(_ label: String) -> NSObject? {
            Hosted.accessibilityElements(in: page).first { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) }
        }
        // A bar's button answers its control's events, and not accessibilityActivate.
        let edit = try await Hosted.eventually { button("Edit") }
        var view = edit as? UIView
        while let v = view, !(v is UIControl) { view = v.superview }
        try #require(view as? UIControl, "\(type(of: edit))").sendActions(for: .touchUpInside)
        _ = try await Hosted.eventually { button("Done") }
        // Move Up and Move Down stay.
        #expect(run(try await action("Move Down", on: "desk", in: page)))
        #expect(names(m).dropLast() == ["laptop", "desk", "mini"])

        m.prefs.servers.removeAll { $0.name != "mini" }
        m.rebuildServers()
        await eventually { button("Done") == nil && button("Edit") == nil }
        #expect(button("Done") == nil && button("Edit") == nil, "the sample can't be moved")
        // One more again: the page isn't editing.
        #expect(m.addServer(ServerConfig(name: "attic", url: "http://127.0.0.1:2")))
        _ = try await Hosted.eventually { button("Edit") }
        #expect(button("Done") == nil)
        for s in m.servers { s.stop() }
    }
}
