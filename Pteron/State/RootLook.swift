import Foundation
import GlanceModel
import Observation

/// Every word the app shows about root commands. What an approval means is said here and nowhere else.
enum RootCopy {
    static let menuTitle = "Approve Root Commands…"
    static let approve = "Approve"
    static let deny = "Deny"
    static let warning = "This gives the command full control of"
    static let rest = "What a package or service does then isn't shown here, and other packages may come or go with it."

    static func title(_ computer: String) -> String { "Run This as Root on \(computer)?" }
    static func warning(_ computer: String) -> String { "\(warning) \(computer)." }
    static func askedBy(_ account: String) -> String { "a program running as \(account)" }
    /// The words of iOS's own panel.
    static func reason(_ computer: String) -> String { "Run this command as root on \(computer)" }

    static let unexplained = "\(Brand.appName) can't say what this command does. Update \(Brand.appName), or run it at the computer."

    /// Everything about the start that isn't in the command itself.
    static func facts(_ request: RootRequest) -> [(label: String, value: String)] {
        [("Program", request.file), ("Folder", "/"), ("Input", "none"), ("Asked by", askedBy(request.owner.account))]
    }

    // What came of it.
    static let sent = "Approval sent"
    static let late = "Not run: the time was over."
    static let notRun = "Not run."
    static let unsure = "Couldn't confirm. Look in the pane."
    static func notForThisPhone(_ computer: String) -> String { "Nothing for this \(DeviceWord.current) to approve on \(computer)." }
    /// In another window, or before on this phone. How it ended is told there.
    static let answered = "Already answered. Look in the pane."
    static let unread = "This request can't be read here, so it can't be approved."

    static func running(_ computer: String) -> String { "Running on \(computer)" }
    /// An empty answer also comes for a request that had ended by then, so nothing is said of a pause.
    static let denied = "Denied. Nothing was approved."
    static func denyUnsure(_ computer: String) -> String { "Couldn't reach \(computer). Nothing was approved." }
    static func nothing(_ computer: String) -> String { "Nothing waits on \(computer) any more." }
    static func unreached(_ computer: String) -> String { "Couldn't reach \(computer)." }
    static func tooOld(_ computer: String) -> String { "\(computer)'s root program is too old. Update it at the computer." }
    static func changed(_ method: String) -> String { "\(method) changed. Pair again at the computer." }
    static func unavailable(_ method: String) -> String { "\(method) isn't available right now." }
    static func notPaired(_ computer: String) -> String { "\(computer) isn't paired with this \(DeviceWord.current). Pair again at the computer." }

    /// The notice's words, as in the notification: an IP address is no name.
    static func asks(_ computer: String) -> String { isAddress(computer) ? "A computer asks for root" : "\(computer) asks for root" }

    static func isAddress(_ name: String) -> Bool {
        let bare = name.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var four = in_addr(), six = in6_addr()
        return inet_pton(AF_INET, bare, &four) == 1 || inet_pton(AF_INET6, bare, &six) == 1
    }
}

/// What came back when the computer was asked for the command that waits.
enum RootRead: Equatable, Sendable {
    /// `until`: when it stops waiting, counted from before the question left.
    case asked(RootRequest, until: ContinuousClock.Instant)
    /// This phone has given its answer to it.
    case answered
    case nothing
    case unreached
    /// It doesn't open here. It may be meant for another phone.
    case notForThisPhone
    case unread
    case tooOld
    case notPaired
}

/// How an approval ended. Nothing but the computer's own sealed word says that it runs or doesn't.
enum RootApproval: Equatable, Sendable {
    case started
    case notRun
    case unsure
    /// It never left this phone: the time ran out or the app locked first.
    case expired
    /// This phone has answered it before. Nothing was sent.
    case answered
}

enum RootDenial: Equatable, Sendable {
    case denied, nothing, unsure, answered
}

/// One look at one command that waits, from the tap to the sheet's end (docs/root-commands.md). What it shows
/// is never replaced by another request: what is signed is the identity of the very bytes the text on the
/// sheet was read from. The command is only here, in memory: never written, logged or handed on.
@MainActor
@Observable
final class RootLook {
    enum Phase: Equatable {
        case reading
        case unreached
        case asking(RootRequest, problem: String?)
        /// Face ID is asked.
        case proving(RootRequest)
        case sent
        case denying
        case ended(RootEnd)
        case closed
    }

