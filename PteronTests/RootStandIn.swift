import CryptoKit
import Foundation
@testable import Pteron

/// Ordinary keys in the place of the enclave's, and Face ID answered by hand.
final class TestRootKeys: RootKeys, @unchecked Sendable {
    final class Proof: RootProof, @unchecked Sendable {
        var ended = false
        func end() { ended = true }
    }

    /// What Face ID says, one for each question. Without one the question stays up until `answer`.
    var answers: [Result<Void, RootSignFailure>] = []
    var proofs: [Proof] = []
    var signed: [Data] = []
    var made = 0
    private var waiting: [CheckedContinuation<Result<Void, RootSignFailure>, Never>] = []

    var isAsking: Bool { !waiting.isEmpty }

    func answer(_ how: Result<Void, RootSignFailure>) {
        let all = waiting
        waiting = []
        for w in all { w.resume(returning: how) }
    }

    func make() async throws -> RootKeyPair {
        made += 1
        return Self.pair(P256.Signing.PrivateKey(), P256.KeyAgreement.PrivateKey())
    }

    static func pair(_ approve: P256.Signing.PrivateKey, _ read: P256.KeyAgreement.PrivateKey) -> RootKeyPair {
        RootKeyPair(approve: approve.rawRepresentation, read: read.rawRepresentation,
                    approvePublic: approve.publicKey.x963Representation, readPublic: read.publicKey.x963Representation)
    }

    func open(_ sealed: Data, info: Data, about: Data, from computer: Data, _ keys: RootKeyPair) throws -> Data {
        try Self.open(sealed, info: info, about: about, from: computer, with: P256.KeyAgreement.PrivateKey(rawRepresentation: keys.read))
    }

    @MainActor func proof(_ reason: String) -> any RootProof {
        let proof = Proof()
        proofs.append(proof)
        return proof
    }

    @MainActor func sign(_ message: Data, _ proof: any RootProof, _ keys: RootKeyPair) async throws(RootSignFailure) -> Data {
        let how = answers.isEmpty ? await withCheckedContinuation { waiting.append($0) } : answers.removeFirst()
        try how.get()
        signed.append(message)
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: keys.approve), let s = try? key.signature(for: message) else { throw .unavailable }
        return s.rawRepresentation
    }
}

/// The root program of a computer with its Beacon in front, as far as a phone can tell (Root/src/attempt.rs,
/// Relay/src/relay/root.rs).
@MainActor
final class RootStandIn {
    private(set) var key = P256.KeyAgreement.PrivateKey()
    var owner = RootFixture.owner
    /// The phone it is paired with.
    private(set) var paired: RootKeyPair?

    /// The command that waits.
    var request: Data?
    var seconds: UInt16 = 90
    /// What an approval leads to; nil for an empty answer.
    var word: UInt8? = 1
    /// Beacon's codes, one for each message that comes, before anything reaches the program.
    var codes: [String] = []
    /// The answer to the next message gets lost on its way back, after the message arrived.
    var losesAnswers = false
    /// Turns an answer into another one.
    var forges: ((RootMessage, Data) -> Data)?
    var onMessage: ((RootMessage) -> Void)?
    private(set) var heard: [RootMessage] = []
    private(set) var approvals: [Data] = []

    // One run of the pairing.
    private(set) var offer: Data?
    private var reply: Data?
    private(set) var isConfirmed = false
    private var isStored = false

    func pair(_ keys: RootKeyPair) -> RootPairing {
        paired = keys
        return RootPairing(owner: owner, name: "studio", computerKey: key.publicKey.x963Representation, keys: keys)
    }

    /// `pteron-root pair`.
    func startPairing() {
        key = P256.KeyAgreement.PrivateKey()
        offer = Data([1]) + owner.computer + RootWire.text("studio") + RootWire.number(owner.uid) + RootWire.text(owner.account)
            + key.publicKey.x963Representation + RootCenter.random(32)
        reply = nil
        isConfirmed = false
        isStored = false
    }

    /// The digits typed at the computer.
    func type(_ digits: String) {
        guard isConfirmed, let exchange, RootWire.code(exchange) == digits else { return }
        isStored = true
    }

    private var exchange: Data? {
        guard let offer, let reply, let o = try? RootOffer(offer) else { return nil }
        return o.exchange(reply)
    }

    func carry(_ message: RootMessage, _ mayLeave: @MainActor () -> Bool) async -> RootReply {
        await Task.yield()
        guard mayLeave() else { return .unsent }
        heard.append(message)
        onMessage?(message)
        if !codes.isEmpty {
            let code = codes.removeFirst()
            if !code.isEmpty { return code == "unsent" ? .unsent : .failed(code) }
        }
        let answer = answer(message)
        if losesAnswers {
            losesAnswers = false
            return .failed("timed_out")
        }
        return answer.map { .message(forges?(message, $0) ?? $0) } ?? .failed("nothing_waits")
    }

