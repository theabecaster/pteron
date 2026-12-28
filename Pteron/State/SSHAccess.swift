import CryptoKit
import Foundation
import RexKit
import RexSSH

/// The key this phone signs in to computers with over SSH, one for all of them: P-256, made on
/// first need in the Secure Enclave, which never gives it out. Where there is none it is in the
/// Keychain. `KeychainItem` keeps it on this device, out of every backup, and readable once the
/// phone has been unlocked after a restart, so a watch action or a notification's button can sign
/// in while the phone is locked.
final class PhoneKey: Sendable {
    /// `data`: what the Secure Enclave reopens its key with, which is no use elsewhere, or the key itself.
    private struct Kept: Codable {
        var enclave: Bool
        var data: Data
    }

    private let item: KeychainItem
    private let hasEnclave: Bool
    /// Two windows that need the key at once get the same one.
    private let making = NSLock()

    init(keychain: KeychainCalls = .system, enclave: Bool = SecureEnclave.isAvailable) {
        item = KeychainItem(service: SSHAccess.service, account: "phone-key", keychain: keychain)
        hasEnclave = enclave
    }

    /// The key there is, for connections the app makes by itself. With none (a new phone has the
    /// computers of a backup and not their key) it is as if the computer had refused it: the
    /// person signs in again.
    func read() throws -> SSHKey {
        guard let data = try item.read() else { throw SSHFailure.signInRefused }
        return try Self.key(data)
    }

    /// The key, made when there is none or when the one that was kept can't be used any more. Only
    /// for what the person does in the app: then the phone is unlocked, so a key that doesn't open
    /// never will.
    func readOrMake() throws -> SSHKey {
        try making.withLock {
            if let data = try item.read(), let key = try? Self.key(data) { return key }
            let kept: Kept
            if hasEnclave {
                var error: Unmanaged<CFError>?
                guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                                                   .privateKeyUsage, &error) else {
                    throw error?.takeRetainedValue() as Error? ?? KeychainError(status: errSecParam)
                }
                kept = Kept(enclave: true, data: try SecureEnclave.P256.Signing.PrivateKey(accessControl: access).dataRepresentation)
            } else {
                kept = Kept(enclave: false, data: P256.Signing.PrivateKey().rawRepresentation)
            }
            let data = try JSONEncoder().encode(kept)
            // One that isn't kept would be lost with the app, and its line on the computer useless.
            try item.write(data)
            return try Self.key(data)
        }
    }

    private static func key(_ data: Data) throws -> SSHKey {
        let kept = try JSONDecoder().decode(Kept.self, from: data)
        return kept.enclave ? SSHKey(try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: kept.data))
            : SSHKey(try P256.Signing.PrivateKey(rawRepresentation: kept.data))
    }
}

extension KeychainItem: SSHStore {}

/// What the app needs for computers it reaches over SSH: this phone's key, and what it remembers
/// of them (`SSHMemory`: whose identity was trusted, where a sign-in was refused).
@MainActor
final class SSHAccess {
    nonisolated static let service = "dev.abrahamgonzalez.pteron.ssh"

    let key: PhoneKey
    let memory: SSHMemory
    /// Connect with SSH as it is open, in every window: its computer isn't saved yet.
    private(set) var setups: [SSHModel] = []

    func began(_ setup: SSHModel) { setups.append(setup) }
    func ended(_ setup: SSHModel) { setups.removeAll { $0 === setup } }

    init(keychain: KeychainCalls = .system) {
        key = PhoneKey(keychain: keychain)
        memory = SSHMemory(store: KeychainItem(service: Self.service, account: "computers", keychain: keychain))
    }
}
