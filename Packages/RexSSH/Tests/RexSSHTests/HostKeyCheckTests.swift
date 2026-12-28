import XCTest
@testable import RexSSH

/// The answer to a host key, and how a key is written for a person to compare.
final class HostKeyCheckTests: XCTestCase {
    private let key = HostKey(blob: Data("one".utf8))
    private let other = HostKey(blob: Data("another".utf8))

    func testOnlyTheTrustedKeyIsTrusted() {
        XCTAssertEqual(HostKeyCheck(shown: key, pin: .trusted(key)), .trusted)
        XCTAssertEqual(HostKeyCheck(shown: other, pin: .trusted(key)), .changed)
        XCTAssertEqual(HostKeyCheck(shown: key, pin: .none), .firstUse)
    }

    /// Once another key was seen, the old one doesn't help either: the person looks first.
    func testAfterAChangeNoKeyIsTrusted() {
        XCTAssertEqual(HostKeyCheck(shown: key, pin: .changed(other)), .changed)
        XCTAssertEqual(HostKeyCheck(shown: other, pin: .changed(other)), .changed)
    }

    func testAKeyThatCouldNotBeReadMatchesNothing() {
        let empty = HostKey(blob: Data())
        XCTAssertEqual(HostKeyCheck(shown: empty, pin: .trusted(empty)), .changed)
    }

    /// Against `ssh-keygen -l`'s output for this key.
    func testTheFingerprintIsOpenSSHs() throws {
        let line = "AAAAC3NzaC1lZDI1NTE5AAAAICI39MrjCuwycILAfnNZ/xl0xfo/Vue8k1mym7n+cCzF"
        XCTAssertEqual(HostKey(blob: try XCTUnwrap(Data(base64Encoded: line))).fingerprint, "SHA256:tpXqte/GYVOUSz+QFsFPw00EbTTkPrzooSnRlIi+95A")
    }

    /// Nothing that is printed, dumped or put into a failure's message holds the secret.
    func testACredentialNeverShowsItsSecret() {
        let c = SSHCredential.password("hunter2")
        var dumped = ""
        dump(c, to: &dumped)
        for text in ["\(c)", String(reflecting: c), dumped, "\([c])", "\(Optional(c) as Any)"] {
            XCTAssertFalse(text.contains("hunter2"), text)
        }
    }
}
