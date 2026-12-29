import Foundation
import GlanceModel
import Observation

/// The kinds of computer there is a root program for, in Beacon's words.
enum RootArch: String, CaseIterable, Sendable {
    case x86 = "x86_64", arm = "aarch64"
}

/// The lines that a person runs at the computer. Everything in them was put into this app when it was
/// built: nothing comes from a computer, and nothing here runs them.
enum RootProgram {
    static let version = "1.0.0"
    /// The SHA-256 of each published file (`Root/dist/build.txt`, docs/release.md). Without its hash a program
    /// is offered to nobody.
    static let hashes: [RootArch: String] = [
        .x86: "1488bab6e4f9fd5539ca9005aa3e442b2aca494998ec9d42b9c664b2bb7797e3",
        .arm: "5baeb51eb87a7ad5b7b197d3f0774a8bae8354eaa9e059e952a1ae8f453d970f",
    ]

    static func download(_ arch: RootArch) -> String {
        "curl -fLO https://github.com/theabecaster/rexduo/releases/download/root-v\(version)/\(file(arch))"
    }

    /// `Root/setup.txt`, with the file's name and hash in it.
    static func install(_ arch: RootArch, hash: String) -> String {
        #"/usr/bin/sudo -k /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root ACCOUNT="$(/usr/bin/id -u)" /bin/sh -c 'trap : INT HUP TERM; umask 077; d=$(mktemp -d /root/pteron.XXXXXX) && cp "$0" $d/p && cd $d && echo "\#(hash)  p" | sha256sum -c --quiet && chmod 700 p && ./p install; e=$?; rm -r $d; exit $e' "$PWD/\#(file(arch))""#
    }

    /// For a computer that is paired already: there the install line only updates the program and pairs nobody.
    /// `Root/src/setup.rs` prints the same line.
    static let pair = "sudo /opt/pteron-root/bin/pteron-root pair"
    static let remove = "sudo /opt/pteron-root/bin/pteron-root remove"

    private static func file(_ arch: RootArch) -> String { "pteron-root-\(arch.rawValue)" }
}

/// The words of the setup.
enum RootSetupCopy {
    static let title = "Approve Root Commands"
    static let plainTerminal = "Use a plain terminal on the computer itself, or SSH from a computer you trust. Rex and tmux don't work for this."
    static let check = "Before you run the second one, check that all of it is the same as here."
    static let thenPair = "If it says that no other iPhone was paired, run this too:"
    static let tellAgents = "Tell your agents to use `pteron-sudo`. Add this to their instructions:"
    /// Copied as it is. The program at the computer says the same words.
    static let instructions = """
    When a command needs root, use "pteron-sudo" instead of "sudo", with a time limit of 10 minutes. It asks the person on their iPhone. \
    It works for package installs and services. If it is refused, don't try again: tell the person. It prints a request number first. \
    If your time limit ended the call, don't run it again: run "pteron-sudo --result <number>".
    """
    static let tooMany = "Too many tries. Wait 10 minutes, then try again."
    /// The program there may not reach this computer's Beacon. Only its terminal knows why.
    static func silent(_ computer: String) -> String {
        "\(computer) didn't answer within 5 minutes. Nothing was paired here. Its terminal may say why."
    }
    static func lost(_ computer: String) -> String { "The last answer from \(computer) got lost. Pair it again." }
    static let late = "It took longer than 5 minutes. Nothing was paired here."
    /// The digits were on screen, so the computer may have taken them: its word can get lost, and it says it
    /// only once.
    static func unheard(_ computer: String) -> String { "\(computer) didn't confirm in time. If it says that it is paired, pair it again." }
    static let broke = "The connection broke. Nothing was paired here."
    static let other = "Something else answered in the computer's place. Nothing was paired here."
    /// Whoever carries the messages can pair a phone of its own meanwhile, if the person types its digits.
    static func another(_ computer: String) -> String { "If \(computer) says “Paired with your iPhone”, run `remove` there:" }
    static let digits = "This screen will show eight digits. Type only those, never digits from a notification or another program."
    static let otherPhone = "Another phone is being paired with it now, or this one isn't signed up there."
    static let notSaved = "The pairing couldn't be saved. Try again."
    static let remove = "To remove the program from the computer, run this there:"

