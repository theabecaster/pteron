import CryptoKit
import Foundation
import GlanceModel
import RexKit

// What a phone may do with a computer's agents, without the network in it: what the computer's Beacon
// says it can do, what the phone signs, and the command that lets it (docs/last-answer.md,
// docs/agent-choices.md; Relay/README.md, steps 12 and 13).

/// What a computer's Beacon says of its agents for this phone (`helper_status.agents`).
struct AgentAccess: Equatable, Sendable {
    /// What a phone can be allowed: to read an agent's last answer, to see and answer its requests,
    /// and for the agents that need it an entry in their settings, without which Beacon hears of no request.
    static let answers = "answers", choices = "choices", hooks = "hooks"

    /// What one question asks for, all of it at once. Fixed when the question is shown, so the phone never
    /// asks for more than the person read.
    enum Offer: Equatable, Sendable {
        /// A Beacon that knows last answers only.
        case answers
        case all

        /// In the order they are signed.
        var names: [String] {
            switch self {
            case .answers: [AgentAccess.answers]
            case .all: [AgentAccess.answers, AgentAccess.choices, AgentAccess.hooks]
            }
        }
    }

    /// The agents whose answers it can read, by the name in their status record.
    var readable: Set<String>
    /// The agents whose requests can be answered now. Nil from a Beacon that knows nothing of requests.
    var choosable: Set<String>?
    /// The agents there that need an entry in their settings, and whether it is there.
    var hooks: [String: Bool] = [:]
    var allowed: Set<String>

    init(readable: Set<String>, choosable: Set<String>? = nil, hooks: [String: Bool] = [:], allowed: Set<String> = []) {
        self.readable = readable
        self.choosable = choosable
        self.hooks = hooks
        self.allowed = allowed
    }

    /// Nil from a Beacon that doesn't say: one from before this, or one that can't.
    init?(_ status: JSONObject) {
        guard let o = status.obj("agents") else { return nil }
        self.init(readable: Self.names(o["answers"]), choosable: o["choices"] is [Any] ? Self.names(o["choices"]) : nil,
                  hooks: (o.obj("hooks") ?? [:]).compactMapValues { $0 as? Bool }, allowed: Self.allowed(o))
    }

    private static func names(_ list: Any?) -> Set<String> { Set((list as? [Any] ?? []).compactMap { $0 as? String }) }

    /// The `allowed` of a status, or of the answer to `allow_agents` and `revoke_agents`.
    static func allowed(_ o: JSONObject) -> Set<String> { names(o["allowed"]) }

    var readsAnswers: Bool { allowed.contains(Self.answers) }
    /// The one Allow asks for both: Beacon gives a phone the requests of Claude Code and Qwen Code only with `hooks`.
    var answersRequests: Bool { allowed.isSuperset(of: [Self.choices, Self.hooks]) }
    var offer: Offer { choosable == nil ? .answers : .all }

    /// Whether a request of `app` can be answered from here, or could be once the person allows it.
    /// An agent that needs an entry in its settings is among `choosable` only while that is there.
    func offers(_ app: String) -> Bool {
        guard let choosable else { return false }
        if choosable.contains(app) { return true }
        guard !answersRequests else { return false }
        return hooks.keys.contains { $0 == app || AgentKind.fromApp($0).map { $0 == AgentKind.fromApp(app) } == true }
    }

    /// An agent as the app's sentences call it, by the name in its status record.
    static func name(_ app: String) -> String {
        AgentKind.fromApp(app)?.displayName ?? (app == "qwen-code" ? "Qwen Code" : app)
    }

    /// What could not be changed in an agent's settings, in Beacon's words (`hooks_left`).
    static func left(_ o: JSONObject) -> String? {
        let said = (o.obj("hooks_left") ?? [:]).sorted { $0.key < $1.key }.compactMap { app, why -> String? in
            guard let why = why as? String else { return nil }
            let text = AnswerText.clean(why).trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)
            return text.isEmpty ? nil : "\(name(app)): \(text)"
        }
        return said.isEmpty ? nil : said.joined(separator: "\n")
    }
}

