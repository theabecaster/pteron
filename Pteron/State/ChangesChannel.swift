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

/// A computer's answers about changes, one question at a time: its Beacon takes no more. The panes
/// that ask take turns. Every question ends: answered, at its limit, or when its task is cancelled.
@MainActor
final class ChangesChannel {
    /// Asks the computer's Beacon (`PushRegistrar.ask`). Tests put their own here.
    var send: @MainActor (_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure>?
    /// Beacon answers within 6 s and Rex gives up after 10.
    var limit: Duration = .seconds(12)
    /// Beacon is still busy with a question whose answer nobody waits for: how long until the next
    /// try, and how many there are. Together longer than the 6 s.
    var pause: Duration = .milliseconds(700)
    static let tries = 10
    /// How long a question nobody waits for any more keeps its turn: most are answered by then, and
    /// the next one would only be told that Beacon is busy.
    var grace: Duration = .milliseconds(700)

    private var isTaken = false
    private var waiting: [(id: Int, turn: CheckedContinuation<Bool, Never>)] = []
    private var serial = 0

    init(send: @escaping @MainActor (_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure>?) {
        self.send = send
    }

    /// Nil only when its task was cancelled, and then at once.
    func ask(_ action: String, _ args: JSONObject) async -> Result<JSONObject, ChangesProblem>? {
        guard await takeTurn() else { return nil }
        var tries = 0
        while !Task.isCancelled {
            tries += 1
            let question = Question(send: send, action: action, args: args, limit: limit)
            switch await question.end() {
            case .answered(.success(let o)):
                endTurn()
                return .success(o)
            case .answered(.failure(let f)):
                guard f.code == ChangesFailure.busy.rawValue, tries < Self.tries else {
                    endTurn()
                    return .failure(ChangesProblem(f))
                }
                try? await Task.sleep(for: pause)
            case .unanswered:
                endTurn()
                return .failure(ChangesProblem(nil))
            case .abandoned:
                question.settle(within: grace) { [weak self] in self?.endTurn() }
                return nil
            }
        }
        endTurn()
        return nil
    }

    // MARK: Turns

    /// False when the task was cancelled before its turn came.
    private func takeTurn() async -> Bool {
        guard isTaken else {
            isTaken = true
            return true
        }
        serial += 1
        let id = serial
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in self.leave(id) }
        }
    }

    private func leave(_ id: Int) {
        guard let i = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: i).turn.resume(returning: false)
    }

    private func endTurn() {
        if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().turn.resume(returning: true) }
    }

    /// One question on its way. Its two tasks end with it.
    @MainActor
    private final class Question {
        enum End {
            case answered(Result<JSONObject, HelperFailure>)
            /// No answer: at the limit, or no Beacon holds this phone.
            case unanswered
            /// The one who asked is gone.
            case abandoned
        }

        private var result: End?
        private var asker: CheckedContinuation<Void, Never>?
        private var sending: Task<Void, Never>?
        private var clock: Task<Void, Never>?
        /// The answer came after the question was abandoned, or isn't waited for any longer.
        private var settled: (() -> Void)?
        private var isAnswered = false

        init(send: @escaping @MainActor (String, JSONObject) async -> Result<JSONObject, HelperFailure>?, action: String, args: JSONObject, limit: Duration) {
            sending = Task {
                let answer = await send(action, args)
                self.isAnswered = true
                self.finish(answer.map(End.answered) ?? .unanswered)
                self.settle()
            }
            clock = Task {
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                self.finish(.unanswered)
                self.sending?.cancel()
            }
        }

        func end() async -> End {
            await withTaskCancellationHandler {
                await withCheckedContinuation { c in
                    if result == nil { asker = c } else { c.resume() }
                }
            } onCancel: {
                Task { @MainActor in self.finish(.abandoned) }
            }
            return result ?? .abandoned
        }

        private func finish(_ end: End) {
            guard result == nil else { return }
            result = end
            clock?.cancel()
            asker?.resume()
            asker = nil
        }

        /// Calls `done` once: when the answer comes, or at `grace`, when the request is given up.
        func settle(within grace: Duration, _ done: @escaping () -> Void) {
            guard !isAnswered else { return done() }
            settled = done
            clock = Task {
                try? await Task.sleep(for: grace)
                guard !Task.isCancelled else { return }
                self.sending?.cancel()
                self.settle()
            }
        }

        private func settle() {
            clock?.cancel()
            settled?()
            settled = nil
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
