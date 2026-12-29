import CryptoKit
import Foundation
import Testing
@testable import Pteron

/// One command on the sheet: what is signed is what is on screen, every approval takes its own Face ID, and
/// only the computer's sealed word says that something runs. Every command here is made up.
@MainActor
struct RootLookTests {
    private func world() async throws -> RootWorld {
        let w = RootWorld()
        try await w.paired()
        return w
    }

    // MARK: What is signed

    @Test func whatIsSignedIsWhatIsOnTheSheet() async throws {
        let w = try await world(), look = await w.look("systemctl restart nginx.service")
        let shown = try #require(look.request)
        #expect(shown.line == "systemctl restart nginx.service" && look.phase == .asking(shown, problem: nil))
        w.keys.answers = [.success(())]
        look.approve()
        await look.work?.value
        // The text is read from the very bytes whose identity was signed.
        #expect(try RootRequest(shown.bytes) == shown)
        #expect(w.keys.signed == [Data("pteron-root-approve-v1\n".utf8) + Data(SHA256.hash(data: Data("pteron-root-request-v1\n".utf8) + shown.bytes))])
        #expect(w.computer.approvals == [shown.identity] && look.phase == .ended(.running))
    }

    /// Hazard 16: a request that comes while the sheet is up changes nothing on it, and isn't what a tap approves.
    @Test func newerRequestWaits() async throws {
        let w = try await world(), look = await w.look("apt-get update", id: Data(repeating: 1, count: 32))
        let first = try #require(look.request)
        w.computer.request = RootFixture.request(["apt-get", "remove", "-y", "nginx"], id: Data(repeating: 2, count: 32))
        look.start()
        look.tryAgain()
        await w.settle()
        #expect(look.request == first)
        w.keys.answers = [.success(())]
        look.approve()
        await look.work?.value
        // Its approval names the first one, and does nothing to the newer.
        #expect(w.keys.signed == [RootWire.approval(first.identity)] && w.computer.approvals.isEmpty && w.computer.request != nil)
        #expect(look.phase == .ended(.unsure))
    }

    // MARK: Taps

    /// Hazard 15: a touch meant for what was there before.
    @Test func aTapAsTheSheetAppearsApprovesNothing() async throws {
        let w = try await world()
        w.computer.request = RootFixture.request(["apt-get", "update"])
        let look = w.plainLook()
        look.start()
        await look.work?.value
        w.now += .seconds(5)
        look.approve()
        look.deny()
        #expect(look.request != nil && w.keys.proofs.isEmpty, "still on its way up")
        look.cameUp()
        w.now += .milliseconds(499)
        look.approve()
        look.deny()
        #expect(w.keys.proofs.isEmpty && w.computer.heard.count == 1)
        look.moved()
        w.now += .milliseconds(499)
        look.approve()
        #expect(w.keys.proofs.isEmpty)
        w.now += .milliseconds(1)
        look.approve()
        look.approve()
        #expect(w.keys.proofs.count == 1 && look.isProving)
    }

    // MARK: Face ID

    @Test func everyApprovalAsksAnew() async throws {
        let w = try await world()
        for n in 1...3 {
            let look = await w.look(id: Data(repeating: UInt8(n), count: 32))
            w.keys.answers = [.success(())]
            look.approve()
            await look.work?.value
            #expect(look.phase == .ended(.running))
            // Its own question, and nothing of it is left to use.
            #expect(w.keys.proofs.count == n && w.keys.proofs.allSatisfy(\.ended))
        }
        #expect(Set(w.keys.proofs.map(ObjectIdentifier.init)).count == 3)
    }

    /// Hazard 17. The answer that still comes counts for nothing, whatever it says.
    @Test(arguments: ["left", "closed", "locked", "late"]) func whatEndsFaceIDEndsTheApproval(_ how: String) async throws {
        let w = try await world(), look = await w.look()
        look.approve()
        await w.settle()
        #expect(look.isProving && w.keys.isAsking)
        switch how {
        case "left": look.left()
        case "closed": look.close()
        case "locked": look.stop()
        default:
            w.now += .seconds(90)
            try await eventually { !look.isProving }
        }
        #expect(w.keys.proofs[0].ended)
        w.keys.answer(.success(()))
        await w.settle()
        #expect(w.computer.approvals.isEmpty && w.computer.heard.count == 1)
        switch how {
        case "left": #expect(look.request != nil, "the command waits for another tap")
        case "late": #expect(look.phase == .ended(.nothing))
        default: #expect(look.phase == .closed)
        }
    }

