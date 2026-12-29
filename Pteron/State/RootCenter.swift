import CryptoKit
import Foundation
import Observation

/// What this phone knows of a computer it is paired with: whom it belongs to, the name it gave when it was
/// paired, its key, and this phone's two keys for it.
struct RootPairing: Codable, Equatable, Sendable {
    var owner: RootOwner
    var name: String
    var computerKey: Data
    var keys: RootKeyPair
}

/// The pairings, by computer. One file that only this phone can use, readable while it is unlocked and left
/// out of backups. Without a file they are only in memory.
@MainActor
@Observable
final class RootPairings {
    static var standardFile: URL { URL.applicationSupportDirectory.appending(path: "Root/pairings.json") }

    @ObservationIgnored private let file: URL?
    /// Nil until the file was read. Not observed, because the first look at it, from a view too, reads the file.
    @ObservationIgnored private var all: [UUID: RootPairing]?
    /// What views observe in its place.
    private var changes = 0

    init(file: URL?) {
        self.file = file
        if file == nil { all = [:] }
    }

    subscript(_ id: UUID) -> RootPairing? {
        _ = changes
        return read()?[id]
    }

    func others(_ id: UUID) -> [RootPairing] {
        _ = changes
        return (read() ?? [:]).filter { $0.key != id }.map(\.value)
    }

    /// Nil while the file is there and can't be read: that is not the same as no pairing, and nothing is
    /// written over it.
    private func read() -> [UUID: RootPairing]? {
        if let all { return all }
        guard let file else { return nil }
        guard FileManager.default.fileExists(atPath: file.path) else {
            all = [:]
            return all
        }
        guard let data = try? Data(contentsOf: file) else { return nil }
        all = (try? JSONDecoder().decode([UUID: RootPairing].self, from: data)) ?? [:]
        return all
    }

    /// Takes the place of an earlier pairing in one step. Throws with that one still in place.
    func put(_ id: UUID, _ pairing: RootPairing?) throws {
        guard var next = read() else { throw CocoaError(.fileReadNoPermission) }
        guard next[id] != pairing else { return }
        next[id] = pairing
        if let file {
            var folder = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtection])
        }
        all = next
        changes += 1
    }
}

/// What came back for one message, before anything of it is read.
enum RootReply: Equatable, Sendable {
    case message(Data)
    /// Beacon's code. The message may have arrived all the same.
    case failed(String)
    /// It never left: no Beacon there is known to be this phone's, or it was held back.
    case unsent

    init(_ result: Result<[String: Any], HelperFailure>?) {
        switch result {
        case .success(let o): self = (o["message"] as? String).flatMap(RootMessage.read).map(RootReply.message) ?? .failed("")
        case .failure(let f): self = f.neverSent ? .unsent : .failed(f.code)
        case nil: self = .unsent
        }
    }
}

/// Talks with the root programs of the computers this phone is paired with (docs/root-commands.md). Beacon
/// carries the messages and can read none of them, so nothing it says is believed but that nothing waits.
@MainActor
@Observable
final class RootCenter {
    /// Sends one message, once. `mayLeave` is asked as the last thing before it leaves.
    typealias Carrier = @MainActor (UUID, RootMessage, _ mayLeave: @MainActor () -> Bool) async -> RootReply

    let pairings: RootPairings
    @ObservationIgnored let keys: any RootKeys
    @ObservationIgnored var carry: Carrier
    @ObservationIgnored var now: @MainActor () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored var pause: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// How often the app has locked (`AppLock.locks`). A lock ends every answer that hasn't left, whether or not
    /// its sheet still shows.
    @ObservationIgnored var locks: @MainActor () -> Int = { 0 }
    /// The requests this phone has given its answer to, or is giving it now, by their identity. Every window
    /// answers through here, so none is answered twice.
    @ObservationIgnored private var answered: Set<Data> = []
    /// When a pairing with each computer was started.
    @ObservationIgnored private var starts: [UUID: [ContinuousClock.Instant]] = [:]

    /// The setup sheets on screen, in all windows.
    @ObservationIgnored private var setups = 0
    /// A computer is being paired: no notification may come over the screen with the digits.
    var isSettingUp: Bool { setups > 0 }

    /// Beacon is still busy with another message for this long at most.
    static let busyTries = 10
    /// A computer that is only just connecting.
    static let connecting = Duration.seconds(30)

    init(pairings: RootPairings, keys: any RootKeys, carry: @escaping Carrier) {
        self.pairings = pairings
        self.keys = keys
        self.carry = carry
    }

    static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    // MARK: One request

    /// The name that a sheet shows: the one given when the computer was paired. If another computer gave the same
    /// one, with the name it has in the app behind it.
    func name(_ id: UUID, own: String) -> String? {
        pairings[id].map { pairing in
            pairings.others(id).contains { $0.name.caseInsensitiveCompare(pairing.name) == .orderedSame } ? "\(pairing.name) (\(own))" : pairing.name
        }
    }

