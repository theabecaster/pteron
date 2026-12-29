import CryptoKit
import Foundation
import RexKit
import Testing
@testable import Pteron

/// An agent's request as Beacon tells it: that all of it is read or none of it can be allowed, what is
/// signed, and which answers it takes. Every request here is made up.
@MainActor
struct AgentChoiceTests {
    /// Relay/fixtures/choices.json: Beacon's tests make it, and these read it.
    static func contract() throws -> JSONObject {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Relay/fixtures/choices.json"))) as? JSONObject)
    }

    static let id = "00112233445566ff"

    static func permission(_ details: [(String, String)] = [("command", "npm test"), ("folder", "/app")], id: String = AgentChoiceTests.id,
                           roles: [String] = ["allow", "deny"], more: JSONObject = [:]) -> JSONObject {
        let decisions = roles.enumerated().map { ["id": "d\($0.offset)", "label": "\($0.element) \($0.offset)", "role": $0.element] as JSONObject }
        return ["id": id, "agent": "codex", "session": "s1", "block": "b1", "kind": "permission", "title": "Run a command?",
                "details": details.map { ["name": $0.0, "text": $0.1] as JSONObject }, "whole": true, "decisions": decisions,
                "questions": [JSONObject](), "asked_at": "2026-12-27T10:00:00Z"].merging(more) { $1 }
    }

    static func question(multiple: Bool = false, other: Bool = true, _ more: JSONObject = [:]) -> JSONObject {
        let options: [JSONObject] = [["id": "o0", "label": "A", "description": "a"], ["id": "o1", "label": "B", "description": ""]]
        let q: JSONObject = ["id": "q0", "header": "H", "text": "Which?", "multiple": multiple, "other": other, "options": options]
        return ["id": id, "agent": "codex", "session": "s1", "block": "b1", "kind": "question", "title": "Codex has a question.",
                "details": [JSONObject](), "whole": true, "decisions": [JSONObject](), "questions": [q], "asked_at": "x"].merging(more) { $1 }
    }

    // MARK: The contract