    /// A call came as Face ID ended: the app isn't in front, so nothing leaves.
    @Test func aSignatureCountsOnlyInFront() async throws {
        let w = try await world(), look = await w.look()
        w.inFront = false
        w.keys.answers = [.success(())]
        look.approve()
        await look.work?.value
        #expect(look.request != nil && !look.isProving && w.computer.approvals.isEmpty)
    }

    /// Face ID passed, and the person left or the app locked before its panel was gone.
    @Test(arguments: [true, false]) func leavingRightAfterFaceIDSendsNothing(_ locks: Bool) async throws {
        let w = try await world(), look = await w.look()
        w.whileReturning = { locks ? look.stop() : look.left() }
        w.keys.answers = [.success(())]
        look.approve()
        await look.work?.value
        #expect(w.computer.approvals.isEmpty && w.computer.heard.count == 1 && (look.request == nil) == locks)
    }

    @Test func whyThereIsNoSignatureIsSaid() async throws {
        let w = try await world(), look = await w.look(), request = try #require(look.request)
        for (failure, problem) in [(RootSignFailure.cancelled, nil), (.unavailable, "Face ID isn't available right now.")] as [(RootSignFailure, String?)] {
            w.keys.answers = [.failure(failure)]
            w.now += .seconds(1)
            look.approve()
            await look.work?.value
            #expect(look.phase == .asking(request, problem: problem))
        }
        // A new face: the key is of no use any more, so nothing here can be tried again.
        w.keys.answers = [.failure(.changed)]
        w.now += .seconds(1)
        look.approve()
        await look.work?.value
        #expect(look.phase == .ended(.changed("Face ID")) && look.request == nil && w.computer.approvals.isEmpty)
        #expect(RootEnd.changed("Face ID").text("studio") == "Face ID changed. Pair again at the computer.")
    }

    @Test func whatAnErrorOfFaceIDMeans() {
        func read(_ code: Int, _ isSame: Bool? = true, _ domain: String = "com.apple.LocalAuthentication") -> RootSignFailure {
            FaceProof.failure(NSError(domain: domain, code: code), isSame: isSame)
        }
        #expect([-1, -2, -3, -4, -9].allSatisfy { read($0) == .cancelled })
        #expect(read(-6) == .unavailable && read(-8) == .unavailable && read(-7) == .changed && read(-5) == .changed)
        #expect(read(-3, false, "CryptoTokenKit") == .changed && read(-3, true, "CryptoTokenKit") == .unavailable && read(-3, nil, "CryptoTokenKit") == .unavailable)
    }

    // MARK: The end of the time

    @Test func aRequestThatEndedCantBeApproved() async throws {
        let w = try await world(), look = await w.look()
        w.now += .seconds(90)
        look.approve()
        #expect(w.keys.proofs.isEmpty)
        try await eventually { look.phase == .ended(.nothing) }
        #expect(RootEnd.nothing.text("Studio") == "Nothing waits on Studio any more." && w.settled == 1)
        // Late from the start.
        let later = w.plainLook()
        w.computer.request = nil
        later.start()
        await later.work?.value
        #expect(later.phase == .ended(.nothing))
    }

    // MARK: How it ends

    /// Hazard 18. "Not known" never becomes "not run", and never leads to a second approval.
    @Test(arguments: ["started", "not run", "empty", "lost", "forged", "another word", "gone", "unsent"]) func onlyTheSealedWordSaysWhatHappened(_ how: String) async throws {
        let w = try await world(), look = await w.look(), request = try #require(look.request)
        let stranger = P256.KeyAgreement.PrivateKey(), phone = try #require(w.computer.paired), computer = w.computer
        switch how {
        case "not run": computer.word = 2
        case "empty": computer.word = nil
        case "lost": computer.losesAnswers = true
        case "forged": computer.forges = { _, _ in computer.seal([1, 2], .word, about: request.identity, to: phone, from: stranger) }
        case "another word": computer.forges = { _, _ in computer.seal([1, 2], .word, about: Data(count: 32), to: phone) }
        case "gone": computer.codes = ["nothing_waits"]
        case "unsent": computer.codes = ["unsent"]
        default: break
        }
        w.keys.answers = [.success(()), .success(())]
        look.approve()
        await look.work?.value
        let end: RootEnd = switch how {
        case "started": .running
        case "not run": .notRun
        default: .unsure
        }
        #expect(look.phase == .ended(end))
        w.now += .seconds(2)
        look.approve()
        look.deny()
        look.tryAgain()
        await w.settle()
        #expect(w.keys.signed.count == 1 && w.computer.heard.count == 2, "nothing goes a second time")
        #expect(RootCopy.unsure == "Couldn't confirm. Look in the pane.")
    }