    /// What it needs of the app. Tests put their own here.
    struct Parts {
        var read: @MainActor () async -> RootRead
        var proof: @MainActor (String) -> any RootProof
        /// Asks for Face ID and signs the approval of this request.
        var sign: @MainActor (RootRequest, any RootProof) async -> Result<Data, RootSignFailure>
        /// This phone has answered it, in another window.
        var isAnswered: @MainActor (RootRequest) -> Bool = { _ in false }
        /// The app is in front, once iOS's own panel has gone.
        var isInFront: @MainActor () async -> Bool
        /// Sends it once. `mayLeave` is asked as the last thing before it leaves.
        var approve: @MainActor (RootRequest, _ signature: Data, _ mayLeave: @escaping @MainActor () -> Bool) async -> RootApproval
        var deny: @MainActor (RootRequest) async -> RootDenial
        /// "Face ID", or what this phone has in its place.
        var method: @MainActor () -> String = { LockMethod.biometryName() }
        var now: @MainActor () -> ContinuousClock.Instant = { .now }
        var sleep: @MainActor (ContinuousClock.Instant) async -> Void = { try? await Task.sleep(until: $0, clock: .continuous) }
    }

    /// The name from the pairing, never one that came with the request.
    let computer: String
    private(set) var phase = Phase.reading
    /// The sheet shows nothing that can still be answered: a newer request may be told of.
    @ObservationIgnored var onSettled: () -> Void = {}
    /// How an approval or a denial ended whose sheet was closed meanwhile.
    @ObservationIgnored var onLate: (RootEnd) -> Void = { _ in }
    @ObservationIgnored private let parts: Parts
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var until: ContinuousClock.Instant?
    @ObservationIgnored private var proof: (any RootProof)?
    /// The sheet is all the way up.
    @ObservationIgnored private var isUp = false
    @ObservationIgnored private var still: ContinuousClock.Instant?
    /// The app locked: nothing leaves any more.
    @ObservationIgnored private var isStopped = false

    init(computer: String, parts: Parts) {
        self.computer = computer
        self.parts = parts
    }

    /// The command on the sheet.
    var request: RootRequest? {
        switch phase {
        case .asking(let request, _), .proving(let request): request
        default: nil
        }
    }

    var isProving: Bool { if case .proving = phase { true } else { false } }

    /// The person answered, and how it ended isn't known yet.
    var isAnswering: Bool {
        switch phase {
        case .proving, .sent, .denying: true
        default: false
        }
    }

    /// Nothing here can be answered any more.
    var isSettled: Bool {
        switch phase {
        case .ended, .closed, .unreached: true
        default: false
        }
    }

    func start() {
        guard phase == .reading, work == nil else { return }
        read()
    }

    func tryAgain() {
        guard phase == .unreached else { return }
        phase = .reading
        read()
    }

    private func read() {
        work = Task {
            let read = await parts.read()
            guard phase == .reading else { return }
            switch read {
            case .asked(let request, let until):
                guard parts.now() < until else { return end(.nothing) }
                self.until = until
                phase = .asking(request, problem: nil)
                moved()
                startClock(until)
            case .answered: end(.answered)
            case .nothing: end(.nothing)
            case .unreached:
                phase = .unreached
                onSettled()
            case .notForThisPhone: end(.notForThisPhone)
            case .unread: end(.unread)
            case .tooOld: end(.tooOld)
            case .notPaired: end(.notPaired)
            }
        }
    }

    private func startClock(_ until: ContinuousClock.Instant) {
        clock = Task { [weak self, sleep = parts.sleep] in
            await sleep(until)
            guard !Task.isCancelled else { return }
            self?.timeIsOver()
        }
    }

    /// Nobody waits for an answer any more. Face ID's question goes with it.
    private func timeIsOver() {
        guard request != nil else { return }
        dropProof()
        end(.nothing)
    }

    private var isOver: Bool { until.map { parts.now() >= $0 } ?? true }

    // MARK: Answering

    /// The sheet came all the way up, or what it shows moved.
    func cameUp() {
        isUp = true
        moved()
    }

    func moved() { still = isUp ? parts.now() : nil }

    /// Buttons take a touch only once the sheet has stood still for a moment, so none meant for what was
    /// there before approves or denies anything.
    var takesTouches: Bool { still.map { parts.now() - $0 >= ChoiceLook.stillness } ?? false }

    /// Asks for Face ID, for this request alone, and sends the approval if everything is still as it was.
    func approve() {
        guard case .asking(let request, _) = phase, RootCommand.sentence(request) != nil, takesTouches, !isOver else { return }
        guard !parts.isAnswered(request) else { return end(.answered) }
        let proof = parts.proof(RootCopy.reason(computer))
        self.proof = proof
        phase = .proving(request)
        work = Task {
            let signed = await parts.sign(request, proof)
            // The app left, locked, or the time ran out: that signature is of no use to anybody.
            guard self.proof === proof else { return }
            // iOS's panel is still on its way out. A call or the switcher is not.
            let inFront = await parts.isInFront()
            guard self.proof === proof, phase == .proving(request) else { return }
            dropProof()
            guard !isOver else { return end(.nothing) }
            switch signed {
            case .failure(.cancelled): ask(request, problem: nil)
            case .failure(.unavailable): ask(request, problem: RootCopy.unavailable(parts.method()))
            case .failure(.changed): end(.changed(parts.method()))
            case .success where !inFront: ask(request, problem: nil)
            case .success(let signature): await send(request, signature)
            }
        }
    }

