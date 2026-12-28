import Foundation
import os
import XCTest

// How the tests wait for something that must happen. No test has a wait of its own: a limit of a
// few seconds is a guess about the machine, and a crowded one breaks it.
//
// - `eventually`: it must happen, and when is no part of the test.
// - `within`: it must happen by then, and later would be a fault. The time has a meaning.
// - For something that must NOT happen a test sleeps for as long as it would have taken.

/// How long a wait that only guards a hang goes on: a minute of a machine that runs, five of any.
/// The test's own limit (ci.yml) is longer.
///
/// A crowded machine can stand still, all of it or only the threads that Swift's tasks share: those
/// got no turn for more than a minute on GitHub's. What is waited for got no time then either, so
/// only time with a turn for those threads counts, and at most a quarter of a second a look.
private struct Patience {
    private static let limit = Duration.seconds(60), most = Duration.seconds(300)
    private let began = ContinuousClock.now
    private var waited = Duration.zero
    private var last = ContinuousClock.now
    private var turn = TaskTurn()

    mutating func lasts() -> Bool {
        let now = ContinuousClock.now
        if turn.came {
            waited += min(now - last, .milliseconds(250))
            last = now
            turn = TaskTurn()
        }
        guard now - began < Self.most else {
            print("error: a wait gave up after \(now - began): the machine stood still, its task threads ran for \(waited)")
            return false
        }
        return waited < Self.limit
    }
}

/// Asks for one turn of the threads that tasks share.
private struct TaskTurn {
    private let state = OSAllocatedUnfairLock(initialState: false)
    var came: Bool { state.withLock { $0 } }

    init() {
        Task.detached { [state] in state.withLock { $0 = true } }
    }
}

/// A moment, on the main queue's timer and not on `Task.sleep`: that one comes back through the few
/// threads all tasks share, and something that holds them would hold the wait too.
private func moment(isolation: isolated (any Actor)? = #isolation) async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { done.resume() }
    }
}

/// Waits for `condition`, which must come to hold, and returns as soon as it does. False after a
/// minute without it (`Patience`).
@discardableResult
func eventually(isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async -> Bool {
    var patience = Patience()
    while !condition() {
        guard patience.lasts() else { return false }
        await moment()
    }
    return true
}

/// The same with something to do before each look (`KeyboardTrace.giveBack`).
@discardableResult
@MainActor
func eventually(after turn: @MainActor () async throws -> Void, _ condition: @MainActor () -> Bool) async throws -> Bool {
    var patience = Patience()
    while true {
        try await turn()
        if condition() { return true }
        guard patience.lasts() else { return false }
        await moment()
    }
}

/// The same where the thread itself waits, for what other queues bring: nothing else runs on it.
@discardableResult
func eventuallyBlocking(_ condition: () -> Bool) -> Bool {
    var patience = Patience()
    while !condition() {
        guard patience.lasts() else { return false }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return true
}

/// Waits for `condition` for `seconds` and no longer: a later one is a fault. True when it held in time.
func within(isolation: isolated (any Actor)? = #isolation, _ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        guard ContinuousClock.now < end else { return false }
        await moment()
    }
    return true
}

extension XCTestCase {
    /// `eventually` for a test that is not async: the main run loop turns meanwhile.
    @MainActor
    @discardableResult
    func eventuallyOnRunLoop(_ condition: () -> Bool) -> Bool {
        var patience = Patience()
        while !condition() {
            guard patience.lasts() else { return false }
            let turn = expectation(description: "a turn")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { turn.fulfill() }
            wait(for: [turn], timeout: 60)
        }
        return true
    }

    /// `eventually`, and the test fails by the name of what never came.
    @MainActor
    func wait(_ what: String, _ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        if await !eventually(condition) { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }

    @MainActor
    func wait(_ what: String, after turn: @MainActor () async throws -> Void, _ condition: @MainActor () -> Bool,
              file: StaticString = #filePath, line: UInt = #line) async throws {
        if try await !eventually(after: turn, condition) { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }
}
