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

    private init(_ link: SSHLink, _ place: SSHPlace) {
        self.link = link
        self.place = place
    }

    /// Connects and signs in. A computer whose host key isn't the trusted one gets nothing, not
    /// the user's name either, and ends this with `SSHFailure.hostKeyUnknown` or `.hostKeyChanged`,
    /// which carry the key it showed. A password is spent afterwards, whatever became of it.
    public static func open(_ place: SSHPlace, _ credential: SSHCredential, memory: SSHMemory, within seconds: Double) async throws -> SSHSession {
        defer { if case .password(let p) = credential { _ = p.take() } }
        let permit = Permit()
        permit.give()
        let link = SSHLink(place: place, credential: credential, memory: memory, permit: permit)
        do {
            try await withTaskCancellationHandler {
                try await link.signIn(within: .milliseconds(Int64(seconds * 1000))).get()
            } onCancel: {
                link.close()
            }
        } catch SSHFailure.signInRefused {
            throw Refused(takesPasswords: try await link.loop.submit { link.takesPasswords }.get())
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

extension SSHKey {
    /// One command that adds this key to an account, for the person to run on the computer.
    public func command(for app: String) -> String { KeyInstaller(app: app).command(publicLine) }
    /// What its line in `authorized_keys` ends with.
    public func lineEnd(for app: String) -> String { KeyInstaller(app: app).comment(publicLine) }
}
