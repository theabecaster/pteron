import CryptoKit
import Foundation
import NIOSSH

/// An account on a computer, over SSH. Where Rex's socket is there, `SSHMemory` knows.
public struct SSHPlace: Hashable, Sendable {
    public var host: String
    public var port: Int
    public var user: String

    public init(host: String, port: Int = 22, user: String) {
        self.host = host
        self.port = port
        self.user = user
    }
}

/// The private key this phone signs in with.
public struct SSHKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let key: NIOSSHPrivateKey

    /// A key that never leaves the Secure Enclave.
    public init(_ key: SecureEnclave.P256.Signing.PrivateKey) { self.key = NIOSSHPrivateKey(secureEnclaveP256Key: key) }
    public init(_ key: P256.Signing.PrivateKey) { self.key = NIOSSHPrivateKey(p256Key: key) }
    public init(_ key: P384.Signing.PrivateKey) { self.key = NIOSSHPrivateKey(p384Key: key) }
    public init(_ key: Curve25519.Signing.PrivateKey) { self.key = NIOSSHPrivateKey(ed25519Key: key) }

    /// The public half, as a line of `authorized_keys` without its comment.
    public var publicLine: String { String(openSSHPublicKey: key.publicKey) }

    public var description: String { "SSHKey" }
    public var debugDescription: String { description }
}

/// A password for one sign-in. It is handed out once and gone from here then, whatever becomes of
/// the sign-in, and the app keeps no other copy.
public final class OneTimePassword: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    // `@unchecked`: `value` is read and written under `lock`.
    private let lock = NSLock()
    private var value: String?
    public init(_ password: String) { value = password }

    func take() -> String? {
        lock.withLock {
            defer { value = nil }
            return value
        }
    }

    public var isSpent: Bool { lock.withLock { value == nil } }
    public var description: String { "password" }
    public var debugDescription: String { description }
    /// `dump` and a failed test's message read the mirror and not the description.
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// What a sign-in offers. Its descriptions say nothing of the secret.
public enum SSHCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The phone's key, read from the Keychain when it is needed and not on the main thread. It
    /// can't be read before the phone's first unlock. An `SSHFailure` it throws is what the
    /// connection ends with; any other error is tried again.
    case key(@Sendable () throws -> SSHKey)
    case password(OneTimePassword)

    public var description: String {
        switch self {
        case .key: "key"
        case .password: "password"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