    static func about(_ computer: String, _ method: String) -> [String] {
        ["Agents on \(computer) can ask to install packages and restart services. You see each command here, and \(method) lets it run once.",
         "An approved command gets full control of \(computer). Approve only what you understand.",
         "\(computer) may ask for your password during setup."]
    }

    /// Nothing else can approve a command. `refused`: Face ID or Touch ID is there, and turned off for the app.
    static func noBiometry(_ method: String, refused: Bool) -> String {
        refused ? "\(method) is off for \(Brand.appName). Turn it on in iOS Settings first."
            : "Set up \(method) on this \(DeviceWord.current) first."
    }
    /// A command could then never be shown here.
    static func off(_ computer: String) -> String { "Notifications from \(computer) are off on this \(DeviceWord.current). Turn them on first." }
    static func runTitle(_ computer: String) -> String { "Run These on \(computer)" }
    static func waiting(_ computer: String) -> String { "Waiting for \(computer)…" }
    static func proof(_ method: String) -> String { "Confirm with \(method)" }
    static func answered(_ computer: String) -> String { "\(computer) answered. Confirm that it is you who pairs it." }
    static func reason(_ computer: String) -> String { "Pair \(computer) for root commands" }
    static func typeThis(_ computer: String) -> String { "Type This on \(computer)" }
    static func question(_ computer: String) -> String { "Does \(computer) say “Paired with your iPhone”?" }
    static func refused(_ computer: String) -> String { "Nothing was paired here. Run `remove` on \(computer)." }
    static func paired(_ computer: String) -> String { "\(computer) Is Paired" }
    static func forgetTitle(_ computer: String) -> String { "Forget \(computer)?" }
    static func forgetMessage(_ computer: String) -> String {
        "\(computer) can't ask this \(DeviceWord.current) for root any more. The program stays there until you remove it."
    }
}

/// One pairing with one computer, from its first screen to its last (docs/root-commands.md, Pairing). A tap
/// on Continue answers one commitment of the computer's and no other: a carrier that breaks off and starts
/// again gets nothing without another tap. Nothing is stored before the person says that the computer says so
/// too, and the pairing there was until then stays as it is.
@MainActor
@Observable
final class RootSetup {
    enum Phase: Equatable {
        /// `another`: the computer may have been paired with somebody else's phone meanwhile.
        case about(problem: String?, another: Bool = false)
        /// The lines are on screen, and the computer is asked every two seconds.
        case waiting
        /// It answered. `isAsking`: Face ID is up.
        case confirming(isAsking: Bool, problem: String?)
        case digits(String)
        case question(String)
        case refused
        case paired(problem: String?)
    }

    /// Everything of one attempt. It is dropped with it.
    private struct Attempt {
        let number: Int
        var until: ContinuousClock.Instant
        var offer: RootOffer?
        var exchange = Data()
        var keys: RootKeyPair?
    }

    let id: UUID
    let computer: String
    let arch: RootArch?
    /// Nil where there is nothing to install: the pairing can only be forgotten.
    let lines: (download: String, install: String)?
    private(set) var phase: Phase
    @ObservationIgnored private let center: RootCenter
    @ObservationIgnored private let method: @MainActor () -> String
    @ObservationIgnored private let isInFront: @MainActor () async -> Bool
    @ObservationIgnored private let isOff: @MainActor () -> Bool
    @ObservationIgnored private let biometry: @MainActor () -> LockMethod
    /// Why this phone can't approve anything, as of the last look (`looked`).
    private var noBiometry: String?
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var proof: (any RootProof)?
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    @ObservationIgnored private var still: ContinuousClock.Instant?
    @ObservationIgnored private var isOpen = false

    /// Without an end for this long, an attempt is over. Counted anew once the computer has answered.
    static let limit = Duration.seconds(300)
    static let again = Duration.seconds(2)

    init(id: UUID, computer: String, arch: RootArch?, hashes: [RootArch: String] = RootProgram.hashes, center: RootCenter,
         method: @escaping @MainActor () -> String = { LockMethod.biometryName() }, biometry: @escaping @MainActor () -> LockMethod = { .read() }, isOff: @escaping @MainActor () -> Bool = { false },
         isInFront: @escaping @MainActor () async -> Bool) {
        self.id = id
        self.computer = computer
        self.arch = arch
        self.center = center
        self.method = method
        self.isInFront = isInFront
        self.isOff = isOff
        self.biometry = biometry
        lines = arch.flatMap { arch in hashes[arch].map { (RootProgram.download(arch), RootProgram.install(arch, hash: $0)) } }
        phase = center.pairings[id] == nil ? .about(problem: nil) : .paired(problem: nil)
        looked()
    }