    @Test func whatBeaconGivesIsReadAsItIsMeant() throws {
        let requests = try #require(try Self.contract().obj("requests"))
        func read(_ name: String) throws -> AgentChoice { try #require(requests.obj(name).flatMap(AgentChoice.init), "\(name)") }
        let command = try read("a command")
        #expect(command.whole && command.kind == .permission && command.agent == "claude-code" && command.session == "session:1" && command.block == "block:1")
        #expect(command.details.map(\.name) == [.command, .folder, .reason])
        // A hidden character arrives as something to see, and is shown like that.
        #expect(command.details[0].text == "rm -r build‹U+202E›")
        #expect(command.decisions.map(\.role) == [.allow, .deny] && command.only(.deny)?.id == "d1")
        // Beacon's line, its warning, and no Allow outside the sheet.
        #expect(command.headline == "Run a command" && command.findings.first?.name == "unclear" && command.only(.allow) == nil && command.notice == nil)
        let short = try read("a short command")
        #expect(short.whole && short.findings.isEmpty && short.notice == "Run the project's script \"test\" with npm\nnpm test\nIn /app")
        #expect(ChoiceNotice(.allow, shown: short.notice ?? "", read: .choice(short)) == .answer(short, decision: "d0"))
        #expect(try read("a change").details.map(\.name) == [.file, .change, .change, .input])
        let cut = try read("too long to be shown whole")
        #expect(!cut.whole && cut.only(.allow) == nil && cut.only(.deny)?.id == "d1")
        let questions = try read("questions")
        #expect(questions.kind == .question && questions.whole && questions.questions.map(\.multiple) == [false, true] && questions.questions.allSatisfy(\.other))
        // Every one is read, and a notification may answer exactly those with a `notice`.
        for name in requests.keys.sorted() {
            let choice = try read(name), raw = try #require(requests.obj(name))
            #expect(choice.notice == raw.str("notice") && choice.details.count == raw.arr("details").count, "\(name)")
            #expect(choice.headline == (raw.obj("summary")?.str("text") ?? raw.str("title")), "\(name)")
            let verdict = ChoiceNotice(.allow, shown: raw.str("notice") ?? "", read: .choice(choice))
            #expect((verdict == .sheet(.onlyInPane)) == (raw.str("notice") == nil), "\(name)")
        }
        #expect(requests.values.contains { ($0 as? JSONObject)?["notice"] != nil })
        #expect(try Self.contract()["results"] as? [String] == ["sent", "ended", "unsure"])
    }

    /// The signatures that Beacon's tests made are good for the lines the app signs, with the answers as the app writes them.
    @Test func whatIsSignedIsWhatBeaconChecks() throws {
        let all = try Self.contract()
        let agents = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Relay/fixtures/agents.json"))) as? JSONObject).obj("app")
        let raw = try #require(agents?.str("phone_key").flatMap { Data(base64Encoded: $0) }), code = try #require(agents?.str("code"))
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw).publicKey
        let allow = try #require(all.obj("allow"))
        #expect(allow["names"] as? [String] == AgentAccess.Offer.all.names)
        #expect(AgentProof.seal(code: code, names: AgentAccess.Offer.all.names, key: key.rawRepresentation.base64EncodedString(), device: "abcd1234",
                                helper: "relay-1", requester: "app-client-1") == allow.str("seal"))
        func check(_ made: Data, _ o: JSONObject?) throws {
            let o = try #require(o)
            #expect(String(decoding: made, as: UTF8.self) == o.str("signed"))
            let signature = try #require(o.str("signature").flatMap { Data(base64Encoded: $0) })
            #expect(key.isValidSignature(signature, for: made))
        }
        try check(AgentProof.choices(.pane(session: "session:1", block: "block:1"), helper: "relay-1", requester: "app-client-1"), all.obj("choices")?.obj("pane"))
        try check(AgentProof.choices(.ask(Self.id), helper: "relay-1", requester: "app-client-1"), all.obj("choices")?.obj("ask"))
        let command = try #require(all.obj("requests")?.obj("a command").flatMap(AgentChoice.init))
        let questions = try #require(all.obj("requests")?.obj("questions").flatMap(AgentChoice.init))
        let given: [(ChoiceAnswer, AgentChoice)] = [
            (.decision("d0"), command),
            (.answers([.init(question: "q0", options: ["o1"]), .init(question: "q1", options: ["o1", "o0"], text: " é 漢\n")]), questions),
        ]
        #expect(all.arr("answers").count == given.count)
        for ((answer, choice), o) in zip(given, all.arr("answers")) {
            let json = try #require(answer.json(for: choice))
            #expect(json == o.str("answer"))
            try check(AgentProof.choiceAnswer(id: Self.id, action: o.str("action_id") ?? "", answer: json, helper: "relay-1", requester: "app-client-1"), o)
        }
    }

    // MARK: Strictness

    /// Hazard 6. What isn't whole, or holds anything new, can't be allowed. No is always possible.
    @Test func whatCantBeShownWholeIsNeverAllowed() throws {
        let whole = try #require(AgentChoice(Self.permission(roles: ["allow", "allow_always", "deny"])))
        #expect(whole.whole && whole.decisions.count == 3)
        var odd: [(String, JSONObject)] = [
            ("said so", Self.permission(roles: ["allow", "allow_always", "deny"], more: ["whole": false])),
            ("a new field", Self.permission(more: ["limits": "none"])),
            ("a hidden character", Self.permission([("command", "rm \u{202E}x")])),
            ("no width", Self.permission([("command", "npm test"), ("folder", "/a\u{200B}pp")])),
            ("an escape", Self.permission([("command", "a\u{1B}[2K")])),
            ("a return", Self.permission([("command", "rm x\rls")])),
            ("nothing to allow", Self.permission([("folder", "/app"), ("reason", "Trust me")])),
            ("an empty command", Self.permission([("command", " ")])),
        ]
        var decision = Self.permission(), detail = Self.permission()
        decision["decisions"] = [["id": "d0", "label": "Allow Once", "role": "allow", "rule": "all"], ["id": "d1", "label": "Deny", "role": "deny"]] as [JSONObject]
        detail["details"] = [["name": "command", "text": "ls", "cut": true]] as [JSONObject]
        odd += [("a decision with more to it", decision), ("a detail with more to it", detail)]
        for (what, o) in odd {
            let choice = try #require(AgentChoice(o), "\(what)")
            #expect(!choice.whole && choice.decisions.allSatisfy { $0.role == .deny } && !choice.decisions.isEmpty, "\(what)")
            #expect(ChoiceAnswer.decision("d0").json(for: choice) == nil, "\(what)")
            #expect(choice.only(.deny).flatMap { ChoiceAnswer.decision($0.id).json(for: choice) } != nil, "\(what)")
        }
        let asked = try #require(AgentChoice(Self.question(["whole": false])))
        #expect(ChoiceAnswer.answers([.init(question: "q0", options: ["o0"])]).json(for: asked) == nil)
    }

    @Test func whatTheAppHasNoNameForIsForThePane() {
        #expect(AgentChoice(Self.permission()) != nil && AgentChoice(Self.question()) != nil)
        let odd: [(String, JSONObject)] = [
            ("kind", Self.permission(more: ["kind": "plan"])), ("role", Self.permission(roles: ["allow_forever", "deny"])),
            ("detail", Self.permission([("command", "ls"), ("network", "all")])), ("no id", Self.permission(id: "")),
            ("an id of another form", Self.permission(id: "00112233445566FF")), ("nothing to decide", Self.permission(roles: [])),
            ("whole as a number", Self.permission(more: ["whole": 1])), ("no title", Self.permission(more: ["title": ""])),
            ("details as text", Self.permission(more: ["details": "ls"])), ("details of text", Self.permission(more: ["details": ["ls"]])),
            ("both kinds", Self.permission(more: ["questions": Self.question()["questions"]!])),
            ("no pane", Self.permission(more: ["block": ""])), ("no questions", Self.question(["questions": [JSONObject]()])),
            ("too much", Self.permission([("command", String(repeating: "x", count: AgentChoice.limit + 1))])),
            ("the same id twice", Self.permission(more: ["decisions": [["id": "d0", "label": "Allow", "role": "allow"], ["id": "d0", "label": "Deny", "role": "deny"]] as [JSONObject]])),
            ("the same words twice", Self.permission(more: ["decisions": [["id": "d0", "label": "Yes", "role": "allow"], ["id": "d1", "label": "Yes", "role": "deny"]] as [JSONObject]])),
        ]
        for (what, o) in odd { #expect(AgentChoice(o) == nil, "\(what)") }
    }

    /// Beacon's line, where there is one that holds, and else the title. The rest works either way.
    @Test func theLineIsBeaconsOrTheTitle() throws {
        func made(_ summary: Any) throws -> AgentChoice { try #require(AgentChoice(Self.permission(more: ["summary": summary]))) }
        let good = try made(["text": "Run the project's script \"test\" with npm", "findings": [["name": "sends", "text": "Sends data out"]] as [JSONObject]] as JSONObject)
        #expect(good.headline == "Run the project's script \"test\" with npm" && good.findings.map(\.text) == ["Sends data out"] && good.whole)
        #expect(good.only(.allow) != nil, "a note doesn't take the button away")
        for bad: Any in ["text", 3, [:] as JSONObject, ["text": ""] as JSONObject, ["text": String(repeating: "x", count: 201)] as JSONObject,
                         ["text": "a\nb"] as JSONObject, ["text": "a\u{202E}b"] as JSONObject] {
            let choice = try made(bad)
            #expect(choice.headline == "Run a command?" && choice.findings.isEmpty && choice.whole && choice.decisions.count == 2, "\(bad)")
        }
        // A finding this app never heard of is shown by its text.
        #expect(try made(["text": "x", "findings": [["name": "later", "text": "Something new"]] as [JSONObject]] as JSONObject).findings.map(\.text) == ["Something new"])
    }

    /// The six findings that always open the sheet, whatever sent the notification.
    @Test func aRiskyRequestIsNotAllowedFromTheNotification() throws {
        #expect(AgentChoice.Finding.sheetOnly.count == 6)
        for name in AgentChoice.Finding.sheetOnly {
            let summary: JSONObject = ["text": "Run a command", "findings": [["name": name, "text": "x"]] as [JSONObject]]
            let choice = try #require(AgentChoice(Self.permission(more: ["summary": summary])))
            #expect(choice.only(.allow) == nil && choice.only(.deny) != nil, "\(name)")
            #expect(choice.decisions.contains { $0.role == .allow }, "the sheet has it")
        }
        // Two of a kind: which one the button means can't be told.
        let two = try #require(AgentChoice(Self.permission(roles: ["allow", "allow", "deny", "deny"])))
        #expect(two.only(.allow) == nil && two.only(.deny) == nil)
        let question = try #require(AgentChoice(Self.question()))
        #expect(question.only(.deny) == nil)
    }

    // MARK: What is asked for and what comes

    @Test func onlyTheRequestThatWasAskedForIsTaken() throws {
        func read(_ all: [JSONObject], _ query: ChoiceQuery) -> ChoiceRead { ChoiceRead(.success(["choices": all]), for: query) }
        let pane = ChoiceQuery.pane(session: "s1", block: "b1"), one = try #require(AgentChoice(Self.permission()))
        let other = Self.permission(id: "ffffffffffffffff")
        #expect(read([Self.permission(), other], pane) == .choice(one), "the oldest")
        #expect(read([Self.permission()], .ask(Self.id)) == .choice(one))
        #expect(read([other], .ask(Self.id)) == .onlyInPane && read([Self.permission(), other], .ask(Self.id)) == .onlyInPane)
        #expect(read([Self.permission()], .pane(session: "s1", block: "b2")) == .onlyInPane)
        #expect(read([], pane) == .none && read([], .ask(Self.id)) == .none)
        // The oldest is what the agent waits with: the next is no way past it.
        #expect(read([Self.permission(more: ["kind": "plan"]), Self.permission()], pane) == .onlyInPane)
        #expect(ChoiceRead(.success([:]), for: pane) == .onlyInPane && ChoiceRead(nil, for: pane) == .unreached)
        for (code, end) in [("not_allowed", ChoiceRead.notAllowed), ("not_registered", .onlyInPane), ("not_available", .onlyInPane),
                            ("not_supported", .onlyInPane), ("busy", .unreached), ("timeout", .unreached), ("", .unreached)] {
            #expect(ChoiceRead(.failure(HelperFailure(code: code, message: "")), for: pane) == end, "\(code)")
        }
    }

    // MARK: Answers

    @Test func onlyAnAnswerTheRequestTakesIsWritten() throws {
        let one = try #require(AgentChoice(Self.question())), many = try #require(AgentChoice(Self.question(multiple: true)))
        let closed = try #require(AgentChoice(Self.question(other: false)))
        func json(_ options: [String], _ text: String?, _ choice: AgentChoice) -> String? {
            ChoiceAnswer.answers([.init(question: "q0", options: options, text: text)]).json(for: choice)
        }
        #expect(json(["o1"], nil, one) == #"{"answers":[{"question":"q0","options":["o1"],"text":null}]}"#)
        #expect(json([], "a \"b\"/\n", one) == #"{"answers":[{"question":"q0","options":[],"text":"a \"b\"/"}]}"#)
        #expect(json(["o1", "o0"], "c", many) == #"{"answers":[{"question":"q0","options":["o0","o1"],"text":"c"}]}"#)
        #expect(json([], nil, one) == nil && json([], nil, many) == nil && json([], " \n", one) == nil && json(["o0"], " ", many) == nil)
        #expect(json(["o0", "o1"], nil, one) == nil && json(["o0"], "c", one) == nil && json(["o7"], nil, one) == nil && json(["o0", "o0"], nil, many) == nil)
        #expect(json([], "c", closed) == nil && json(["o0"], nil, closed) != nil)
        #expect(json([], String(repeating: "x", count: ChoiceAnswer.textLimit + 1), one) == nil)
        #expect(ChoiceAnswer.answers([]).json(for: one) == nil && ChoiceAnswer.decision("d0").json(for: one) == nil)
        let command = try #require(AgentChoice(Self.permission()))
        #expect(ChoiceAnswer.decision("d0").json(for: command) == #"{"decision":"d0"}"#)
        #expect(ChoiceAnswer.decision("d7").json(for: command) == nil && json(["o0"], nil, command) == nil)
    }

    @Test func theFormGivesOneChoiceOrSeveral() throws {
        let one = try #require(AgentChoice(Self.question())), q = one.questions[0]
        var form = ChoiceForm()
        #expect(form.answer(to: one) == nil)
        form.pick("o0", q)
        form.pick("o1", q)
        #expect(form.answer(to: one) == .answers([.init(question: "q0", options: ["o1"])]))
        // Own words take the place of the choice, and stay in the field when a choice takes theirs.
        form.write("mine", q)
        #expect(form.answer(to: one) == .answers([.init(question: "q0", text: "mine")]) && !form.isPicked("o1", q))
        form.pick("o0", q)
        #expect(form.answer(to: one) == .answers([.init(question: "q0", options: ["o0"])]) && form.text(q) == "mine")
        form.write("mine", q)
        #expect(!form.other.contains("q0"), "the field said again what it has")
        form.pickOther(q)
        form.write("", q)
        #expect(form.answer(to: one) == nil)

        let many = try #require(AgentChoice(Self.question(multiple: true))), m = many.questions[0]
        form = ChoiceForm()
        form.pick("o1", m)
        form.pick("o0", m)
        form.write("more", m)
        #expect(form.answer(to: many) == .answers([.init(question: "q0", options: ["o0", "o1"], text: "more")]))
        form.pick("o0", m)
        form.pick("o1", m)
        form.pickOther(m)
        #expect(form.answer(to: many) == nil)
    }

    /// Nothing the request holds is missing on the sheet, and the agent's own words come last.
    @Test func everyDetailIsOnTheSheetOnce() throws {
        let names = ["reason", "input", "change", "folder", "host", "file", "command", "change"]
        let choice = try #require(AgentChoice(Self.permission(names.enumerated().map { ($0.element, "\($0.element)-\($0.offset)") })))
        #expect(ChoicePart.parts(of: choice) == [.code(label: "Command", "command-6"), .change("change-2"), .code(label: "File", "file-5"), .change("change-7"),
                                                  .code(label: "Host", "host-4"), .folder("folder-3"), .input("input-1"), .reason("reason-0")])
        // Two files, and each with its own lines under it.
        let patch = try #require(AgentChoice(Self.permission([("file", "a"), ("change", "- 1"), ("change", "+ 2"), ("file", "b"), ("change", "+ 3")])))
        #expect(ChoicePart.parts(of: patch) == [.code(label: "File", "a"), .change("- 1\n+ 2"), .code(label: "File", "b"), .change("+ 3")])
        #expect(ChoicePart.spoken(change: "- a\n+ b\n c") == "Removed:  a\nAdded:  b\n c")
    }

    /// "One place only" is left out, and only beside a change, where it is known to say that. Everything else stays.
    @Test func whereAChangeIsMadeIsSaidInWords() throws {
        func parts(_ input: String, _ name: String = "change") throws -> ChoicePart? {
            let all = ChoicePart.parts(of: try #require(AgentChoice(Self.permission([("file", "a"), (name, "+ 1"), ("input", input)]))))
            return all.count == 2 ? nil : all.last
        }
        #expect(try parts("replace_all: false") == nil && parts("replace_all: true") == .everywhere)
        for other in ["replace_all: \"false\"", "replace_all: false ", "replace_all: 0", "dry_run: false"] { #expect(try parts(other) == .input(other)) }
        for all in ["replace_all: false", "replace_all: true"] { #expect(try parts(all, "command") == .input(all)) }
    }

    /// Beside a warning nothing is put forward: the no comes first.
    @Test func aWarningPutsTheNoFirst() throws {
        func order(_ findings: [JSONObject]) throws -> [AgentChoice.Decision.Role] {
            var o = Self.permission([("command", "x")])
            o["decisions"] = [["id": "d0", "label": "No", "role": "deny"], ["id": "d1", "label": "Always", "role": "allow_always"],
                              ["id": "d2", "label": "Once", "role": "allow"]] as [JSONObject]
            o["summary"] = ["text": "Run it", "findings": findings] as JSONObject
            return ChoiceSheet.order(try #require(AgentChoice(o))).map(\.role)
        }
        #expect(try order([]) == [.allow, .allowAlways, .deny])
        #expect(try order([["name": "deletes_outside", "text": "Deletes outside pteron"]]) == [.deny, .allow, .allowAlways])
        #expect(try order([["name": "new", "text": "Something new"]]) == [.deny, .allow, .allowAlways])
    }
}

/// One answer to one request: how often it leaves, and what is written down of it.
@MainActor
struct ChoiceAnswersTests {
    private let studio = UUID()

    /// The way to Beacon, with its next replies in order.
    @MainActor
    final class Line {
        // `@unchecked`: an immutable JSON value on its way through a continuation.
        struct Reply: @unchecked Sendable { var value: Result<JSONObject, HelperFailure>? }
        var replies: [Result<JSONObject, HelperFailure>?]
        var sent: [(id: String, action: String, answer: String)] = []
        /// What was on the disk as each left.
        var written: [String] = []
        var held: CheckedContinuation<Reply, Never>?
        var holds = false
        let file: URL

        init(_ replies: [Result<JSONObject, HelperFailure>?] = [], file: URL) {
            self.replies = replies
            self.file = file
        }

        var send: ChoiceAnswers.Send {
            { id, action, answer, mayLeave in
                guard mayLeave() else { return nil }
                self.sent.append((id, action, answer))
                self.written.append((try? String(contentsOf: self.file, encoding: .utf8)) ?? "")
                // Only the first is held: a second one must fail its test, not wait for ever.
                if self.holds, self.held == nil { return await withCheckedContinuation { self.held = $0 }.value }
                return self.replies.isEmpty ? .success(["result": "sent"]) : self.replies.removeFirst()
            }
        }
    }

    private func file() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("choice-answers-\(UUID().uuidString).json") }
    private func fail(_ code: String, neverSent: Bool = false) -> Result<JSONObject, HelperFailure> {
        .failure(HelperFailure(code: code, message: "", neverSent: neverSent))
    }
    private func choice(_ command: String = "npm test") throws -> AgentChoice { try #require(AgentChoice(AgentChoiceTests.permission([("command", command)]))) }

    @Test func eachReplyMeansOneThing() {
        func end(_ r: Result<JSONObject, HelperFailure>?) -> ChoiceEnd { ChoiceAnswers.end(of: r) }
        #expect(end(.success(["result": "sent"])) == .sent && end(.success(["result": "ended"])) == .ended)
        #expect(end(nil) == .unreached && end(fail("client", neverSent: true)) == .unreached && end(fail("busy")) == .unreached)
        #expect(end(fail("not_allowed")) == .notAllowed)
        for code in ["bad_request", "not_registered", "not_available", "not_supported"] { #expect(end(fail(code)) == .onlyInPane, "\(code)") }
        // Whatever isn't known for certain may have arrived.
        for r in [.success(["result": "unsure"]), .success([:]), .success(["result": "later"]), fail("client"), fail("timeout"), fail(""), fail("internal")] {
            #expect(end(r) == .unsure, "\(r)")
        }
    }

    /// Hazard 12, cut before it left: the same try goes again, and only because the person asked.
    @Test func whatNeverLeftGoesAgainAsTheSameTry() async throws {
        let file = file(), line = Line([nil, fail("client", neverSent: true), fail("busy")], file: file), answers = ChoiceAnswers(file: file), choice = try choice()
        defer { try? FileManager.default.removeItem(at: file) }
        for _ in 0..<3 { #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send) == .unreached) }
        #expect(line.sent.count == 3, "never by itself")
        #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send) == .sent)
        #expect(Set(line.sent.map(\.action)).count == 1 && line.sent[0].action.count == 32)
        #expect(line.sent[0].action.allSatisfy { "0123456789abcdef".contains($0) })
        // Answered: nothing leaves any more, whatever it is.
        for id in ["d0", "d1"] { #expect(await answers.answer(.decision(id), to: choice, on: studio, send: line.send) == .answered) }
        #expect(line.sent.count == 4)
    }

    /// A request that Beacon doesn't know was not answered by this phone, also when it is tried again.
    @Test func aRequestThatIsGoneIsNotCalledAnswered() async throws {
        let file = file(), gone = Result<JSONObject, HelperFailure>.success(["result": "ended"]), choice = try choice()
        let line = Line([gone, gone], file: file), answers = ChoiceAnswers(file: file)
        defer { try? FileManager.default.removeItem(at: file) }
        for _ in 0..<2 { #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send) == .ended) }
    }

    /// The app locked after the person's tap, and may be open again by the time the answer could leave. Its
    /// sheet, or its notification, need not be there any more.
    @Test func aLockEndsAnAnswerThatHasntLeft() async throws {
        let file = file(), line = Line(file: file), answers = ChoiceAnswers(file: file), choice = try choice()
        defer { try? FileManager.default.removeItem(at: file) }
        var locks = 3
        answers.locks = { locks }
        let late: ChoiceAnswers.Send = { id, action, answer, mayLeave in
            locks += 1
            return await line.send(id, action, answer, mayLeave)
        }
        #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: late) == .unreached)
        #expect(line.sent.isEmpty)
        // The person sends it again.
        #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send) == .sent)
        #expect(line.sent.count == 1)
    }

    /// Another decision after one that never left is another try: Beacon takes one id for one answer.
    @Test func anotherAnswerIsAnotherTry() async throws {
        let file = file(), line = Line([fail("busy"), fail("busy")], file: file), choice = try choice()
        defer { try? FileManager.default.removeItem(at: file) }
        _ = await ChoiceAnswers(file: file).answer(.decision("d0"), to: choice, on: studio, send: line.send)
        // Also after a new launch: the same decision has the same id, the other a new one.
        _ = await ChoiceAnswers(file: file).answer(.decision("d0"), to: choice, on: studio, send: line.send)
        #expect(await ChoiceAnswers(file: file).answer(.decision("d1"), to: choice, on: studio, send: line.send) == .sent)
        #expect(line.sent[0].action == line.sent[1].action && line.sent[2].action != line.sent[0].action)
    }

    /// Hazard 12, cut after it left: never again, by nobody, also after a new launch.
    @Test func whatMayHaveArrivedIsNeverSentAgain() async throws {
        for reply in [fail("client"), fail("timeout"), .success(["result": "unsure"])] {
            let file = file(), line = Line([reply], file: file), answers = ChoiceAnswers(file: file), choice = try choice()
            defer { try? FileManager.default.removeItem(at: file) }
            #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send) == .unsure)
            for again in [answers, ChoiceAnswers(file: file)] {
                for id in ["d0", "d1"] { #expect(await again.answer(.decision(id), to: choice, on: studio, send: line.send) == .unsure) }
            }
            #expect(line.sent.count == 1)
        }
    }

    /// The app ends between the send and its reply.
    @Test func aLaunchAfterTheAppEndedKnowsThatOneLeft() async throws {
        let file = file(), line = Line(file: file), choice = try choice()
        defer { try? FileManager.default.removeItem(at: file) }
        line.holds = true
        let first = Task { await ChoiceAnswers(file: file).answer(.decision("d0"), to: choice, on: studio, send: line.send) }
        try #require(await eventually { line.held != nil })
        #expect(await ChoiceAnswers(file: file).answer(.decision("d0"), to: choice, on: studio, send: line.send) == .unsure)
        #expect(line.sent.count == 1)
        line.held?.resume(returning: .init(value: .success(["result": "sent"])))
        #expect(await first.value == .sent)
    }

    /// The sheet and the notification at the same moment.
    @Test func twoAtOnceSendOne() async throws {
        let file = file(), line = Line(file: file), answers = ChoiceAnswers(file: file), choice = try choice()
        defer { try? FileManager.default.removeItem(at: file) }
        line.holds = true
        let first = Task { await answers.answer(.decision("d1"), to: choice, on: studio, send: line.send) }
        try #require(await eventually { line.held != nil })
        #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send) == .unsure)
        line.held?.resume(returning: .init(value: .success(["result": "sent"])))
        #expect(await first.value == .sent && line.sent.count == 1)
    }

    /// Hazards 12 and 15: the id is on the disk before anything leaves, and nothing of the request or of the
    /// person's own words ever is.
    @Test func theFileHasTheIdFirstAndNoWords() async throws {
        let file = file(), line = Line([fail("busy")], file: file), answers = ChoiceAnswers(file: file)
        defer { try? FileManager.default.removeItem(at: file) }
        _ = await answers.answer(.decision("d0"), to: try choice("curl -H token-in-command"), on: studio, send: line.send)
        let question = try #require(AgentChoice(AgentChoiceTests.question(["id": "0000000000000001"])))
        _ = await answers.answer(.answers([.init(question: "q0", text: "words-of-mine")]), to: question, on: studio, send: line.send)
        #expect(line.written.count == 2)
        for (written, sent) in zip(line.written, line.sent) { #expect(written.contains(sent.action) && written.contains(sent.id) && written.contains("sending")) }
        let end = try String(contentsOf: file, encoding: .utf8)
        for word in ["token-in-command", "words-of-mine", "curl", "codex"] { #expect(!(line.written.joined() + end).contains(word), "\(word)") }
    }

    @Test func whatCantBeWrittenDownIsNotSent() async throws {
        // A folder where the file should be.
        let file = file(), line = Line(file: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await ChoiceAnswers(file: file).answer(.decision("d0"), to: try choice(), on: studio, send: line.send) == .onlyInPane)
        #expect(line.sent.isEmpty)
    }

    @Test func oneThatMayNotLeaveStaysAndCanBeSentLater() async throws {
        let file = file(), line = Line(file: file), answers = ChoiceAnswers(file: file), choice = try choice()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await answers.answer(.decision("d0"), to: choice, on: studio, mayLeave: { false }, send: line.send) == .unreached)
        #expect(line.sent.isEmpty)
        // Another computer's request with the same id is another request.
        #expect(await answers.answer(.decision("d0"), to: choice, on: UUID(), send: line.send) == .sent)
        #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send) == .sent)
    }

    @Test func theNewestAreKept() async throws {
        let file = file(), line = Line(file: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let answers = ChoiceAnswers(file: file) { time }
        for n in 0..<(ChoiceAnswers.memory + 5) {
            time += 1
            let choice = try #require(AgentChoice(AgentChoiceTests.permission(id: String(format: "%016x", n))))
            _ = await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send)
        }
        let kept = try JSONDecoder().decode([String: ChoiceAnswers.Entry].self, from: Data(contentsOf: file))
        #expect(kept.count == ChoiceAnswers.memory && kept["\(studio.uuidString)|\(String(format: "%016x", ChoiceAnswers.memory + 4))"] != nil)
    }

    /// The text of an answer that didn't leave goes with the record of its request.
    @Test func whatDidNotLeaveIsForgottenWithItsRecord() async throws {
        let file = file(), count = ChoiceAnswers.memory + 5, line = Line(Array(repeating: nil, count: count), file: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let answers = ChoiceAnswers(file: file) { time }
        for n in 0..<count {
            time += 1
            let choice = try #require(AgentChoice(AgentChoiceTests.permission(id: String(format: "%016x", n))))
            #expect(await answers.answer(.decision("d0"), to: choice, on: studio, send: line.send) == .unreached)
        }
        let kept = try JSONDecoder().decode([String: ChoiceAnswers.Entry].self, from: Data(contentsOf: file))
        #expect(kept.count == ChoiceAnswers.memory && Set(answers.unsent.keys) == Set(kept.keys))
    }
}
