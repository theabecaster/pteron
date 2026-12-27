import Foundation
import RexKit

/// Why there are no changes to show. Each has its words in `ChangesCopy`.
enum ChangesProblem: Error, Equatable {
    /// The computer's answer (`ChangesFailure`).
    case computer(ChangesFailure)
    /// The repository uses files outside its own folder.
    case outside
    /// A partial clone, and the computer's Git is too old for one.
    case partialClone
    /// The computer's Beacon doesn't know the question.
    case outdated
    /// No answer: the connection dropped, or Beacon doesn't run.
    case lost
    /// The pane's program works in another repository now.
    case moved
    /// An answer this app can't read.
    case unreadable

    /// Nil: no Beacon on the connection holds this phone.
    init(_ f: HelperFailure?) {
        guard let f else {
            self = .lost
            return
        }
        if let known = ChangesFailure(rawValue: f.code) {
            // Beacon has one code for both, and says which in its message.
            self = known != .failed ? .computer(known)
                : f.message.contains("outside its own folder") ? .outside
                : f.message.contains("partial clone") ? .partialClone : .computer(.failed)
        } else {
            self = f.isUnknownAction ? .outdated : .lost
        }
    }
}

/// A computer's answers about changes, one question at a time: its Beacon takes no more. Of the
/// questions that wait only the newest is asked. Every question ends, answered or not.
@MainActor
final class ChangesChannel {
    /// Asks the computer's Beacon (`PushRegistrar.ask`). Tests put their own here.
    var send: @MainActor (_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure>?
    /// Beacon answers within 6 s and Rex gives up after 10.
    var limit: Duration = .seconds(12)
    /// Beacon is still busy with a question whose answer nobody waits for: how long until the next
    /// try, and how many there are.
    var pause: Duration = .milliseconds(700)
    static let tries = 6

    private var asking = false
    private var waiting: CheckedContinuation<Bool, Never>?

    init(send: @escaping @MainActor (_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure>?) {
        self.send = send
    }

    /// Nil when a newer question took this one's place, or its task was cancelled.
    func ask(_ action: String, _ args: JSONObject) async -> Result<JSONObject, ChangesProblem>? {
        if asking {
            waiting?.resume(returning: false)
            guard await withCheckedContinuation({ waiting = $0 }) else { return nil }
        }
        asking = true
        defer {
            if let next = waiting {
                waiting = nil
                next.resume(returning: true)
            } else {
                asking = false
            }
        }
        var tries = 0
        while !Task.isCancelled {
            tries += 1
            switch await answer(action, args) {
            case .success(let o)?:
                return .success(o)
            case .failure(let f)?:
                guard f.code == ChangesFailure.busy.rawValue, tries < Self.tries else { return .failure(ChangesProblem(f)) }
                try? await Task.sleep(for: pause)
            case nil:
                return .failure(ChangesProblem(nil))
            }
        }
        return nil
    }

    /// The answer, or nil at the limit: an answer after that goes nowhere.
    private func answer(_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure>? {
        let once = Once(), question = Boxed(value: args)
        return await withCheckedContinuation { c in
            once.waiting = c
            Task { once.end(Boxed(value: await send(action, question.value))) }
            Task {
                try? await Task.sleep(for: limit)
                once.end(Boxed(value: nil))
            }
        }.value
    }

    /// JSON on its way between two tasks of the main actor.
    // `@unchecked`: it is an immutable JSON value (see `DecodedJSON`).
    private struct Boxed<Value>: @unchecked Sendable {
        let value: Value
    }

    @MainActor
    private final class Once {
        var waiting: CheckedContinuation<Boxed<Result<JSONObject, HelperFailure>?>, Never>?
        func end(_ result: Boxed<Result<JSONObject, HelperFailure>?>) {
            waiting?.resume(returning: result)
            waiting = nil
        }
    }
}

extension ServerConnection {
    /// Whether a pane can show the changes in its folder: the computer's Beacon said it reads them,
    /// and the pane's program works on that computer. Nothing is asked to answer this.
    func showsChanges(session: String, block: String) -> Bool {
        guard phase == .online, changesPossible, let b = blockInfo(session: session, block: block), b.isTerminal, isLocal(b),
              meta[block]?.exited != true else { return false }
        return meta[block]?.foreground.map(ProcessNames.isRemoteWrapper) != true
    }

    private var changesPossible: Bool {
        #if DEBUG
        if ChangesDemo.isOn { return true }
        #endif
        return push?.changesPossible(id) == true
    }

    /// One question to the computer's Beacon, for `ChangesChannel`.
    func askChanges(_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure>? {
        #if DEBUG
        if ChangesDemo.isOn { return await ChangesDemo.answer(action, args) }
        #endif
        let answer = await push?.ask(id, action: action, args: args, timeout: 10_000)
        if case .failure(let f)? = answer, f.isUnknownAction { push?.changesRefused(id) }
        return answer
    }
}
