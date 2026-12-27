import Foundation
@_spi(Sample) import RexKit
import Testing
@testable import Pteron

/// The line under a computer's name where the user picks one (`ComputerLoad`).
@MainActor
struct ComputerLoadTests {
    @Test func whatTheLineSays() {
        #expect(ComputerLoad.line(states: ["working", "working", "working", "idle", nil], busy: false) == "3 agents working")
        #expect(ComputerLoad.line(states: ["working", "done"], busy: true) == "1 agent working · Busy")
        #expect(ComputerLoad.line(states: ["blocked"], busy: false) == "1 waiting")
        #expect(ComputerLoad.line(states: ["blocked", "working", "working"], busy: true) == "2 agents working · 1 waiting · Busy")
        #expect(ComputerLoad.line(states: [], busy: false) == "No agents working")
        #expect(ComputerLoad.line(states: ["idle", "error"], busy: true) == "No agents working · Busy")
    }

    @Test func unknownIsNoLineNeverNoAgents() {
        #expect(ComputerLoad.line(states: nil, busy: false) == nil)
        #expect(ComputerLoad.line(states: [], partly: true, busy: false) == nil)
        #expect(ComputerLoad.line(states: ["working"], partly: true, busy: false) == "1 agent working")
    }

    /// The word joins a line that is there and never makes one, so no row gets a line when it comes.
    @Test func theBusyWordNeverMakesALine() {
        let cases: [([String?]?, Bool)] = [(nil, false), ([], false), ([], true), (["idle"], true), (["working"], true), (["blocked"], false)]
        for (states, partly) in cases {
            #expect((ComputerLoad.line(states: states, partly: partly, busy: true) == nil)
                == (ComputerLoad.line(states: states, partly: partly, busy: false) == nil))
        }
    }

    /// The sample computer: its agents count, and there is no Beacon to ask, so no switch.
    @Test func theSampleComputer() async throws {
        let suite = "load-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let prefs = Prefs(defaults: defaults)
        prefs.sampleComputer = true
        let m = AppModel(prefs: prefs, connect: true)
        m.sceneVisible()
        let s = try #require(m.server(SampleComputer.id))
        try #require(await Poll.until { s.agentStatesKnown ? true : nil } != nil)
        let line = try #require(ComputerLoad.line(s, busy: m.push.readings.busy(s.id)))
        #expect(line.contains("working") && !line.contains("Busy"))
        await m.push.readings.read(s.id)
        #expect(m.push.readings.keepAwake(s.id) == nil)
        s.phase = .connecting
        #expect(ComputerLoad.line(s, busy: true) == nil)
    }
}