    /// Nil: nobody waits for a phone here.
    private func answer(_ message: RootMessage) -> Data? {
        switch message {
        case .ask(let about):
            guard let request, let paired else { return nil }
            return seal([UInt8(seconds >> 8), UInt8(seconds & 255)] + request, .request, about: about, to: paired)
        case .approve(let identity, let signature):
            guard let request, let paired, let r = try? RootRequest(request), r.identity == identity,
                  let key = try? P256.Signing.PublicKey(x963Representation: paired.approvePublic),
                  let s = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
                  key.isValidSignature(s, for: RootWire.approval(identity)) else { return Data() }
            approvals.append(identity)
            self.request = nil
            return word.map { seal([1, $0], .word, about: identity, to: paired) } ?? Data()
        case .deny(let identity):
            guard let request else { return nil }
            if (try? RootRequest(request))?.identity == identity { self.request = nil }
            return Data()
        case .pair:
            guard let offer, let o = try? RootOffer(offer) else { return nil }
            return reply == nil ? o.commitment : Data()
        case .reply(let r):
            guard let offer else { return nil }
            guard reply == nil else { return Data() }
            reply = r
            return offer
        case .confirm(let signature):
            guard let exchange, let reply, let key = try? P256.Signing.PublicKey(x963Representation: reply.dropFirst().prefix(65)),
                  let s = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return nil }
            isConfirmed = key.isValidSignature(s, for: RootWire.pairing(exchange))
            return Data()
        case .isPaired:
            guard isStored, let exchange, let reply else { return offer == nil ? nil : Data() }
            let keys = RootKeyPair(approve: Data(), read: Data(), approvePublic: reply.dropFirst().prefix(65), readPublic: reply.dropFirst(66).prefix(65))
            paired = keys
            return seal([1, 3], .paired, about: exchange, to: keys)
        }
    }

    func seal(_ plain: [UInt8], _ kind: RootWire.Kind, about: Data, to phone: RootKeyPair, from other: P256.KeyAgreement.PrivateKey? = nil,
              owner: RootOwner? = nil) -> Data {
        var padded = RootWire.sized(Data(plain))
        padded += Data(count: (padded.count + 1023) / 1024 * 1024 - padded.count)
        guard let read = try? P256.KeyAgreement.PublicKey(x963Representation: phone.readPublic),
              var sender = try? HPKE.Sender(recipientKey: read, ciphersuite: RootWire.suite, info: RootWire.info(kind, owner ?? self.owner),
                                            authenticatedBy: other ?? key),
              let sealed = try? sender.seal(padded, authenticating: about) else { return Data() }
        return sender.encapsulatedKey + sealed
    }
}

/// The phone's side with a computer that is played. It lives as long as anything that asks it.
@MainActor
final class RootWorld {
    let keys = TestRootKeys(), computer = RootStandIn(), id = UUID()
    let center: RootCenter
    var now = ContinuousClock.now
    var inFront = true
    /// The computer's notifications are off on this phone.
    var isOff = false
    var biometry = LockMethod.faceID
    /// Runs while iOS's panel is on its way out.
    var whileReturning: (() -> Void)?
    /// What is said once the sheet is gone.
    var late: [RootEnd] = []
    var settled = 0

    init(file: URL? = nil) {
        let computer = computer
        center = RootCenter(pairings: RootPairings(file: file), keys: keys) { _, message, mayLeave in await computer.carry(message, mayLeave) }
        center.now = { self.now }
        center.pause = {
            self.now += $0
            // A moment of real time too, so a test that waits gets its looks in between.
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    func paired() async throws {
        try center.pairings.put(id, computer.pair(try await keys.make()))
    }

    /// For what must not happen: as long as it would have taken.
    func quiet() async { try? await Task.sleep(for: .milliseconds(200)) }

    func look(_ command: String = "apt-get install -y ripgrep", id request: Data = Data(32..<64)) async -> RootLook {
        let words = command.split(separator: " ").map(String.init)
        computer.request = RootFixture.request(words, file: "/usr/bin/\(words[0])", id: request)
        let look = plainLook()
        look.cameUp()
        look.start()
        await look.work?.value
        now += .seconds(1)
        return look
    }

    func plainLook() -> RootLook {
        var parts = RootLook.Parts.live(center, id, method: { "Face ID" }, isInFront: {
            self.whileReturning?()
            return self.inFront
        })
        parts.now = { self.now }
        // The clock is moved by hand.
        parts.sleep = { until in while self.now < until, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
        let look = RootLook(computer: "studio", parts: parts)
        look.onLate = { self.late.append($0) }
        look.onSettled = { self.settled += 1 }
        return look
    }

    func setup() -> RootSetup {
        RootSetup(id: id, computer: "Studio", arch: .x86, hashes: [.x86: String(repeating: "ab", count: 32)], center: center,
                  method: { "Face ID" }, biometry: { self.biometry }, isOff: { self.isOff }, isInFront: { self.inFront })
    }
}