    @Test func theTimeWasOverIsSaidOnlyWhenItWas() async throws {
        let w = try await world(), look = await w.look()
        w.computer.word = 2
        w.computer.onMessage = { if case .approve = $0 { w.now += .seconds(95) } }
        w.keys.answers = [.success(())]
        look.approve()
        await look.work?.value
        #expect(look.phase == .ended(.late) && RootEnd.late.text("studio") == "Not run: the time was over." && RootEnd.notRun.text("studio") == "Not run.")
    }

    /// Beacon says that it passed nothing on: the same bytes go again, until the time is over. Then nobody knows:
    /// a false Beacon passes the approval on and says the same.
    @Test func whatBeaconHeldBackGoesAgainAsItIs() async throws {
        let w = try await world(), look = await w.look()
        w.computer.codes = ["busy", "busy"]
        w.keys.answers = [.success(())]
        look.approve()
        await look.work?.value
        #expect(look.phase == .ended(.running) && w.keys.signed.count == 1)
        #expect(Set(w.computer.heard.dropFirst().map(\.bytes)).count == 1 && w.computer.heard.count == 4)

        let other = await w.look()
        w.computer.codes = Array(repeating: "busy", count: 200)
        w.keys.answers = [.success(())]
        other.approve()
        await other.work?.value
        #expect(other.phase == .ended(.unsure) && w.computer.approvals.count == 1)
    }

    @Test func aDenialIsToldAsItWas() async throws {
        for (code, end) in [("", RootEnd.denied), ("nothing_waits", .nothing), ("timed_out", .denyUnsure)] {
            let w = try await world(), look = await w.look()
            w.computer.codes = [code]
            look.deny()
            await look.work?.value
            #expect(look.phase == .ended(end), "\(code)")
            #expect(w.keys.proofs.isEmpty && w.computer.approvals.isEmpty)
        }
        #expect(RootEnd.denied.text("Studio") == "Denied. Nothing was approved.")
    }

    /// The sheet was closed right after the approval: how it ended is still told. A lock lets nothing
    /// more leave.
    @Test func whatFollowsOnceTheSheetIsGone() async throws {
        let w = try await world(), look = await w.look()
        w.computer.onMessage = { if case .approve = $0 { look.close() } }
        w.keys.answers = [.success(())]
        look.approve()
        await look.work?.value
        #expect(look.phase == .closed && w.late == [.running])

        let locked = await w.look()
        w.computer.codes = ["busy"]
        w.computer.onMessage = { if case .approve = $0 { locked.stop() } }
        w.keys.answers = [.success(())]
        locked.approve()
        await locked.work?.value
        #expect(w.computer.approvals.count == 1 && w.late == [.running, .unsure])
    }

    // MARK: What can't be said in a sentence

    /// It is shown, and can only be denied: neither a tap nor anything else in the app gets it signed.
    @Test func aCommandWithoutASentenceIsNeverSigned() async throws {
        let w = try await world(), look = await w.look("apt-get purge -y nginx")
        let request = try #require(look.request), pairing = try #require(w.center.pairings[w.id])
        #expect(request.line == "apt-get purge -y nginx" && look.takesTouches)
        w.keys.answers = [.success(()), .success(())]
        look.approve()
        await w.settle()
        #expect(!look.isProving && look.request == request && w.keys.proofs.isEmpty)
        #expect(await w.center.sign(request, w.keys.proof(""), pairing) == .failure(.cancelled) && w.keys.signed.isEmpty)
        #expect(w.computer.approvals.isEmpty)
        look.deny()
        await look.work?.value
        #expect(look.phase == .ended(.denied))
    }

    // MARK: Whose request it is

