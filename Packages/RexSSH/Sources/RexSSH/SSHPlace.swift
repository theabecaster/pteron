import CryptoKit
import Foundation
import NIOSSH

/// Where a computer's Rex is, over SSH.
public struct SSHPlace: Hashable, Sendable {
    public var host: String
    public var port: Int
    public var user: String
    /// The path of Rex's Unix socket on the computer.
    public var socketPath: String

    public init(host: String, port: Int = 22, user: String, socketPath: String) {
        self.host = host
        self.port = port
        self.user = user
        self.socketPath = socketPath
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

/// What a sign-in offers. Its descriptions say nothing of the secret.
public enum SSHCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case key(SSHKey)
    case password(String)

    public var description: String {
        switch self {
        case .key: "key"
        case .password: "password"
        }
    }

    public var debugDescription: String { description }
    /// `dump` and a failed test's message read the mirror and not the description.
    public var customMirror: Mirror { Mirror(self, children: []) }
}
