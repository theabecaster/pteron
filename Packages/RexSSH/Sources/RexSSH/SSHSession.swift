import Foundation
import NIOCore
import NIOSSH
import RexKit

/// One connection for what the person does with a computer over SSH: checking who it is, signing
/// in, and putting the phone's key there. Every call is one the person asked for, so an earlier
/// refusal doesn't stop it; a host key that changed does.
public final class SSHSession: Sendable {
    private let link: SSHLink
    private let place: SSHPlace

    /// The computer said no to the credential. `takesPasswords` false: a password never works there.
    public struct Refused: Error, Equatable {
        public var takesPasswords: Bool
        public init(takesPasswords: Bool) { self.takesPasswords = takesPasswords }
    }

    /// The network's reason why the computer was never reached. An error of the network that comes
    /// without this one is of a connection that stood.
    public struct NotReached: Error {
        public var reason: URLError
        public init(_ reason: URLError) { self.reason = reason }
    }

    private init(_ link: SSHLink, _ place: SSHPlace) {
        self.link = link
        self.place = place
    }

    /// Connects and signs in. A computer whose host key isn't the trusted one gets nothing, not
    /// the user's name either, and ends this with `SSHFailure.hostKeyUnknown` or `.hostKeyChanged`,
    /// which carry the key it showed. A password is spent afterwards, whatever became of it.
    ///
    /// `pause`: when the app is held up meanwhile, by the system's question about the local network
    /// for example, and the computer wasn't reached, the attempt is made once more after that. Nothing
    /// was sent before the computer is reached, so the credential still goes out once at most.
    public static func open(_ place: SSHPlace, _ credential: SSHCredential, memory: SSHMemory, within seconds: Double,
                            pause: AppPause? = nil) async throws -> SSHSession {
        defer { if case .password(let p) = credential { _ = p.take() } }
        let permit = Permit()
        permit.give()
        let first = SSHLink(place: place, credential: credential, memory: memory, permit: permit)
        pause?.whenOver { first.startOver() }
        do {
            return try await signIn(first, place, within: seconds)
        } catch {
            guard let pause, pause.happened, try await !first.loop.submit({ first.isConnected }).get() else { throw error }
            await pause.over()
            try Task.checkCancellation()
        }
        return try await signIn(SSHLink(place: place, credential: credential, memory: memory, permit: permit), place, within: seconds)
    }

    private static func signIn(_ link: SSHLink, _ place: SSHPlace, within seconds: Double) async throws -> SSHSession {
        do {
            try await withTaskCancellationHandler {
                try await link.signIn(within: .milliseconds(Int64(seconds * 1000))).get()
            } onCancel: {
                link.close()
            }
        } catch SSHFailure.signInRefused {
            throw Refused(takesPasswords: try await link.loop.submit { link.takesPasswords }.get())
        } catch let error as URLError {
            guard try await link.loop.submit({ link.isConnected }).get() else { throw NotReached(error) }
            throw error
        }
        return SSHSession(link, place)
    }

    /// Adds the phone's key to the account. False: it can't be written there. True says that the
    /// line is in the file, and only a sign-in with the key says that the computer goes by it.
    /// `app`: the app's name, for the end of the line.
    public func add(_ key: SSHKey, for app: String) async throws -> Bool {
        let said = try await run(KeyInstaller(app: app).add(key.publicLine))
        return said == [KeyInstaller.Outcome.added.rawValue] || said == [KeyInstaller.Outcome.present.rawValue]
    }

    /// Starts Rex's server on a computer with Linux. False: that did not work.
    public func startRex() async throws -> Bool {
        try await run(RexFinder.start()) == ["started"]
    }

    /// Nothing is asked of the computer once the person has cancelled, and a cancel meanwhile ends
    /// the connection at once.
    private func run(_ command: SSHCommand) async throws -> [String] {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await link.run(command).get()
        } onCancel: {
            link.close()
        }
    }

    public func close() { link.close() }
}

/// Whether the app was held up, as it is while the system asks the person something. The app says so,
/// from any thread. Good for one `SSHSession.open`.
public final class AppPause: @unchecked Sendable {
    // `@unchecked`: the `var`s are read and written under `lock`.
    private let lock = NSLock()
    private var now: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
    private var before = false
    private var awaited = false
    private var then: (@Sendable () -> Void)?

    public init() {}

    public func begin() {
        lock.withLock {
            before = true
            if now == nil { now = AsyncStream<Void>.makeStream() }
        }
    }

    public func end() {
        let (pause, then) = lock.withLock {
            defer { now = nil }
            return (now, self.then)
        }
        guard let pause else { return }
        pause.continuation.finish()
        then?()
    }

    /// There was one, or there is one now.
    var happened: Bool { lock.withLock { before } }
    func whenOver(_ body: @escaping @Sendable () -> Void) { lock.withLock { then = body } }

    /// An attempt runs that will hear of the end, or one waits for it. For tests.
    var isWatched: Bool { lock.withLock { then != nil } }
    var isAwaited: Bool { lock.withLock { awaited } }

    /// Returns when the app isn't held up, or the task is cancelled.
    func over() async {
        guard let stream = lock.withLock({ awaited = true; return now?.stream }) else { return }
        for await _ in stream {}
    }
}

extension SSHKey {
    /// One command that adds this key to an account, for the person to run on the computer whose
    /// host key is `computer` and whose address is `host`. On any other it adds nothing.
    public func command(for app: String, on computer: HostKey, at host: String) -> String {
        KeyInstaller(app: app).command(publicLine, on: computer, at: host)
    }
    /// What its line in `authorized_keys` ends with.
    public func lineEnd(for app: String) -> String { KeyInstaller(app: app).comment(publicLine) }
}
