import CryptoKit
import Foundation
import GlanceModel
import RexKit

// What an agent asks, as its computer's Beacon tells it, and what may be answered (docs/agent-choices.md;
// Relay/README.md, step 13). Pure. Every text in it came from an agent.

/// One open request. What the app doesn't know in it never becomes an Allow: a kind, a role or a detail
/// it has no name for makes no request at all, and anything else that is new makes it one that isn't whole.
struct AgentChoice: Equatable, Sendable {
    enum Kind: String, Sendable { case permission, question }

    struct Detail: Equatable, Sendable {
        enum Name: String, Sendable { case command, folder, reason, file, host, change, input }
        var name: Name
        var text: String
    }

    struct Decision: Equatable, Sendable {
        enum Role: String, Sendable {
            case allow, deny
            case allowAlways = "allow_always"
        }
        var id: String
        /// The agent's own words.
        var label: String
        var role: Role
    }

    struct Option: Equatable, Sendable {
        var id: String
        var label: String
        var description: String
    }

    struct Question: Equatable, Sendable {
        var id: String
        var header: String
        var text: String
        var multiple: Bool
        /// It takes an answer in the person's own words.
        var other: Bool
        var options: [Option]
    }

    /// Something Beacon recognized in the request. Its absence says nothing.
    struct Finding: Equatable, Sendable {
        /// The ones a notification never offers Allow for, whoever sent it.
        static let sheetOnly: Set<String> = ["admin", "internet_code", "deletes_outside", "rewrites", "unlimited", "unclear"]
        var name: String
        var text: String
    }

    let id: String
    let agent: String
    let session: String
    let block: String
    let kind: Kind
    /// Beacon's line that says what is asked, else the request's title.
    let headline: String
    /// The body of the notification that may be answered, with the whole request in it. Nil: only the sheet
    /// may answer.
    let notice: String?
    let findings: [Finding]
    let details: [Detail]
    /// All of it is here and can be shown. Without that nothing in it can be allowed or answered.
    let whole: Bool
    /// What can be decided. An Allow is in it only when the request is whole.
    let decisions: [Decision]
    let questions: [Question]

    /// More than Beacon ever sends.
    static let limit = 256 * 1024
    private static let fields: Set<String> = ["id", "agent", "session", "block", "kind", "title", "details", "whole", "decisions", "questions",
                                              "asked_at", "summary", "notice"]

    /// Nil for a request that has to be answered in its pane.
    init?(_ o: JSONObject) {
        guard let id = o.str("id"), Self.isID(id), let agent = o.text("agent"), let session = o.text("session"), let block = o.text("block"),
              let kind = o.str("kind").flatMap(Kind.init), let title = o.text("title"), let whole = Self.flag(o["whole"]),
              let details = Self.list(o["details"]), let decisions = Self.list(o["decisions"]), let questions = Self.list(o["questions"]) else { return nil }
        var known = Set(o.keys).isSubset(of: Self.fields)
        func only(_ o: JSONObject, _ keys: Set<String>) { if !Set(o.keys).isSubset(of: keys) { known = false } }

        self.details = details.compactMap { d in
            only(d, ["name", "text"])
            guard let name = d.str("name").flatMap(Detail.Name.init), let text = d.str("text") else { return nil }
            return Detail(name: name, text: text)
        }
        let all = decisions.compactMap { d -> Decision? in
            only(d, ["id", "label", "role"])
            guard let id = d.str("id"), Self.isName(id), let label = d.text("label"), let role = d.str("role").flatMap(Decision.Role.init) else { return nil }
            return Decision(id: id, label: label, role: role)
        }
        self.questions = questions.compactMap { q in
            only(q, ["id", "header", "text", "multiple", "other", "options"])
            guard let id = q.str("id"), Self.isName(id), let header = q.str("header"), let text = q.str("text"), let multiple = Self.flag(q["multiple"]),
                  let other = Self.flag(q["other"]), let options = Self.list(q["options"]) else { return nil }
            let made = options.compactMap { o -> Option? in
                only(o, ["id", "label", "description"])
                guard let id = o.str("id"), Self.isName(id), let label = o.text("label"), let description = o.str("description") else { return nil }
                return Option(id: id, label: label, description: description)
            }
            guard made.count == options.count, Self.differ(made.map(\.id)), Self.differ(made.map(\.label)), other || !made.isEmpty,
                  !(header + text).allSatisfy(\.isWhitespace) else { return nil }
            return Question(id: id, header: header, text: text, multiple: multiple, other: other, options: made)
        }
        guard self.details.count == details.count, all.count == decisions.count, self.questions.count == questions.count,
              Self.differ(all.map(\.id)), Self.differ(all.map(\.label)), Self.differ(self.questions.map(\.id)) else { return nil }
        // A permission has something to decide, a question something to answer, and neither the other's.
        guard (kind == .permission) == !all.isEmpty, (kind == .question) == !self.questions.isEmpty else { return nil }

        let texts = [title] + self.details.map(\.text) + all.map(\.label)
            + self.questions.flatMap { [$0.header, $0.text] + $0.options.flatMap { [$0.label, $0.description] } }
        guard texts.reduce(0, { $0 + $1.utf8.count }) <= Self.limit else { return nil }
        // Allow needs to say of what.
        let says = kind == .question || self.details.contains { ![.reason, .folder].contains($0.name) && !$0.text.allSatisfy(\.isWhitespace) }
        let isWhole = whole && known && says && !texts.contains(where: Self.hides)
        self.whole = isWhole
        self.decisions = isWhole ? all : all.filter { $0.role == .deny }

        // One that is damaged is left out, and everything else holds.
        let summary = kind == .permission ? o.obj("summary") : nil
        notice = o.text("notice")
        headline = summary?.text("text").flatMap { $0.count <= 200 && !Self.hides($0) && !$0.contains("\n") ? $0 : nil } ?? title
        findings = (summary?.arr("findings") ?? []).prefix(5).compactMap { f in
            guard let text = f.text("text"), text.count <= 80, !Self.hides(text), !text.contains("\n") else { return nil }
            return Finding(name: f.str("name") ?? "", text: text)
        }
        self.id = id
        self.agent = agent
        self.session = session
        self.block = block
        self.kind = kind
    }