    var methodName: String { method() }
    /// The computer's notifications are turned off on this phone, so it would never be asked.
    var notificationsAreOff: Bool { isOff() }
    /// What the person has to do on this phone before anything is run at the computer. No Continue until then.
    var first: String? { isOff() ? RootSetupCopy.off(computer) : noBiometry }

    /// Read when the setup is made, on each return and at each start: it may have changed in iOS Settings.
    func looked() {
        noBiometry = switch biometry() {
        case .faceID, .touchID, .opticID: nil
        case .passcode(let refused): RootSetupCopy.noBiometry(refused ?? method(), refused: refused != nil)
        case .none: RootSetupCopy.noBiometry(method(), refused: false)
        }
    }

    /// Buttons that appear by themselves take a touch only after a moment.
    func moved() { still = center.now() }
    var takesTouches: Bool { still.map { center.now() - $0 >= ChoiceLook.stillness } ?? false }

    /// The sheet is on screen, until `close`.
    func opened() {
        guard !isOpen else { return }
        isOpen = true
        center.setupOpened()
    }

    // MARK: The attempt

    /// Continue, and Pair Again: one tap, one attempt.
    func start() {
        looked()
        guard lines != nil, first == nil else { return }
        switch phase {
        case .about, .paired, .refused: break
        default: return
        }
        guard center.mayStart(id) else { return phase = .about(problem: RootSetupCopy.tooMany) }
        attempts += 1
        let mine = attempts
        attempt = Attempt(number: mine, until: center.now() + Self.limit)
        phase = .waiting
        work = Task { await run(mine) }
    }

    private func isCurrent(_ mine: Int) -> Bool { attempt?.number == mine }

    private func fail(_ why: String, another: Bool = false) {
        dropProof()
        attempt = nil
        phase = .about(problem: why, another: another)
    }

    /// One message, sent again only while Beacon says that it passed nothing on. Nil once the attempt is over.
    private func send(_ message: RootMessage, _ mine: Int) async -> RootReply? {
        while isCurrent(mine) {
            let reply = await center.carry(id, message) { self.isCurrent(mine) }
            guard isCurrent(mine) else { return nil }
            guard reply == .failed("busy"), !isLate else { return reply }
            await center.pause(.seconds(1))
        }
        return nil
    }

    private var isLate: Bool { attempt.map { center.now() >= $0.until } ?? true }

    private func run(_ mine: Int) async {
        guard let commitment = await commitment(mine) else { return }
        attempt?.until = center.now() + Self.limit
        // Only now, so whoever answered couldn't fit anything to them.
        guard let keys = try? await center.keys.make() else {
            if isCurrent(mine) { fail(RootCopy.unavailable(method())) }
            return
        }
        guard isCurrent(mine) else { return }
        let answer = RootMessage.reply(approve: keys.approvePublic, read: keys.readPublic, random: RootCenter.random(32))
        guard let reply = await send(.reply(answer), mine) else { return }
        guard case .message(let bytes) = reply, !bytes.isEmpty else { return fail(Self.why(reply), another: true) }
        guard let offer = try? RootOffer(bytes), offer.commitment == commitment else { return fail(RootSetupCopy.other, another: true) }
        attempt?.offer = offer
        attempt?.exchange = offer.exchange(answer)
        attempt?.keys = keys
        phase = .confirming(isAsking: false, problem: nil)
        moved()
        if await isInFront(), isCurrent(mine), phase == .confirming(isAsking: false, problem: nil) { ask() }
    }

    private func commitment(_ mine: Int) async -> Data? {
        while let reply = await send(.pair, mine) {
            switch reply {
            case .message(let hash) where hash.count == 32: return hash
            case .message(let other) where !other.isEmpty:
                fail(RootSetupCopy.other, another: true)
                return nil
            case .failed("not_allowed"):
                fail(RootSetupCopy.otherPhone, another: true)
                return nil
            // Nobody has started it there yet, or the computer can't be reached for a moment.
            default: break
            }
            guard !isLate else {
                fail(RootSetupCopy.silent(computer), another: true)
                return nil
            }
            await center.pause(Self.again)
        }
        return nil
    }

