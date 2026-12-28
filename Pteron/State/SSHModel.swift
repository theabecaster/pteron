import Foundation
import Observation
import RexKit
import RexSSH

/// Connect with SSH: from an address and a user name to a computer that this phone's key opens.
/// The same steps sign in again to a computer that is in the app, and look at one whose identity
/// changed. It reaches a computer only through `Steps`, so tests run it without one.
///
/// Every offer of a password or the key follows a tap. The password goes from the field into a
/// `OneTimePassword` and is not kept here.
@MainActor
@Observable
final class SSHModel {
    /// Where the pages start.
    struct Start: Equatable {
        var address = ""
        var user = ""
        /// The name typed with the address; empty for the computer's own.
        var name = ""
        /// Sign In Again… and Review…: the computer that is in the app. Its address and user stay.
        var again: ServerConfig?
        /// Start Rex on the offline screen: with `again`, that comes first.
        var startsRex = false
    }

    enum Work: Equatable { case connecting, signingIn, startingRex }

    /// Why the page with the key's command shows.
    enum KeyReason: Equatable {
        /// The person chose it.
        case asked
        case noPasswords
        /// The key could not be written on the computer.
        case notWritten
        /// The computer refused the key, and may not have it.
        case notAccepted
        /// It refused the key, which is in its file: another line would not help.
        case refusedThere
    }

    enum Step: Equatable {
        case form
        case working(Work)
        /// The computer's identity, for the person to check. `trusted`: the one from before, when
        /// it has changed.
        case identify(HostKey, trusted: HostKey?)
        /// `refused`: the computer said no to the last one.
        case password(refused: Bool)
        case key(KeyReason)
        case problem(ConnectionProblem)
        /// Over: the computer is in the app, or its card shows.
        case done
    }

    /// What is asked of a computer. Each throws why it couldn't be: an `SSHFailure`, an
    /// `SSHSession.Refused` or an error of the network.
    struct Steps {
        /// Signs in with this phone's key, made if need be.
        var signIn: @MainActor (SSHPlace) async throws -> Void
        /// Signs in with the password and adds the key. False: it can't be written there.
        var addKey: @MainActor (SSHPlace, OneTimePassword) async throws -> Bool
        /// Connects to Rex there with the key, and asks who it is.
        var identity: @MainActor (SSHPlace) async throws -> ServerIdentity?
        var startRex: @MainActor (SSHPlace) async throws -> Bool
        var trust: @MainActor (HostKey, SSHPlace) throws -> Void
        var trusted: @MainActor (SSHPlace) -> HostKey?
        /// The command that adds the key, for the person to run there. It does nothing on another computer.
        var command: @MainActor (SSHPlace) throws -> String
    }

    var address: String
    var user: String
    private(set) var step: Step = .form
    private(set) var place: SSHPlace?
    let again: ServerConfig?

    @ObservationIgnored private let steps: Steps
    /// Opens the computer when it is in the app already.
    @ObservationIgnored private let isSaved: (SSHPlace) -> Bool
    @ObservationIgnored private let onDone: (SSHPlace, ServerIdentity?) -> Void
    @ObservationIgnored private let network: () -> NetworkSnapshot
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    init(_ start: Start, steps: Steps, network: @escaping () -> NetworkSnapshot = { .unknown },
         isSaved: @escaping (SSHPlace) -> Bool, onDone: @escaping (SSHPlace, ServerIdentity?) -> Void) {
        address = start.address
        user = start.user
        again = start.again
        self.steps = steps
        self.network = network
        self.isSaved = isSaved
        self.onDone = onDone
        guard let place = start.again?.ssh else { return }
        self.place = place
        if start.startsRex { startRex() } else { connect() }
    }

    /// The computer's name in the texts.
    var name: String { again?.name ?? place?.name ?? "" }

    /// What the form's fields say; nil while they say nothing that can be used. A user name in
    /// the address counts when the field has none.
    var typed: SSHPlace? {
        guard var a = SSHAddress(address) else { return nil }
        a.user = SSHAddress.user(user) ?? (user.isEmpty ? a.user : nil)
        return a.place
    }

