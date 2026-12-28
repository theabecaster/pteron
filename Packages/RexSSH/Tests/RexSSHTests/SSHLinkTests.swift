import CryptoKit
import NIOCore
import XCTest
@testable import RexSSH

/// What a link sends, to whom, and what it says when it doesn't come about.
final class SSHLinkTests: XCTestCase {
    /// Opens the link; the error it ended with, or nil once it is signed in.
    private nonisolated static func outcome(_ link: SSHLink) async -> (any Error)? {
        defer { link.close() }
        return await failure {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                link.loop.execute {
                    link.channel { try $0.pipeline.syncOperations.addHandler(Opened(c.resume)) } failed: { c.resume(throwing: $0) }
                    link.open()
                }
            }
        }
    }

    private final class Opened: ChannelInboundHandler {
        typealias InboundIn = Any
        private let body: () -> Void
        init(_ body: @escaping () -> Void) { self.body = body }
        func channelActive(context: ChannelHandlerContext) { body() }
    }

    func testTheKeySignsIn() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.server.answer(with: .script { _ in nil })
        let error = await Self.outcome(rig.link())
        XCTAssertNil(error)
        XCTAssertEqual(rig.server.offers, [.init(user: TestSSHServer.user, secret: SSHKey(rig.key).publicLine)])
    }

    func testAPasswordSignsIn() async throws {
        let server = TestSSHServer(secret: "correct horse")
        defer { server.stop() }
        let port = try await server.start()
        server.answer(with: .script { _ in nil })
        let memory = MemoryStore()
        memory.trust(server.shownKey, port: port)
        let place = SSHPlace(host: "127.0.0.1", port: port, user: TestSSHServer.user, socketPath: TestSSHServer.path)
        let error = await Self.outcome(SSHLink(place: place, credential: .password("correct horse"), memory: memory))
        XCTAssertNil(error)
    }

    /// A computer nobody trusts yet learns nothing: not the user's name, not the key, not the password.
    func testAnUnknownComputerIsAskedForNothing() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        let link = SSHLink(place: rig.place(), credential: .password("secret"), memory: MemoryStore())
        let error = await Self.outcome(link)
        XCTAssertEqual(error as? SSHFailure, .hostKeyUnknown(rig.server.shownKey))
        XCTAssertEqual(rig.server.accepted, 1)
        XCTAssertEqual(rig.server.offers, [])
    }

    /// And one that shows another key than the trusted one learns nothing either, and ends every
    /// sign-in at that host: the next one doesn't even connect, whoever makes it.
    func testAChangedHostKeyGetsNoCredentialAndEndsEverySignInThere() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.memory.trust(HostKey(blob: Data("the old one".utf8)), port: rig.port)
        let shown = SSHFailure.hostKeyChanged(rig.server.shownKey)
        let first = await Self.outcome(rig.link(.password("secret")))
        XCTAssertEqual(first as? SSHFailure, shown)
        XCTAssertEqual(rig.server.accepted, 1)
        let second = await Self.outcome(rig.link())
        XCTAssertEqual(second as? SSHFailure, shown)
        XCTAssertEqual(rig.server.accepted, 1, "not dialled")
        XCTAssertEqual(rig.server.offers, [])

        // Trusted anew by the person: it goes on.
        rig.server.answer(with: .script { _ in nil })
        rig.memory.trust(rig.server.shownKey, port: rig.port)
        let third = await Self.outcome(rig.link())
        XCTAssertNil(third)
    }

    func testARefusedCredentialIsOfferedOnce() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        for credential in [SSHCredential.password("wrong"), .key(SSHKey(P384.Signing.PrivateKey()))] {
            let before = rig.server.offers.count
            rig.memory.setSignInStop(nil, host: "127.0.0.1", port: rig.port, user: TestSSHServer.user)
            let error = await Self.outcome(rig.link(credential))
            XCTAssertEqual(error as? SSHFailure, .signInRefused)
            XCTAssertEqual(rig.server.offers.count, before + 1)
        }
    }

    /// `MaxAuthTries 1`: the server hangs up instead of saying no.
    func testAServerThatHangsUpAtTheCredentialIsNoLostConnection() async throws {
        let rig = try await Rig(cutsAtRefusal: true)
        defer { rig.server.stop() }
        let error = await Self.outcome(rig.link(.password("wrong")))
        XCTAssertEqual(error as? SSHFailure, .signInCut)
    }

    func testNoSocketAtThePathIsSaidAsThat() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        let error = await Self.outcome(rig.link())
        XCTAssertEqual(error as? SSHFailure, .socketRefused)
    }

    /// Sorted as URLSession's, so the rules above it need nothing new: a refused port is an
    /// answer, and it comes at once.
    func testARefusedPortIsWhatURLSessionCallsIt() async throws {
        let rig = try await Rig()
        rig.server.stop()
        await until { await Self.outcome(rig.link()).map { ($0 as? URLError)?.code == .cannotConnectToHost } ?? false }
        let error = try unwrapped(await Self.outcome(rig.link()))
        XCTAssertEqual((error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(ECONNREFUSED))
    }

    func testANameThatDoesNotResolveIsWhatURLSessionCallsIt() async throws {
        let place = SSHPlace(host: "no-such-host.invalid", user: "u", socketPath: "/s")
        let error = try unwrapped(await Self.outcome(SSHLink(place: place, credential: .password("x"), memory: MemoryStore())))
        XCTAssertEqual(error.code, NSURLErrorCannotFindHost)
    }

    private func unwrapped(_ e: (any Error)?) throws -> NSError { try XCTUnwrap(e) as NSError }

    /// Another SSH, or bytes that make no sense. A server that only says something else first is
    /// within SSH's rules (RFC 4253 §4.2): that attempt ends with its deadline.
    func testSomethingThatIsNoSSHServerEndsTheLink() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        for greeting in [Data("SSH-1.5-old\r\n".utf8), Data(count: 1 << 20),
                         Data("SSH-2.0-x\r\n".utf8) + Data(repeating: 0xFF, count: 4096)] {
            let other = try await Silent(greeting: greeting)
            defer { other.stop() }
            let error = await Self.outcome(rig.link(.password("secret"), port: other.port))
            guard case .protocolBroken = error as? SSHFailure else {
                XCTFail("\(greeting.prefix(12)): \(String(describing: error))")
                continue
            }
        }
    }

    /// The key for the person to look at, from a server that is asked for nothing.
    func testTheHostKeyIsReadWithNothingSent() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        let shown = try await SSHTransport.hostKey(host: "127.0.0.1", port: rig.port, within: 10)
        XCTAssertEqual(shown, rig.server.shownKey)
        XCTAssertTrue(shown.fingerprint.hasPrefix("SHA256:"))
        XCTAssertEqual(rig.server.offers, [])
    }

    /// A computer that takes the connection and then says nothing: the wait has its limit, and
    /// ends at once when it is called off.
    func testReadingTheHostKeyOfASilentComputerEnds() async throws {
        let silent = try await Silent()
        defer { silent.stop() }
        let port = silent.port
        let timedOut = await failure { _ = try await SSHTransport.hostKey(host: "127.0.0.1", port: port, within: 0.2) }
        XCTAssertEqual((timedOut as? URLError)?.code, .timedOut)

        let started = ContinuousClock.now
        let work = Task { try await SSHTransport.hostKey(host: "127.0.0.1", port: port, within: 60) }
        try await Task.sleep(for: .milliseconds(100))
        work.cancel()
        let called = await failure { _ = try await work.value }
        XCTAssertEqual((called as? URLError)?.code, .cancelled)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testClosingDuringASilentHandshakeEndsAtOnce() async throws {
        let silent = try await Silent()
        defer { silent.stop() }
        let rig = try await Rig()
        defer { rig.server.stop() }
        let link = rig.link(port: silent.port)
        async let error = Self.outcome(link)
        await until { silent.accepted > 0 }
        link.close()
        let e = await error
        XCTAssertEqual((e as? URLError)?.code, .cancelled)
    }
}
