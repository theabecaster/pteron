import CryptoKit
import NIOCore
import XCTest
@testable import RexSSH

/// What a link sends, to whom, and what it says when it doesn't come about.
final class SSHLinkTests: XCTestCase {
    /// Opens the link; the error it ended with, or nil once it is signed in.
    nonisolated static func outcome(_ link: SSHLink) async -> (any Error)? {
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

    private final class Calls: @unchecked Sendable {
        // `@unchecked`: `n` is read and written under `lock`.
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func add() { lock.withLock { n += 1 } }
    }

    func testTheKeySignsIn() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.server.answer(with: .script { _ in nil })
        let error = await Self.outcome(rig.link())
        XCTAssertNil(error)
        XCTAssertEqual(rig.server.offers, [.init(user: TestSSHServer.user, secret: SSHKey(rig.key).publicLine)])
    }

    /// A computer that never answers for the socket: the attempt ends by itself, a channel that
    /// opens after all is closed and used by nobody, and the link serves the next one.
    func testASocketThatNeverOpensTimesOut() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.server.answer(with: .script { _ in nil })
        rig.server.holdsChannels = true
        let link = rig.link(), used = Calls()
        let open: @Sendable () async -> (any Error)? = {
            await failure(within: 12) {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                    link.loop.execute {
                        link.channel { _ in used.add(); c.resume() } failed: { c.resume(throwing: $0) }
                        link.open()
                    }
                }
            }
        }
        let error = await open()
        XCTAssertEqual((error as? URLError)?.code, .timedOut)
        XCTAssertEqual(rig.server.opened.count, 1)
        rig.server.holdsChannels = false
        await until { rig.server.socketsClosed == 1 }
        XCTAssertEqual(used.count, 0)
        let next = await open()
        XCTAssertNil(next)
        XCTAssertEqual(used.count, 1)
        XCTAssertEqual(rig.server.accepted, 1)
        link.close()
    }

    /// While the computer's bytes come on another channel, its answer may be behind them: a
    /// channel and a command wait on, up to the whole time. With nothing coming they end after
    /// one step.
    func testBytesFromTheComputerRenewAStepsTime() async throws {
        let rig = try await Rig(), data = try FakeDataServer()
        defer { rig.server.stop(); data.stop() }
        rig.server.answer(with: .port(await data.start()))
        let link = rig.link(limit: .init(step: .milliseconds(500), whole: .seconds(3)))
        let other = rig.socket(on: link)
        try await within(10) { try await other.ping() }
        rig.server.answer(with: .script { _ in nil })
        rig.server.holdsChannels = true
        rig.server.home = FileManager.default.temporaryDirectory
        rig.server.holdsCommands = true
        let channel: @Sendable () async throws -> Void = {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                link.loop.execute { link.channel { _ in c.resume() } failed: { c.resume(throwing: $0) } }
            }
        }
        let command: @Sendable () async throws -> Void = { _ = try await link.run(SSHCommand(["say 1"])).get() }
        for (what, step) in [("channel", channel), ("command", command)] {
            for busy in [true, false] {
                let bytes = Task { while busy, !Task.isCancelled { try await other.ping(); try await Task.sleep(for: .milliseconds(50)) } }
                let start = ContinuousClock.now
                let error = await failure(within: 10, step)
                let took = ContinuousClock.now - start
                bytes.cancel()
                _ = await bytes.result
                XCTAssertEqual((error as? URLError)?.code, .timedOut, what)
                if busy { XCTAssertGreaterThanOrEqual(took, .seconds(3), what) } else { XCTAssertLessThan(took, .seconds(2), what) }
            }
        }
        // The server answers what it held, or its promises are never kept.
        rig.server.holdsChannels = false
        await until { rig.server.socketsClosed == 2 }
        link.close()
    }

    func testAPasswordSignsIn() async throws {
        let server = TestSSHServer(secret: "correct horse")
        defer { server.stop() }
        let port = try await server.start()
        server.answer(with: .script { _ in nil })
        let memory = SSHMemory(store: nil)
        memory.trust(server.shownKey, port: port)
        let place = SSHPlace(host: "127.0.0.1", port: port, user: TestSSHServer.user)
        let error = await Self.outcome(SSHLink(place: place, credential: .password("correct horse"), memory: memory))
        XCTAssertNil(error)
    }

    /// A computer nobody trusts yet learns nothing: not the user's name, not the key, not the password.
    func testAnUnknownComputerIsAskedForNothing() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        let link = SSHLink(place: rig.place(), credential: .password("secret"), memory: SSHMemory(store: nil))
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
        for (n, credential) in [SSHCredential.password("wrong"), .key(SSHKey(P384.Signing.PrivateKey()))].enumerated() {
            let error = await Self.outcome(rig.link(credential))
            XCTAssertEqual(error as? SSHFailure, .signInRefused)
            XCTAssertEqual(rig.server.offers.count, n + 1)
        }
    }

    /// `MaxAuthTries 1`: the server hangs up instead of saying no. The password isn't kept or
    /// counted, since nothing offers it again.
    func testAServerThatHangsUpAtThePasswordIsNoLostConnection() async throws {
        let rig = try await Rig(cutsAtRefusal: true)
        defer { rig.server.stop() }
        let before = rig.store.kept
        let error = await Self.outcome(rig.link(.password("wrong")))
        XCTAssertEqual(error as? SSHFailure, .signInCut)
        XCTAssertEqual(rig.store.kept, before)
    }

    /// Two connections to one account at once: the second offers nothing before the first has its
    /// answer, and nothing at all when that is a no.
    func testOneSignInAtATimeAndARefusalEndsTheOthers() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.server.mood = .waits
        let first = rig.link(.key(SSHKey(P384.Signing.PrivateKey())))
        async let refused = Self.outcome(first)
        await until { rig.server.offers.count == 1 }
        async let second = Self.outcome(rig.link())
        await until { rig.server.accepted == 2 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.server.offers.count, 1, "the second waits for the first one's answer")
        rig.server.answerWaiting()
        let (a, b) = await (refused, second)
        XCTAssertEqual(a as? SSHFailure, .signInRefused)
        XCTAssertEqual(b as? SSHFailure, .signInRefused)
        XCTAssertEqual(rig.server.offers.count, 1)
    }

    /// A link that ends while it has the turn, or while it waits for it, holds up nobody.
    func testALinkThatEndsGivesItsTurnAway() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.server.answer(with: .script { _ in nil })
        rig.server.mood = .waits
        let first = rig.link(), waiting = rig.link()
        async let a = Self.outcome(first)
        await until { rig.server.offers.count == 1 }
        async let b = Self.outcome(waiting)
        await until { rig.server.accepted == 2 }
        async let c = Self.outcome(rig.link())
        await until { rig.server.accepted == 3 }
        try await Task.sleep(for: .milliseconds(100))
        rig.server.mood = .judges
        waiting.close()
        first.close()
        let ends = await (a, b, c)
        XCTAssertEqual((ends.0 as? URLError)?.code, .cancelled)
        XCTAssertEqual((ends.1 as? URLError)?.code, .cancelled)
        XCTAssertNil(ends.2)
        XCTAssertEqual(rig.server.offers.count, 2)
    }

    /// Before the phone's first unlock nothing can be read of what it knows: nothing is dialled,
    /// nothing is taken for an unknown computer, and later all is as it was.
    func testWithoutItsMemoryNothingIsDialled() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.server.answer(with: .script { _ in nil })
        rig.store.lock(true)
        let memory = rig.launchedAgain(), kept = rig.store.kept
        let error = await Self.outcome(SSHLink(place: rig.place(), credential: .key(SSHKey(rig.key)), memory: memory))
        XCTAssertEqual(error as? SSHFailure, .protocolBroken("memory"))
        XCTAssertEqual(rig.server.accepted, 0)
        rig.store.lock(false)
        XCTAssertEqual(rig.store.kept, kept)
        let later = await Self.outcome(SSHLink(place: rig.place(), credential: .key(SSHKey(rig.key)), memory: memory))
        XCTAssertNil(later)
    }

    func testNoSocketAtThePathIsSaidAsThat() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        let error = await Self.outcome(rig.link())
        XCTAssertEqual(error as? SSHFailure, .socketRefused, "it runs no commands, so nothing says why")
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
        let place = SSHPlace(host: "no-such-host.invalid", user: "u")
        let error = try unwrapped(await Self.outcome(SSHLink(place: place, credential: .password("x"), memory: SSHMemory(store: nil))))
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