/// How a change of what a phone may do ended.
enum AccessChange: Equatable {
    /// `note`: what could not be changed in an agent's settings. What was asked for holds all the same.
    case done(note: String?)
    case failed
}

/// What the phone puts its name to. Both client ids are those of the current connection, so what
/// another client saw is of no use to it.
enum AgentProof {
    static let allowVersion = "rexduo-agents-allow-v1"
    static let answerVersion = "rexduo-agents-answer-v1"
    static let choicesVersion = "rexduo-agents-choices-v1"
    static let choiceAnswerVersion = "rexduo-agents-choice-answer-v1"

    /// `allow_agents`: the computer's code vouches for the phone's public `key`, for these `names`. Nil
    /// for a code that isn't 64 hex digits.
    static func seal(code: String, names: [String], key: String, device: String, helper: String, requester: String) -> String? {
        guard let secret = SetupProof.bytes(hex: code), secret.count == 32 else { return nil }
        let message = [allowVersion, names.joined(separator: ","), key, device, helper, requester].joined(separator: "\n")
        return Data(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: secret))).base64EncodedString()
    }

    /// What `last_answer` is signed over.
    static func question(_ place: AnswerPlace, helper: String, requester: String) -> Data {
        let record = place.record.isEmpty ? "root" : "id:" + place.record
        return Data([answerVersion, helper, requester, place.session, place.block, record, place.at].joined(separator: "\n").utf8)
    }

    /// What `choices` is signed over.
    static func choices(_ query: ChoiceQuery, helper: String, requester: String) -> Data {
        let about = switch query {
        case .pane(let session, let block): ["pane:" + session, block]
        case .ask(let id): ["ask:" + id]
        }
        return Data(([choicesVersion, helper, requester] + about).joined(separator: "\n").utf8)
    }

    /// What `choice_answer` is signed over: this answer to this request, and no other.
    static func choiceAnswer(id: String, action: String, answer: String, helper: String, requester: String) -> Data {
        let hash = SHA256.hash(data: Data(answer.utf8)).map { String(format: "%02x", $0) }.joined()
        return Data([choiceAnswerVersion, helper, requester, id, action, hash].joined(separator: "\n").utf8)
    }
}

/// Which open requests are asked for.
enum ChoiceQuery: Equatable, Sendable {
    /// All of a pane's, oldest first.
    case pane(session: String, block: String)
    /// One, by its id (`ask` in a notification).
    case ask(String)
}

/// One finished turn of an agent: the pane, and the report that says so.
struct AnswerPlace: Equatable, Sendable {
    var session: String
    var block: String
    /// The status record's id; empty for the pane's root record.
    var record: String
    /// The report's `updated_at`, as the server wrote it.
    var at: String
    /// The agent's name in the record.
    var app: String
}

/// The command that hands a code to the Beacon installed on a computer, in a tab of its own. The code
/// is in nothing here: it is typed into the tab, as an install's is.
enum AllowCommand {
    /// How long the whole takes at most. The script itself waits 60 s for the code.
    static let timeout: TimeInterval = 75
    /// The tab stays at least this long, so what ran in it can be seen.
    static let shownFor: Duration = .seconds(2)

    /// `script`: `Relay/allow-agents.sh`, for a Mac and Linux.
    static func unix(script: String) -> [String] { [SetupArgs.shell, "-c", script, SetupArgs.name] }

    /// Beacon reads the code itself there (`WindowsCodeGate`).
    static let windowsText = """
    $beacon = Join-Path $env:LOCALAPPDATA 'Programs\\\(Brand.beaconName)\\rex-duo-helper.exe'
    if (-not (Test-Path -LiteralPath $beacon -PathType Leaf)) { Write-Host '\(Brand.beaconName) is not installed here.'; exit 3 }
    & $beacon allow-agents --setup-nonce-console
    exit $LASTEXITCODE
    """

