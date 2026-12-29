import Foundation
import GlanceModel
import RexKit

/// How sending an answer ended.
enum ChoiceEnd: Equatable, Sendable {
    /// The agent was given it.
    case sent
    /// This phone answered it before. Nothing was sent.
    case answered
    /// Beacon no longer knows the request, and nothing waits in its pane: answered elsewhere, taken back, or
    /// about to be asked there. Nothing was sent.
    case ended
    /// Beacon no longer knows the request, and its pane still waits. Nothing was sent.
    case waits
    /// It left, and nobody knows whether it arrived. It is never sent again.
    case unsure
    /// It didn't leave, or the computer said that nothing was done with it.
    case unreached
    /// This one can't be answered from here. Nothing was sent.
    case onlyInPane
    case notAllowed

    /// Beacon says `ended` of every request it doesn't know, also of one it forgot with a restart. So the pane
    /// is asked after that answer. Even one where nothing waits doesn't say that anybody answered.
    /// `stillWaits`: nil when that isn't known.
    @MainActor
    func checked(_ stillWaits: @MainActor () async -> Bool?) async -> ChoiceEnd {
        guard self == .ended else { return self }
        return switch await stillWaits() {
        case true?: .waits
        case false?: .ended
        case nil: .unsure
        }
    }

    /// Whether an agent waits in a pane, asked of the computer now. Nil also when Rex refuses to say, has no
    /// status for the pane, or one that can't be read: that is no word that nothing waits.
    @MainActor
    static func stillWaits(_ control: RexControl, session: String, block: String) async -> Bool? {
        guard let r = try? await control.blockCall("com.superlogical.terminal.program_status", session: session, block: block),
              let records = r["records"] as? [Any], !records.isEmpty else { return nil }
        let states = records.map { ($0 as? JSONObject)?.str("state") }
        if states.contains(ActionGuard.waiting) { return true }
        return states.contains(nil) ? nil : false
    }
}

/// Gives a person's answers to the agents that asked, each request once (docs/agent-choices.md).
/// Owned by `AppModel`. The sheet and a notification's buttons both come here.
///
/// Before an answer leaves, a file has the request's id and the id of this try. While it is not known
/// how a try ended, also after a new launch, no other answer to that request leaves: it may have arrived.
/// The same try goes again only when it is certain that nothing was done with the first one, and only when
/// the person asks for it.
@MainActor
final class ChoiceAnswers {
    /// One try, as it is written down. Nothing of the request, and nothing the person wrote.
    struct Entry: Codable, Equatable {
        enum State: String, Codable {
            /// It left, or is about to.
            case sending
            /// It is certain that nothing was done with it.
            case unsent
            /// The agent was given it.
            case over
        }
        var action: String
        /// Which decision it was. Nil for an answer to a question.
        var decision: String?
        var state: State
        var at: Date
    }

    /// Sends one answer (`PushRegistrar.answerChoice`). `mayLeave` is asked right before it leaves. Nil: it
    /// never left.
    typealias Send = @MainActor (_ id: String, _ action: String, _ answer: String, _ mayLeave: @escaping @MainActor () -> Bool) async
        -> Result<JSONObject, HelperFailure>?

    static let memory = 100
    static var standardFile: URL { URL.applicationSupportDirectory.appendingPathComponent("choice-answers.json") }

    private let file: URL
    private let now: () -> Date
    /// Nil until the file was read.
    private var entries: [String: Entry]?
    private var running: Set<String> = []
    /// The answers whose last try is `unsent`, for this launch, to tell whether the next is the same one.
    private(set) var unsent: [String: String] = [:]

    /// How often the app has locked (`AppLock.locks`). A lock ends every answer that hasn't left, whether or
    /// not its sheet still shows.
    var locks: @MainActor () -> Int = { 0 }

    init(file: URL = ChoiceAnswers.standardFile, now: @escaping () -> Date = { Date() }) {
        self.file = file
        self.now = now
    }

    func answer(_ answer: ChoiceAnswer, to choice: AgentChoice, on computer: UUID, mayLeave: @escaping @MainActor () -> Bool = { true },
                send: Send) async -> ChoiceEnd {
        guard let json = answer.json(for: choice) else { return .onlyInPane }
        let began = locks()
        let key = "\(computer.uuidString)|\(choice.id)"
        // Another answer to it is on its way.
        guard !running.contains(key) else { return .unsure }
        guard let before = load() else { return .onlyInPane }
        var decision: String?
        if case .decision(let id) = answer { decision = id }
        var entry = Entry(action: Self.newAction(), decision: decision, state: .sending, at: now())
        if let last = before[key] {
            switch last.state {
            case .sending: return .unsure
            case .over: return .answered
            case .unsent:
                let same = unsent[key].map { $0 == json } ?? (decision != nil && last.decision == decision)
                if same { entry.action = last.action }
            }
        }
        // What can't be written down isn't sent.
        guard save(key, entry) else { return .onlyInPane }
        running.insert(key)
        defer { running.remove(key) }
        let end = Self.end(of: await send(choice.id, entry.action, json) { [locks] in locks() == began && mayLeave() })
        switch end {
        case .sent, .answered: entry.state = .over
        case .waits, .unsure: return end
        case .ended, .unreached, .onlyInPane, .notAllowed: entry.state = .unsent
        }
        unsent[key] = entry.state == .unsent ? json : nil
        // Not written: it stays one that may have arrived.
        _ = save(key, entry)
        return end
    }

    /// Only Beacon's own refusals, and a call that never left this phone, are certain to have done nothing.
    static func end(of reply: Result<JSONObject, HelperFailure>?) -> ChoiceEnd {
        switch reply {
        case nil: return .unreached
        case .success(let o)?:
            switch o.str("result") {
            case "sent": return .sent
            case "ended": return .ended
            default: return .unsure
            }
        case .failure(let f)?:
            if f.neverSent { return .unreached }
            switch f.code {
            case "busy": return .unreached
            case "not_allowed": return .notAllowed
            case "bad_request", "not_registered", "not_available", "not_supported": return .onlyInPane
            default: return .unsure
            }
        }
    }

    /// 32 hex digits.
    private static func newAction() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    /// Nil when there is a file that can't be read now, as before the phone was first unlocked. One that
    /// holds something else counts as empty.
    private func load() -> [String: Entry]? {
        if let entries { return entries }
        guard FileManager.default.fileExists(atPath: file.path) else {
            entries = [:]
            return [:]
        }
        guard let data = try? Data(contentsOf: file) else { return nil }
        let read = (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
        entries = read
        return read
    }

    private func save(_ key: String, _ entry: Entry) -> Bool {
        var next = entries ?? [:]
        next[key] = entry
        if next.count > Self.memory {
            for old in next.sorted(by: { $0.value.at < $1.value.at }).prefix(next.count - Self.memory) where old.key != key { next[old.key] = nil }
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return false }
        entries = next
        unsent = unsent.filter { next[$0.key] != nil }
        return true
    }
}