    /// Asks which command waits there now.
    func read(_ id: UUID) async -> RootRead {
        guard let pairing = pairings[id] else { return .notPaired }
        let start = now()
        var busy = 0
        while true {
            // The time it has left is counted from before the question left, so never too long.
            let asked = now(), about = Self.random(16)
            switch await carry(id, .ask(about: about), { true }) {
            case .message(let sealed) where sealed.isEmpty: return .nothing
            case .message(let sealed):
                // While a pairing is being changed, Beacon asks both phones: this one was for the other. That is
                // no fault, and no reason to give the pairing up.
                guard let plain = open(sealed, .request, about: about, pairing) else { return .notForThisPhone }
                guard let waits = try? RootAsked(plain), waits.request.owner == pairing.owner else { return .unread }
                guard waits.request.version >= RootVersion.oldest else { return .tooOld }
                guard !isAnswered(waits.request) else { return .answered }
                return .asked(waits.request, until: asked + .seconds(waits.seconds))
            case .failed("nothing_waits"): return .nothing
            case .failed("not_allowed"): return .notPaired
            case .failed("busy") where busy < Self.busyTries:
                busy += 1
                await pause(.seconds(1))
            case .unsent where now() - start < Self.connecting: await pause(.milliseconds(500))
            case .failed, .unsent: return .unreached
            }
        }
    }

    func isAnswered(_ request: RootRequest) -> Bool { answered.contains(request.identity) }

    /// Signs the approval of exactly this request, after a Face ID of its own. What the app can't say in a
    /// sentence is never signed, whoever asks: nobody should approve what they can't read.
    func sign(_ request: RootRequest, _ proof: any RootProof, _ pairing: RootPairing) async -> Result<Data, RootSignFailure> {
        guard RootCommand.sentence(request) != nil else { return .failure(.cancelled) }
        do throws(RootSignFailure) {
            return .success(try await keys.sign(RootWire.approval(request.identity), proof, pairing.keys))
        } catch {
            return .failure(error)
        }
    }

    /// Sends one approval, once. Only when Beacon says that it passed nothing on do the same bytes go again.
    func approve(_ id: UUID, _ request: RootRequest, _ signature: Data, mayLeave: @MainActor () -> Bool) async -> RootApproval {
        guard answered.insert(request.identity).inserted else { return .answered }
        let began = locks()
        let end = await send(id, request.identity, signature) { locks() == began && mayLeave() }
        if end == .expired { answered.remove(request.identity) }
        return end
    }

    private func send(_ id: UUID, _ identity: Data, _ signature: Data, mayLeave: @MainActor () -> Bool) async -> RootApproval {
        // Beacon only says that it passed nothing on. Once it had the approval, the command may have run.
        var hasLeft = false
        while true {
            var isHeld = false
            let reply = await carry(id, .approve(identity: identity, signature: signature)) {
                isHeld = !mayLeave()
                return !isHeld
            }
            switch reply {
            case .message(let sealed):
                guard let pairing = pairings[id], let plain = open(sealed, .word, about: identity, pairing) else { return .unsure }
                return switch try? RootWord(plain, .word) {
                case .started: .started
                case .notRun: .notRun
                case .paired, nil: .unsure
                }
            case .failed("busy"):
                hasLeft = true
                guard mayLeave() else { return .unsure }
                await pause(.seconds(1))
            case .unsent where isHeld: return hasLeft ? .unsure : .expired
            case .failed, .unsent: return .unsure
            }
        }
    }

    /// One that may not have arrived can be given again.
    func deny(_ id: UUID, _ request: RootRequest) async -> RootDenial {
        guard answered.insert(request.identity).inserted else { return .answered }
        let end = await sendDenial(id, request.identity)
        if end == .unsure { answered.remove(request.identity) }
        return end
    }

    private func sendDenial(_ id: UUID, _ identity: Data) async -> RootDenial {
        let began = locks()
        for _ in 0..<Self.busyTries {
            switch await carry(id, .deny(identity: identity), { self.locks() == began }) {
            case .message(let answer): return answer.isEmpty ? .denied : .unsure
            case .failed("nothing_waits"): return .nothing
            case .failed("busy"): await pause(.seconds(1))
            case .failed, .unsent: return .unsure
            }
        }
        return .unsure
    }

    /// Whether an answer may have come that got lost on its way: everything but Beacon's own word that there
    /// was none.
    static func mayBeLost(_ reply: RootReply) -> Bool {
        guard case .failed(let code) = reply else { return false }
        return !["nothing_waits", "busy", "not_registered", "not_allowed", "not_available", "not_saved", "bad_request", "not_supported", "refused"]
            .contains(code)
    }

    /// Nil for whatever this phone's own pairing doesn't open.
    private func open(_ sealed: Data, _ kind: RootWire.Kind, about: Data, _ pairing: RootPairing) -> Data? {
        try? keys.open(sealed, info: RootWire.info(kind, pairing.owner), about: about, from: pairing.computerKey, pairing.keys)
    }

    // MARK: Pairing

    func setupOpened() { setups += 1 }
    func setupClosed() { setups -= 1 }

    /// Several tries in a row would let a carrier try as often: five in ten minutes, whatever screen they
    /// come from.
    static let mostStarts = 5
    static let startsWithin = Duration.seconds(600)

    func mayStart(_ id: UUID) -> Bool {
        let recent = (starts[id] ?? []).filter { now() - $0 < Self.startsWithin }
        starts[id] = recent
        guard recent.count < Self.mostStarts else { return false }
        starts[id]?.append(now())
        return true
    }

    /// Whether `sealed` is the computer's word that this very pairing is complete.
    func isPaired(_ sealed: Data, exchange: Data, _ pairing: RootPairing) -> Bool {
        guard let plain = open(sealed, .paired, about: exchange, pairing) else { return false }
        return (try? RootWord(plain, .paired)) == .paired
    }

    /// Deletes this phone's keys for the computer. What the computer still holds is of no use to it then.
    func forget(_ id: UUID) throws { try pairings.put(id, nil) }

    func serverRemoved(_ id: UUID) {
        starts[id] = nil
        try? forget(id)
    }
}
