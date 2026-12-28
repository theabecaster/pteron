import CryptoKit
import Foundation
import NIOSSH

/// A computer's SSH identity: its public host key.
public struct HostKey: Hashable, Sendable {
    /// The key as SSH sends it (RFC 4253 §6.6), which is what `known_hosts` holds in base64.
    public let blob: Data

    public init(blob: Data) { self.blob = blob }

    init(_ key: NIOSSHPublicKey) {
        // "algorithm base64", the form of a line in a `.pub` file.
        let parts = String(openSSHPublicKey: key).split(separator: " ")
        self.init(blob: parts.count > 1 ? Data(base64Encoded: String(parts[1])) ?? Data() : Data())
    }

    /// As OpenSSH prints it: `SHA256:` and the hash in base64 without padding.
    public var fingerprint: String {
        "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}

/// What this phone knows of the identity at one host and port.
public enum HostPin: Equatable, Sendable {
    /// Nobody has trusted a key there yet.
    case none
    /// The key the person trusted.
    case trusted(HostKey)
    /// Another key than the trusted one was shown. Nothing signs in there until the person has
    /// looked at it and trusted it anew.
    case changed(HostKey)
}

/// The trusted host keys, one store for every connection of the app, so that a changed key seen by
/// one ends the sign-ins of all. Called from the main actor and from connections' event loops.
public protocol HostPins: AnyObject, Sendable {
    func pin(host: String, port: Int) -> HostPin
    /// The computer there showed `key` and not the trusted one: `pin` is `.changed(key)` from now on.
    func keyChanged(host: String, port: Int, to key: HostKey)
}

/// Whether a connection goes on with the key a computer shows. There is no fourth answer, and
/// nothing is sent to a computer whose key isn't `.trusted`.
public enum HostKeyCheck: Equatable, Sendable {
    case trusted
    case firstUse
    case changed

    public init(shown: HostKey, pin: HostPin) {
        switch pin {
        case .none: self = .firstUse
        // An empty key is one that couldn't be read. It matches nothing.
        case .trusted(let key): self = key == shown && !shown.blob.isEmpty ? .trusted : .changed
        case .changed: self = .changed
        }
    }
}
