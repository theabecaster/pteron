import CryptoKit
import XCTest
@testable import RexSSH

/// The whole way against OpenSSH on Linux, with each login shell. `scripts/ssh-linux-check.sh`
/// starts the container and describes it in the environment. Skipped without it.
final class SSHLinuxTests: XCTestCase {
    private var port = 0
    private var password = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let p = env["SSH_CHECK_LINUX_PORT"].flatMap(Int.init), let w = env["SSH_CHECK_LINUX_PASSWORD"] else {
            throw XCTSkip("needs scripts/ssh-linux-check.sh")
        }
        (port, password) = (p, w)
    }

    func testFromThePasswordToRexWithEveryLoginShell() async throws {
        for shell in ["sh", "bash", "zsh", "fish"] {
            let place = SSHPlace(host: "127.0.0.1", port: port, user: "u" + shell)
            let memory = SSHMemory(store: nil), key = SSHKey(P256.Signing.PrivateKey())
            func open(_ c: SSHCredential) async throws -> SSHSession { try await SSHSession.open(place, c, memory: memory, within: 20) }
            do { _ = try await open(.key(key)); XCTFail("trusted") } catch SSHFailure.hostKeyUnknown(let shown) {
                try memory.trust(shown, host: place.host, port: port)
            }
            do { _ = try await open(.key(key)); XCTFail("signed in") } catch let e as SSHSession.Refused { XCTAssertTrue(e.takesPasswords) }

            let session = try await open(.password(password))
            for _ in 0..<2 {
                let added = try await session.add(key, for: "App")
                XCTAssertTrue(added, shell)
            }
            session.close()
            try await open(.key(key)).close()

            func outcome() async -> SSHFailure? {
                await SSHLinkTests.outcome(SSHLink(place: place, credential: .key(key), memory: memory)) as? SSHFailure
            }
            let before = await outcome()
            XCTAssertEqual(before, .rexStopped, shell)
            let again = try await open(.key(key))
            let started = try await again.startRex()
            XCTAssertTrue(started, shell)
            again.close()
            let after = await outcome()
            XCTAssertNil(after, shell)
            XCTAssertEqual(memory.socket(place), "/home/u\(shell)/run/rex.sock")

            // An entry that keeps the key out of here counts as there, and stays the only one.
            let entry = "from=\"192.0.2.1\" \(key.publicLine) mine\n"
            let link = SSHLink(place: place, credential: .password(OneTimePassword(password)), memory: memory)
            try await link.signIn(within: .seconds(20)).get()
            _ = try await link.run(SSHCommand([#"cat >"$HOME/.ssh/authorized_keys""#], input: { _ in entry })).get()
            link.close()
            let restricted = try await open(.password(password))
            let there = try await restricted.add(key, for: "App")
            XCTAssertTrue(there, shell)
            restricted.close()
            do { _ = try await open(.key(key)); XCTFail("signed in past the entry") } catch is SSHSession.Refused {}
        }
    }
}