    /// 16 lowercase hex digits, as `ask` in a notification.
    static func isID(_ text: String) -> Bool { text.utf8.count == 16 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) } }

    private static func isName(_ text: String) -> Bool {
        (1...32).contains(text.utf8.count) && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x5F || $0 == 0x2D }
    }

    private static func differ(_ names: [String]) -> Bool { Set(names).count == names.count }

    /// Only JSON's own true and false: a number is none.
    private static func flag(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private static func list(_ value: Any?) -> [JSONObject]? {
        guard let all = value as? [Any] else { return nil }
        let objects = all.compactMap { $0 as? JSONObject }
        return objects.count == all.count ? objects : nil
    }

    /// Whether a character in it is hidden or turns the order of the others. Beacon writes these as
    /// `‹U+202E›`, so one that arrives all the same came past that.
    static func hides(_ text: String) -> Bool {
        text.unicodeScalars.contains { c in
            switch c.value {
            case 0x09, 0x0A: false
            case 0x00...0x1F, 0x7F...0xA0, 0xAD, 0x34F, 0x61C, 0x115F, 0x1160, 0x1680, 0x17B4, 0x17B5, 0x180B...0x180F, 0x2000...0x200F,
                 0x2028...0x202F, 0x205F...0x206F, 0x2800, 0x3000, 0x3164, 0xFEFF, 0xFFA0, 0xFFF0...0xFFFB, 0x1D173...0x1D17A, 0xE0000...0xE0FFF: true
            default: false
            }
        }
    }

    /// The one decision a button of the notification stands for. Nil when there isn't exactly one, and
    /// for Allow also when the request belongs on the sheet.
    func only(_ role: Decision.Role) -> Decision? {
        let fits = decisions.filter { $0.role == role }
        guard kind == .permission, fits.count == 1 else { return nil }
        if role != .deny, !whole || findings.contains(where: { Finding.sheetOnly.contains($0.name) }) { return nil }
        return fits[0]
    }
}

/// What the person decided.
enum ChoiceAnswer: Equatable, Sendable {
    struct Given: Equatable, Sendable {
        var question: String
        var options: [String] = []
        /// Their own words.
        var text: String?
    }

    case decision(String)
    case answers([Given])

    static let textLimit = 8 * 1024, limit = 32 * 1024

    /// The answer as it is signed and sent. Nil for one that this request doesn't take: it is never sent.
    func json(for choice: AgentChoice) -> String? {
        let out: String
        switch self {
        case .decision(let id):
            guard choice.kind == .permission, choice.decisions.contains(where: { $0.id == id }) else { return nil }
            out = #"{"decision":"\#(id)"}"#
        case .answers(let given):
            guard choice.kind == .question, choice.whole, given.map(\.question) == choice.questions.map(\.id) else { return nil }
            var parts: [String] = []
            for (g, q) in zip(given, choice.questions) {
                let chosen = q.options.map(\.id).filter(g.options.contains)
                let text = g.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard chosen.count == g.options.count, text == nil || (q.other && text != "" && text!.utf8.count <= Self.textLimit) else { return nil }
                let count = chosen.count + (text == nil ? 0 : 1)
                guard q.multiple ? count >= 1 : count == 1, let quoted = Self.quoted(text) else { return nil }
                parts.append(#"{"question":"\#(q.id)","options":[\#(chosen.map { "\"\($0)\"" }.joined(separator: ","))],"text":\#(quoted)}"#)
            }
            out = #"{"answers":[\#(parts.joined(separator: ","))]}"#
        }
        return out.utf8.count <= Self.limit ? out : nil
    }

    private static func quoted(_ text: String?) -> String? {
        guard let text else { return "null" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// What asking for open requests came to.
enum ChoiceRead: Equatable, Sendable {
    case choice(AgentChoice)
    /// None is open.
    case none
    /// There is one, or there may be, and it has to be answered in the pane.
    case onlyInPane
    case notAllowed
    case unreached

    /// `reply`: nil when nothing was asked. The first is the oldest; of others nothing is said.
    init(_ reply: Result<JSONObject, HelperFailure>?, for query: ChoiceQuery) {
        switch reply {
        case nil: self = .unreached
        case .failure(let f)?:
            switch f.code {
            case "not_allowed": self = .notAllowed
            case "not_registered", "not_available", "not_supported", "bad_request": self = .onlyInPane
            default: self = .unreached
            }
        case .success(let o)?:
            guard let all = o["choices"] as? [Any] else { self = .onlyInPane; return }
            guard let first = all.first else { self = .none; return }
            guard let choice = (first as? JSONObject).flatMap(AgentChoice.init) else { self = .onlyInPane; return }
            let isIt = switch query {
            case .ask(let id): all.count == 1 && choice.id == id
            case .pane(let session, let block): choice.session == session && choice.block == block
            }
            self = isIt ? .choice(choice) : .onlyInPane
        }
    }
}
