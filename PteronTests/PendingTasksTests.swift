import Foundation
import RexKit
import Testing
@testable import Pteron

/// When a task's message counts as arrived, and when it comes back: never lost, never offered
/// for a second send once its agent has it.
@MainActor
struct PendingTasksTests {
    private let server = UUID()
    private let slot = ComposeSlot()
    private let tasks = PendingTasks()

    private func meta(_ state: String? = nil, kind: String? = nil, exited: Bool = false) -> BlockMeta {
        var m = BlockMeta()
        if let state { m.statuses["a"] = ProgramStatus(["state": state, "kind": kind as Any]) }
        m.exited = exited
        return m
    }

    private func start(passed: Bool = true) {
        slot.text = "Fix it"
        tasks.started("Fix it", passed: passed, server: server, block: "b", slot: slot)
    }

    @Test(arguments: ["working", "blocked", "done", "error"])
    func anyStatusButIdleClearsTheDraft(state: String) {
        start()
        tasks.heard(server: server, block: "b", meta("idle"))
        tasks.heard(server: UUID(), block: "b", meta(state))
        tasks.heard(server: server, block: "c", meta(state))
        #expect(slot.text == "Fix it")
        tasks.heard(server: server, block: "b", meta(state))
        #expect(slot.text.isEmpty)
        // A close right after it brings nothing back.
        tasks.closed(server: server, block: "b")
        #expect(tasks.takeUnsent(for: server) == nil)
    }

    @Test func aSignInScreenKeepsTheDraft() {
        start()
        tasks.heard(server: server, block: "b", meta("blocked", kind: "auth"))
        #expect(slot.text == "Fix it")
        tasks.heard(server: server, block: "b", meta("working"))
        #expect(slot.text.isEmpty)
    }

    @Test func theDraftNeverGoesFromUnderAnOpenCompose() {
        start()
        slot.open = true
        tasks.heard(server: server, block: "b", meta("working"))
        #expect(slot.text == "Fix it")
        slot.open = false
        #expect(slot.text.isEmpty)
    }

    @Test func anEditedDraftStays() {
        start()
        slot.open = true
        slot.text = "Fix it, and the docs"
        tasks.heard(server: server, block: "b", meta("working"))
        slot.open = false
        #expect(slot.text == "Fix it, and the docs")
    }

    /// The agent was started without it: Compose has the only copy.
    @Test func aMessageThatWaitsInComposeStaysThere() {
        start(passed: false)
        tasks.heard(server: server, block: "b", meta("working"))
        #expect(slot.text == "Fix it")
    }

    /// It reported a status, never had the message, and ended: the draft in its pane was the only one.
    @Test(arguments: ["working", "blocked"])
    func aMessageItNeverHadComesBackWhenItEndsAfterAStatus(state: String) {
        start(passed: false)
        tasks.heard(server: server, block: "b", meta(state))
        #expect(slot.text == "Fix it")
        tasks.heard(server: server, block: "b", meta(state, exited: true))
        #expect(tasks.takeUnsent(for: server) == "Fix it")
        #expect(slot.text.isEmpty)
    }

    @Test func aDraftThatWasSentOrEditedIsNotOfferedAgain() {
        for text in ["", "Fix it, and the docs"] {
            start(passed: false)
            slot.text = text
            tasks.closed(server: server, block: "b", unseen: true)
            #expect(tasks.takeUnsent(for: server) == nil)
            #expect(slot.text == text)
        }
    }

    @Test func aFailedLaunchBringsTheMessageBackOnce() {
        start()
        tasks.heard(server: server, block: "b", meta(exited: true))
        #expect(slot.text.isEmpty)
        #expect(tasks.takeUnsent(for: UUID()) == nil)
        #expect(tasks.takeUnsent(for: server) == "Fix it")
        #expect(tasks.takeUnsent(for: server) == nil)
    }

    @Test func aLateEndBringsNothingBack() {
        var time = Date()
        tasks.now = { time }
        start()
        time += PendingTasks.launchWindow + 1
        tasks.closed(server: server, block: "b")
        #expect(tasks.takeUnsent(for: server) == nil)
        #expect(tasks.count == 0)
        // Unless the app never saw the pane, and hears that only now.
        start()
        time += PendingTasks.launchWindow + 1
        tasks.closed(server: server, block: "b", unseen: true)
        #expect(tasks.takeUnsent(for: server) == "Fix it")
    }

    @Test func twoMessagesThatCameBackAreBothThere() {
        tasks.keep("One", for: server)
        tasks.keep("One", for: server)
        tasks.keep("Two", for: server)
        #expect(tasks.takeUnsent(for: server) == "One\n\nTwo")
        // Written before a computer was chosen: the next sheet has it, whichever it opens on.
        tasks.keep("Three", for: nil)
        #expect(tasks.takeUnsent(for: UUID()) == "Three")
    }
}