    static var windows: [String] {
        [WindowsBootstrap.powershell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand",
         (windowsText.data(using: .utf16LittleEndian) ?? Data()).base64EncodedString()]
    }

    static func script(_ bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: "allow-agents", withExtension: "sh"), let data = try? Data(contentsOf: url),
              !data.isEmpty, data.count < SetupScript.maxBytes else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// The tab in which a code is handed over.
struct AllowTab: Equatable {
    var session: String
    var block: String
}

/// How a try to allow this phone ended.
enum AllowOutcome: Equatable {
    /// `note`: what could not be changed in an agent's settings.
    case allowed(note: String?)
    /// The computer's Rex can't run the command, or its Beacon doesn't know it.
    case unsupported
    /// Anything else. Another try makes a new code.
    case failed
}

/// The tab in which a code is handed to a computer's Beacon: types the code when it is asked for, and
/// waits for the program to end.
@MainActor
final class AllowRun {
    /// Calls the terminal of the tab (`RexControl.blockCall`). Tests put their own here.
    typealias Terminal = @MainActor (_ method: String, _ args: JSONObject) async throws -> JSONObject

    private let isWindows: Bool
    private let terminal: Terminal
    /// Until it is typed.
    private var code: String?
    private var asked = false
    private var request: WindowsCodeGate.Request?
    private let pause: Duration

    init(code: String, isWindows: Bool, pause: Duration = .milliseconds(300), terminal: @escaping Terminal) {
        self.code = code
        self.isWindows = isWindows
        self.pause = pause
        self.terminal = terminal
    }

    /// What Rex says of the tab meanwhile, for the gate on Windows.
    func receive(_ name: String, _ payload: JSONObject) {
        switch name {
        case "process_changed": request?.changed(front: payload.obj("foreground")?.int("pid"))
        case "program_status_removed":
            if (payload["ids"] as? [Any])?.contains(where: { $0 as? String == SetupRecord.id }) == true { request?.ended() }
        default: break
        }
    }

    /// The program's exit code. Nil when the code may not be typed, the tab is gone, the time is up
    /// or the task was cancelled.
    func exitCode(within limit: TimeInterval) async -> Int? {
        let end = Date().addingTimeInterval(limit)
        while Date() < end, !Task.isCancelled {
            do {
                let process = try await terminal("com.superlogical.terminal.process", [:])
                if let exit = process.obj("last_exit")?.int("exit_code") { return exit }
                if code != nil, try await !answer(process) { return nil }
            } catch let e as RexError where e.code.contains("not_found") {
                return nil
            } catch {
                // No answer this time: the next round asks again.
            }
            try? await Task.sleep(for: pause)
        }
        return nil
    }

    /// Types the code, once, only into the program that asked for it, under the installer's own rules
    /// (`SetupCode.allows`, `WindowsCodeGate`). False when it never may be typed any more.
    private func answer(_ process: JSONObject) async throws -> Bool {
        guard asked else {
            let status = try await terminal("com.superlogical.terminal.program_status", [:])
            guard let record = SetupRecord.find(in: status.arr("records")), SetupCode.isRequest(record, answered: false) else { return true }
            asked = true
            if isWindows { request = WindowsCodeGate.Request(record) }
            return !isWindows || request != nil
        }
        if isWindows {
            switch request?.look(process) ?? .refuse {
            case .wait: return true
            case .refuse: return false
            case .type: break
            }
        } else {
            let mode = try await terminal("com.superlogical.terminal.input_mode", [:])
            let front = try await terminal("com.superlogical.terminal.process", [:])
            guard SetupCode.allows(inputMode: mode, process: front) else { return true }
        }
        // Nothing between the check and the write waits.
        guard let code, !Task.isCancelled else { return false }
        self.code = nil
        // A write that failed may have arrived in part: the code is spent.
        return (try? await terminal("com.superlogical.terminal.write", ["data": SetupCode.input(code)])) != nil
    }
}