    /// Two computers may call themselves the same. Then the app's own name says which one asks.
    @Test func computersOfTheSameNameAreToldApart() async throws {
        let w = try await world(), other = UUID(), pairing = try #require(w.center.pairings[w.id])
        #expect(w.center.name(w.id, own: "Home Server") == "studio" && w.center.name(other, own: "Attic") == nil)
        let named = { (name: String) in RootPairing(owner: pairing.owner, name: name, computerKey: pairing.computerKey, keys: pairing.keys) }
        try w.center.pairings.put(other, named("Studio"))
        #expect(w.center.name(w.id, own: "Home Server") == "studio (Home Server)" && w.center.name(other, own: "Attic") == "Studio (Attic)")
        try w.center.pairings.put(other, named("desk"))
        #expect(w.center.name(w.id, own: "Home Server") == "studio")
    }

    @Test func anAddressIsNoName() {
        for address in ["100.101.102.103", "fd7a:115c:a1e0::1", "[fd7a:115c:a1e0::1]"] { #expect(RootCopy.asks(address) == "A computer asks for root") }
        for name in ["studio", "10", "box-100.101", "beef"] { #expect(RootCopy.asks(name) == "\(name) asks for root") }
    }

    @Test(arguments: ["another computer", "another account", "another key", "another question", "old pairing", "too old", "no pairing", "another phone", "away"])
    func whatIsNotThisPairingsIsNeverShown(_ how: String) async throws {
        let w = try await world(), computer = w.computer, o = RootFixture.owner, phone = try #require(computer.paired)
        let words = ["apt-get", "update"]
        computer.request = RootFixture.request(words)
        var end = RootLook.Phase.ended(.unread)
        switch how {
        // Sealed as for this pairing, but the request inside names another.
        case "another computer": computer.request = RootFixture.request(words, owner: RootOwner(computer: Data(1..<17), uid: o.uid, account: o.account))
        case "another account": computer.request = RootFixture.request(words, owner: RootOwner(computer: o.computer, uid: 0, account: "root"))
        // Meant for the other phone while a pairing is being changed, or for no phone at all.
        case "another key":
            end = .ended(.notForThisPhone)
            let stranger = P256.KeyAgreement.PrivateKey(), request = RootFixture.request(words)
            computer.forges = { message, _ in
                guard case .ask(let about) = message else { return Data() }
                return computer.seal([0, 90] + request, .request, about: about, to: phone, from: stranger)
            }
        // The answer to an earlier question, kept by a carrier.
        case "another question":
            end = .ended(.notForThisPhone)
            computer.forges = { _, _ in computer.seal([0, 90] + RootFixture.request(words), .request, about: Data(count: 16), to: phone) }
        case "old pairing":
            end = .ended(.notForThisPhone)
            _ = computer.pair(try await w.keys.make())
        case "too old":
            computer.request = RootFixture.request(words, version: [0, 0, 0, 9, 0, 0])
            end = .ended(.tooOld)
        case "no pairing":
            try w.center.forget(w.id)
            end = .ended(.notPaired)
        case "another phone":
            computer.codes = ["not_allowed"]
            end = .ended(.notPaired)
        default:
            computer.codes = Array(repeating: "unsent", count: 200)
            end = .unreached
        }
        let pairing = w.center.pairings[w.id], look = w.plainLook()
        look.cameUp()
        look.start()
        await look.work?.value
        w.now += .seconds(1)
        #expect(look.phase == end && look.request == nil)
        #expect(w.center.pairings[w.id] == pairing, "whatever came, the pairing stays")
        look.approve()
        look.deny()
        #expect(w.keys.proofs.isEmpty && w.keys.signed.isEmpty)
        if how == "away" {
            computer.codes = []
            look.tryAgain()
            await look.work?.value
            #expect(look.request?.line == "apt-get update")
        }
    }

    /// A command that didn't start: its time counts from before the question left.
    @Test func theTimeIsNeverTooLong() async throws {
        let w = try await world()
        w.computer.seconds = 10
        w.computer.onMessage = { _ in w.now += .seconds(8) }
        let look = await w.look()
        #expect(look.request != nil)
        w.now += .seconds(1)
        look.approve()
        #expect(w.keys.proofs.isEmpty)
        try await eventually { look.phase == .ended(.nothing) }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<2000 where !condition() { try await Task.sleep(for: .milliseconds(1)) }
        #expect(condition())
    }
}