    var command: String? { place.flatMap { try? steps.command($0) } }

    /// The name in the address that was typed here. A saved computer's can't be changed on these pages.
    var typedName: String? { again == nil ? place?.hostName : nil }

    // MARK: What the person does

    func proceed() {
        guard step == .form, let typed else { return }
        if isSaved(typed) {
            step = .done
            return
        }
        place = typed
        connect()
    }

    func trust() {
        guard case .identify(let key, _) = step, let place else { return }
        do {
            try steps.trust(key, place)
            connect()
        } catch {
            fail(error)
        }
    }

    func signIn(password: String) {
        guard case .password = step, !password.isEmpty else { return }
        let once = OneTimePassword(password)
        run(.signingIn) { model, place in
            do {
                guard try await model.steps.addKey(place, once) else { return model.show(.key(.notWritten)) }
            } catch let no as SSHSession.Refused {
                return model.show(no.takesPasswords ? .password(refused: true) : .key(.noPasswords))
            }
            // The key's own sign-in says whether the computer goes by it.
            do {
                try await model.steps.signIn(place)
            } catch is SSHSession.Refused {
                return model.show(.key(.refusedThere))
            }
            try await model.finish(place)
        }
    }

    func useKey() {
        guard case .password = step else { return }
        step = .key(.asked)
    }

    /// Try Again, after a problem or once the key's command ran on the computer.
    func tryAgain() {
        switch step {
        case .problem: connect()
        case .key(let reason): connect(from: reason)
        default: break
        }
    }

    func startRex() {
        run(.startingRex) { model, place in
            guard try await model.steps.startRex(place) else {
                return model.show(.problem(ConnectionProblem(kind: .rexNotRunning, detail: "rex server start")))
            }
            try await model.finish(place)
        }
    }

    /// Back to the fields; for a computer that is in the app there are none.
    func back() {
        task?.cancel()
        task = nil
        if step != .done { step = .form }
    }

    /// The pages are gone.
    func cancel() { task?.cancel() }

    // MARK: Steps

    /// `reason`: from the page with the key's command, which stays when the key is refused again.
    private func connect(from reason: KeyReason? = nil) {
        run(.connecting) { model, place in
            do {
                try await model.steps.signIn(place)
            } catch let no as SSHSession.Refused {
                if let reason { return model.show(.key(reason == .refusedThere ? reason : .notAccepted)) }
                return model.show(no.takesPasswords ? .password(refused: false) : .key(.noPasswords))
            }
            try await model.finish(place)
        }
    }

    private func finish(_ place: SSHPlace) async throws {
        let identity = try await steps.identity(place)
        try Task.checkCancellation()
        step = .done
        onDone(place, identity)
    }

    private func run(_ work: Work, _ body: @escaping @MainActor (SSHModel, SSHPlace) async throws -> Void) {
        guard let place else { return }
        task?.cancel()
        step = .working(work)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await body(self, place)
            } catch {
                self.fail(error)
            }
        }
    }

    /// An answer to something the person has left changes nothing.
    private func show(_ next: Step) {
        if !Task.isCancelled { step = next }
    }

    private func fail(_ error: any Error) {
        guard !Task.isCancelled else { return }
        #if DEBUG
        if let simulated = error as? SimulatedProblem {
            step = .problem(.simulated(simulated.kind))
            return
        }
        #endif
        switch error {
        case SSHFailure.hostKeyUnknown(let key): step = .identify(key, trusted: nil)
        case SSHFailure.hostKeyChanged(let key): step = .identify(key, trusted: place.flatMap(steps.trusted))
        default:
            let unreached = error as? SSHSession.NotReached
            let failure = ConnectionFailure(unreached?.reason ?? error)
            var problem = ConnectionProblem.classify(failure, network: network())
            if unreached != nil, typedName != nil, failure.foundNobody, problem.kind != .noInternet { problem.kind = .hostNotFound }
            step = .problem(problem)
        }
    }
}
