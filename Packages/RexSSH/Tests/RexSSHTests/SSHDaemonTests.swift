import CryptoKit
import NIOCore
import NIOPosix
import XCTest
@testable import RexKit
@testable import RexSSH

/// Against OpenSSH's own server, which `scripts/ssh-check.sh` starts and describes to these tests
/// in the environment. Skipped without it.
@MainActor
final class SSHDaemonTests: XCTestCase {
    private var dir = ""
    private var port = 0
    private let key = P256.Signing.PrivateKey()
    private var relays: [any Channel] = []
    private var data: FakeDataServer!
    private var rex: FakeRexServer!

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let d = env["SSH_CHECK_DIR"], let p = env["SSH_CHECK_PORT"].flatMap(Int.init) else {
            throw XCTSkip("needs scripts/ssh-check.sh")
        }
        (dir, port) = (d, p)
        try allow(SSHKey(key))
        rex = try FakeRexServer()
        data = try FakeDataServer()
        let address = try await rex.start(), dataPort = await data.start()
        try await listen("rex.sock", to: try XCTUnwrap(URL(string: address)?.port))
        try await listen("data.sock", to: dataPort)
    }

    override func tearDown() async throws {
        for r in relays { try? await r.close() }
        relays = []
        rex?.stop()
        data?.stop()
    }

    private func allow(_ key: SSHKey) throws {
        try Data("restrict,port-forwarding \(key.publicLine) test\n".utf8).write(to: URL(fileURLWithPath: dir + "/authorized_keys"))
    }

    /// The Ed25519 key, which is the first both sides know.
    private func hostKey() throws -> HostKey {
        let line = try String(contentsOfFile: dir + "/host_ed25519.pub", encoding: .utf8).split(separator: " ")
        return HostKey(blob: try XCTUnwrap(Data(base64Encoded: String(line[1]).trimmingCharacters(in: .whitespacesAndNewlines))))
    }

    /// A Unix socket that leads to a TCP port of this Mac, as Rex's socket leads to Rex.
    private func listen(_ name: String, to port: Int) async throws {
        let path = dir + "/" + name
        relays.append(try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(.autoRead, value: false)
            .childChannelInitializer { Glue.join($0, toPort: port) }
            .bind(unixDomainSocketPath: path, cleanupExistingSocketFile: true).get())
    }

    private var place: SSHPlace { SSHPlace(host: "127.0.0.1", port: port, user: NSUserName()) }

    /// Knows the computer and where its socket is, and nothing of a sign-in.
    private func memory(_ socket: String, trusts key: HostKey? = nil) throws -> SSHMemory {
        let memory = SSHMemory(store: nil)
        memory.trust(try key ?? hostKey(), port: port, user: place.user, socket: dir + "/" + socket)
        return memory
    }

    private func socket(_ name: String, key: SSHKey? = nil, trusts host: HostKey? = nil) throws -> SSHDataSocket {
        let link = SSHLink(place: place, credential: .key(key ?? SSHKey(self.key)), memory: try memory(name, trusts: host))
        let s = SSHWebSocket(link: link, path: "api/data", subprotocol: "rex.data.bytes.v1", ownsLink: true)
        s.resume()
        return SSHDataSocket(s)
    }

    func testRexIsReachedAndReachedAgain() async throws {
        rex.reply("session.list", ["note": "one"])
        let transport = SSHTransport(place: place, key: { [key] in SSHKey(key) }, memory: try memory("rex.sock"))
        let control = RexControl(address: "ssh://test", client: ClientInfo(name: "test", version: "0", label: "test"), transport: transport)
        try await control.connect()
        let answer = try await control.call("session.list")
        XCTAssertEqual(answer.str("note"), "one")
        try await control.ping()
        rex.dropAll()
        await until { control.state != .connected }
        await until(20) { control.state == .connected }
        XCTAssertEqual(rex.lastHello?.str("reconnect_token"), "t1")
        control.invalidate()
    }

    func testEveryKindOfKeyASignInCanUse() async throws {
        for key in [SSHKey(P256.Signing.PrivateKey()), SSHKey(P384.Signing.PrivateKey()), SSHKey(Curve25519.Signing.PrivateKey())] {
            try allow(key)
            let s = try socket("data.sock", key: key)
            try await within(10) { try await s.ping() }
            s.abort()
        }
    }

    func testAKeyThatIsNotAllowedIsRefused() async throws {
        let s = try socket("data.sock", key: SSHKey(P256.Signing.PrivateKey()))
        let error = await failure { try await s.ping() }
        XCTAssertEqual(error as? SSHFailure, .signInRefused)
    }

    /// A socket that isn't there and one `sshd` doesn't lead to: SSH says the same of both.
    func testAnAbsentAndAForbiddenSocketAreRefused() async throws {
        for name in ["absent.sock", "other.sock"] {
            let s = try socket(name)
            let error = await failure { try await s.ping() }
            XCTAssertEqual(error as? SSHFailure, .socketRefused, name)
        }
    }

    func testTheHostKeyIsTheOneOnDisk() async throws {
        let shown = try hostKey(), key = SSHKey(key), place = place
        let first = await failure {
            _ = try await SSHSession.open(place, .key(key), memory: SSHMemory(store: nil), within: 10)
        }
        XCTAssertEqual(first as? SSHFailure, .hostKeyUnknown(shown))
        let s = try socket("data.sock", trusts: HostKey(blob: Data("another".utf8)))
        let error = await failure { try await s.ping() }
        XCTAssertEqual(error as? SSHFailure, .hostKeyChanged(shown))
    }

    func testAbortLeavesTheStreamAndCloseEndsIt() async throws {
        for (close, end) in [(false, FakeDataServer.End.vanished), (true, .closed(1000))] {
            let s = try socket("data.sock")
            try await within(10) { try await s.ping() }
            let before = data.ends.count
            if close { s.close() } else { s.abort() }
            await until { self.data.ends.count > before }
            XCTAssertEqual(data.ends.last, end)
        }
    }

    /// 64 MB each way at once, with new keys every megabyte.
    func testTrafficThroughNewKeysArrivesWhole() async throws {
        let s = try socket("data.sock")
        let total = 64 << 20, chunk = 65_536
        try await within(120) {
            async let up: Void = {
                for i in 0..<total / chunk { try await s.send(Data(repeating: UInt8(truncatingIfNeeded: i), count: chunk)) }
            }()
            for i in 0..<total / chunk {
                let back = try await s.receive()
                guard back == Data(repeating: UInt8(truncatingIfNeeded: i), count: chunk) else { return XCTFail("chunk \(i)") }
            }
            try await up
        }
        s.close()
    }
}
