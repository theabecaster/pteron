import Foundation
import RexKit
import Testing
@testable import Pteron

/// Which questions of other people's runs the phone takes, and what it says about them.
struct OutsideQuestionTests {
    private let desk = UUID(), studio = UUID()
    private let t0 = Date(timeIntervalSinceReferenceDate: 1000)

    private func ask(_ id: String = "1", action: String? = "deploy", kind: String = "input", title: String = "Branch name",
                     seconds: Double = 300, at date: Date? = nil, block: String? = nil) -> PromptRequest {
        var p: JSONObject = ["call_id": id, "timeout_ms": Int(seconds * 1000), "prompt": ["kind": kind, "title": title] as JSONObject]
        if let action { p["action"] = action }
        if let block { p["block_id"] = block }
        return PromptRequest(p, receivedAt: date ?? t0, connectionSerial: 1)!
    }

    private func offers(_ r: PromptRequest, now: Date? = nil, _ change: (inout OutsideQuestion.Situation) -> Void = { _ in }) -> Bool {
        var q = OutsideQuestion(), s = OutsideQuestion.Situation()
        change(&s)
        let took = q.offer(r, server: desk, title: "Deploy", now ?? t0, in: s)
        #expect((q.held != nil) == took)
        return took
    }

    @Test func itTakesOnlyWhatThePersonCanAnswerHereNow() {
        #expect(offers(ask()))
        #expect(offers(ask(kind: "pick")))
        #expect(!offers(ask(kind: "color_wheel")), "a kind from the future")
        #expect(!offers(ask()) { $0.supported = false })
        #expect(!offers(ask()) { $0.isSample = true })
        #expect(!offers(ask()) { $0.inFront = false })
        #expect(!offers(ask()) { $0.asking = true })
        #expect(!offers(ask(seconds: 5)), "no time to answer in")
        #expect(!offers(ask(seconds: 60), now: t0.addingTimeInterval(56)))
    }

    /// A pane does nothing else while it asks, and nobody here ran its action.
    @Test func aPanesOwnQuestionIsLeftToThePane() {
        #expect(!offers(ask(action: "com.superlogical.fs.rename")))
        #expect(!offers(ask(block: "block:1")))
        #expect(!offers(ask(action: nil)), "who asks isn't known")
    }

    @Test func oneAtATimeAndTheNoticeComesAfterTwoSeconds() {
        var q = OutsideQuestion()
        let s = OutsideQuestion.Situation()
        let took1 = q.offer(ask("1"), server: desk, title: "Deploy", t0, in: s)
        #expect(took1)
        #expect(q.noticeDue == t0.addingTimeInterval(2))
        let took2 = q.offer(ask("2", action: "other"), server: studio, title: "Other", t0, in: s)
        #expect(!took2)
        #expect(q.held?.callID == "1")
        q.noticeShown()
        #expect(q.noticeDue == nil && q.held != nil)
        q.drop()
        #expect(q.held == nil)
        let took3 = q.offer(ask("2", action: "other"), server: studio, title: "Other", t0, in: s)
        #expect(took3)
    }

    @Test func aLoopingScriptGetsThreeAMinuteOnEachComputer() {
        var q = OutsideQuestion()
        let s = OutsideQuestion.Situation()
        func take(_ server: UUID, _ after: Double) -> Bool {
            let now = t0.addingTimeInterval(after)
            defer { q.drop() }
            return q.offer(ask(at: now), server: server, title: "Deploy", now, in: s)
        }
        #expect(take(desk, 0) && take(desk, 1) && take(desk, 2))
        #expect(!take(desk, 3))
        #expect(take(studio, 3), "another computer")
        #expect(take(desk, 61))
    }

    @Test func notNowKeepsTheDraftAndQuietsThatActionForTenMinutes() {
        var q = OutsideQuestion()
        let s = OutsideQuestion.Situation()
        let took4 = q.offer(ask(), server: desk, title: "Deploy", t0, in: s)
        #expect(took4)
        q.notNow(.init(text: "fea", checked: []), now: t0)
        #expect(q.held?.callID == "1" && q.draft?.text == "fea" && q.noticeDue == nil, "it stays open")
        q.drop()
        #expect(q.draft == nil)
        func takes(_ action: String, _ server: UUID, _ after: Double) -> Bool {
            var copy = q
            let now = t0.addingTimeInterval(after)
            return copy.offer(ask("2", action: action, at: now), server: server, title: "x", now, in: s)
        }
        #expect(!takes("deploy", desk, 599))
        #expect(takes("deploy", desk, 601))
        #expect(takes("other", desk, 5) && takes("deploy", studio, 5))
    }

    @Test func theWordsAreCleanAndNameTheComputerOnlyWhenAsked() throws {
        let odd = "Branch\n\u{202E}name" + String(repeating: "!", count: 300)
        let p = try #require(PalettePrompt(ask(title: odd), serverID: desk, source: .elsewhere("deploy"), actionTitle: "Deploy"))
        let short = try #require(PalettePrompt(ask(), serverID: desk, source: .elsewhere("deploy"), actionTitle: "Deploy"))
        #expect(OutsideQuestion.notice(short, computer: nil) == "Deploy asks: Branch name")
        #expect(OutsideQuestion.notice(short, computer: "Studio") == "Deploy on Studio asks: Branch name")
        #expect(OutsideQuestion.row(short) == "Answer “Branch name”")
        let text = OutsideQuestion.notice(p, computer: nil)
        #expect(text.hasPrefix("Deploy asks: Branch name!!!") && text.hasSuffix("…") && text.count == "Deploy asks: ".count + 80)
        #expect(OutsideQuestion.ended(short, reason: "answered") == "Answered or cancelled on another device.")
        #expect(OutsideQuestion.ended(short, reason: "timeout") == "That question timed out.")
        #expect(OutsideQuestion.ended(short, reason: "cancelled") == "Deploy stopped asking.")
    }

    @Test func twoComputersMayUseOneCallID() throws {
        let a = try #require(PalettePrompt(ask("1"), serverID: desk, source: .ownRun(1), actionTitle: "x"))
        let b = try #require(PalettePrompt(ask("1"), serverID: studio, source: .ownRun(2), actionTitle: "x"))
        var q = PromptQueue()
        let first = q.add(a), second = q.add(b)
        #expect(first && !second)
        let next = q.remove(b.id, now: t0)
        #expect(next == nil)
        #expect(q.shown?.serverID == desk && q.waiting.isEmpty)
    }

    /// The same computer counts from one again on its next connection.
    @Test func anotherConnectionsCallIsAnotherQuestion() throws {
        var again = ask("1")
        again.connectionSerial = 2
        let old = try #require(PalettePrompt(ask("1"), serverID: desk, source: .ownRun(1), actionTitle: "x"))
        let new = try #require(PalettePrompt(again, serverID: desk, source: .ownRun(1), actionTitle: "x"))
        var q = PromptQueue()
        _ = q.add(new)
        _ = q.remove(old.id, now: t0)
        #expect(q.shown?.id == new.id)
    }
}