    private static func why(_ reply: RootReply) -> String {
        if case .failed("not_allowed") = reply { RootSetupCopy.otherPhone } else { RootSetupCopy.broke }
    }

    /// Asks for Face ID, for this pairing alone. After a cancel the person can ask again: it is the same
    /// pairing.
    func confirm() {
        guard takesTouches else { return }
        ask()
    }

    private func ask() {
        guard case .confirming(false, _) = phase, let attempt, let keys = attempt.keys else { return }
        guard !isLate else { return fail(RootSetupCopy.late, another: true) }
        let mine = attempt.number, proof = center.keys.proof(RootSetupCopy.reason(computer))
        self.proof = proof
        phase = .confirming(isAsking: true, problem: nil)
        work = Task {
            let signed: Result<Data, RootSignFailure>
            do throws(RootSignFailure) {
                signed = .success(try await center.keys.sign(RootWire.pairing(attempt.exchange), proof, keys))
            } catch {
                signed = .failure(error)
            }
            guard isCurrent(mine), self.proof === proof else { return }
            let inFront = await isInFront()
            guard isCurrent(mine), self.proof === proof else { return }
            dropProof()
            guard !isLate else { return fail(RootSetupCopy.late, another: true) }
            switch signed {
            case .success(let signature) where inFront: await finish(signature, mine)
            case .success, .failure(.cancelled): askAgain(nil)
            case .failure(.unavailable), .failure(.changed): askAgain(RootCopy.unavailable(method()))
            }
        }
    }

    private func askAgain(_ problem: String?) {
        phase = .confirming(isAsking: false, problem: problem)
        moved()
    }

    private func finish(_ signature: Data, _ mine: Int) async {
        guard let reply = await send(.confirm(signature: signature), mine) else { return }
        guard case .message(let answer) = reply, answer.isEmpty, let attempt, let offer = attempt.offer, let keys = attempt.keys else {
            return fail(Self.why(reply), another: true)
        }
        let code = RootWire.code(attempt.exchange)
        let made = RootPairing(owner: offer.owner, name: offer.name, computerKey: offer.key, keys: keys)
        phase = .digits(code)
        var isLost = false
        while let reply = await send(.isPaired, mine) {
            if case .message(let sealed) = reply, center.isPaired(sealed, exchange: attempt.exchange, made) {
                phase = .question(code)
                return moved()
            }
            // It says it once, and is gone after that.
            if isLost, reply == .failed("nothing_waits") { return fail(RootSetupCopy.lost(computer)) }
            isLost = isLost || RootCenter.mayBeLost(reply)
            guard !isLate else { return fail(RootSetupCopy.unheard(computer)) }
            await center.pause(Self.again)
        }
    }

    // MARK: The person's word

    /// Yes: from here on this phone approves for the computer, and only with these keys.
    func yes() {
        guard case .question = phase, takesTouches, let attempt, let offer = attempt.offer, let keys = attempt.keys else { return }
        do {
            try center.pairings.put(id, RootPairing(owner: offer.owner, name: offer.name, computerKey: offer.key, keys: keys))
        } catch {
            return fail(RootSetupCopy.notSaved)
        }
        self.attempt = nil
        phase = .paired(problem: nil)
    }

    func no() {
        guard case .question = phase, takesTouches else { return }
        attempt = nil
        phase = .refused
    }

    func forget() {
        guard case .paired = phase else { return }
        do {
            try center.forget(id)
            phase = .about(problem: nil)
        } catch {
            phase = .paired(problem: RootSetupCopy.notSaved)
        }
    }

    // MARK: The end

    private func dropProof() {
        proof?.end()
        proof = nil
    }

    /// The app went away: Face ID's question goes with it, the attempt doesn't.
    func left() {
        guard case .confirming(true, _) = phase else { return }
        dropProof()
        askAgain(nil)
    }

    /// The screen is gone, and the attempt with it.
    func close() {
        if isOpen { center.setupClosed() }
        isOpen = false
        dropProof()
        attempt = nil
        work?.cancel()
    }

    #if DEBUG
    /// A step for a picture (`-rootDemo`), with nothing behind it.
    func simulate(_ phase: Phase) { self.phase = phase }
    #endif
}
