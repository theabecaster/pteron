import CryptoKit
import Foundation
import RexKit
@testable import RexSSH
import Testing
@testable import Pteron

/// This phone's key for SSH and what it remembers of computers, in the Keychain.
@MainActor
struct SSHAccessTests {
    private typealias Keychain = PushGatewayTests.KeychainRecorder
    private let place = SSHPlace(host: "studio.local", user: "alex")

    @Test(arguments: [false, SecureEnclave.isAvailable])
    func oneP256KeyIsMadeAndKept(enclave: Bool) throws {
        let keychain = Keychain()
        let made = try PhoneKey(keychain: keychain.calls, enclave: enclave).readOrMake()
        #expect(made.publicLine.hasPrefix("ecdsa-sha2-nistp256 "))
        // The next launch, and a connection that makes itself, use the same one.
        #expect(try PhoneKey(keychain: keychain.calls, enclave: enclave).readOrMake().publicLine == made.publicLine)
        #expect(try PhoneKey(keychain: keychain.calls, enclave: enclave).read().publicLine == made.publicLine)
        #expect(keychain.adds.count == 1 && keychain.updates.isEmpty)
    }

    @Test func whatIsKeptStaysOnThisPhoneAndOpensOnceItWasUnlocked() throws {
        let keychain = Keychain()
        let access = SSHAccess(keychain: keychain.calls)
        _ = try access.key.readOrMake()
        try access.memory.trust(HostKey(blob: Data([1, 2])), host: place.host, port: 22)
        #expect(keychain.adds.count == 2)
        for item in keychain.adds {
            #expect(item[kSecAttrService as String] as? String == "dev.abrahamgonzalez.pteron.ssh")
            #expect(item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            #expect(item[kSecAttrSynchronizable as String] as? Bool == false)
        }
    }

    /// Only the person's own tap makes a key: a connection the app makes by itself says that the
    /// sign-in has to be done again, and one before the first unlock is tried again later.
    @Test func aConnectionNeverMakesAKey() {
        let keychain = Keychain()
        #expect(throws: SSHFailure.signInRefused) { try PhoneKey(keychain: keychain.calls).read() }
        #expect(keychain.adds.isEmpty)
        var locked = keychain.calls
        locked.copy = { _ in (errSecInteractionNotAllowed, nil) }
        #expect(throws: KeychainError(status: errSecInteractionNotAllowed)) { try PhoneKey(keychain: locked).read() }
        // Nor is one made over a key that can't be read now.
        #expect(throws: KeychainError(status: errSecInteractionNotAllowed)) { try PhoneKey(keychain: locked).readOrMake() }
        #expect(keychain.adds.isEmpty && keychain.updates.isEmpty)
    }

    @Test func aKeyThatNoLongerOpensIsReplacedWhenThePersonSignsIn() throws {
        let keychain = Keychain()
        try KeychainItem(service: SSHAccess.service, account: "phone-key", keychain: keychain.calls)
            .write(Data(#"{"enclave":false,"data":"AAAA"}"#.utf8))
        #expect(throws: (any Error).self) { try PhoneKey(keychain: keychain.calls, enclave: false).read() }
        let made = try PhoneKey(keychain: keychain.calls, enclave: false).readOrMake()
        #expect(try PhoneKey(keychain: keychain.calls, enclave: false).read().publicLine == made.publicLine)
    }

    /// iOS ends the app while it is away: the next launch still knows that a sign-in was refused
    /// and that an identity changed.
    @Test func aRefusalAndAChangedIdentityOutliveTheApp() throws {
        let keychain = Keychain()
        let key = HostKey(blob: Data([1])), other = HostKey(blob: Data([2]))
        let first = SSHAccess(keychain: keychain.calls).memory
        try first.trust(key, host: place.host, port: 22)
        try first.offered(place, .refused)
        #expect(try SSHAccess(keychain: keychain.calls).memory.signInStop(place) == .signInRefused)
        try first.keyChanged(host: place.host, port: 22, to: other)
        let next = SSHAccess(keychain: keychain.calls).memory
        #expect(next.shownKey(host: place.host, port: 22) == other)
        #expect(next.trustedKey(host: place.host, port: 22) == key)
    }
}