    private func ask(_ request: RootRequest, problem: String?) {
        phase = .asking(request, problem: problem)
        moved()
    }

    private func send(_ request: RootRequest, _ signature: Data) async {
        phase = .sent
        clock?.cancel()
        let approval = await parts.approve(request, signature) { !self.isStopped && !self.isOver }
        switch approval {
        case .started: finish(.running)
        case .notRun: finish(isOver ? .late : .notRun)
        case .expired: if !isStopped { finish(.nothing) }
        // Never "not run", and nothing here leads to a second approval: it may have run.
        case .unsure: finish(.unsure)
        case .answered: finish(.answered)
        }
    }

    func deny() {
        guard case .asking(let request, _) = phase, takesTouches else { return }
        phase = .denying
        clock?.cancel()
        work = Task {
            switch await parts.deny(request) {
            case .denied: finish(.denied)
            case .nothing: finish(.nothing)
            case .unsure: finish(.denyUnsure)
            case .answered: finish(.answered)
            }
        }
    }

    /// On the sheet, or in a notice once the sheet is gone.
    private func finish(_ how: RootEnd) {
        if phase == .closed { onLate(how) } else { end(how) }
    }

    // MARK: The end

    private func end(_ how: RootEnd) {
        clock?.cancel()
        phase = .ended(how)
        onSettled()
    }

    private func dropProof() {
        proof?.end()
        proof = nil
    }

    /// The app went away: Face ID's question goes, and the command waits for another tap.
    func left() {
        guard case .proving(let request) = phase else { return }
        dropProof()
        ask(request, problem: nil)
    }

    /// The sheet is gone. An answer that is on its way goes on, and `onLate` says how it ended.
    func close() {
        dropProof()
        clock?.cancel()
        phase = .closed
    }

    /// The app locked: an approval that hasn't left stays here.
    func stop() {
        isStopped = true
        close()
    }
}

extension RootLook.Parts {
    /// One computer, asked through its Beacon.
    @MainActor
    static func live(_ center: RootCenter, _ id: UUID, method: @escaping @MainActor () -> String = { LockMethod.biometryName() },
                     isInFront: @escaping @MainActor () async -> Bool) -> Self {
        // The pairing of the request that was read: one made since has other keys.
        var pairing: RootPairing?
        return Self(
            read: {
                pairing = center.pairings[id]
                return await center.read(id)
            },
            proof: { center.keys.proof($0) },
            sign: { request, proof in
                guard let pairing, pairing == center.pairings[id] else { return .failure(.unavailable) }
                return await center.sign(request, proof, pairing)
            },
            isAnswered: { center.isAnswered($0) },
            isInFront: isInFront,
            approve: { await center.approve(id, $0, $1, mayLeave: $2) },
            deny: { await center.deny(id, $0) },
            method: method)
    }
}

/// How a look ended, in the words the sheet shows.
enum RootEnd: Equatable {
    case nothing, notForThisPhone, unread, tooOld, notPaired
    case changed(String)
    case running, late, notRun, unsure, answered
    case denied, denyUnsure

    func text(_ computer: String) -> String {
        switch self {
        case .nothing: RootCopy.nothing(computer)
        case .notForThisPhone: RootCopy.notForThisPhone(computer)
        case .unread: RootCopy.unread
        case .tooOld: RootCopy.tooOld(computer)
        case .notPaired: RootCopy.notPaired(computer)
        case .changed(let method): RootCopy.changed(method)
        case .running: RootCopy.running(computer)
        case .late: RootCopy.late
        case .notRun: RootCopy.notRun
        case .unsure: RootCopy.unsure
        case .answered: RootCopy.answered
        case .denied: RootCopy.denied
        case .denyUnsure: RootCopy.denyUnsure(computer)
        }
    }

    var symbol: String {
        switch self {
        case .nothing, .notForThisPhone: "clock"
        case .running, .answered: "checkmark.circle"
        case .late, .notRun, .denied: "xmark.circle"
        case .unsure: "questionmark.circle"
        case .unread, .tooOld, .notPaired, .changed, .denyUnsure: "exclamationmark.triangle"
        }
    }
}
