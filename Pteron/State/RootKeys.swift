import CryptoKit
import Foundation
import LocalAuthentication

/// The phone's two keys for one computer, as they are stored: wrapped by the Secure Enclave of this phone,
/// and of no use anywhere else.
struct RootKeyPair: Codable, Equatable, Sendable {
    /// Signs approvals, each one after Face ID.
    var approve: Data
    /// Opens what the computer sealed, and asks nobody.
    var read: Data
    var approvePublic: Data
    var readPublic: Data
    /// Which faces or fingers the phone knew then. It only tells why the key stopped working; that it does
    /// is the enclave's work.
    var faces: Data?
}

/// One question to Face ID. It is asked once and never used again.
protocol RootProof: AnyObject, Sendable {
    /// Takes the question down. A signature that comes all the same is dropped by whoever asked.
    func end()
}

/// Why there is no signature.
enum RootSignFailure: Error, Equatable {
    /// The person or iOS put the question away, or Face ID didn't know them.
    case cancelled
    /// No Face ID now: too many tries, or turned off for the app.
    case unavailable
    /// Another face or finger was added since the pairing. The key is of no use any more.
    case changed
}

/// Where the keys are. Tests and the simulator have others than an iPhone.
protocol RootKeys: Sendable {
    func make() async throws -> RootKeyPair
    /// Opens a sealed message. Never shows anything.
    func open(_ sealed: Data, info: Data, about: Data, from computer: Data, _ keys: RootKeyPair) throws -> Data
    @MainActor func proof(_ reason: String) -> any RootProof
    func sign(_ message: Data, _ proof: any RootProof, _ keys: RootKeyPair) async throws(RootSignFailure) -> Data
}

/// Face ID's question. `LAContext` may be ended from any thread, and nothing else is done to it here once
/// it is made.
final class FaceProof: RootProof, @unchecked Sendable {
    let context = LAContext()

    init(_ reason: String) {
        context.localizedReason = reason
        // Never the passcode: whoever holds the unlocked phone may know it.
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0
    }

    func end() { context.invalidate() }

    /// Signing blocks its thread for as long as the question is up, so it gets one of its own.
    static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(with: Result(catching: work)) }
        }
    }

    /// The faces or fingers the phone knows now, as a hash of iOS's. Nil while Face ID can't be asked.
    static func faces() -> Data? {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
        return context.domainState.biometry.stateHash
    }

    static func failure(_ error: any Error, _ keys: RootKeyPair) -> RootSignFailure {
        let now = faces()
        return failure(error, isSame: now == nil || keys.faces == nil ? nil : now == keys.faces)
    }

    /// What an error of the enclave or of Face ID means. `isSame`: the phone still knows the faces it knew
    /// when the keys were made; nil when that can't be told.
    static func failure(_ error: any Error, isSame: Bool?) -> RootSignFailure {
        let e = error as NSError
        if e.domain == LAError.errorDomain, let code = LAError.Code(rawValue: e.code) {
            switch code {
            case .userCancel, .systemCancel, .appCancel, .userFallback, .authenticationFailed, .invalidContext: return .cancelled
            // None is set up any more, so the one of the pairing is gone.
            case .biometryNotEnrolled, .passcodeNotSet: return .changed
            case .biometryLockout, .biometryNotAvailable, .notInteractive: return .unavailable
            default: break
            }
        }
        return isSame == false ? .changed : .unavailable
    }
}

extension RootKeys {
    /// Opens with an ordinary key or one of the enclave.
    static func open<K: HPKEDiffieHellmanPrivateKey>(_ sealed: Data, info: Data, about: Data, from computer: Data, with key: K) throws -> Data
    where K.PublicKey == P256.KeyAgreement.PublicKey {
        guard RootWire.sealedSizes.contains(sealed.count) else { throw RootWireError.length }
        let sender = try P256.KeyAgreement.PublicKey(x963Representation: computer)
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: RootWire.suite, info: info,
                                           encapsulatedKey: sealed.prefix(RootWire.publicKeySize), authenticatedBy: sender)
        return try RootWire.unpadded(recipient.open(sealed.dropFirst(RootWire.publicKeySize), authenticating: about))
    }
}

/// Both keys inside the Secure Enclave. The one that approves works only right after Face ID, and stops
/// working when a face or finger is added.
struct EnclaveRootKeys: RootKeys {
    func make() async throws -> RootKeyPair {
        try await FaceProof.offMain {
            let read = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: Self.rule([.privateKeyUsage]))
            let approve = try SecureEnclave.P256.Signing.PrivateKey(accessControl: Self.rule([.privateKeyUsage, .biometryCurrentSet]))
            return RootKeyPair(approve: approve.dataRepresentation, read: read.dataRepresentation,
                               approvePublic: approve.publicKey.x963Representation, readPublic: read.publicKey.x963Representation, faces: FaceProof.faces())
        }
    }

    private static func rule(_ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let rule = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) else {
            throw error?.takeRetainedValue() ?? RootSignFailure.unavailable as any Error
        }
        return rule
    }

    func open(_ sealed: Data, info: Data, about: Data, from computer: Data, _ keys: RootKeyPair) throws -> Data {
        // It may not ask anybody: a request that is only read never puts Face ID up.
        let silent = LAContext()
        silent.interactionNotAllowed = true
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: keys.read, authenticationContext: silent)
        return try Self.open(sealed, info: info, about: about, from: computer, with: key)
    }

    @MainActor func proof(_ reason: String) -> any RootProof { FaceProof(reason) }

    func sign(_ message: Data, _ proof: any RootProof, _ keys: RootKeyPair) async throws(RootSignFailure) -> Data {
        guard let proof = proof as? FaceProof else { throw .unavailable }
        do {
            return try await FaceProof.offMain {
                try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: keys.approve, authenticationContext: proof.context)
                    .signature(for: message).rawRepresentation
            }
        } catch {
            throw FaceProof.failure(error, keys)
        }
    }
}

extension RootKeys where Self == EnclaveRootKeys {
    /// This device's own.
    static var device: any RootKeys {
        #if targetEnvironment(simulator)
        SimulatorRootKeys()
        #else
        EnclaveRootKeys()
        #endif
    }
}

#if targetEnvironment(simulator)
/// A simulator has no enclave that makes a key behind Face ID. Ordinary keys in their place, and Face ID asked
/// beside them. Not in a build for an iPhone.
struct SimulatorRootKeys: RootKeys {
    func make() async throws -> RootKeyPair {
        let read = P256.KeyAgreement.PrivateKey(), approve = P256.Signing.PrivateKey()
        return RootKeyPair(approve: approve.rawRepresentation, read: read.rawRepresentation,
                           approvePublic: approve.publicKey.x963Representation, readPublic: read.publicKey.x963Representation, faces: FaceProof.faces())
    }

    func open(_ sealed: Data, info: Data, about: Data, from computer: Data, _ keys: RootKeyPair) throws -> Data {
        try Self.open(sealed, info: info, about: about, from: computer, with: P256.KeyAgreement.PrivateKey(rawRepresentation: keys.read))
    }

    @MainActor func proof(_ reason: String) -> any RootProof { FaceProof(reason) }

    func sign(_ message: Data, _ proof: any RootProof, _ keys: RootKeyPair) async throws(RootSignFailure) -> Data {
        guard let proof = proof as? FaceProof else { throw .unavailable }
        do {
            _ = try await proof.context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: proof.context.localizedReason)
            return try P256.Signing.PrivateKey(rawRepresentation: keys.approve).signature(for: message).rawRepresentation
        } catch {
            throw FaceProof.failure(error, keys)
        }
    }
}
#endif
