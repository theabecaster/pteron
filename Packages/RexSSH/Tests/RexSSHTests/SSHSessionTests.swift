import CryptoKit
import NIOCore
import XCTest
@testable import RexSSH

/// What the person does with a computer: who it is, the sign-in, the phone's key, and where Rex is.
final class SSHSessionTests: XCTestCase {
    private var server: TestSSHServer!
    private var place = SSHPlace(host: "127.0.0.1", port: 0, user: TestSSHServer.user)
    private var home = URL(fileURLWithPath: "/")
    private let store = MemoryStore()
    private lazy var memory = SSHMemory(store: store)
    private let key = SSHKey(P256.Signing.PrivateKey())
    private let password = "correct horse"

    override func setUp() async throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "home \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        server = TestSSHServer(secret: password)
        server.home = home
        place.port = try await server.start()
    }

    override func tearDown() async throws {
        server.stop()
        try FileManager.default.removeItem(at: home)
    }

    private func open(_ credential: SSHCredential) async throws -> SSHSession {
        try await SSHSession.open(place, credential, memory: memory, within: 10)
    }

    private func refusal(_ credential: SSHCredential) async -> (any Error)? {
        do { try await open(credential).close(); return nil } catch { return error }
    }

    private func trust() throws { try memory.trust(server.shownKey, host: place.host, port: place.port) }

    /// Rex's tool in the Mac app's place. It says `status`, which may name another socket.
    private func tool(_ script: String) throws {
        let folder = home.appending(path: "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "rex")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    private func outcome() async -> (any Error)? {
        await SSHLinkTests.outcome(SSHLink(place: place, credential: .key(key), memory: memory))
    }

    func testFromAnUnknownComputerToRex() async throws {
        // Who it is comes first, with nothing sent.
        let first = await refusal(.key(key))
        XCTAssertEqual(first as? SSHFailure, .hostKeyUnknown(server.shownKey))
        XCTAssertEqual(server.offers, [])
        try trust()
        let second = await refusal(.key(key))
        XCTAssertEqual(second as? SSHSession.Refused, .init(takesPasswords: true))

        let once = OneTimePassword(password)
        let session = try await open(.password(once))
        XCTAssertTrue(once.isSpent)
        let added = try await session.add(key, for: "App")
        XCTAssertTrue(added)
        session.close()
        try await open(.key(key)).close()
        XCTAssertEqual(server.offers.map(\.secret), [key.publicLine, password, key.publicLine])

        // Rex's socket is found, kept, and not looked for again.
        try tool(#"echo '{"endpoint":"unix:\#(TestSSHServer.path)"}'"#)
        server.answer(with: .script { _ in nil })
        let commands = server.commands
        for _ in 0..<2 {
            let error = await outcome()
            XCTAssertNil(error)
        }
        XCTAssertEqual(server.commands, commands + 1)
        XCTAssertEqual(SSHMemory(store: store).socket(place), TestSSHServer.path)
    }

    /// Whatever becomes of the sign-in, the password is used up, and nothing kept has it.
    func testThePasswordIsGoneAfterEveryEnd() async throws {
        let unknown = OneTimePassword(password)
        _ = await refusal(.password(unknown))
        XCTAssertTrue(unknown.isSpent)
        try trust()
        let wrong = OneTimePassword("wrong horse")
        let error = await refusal(.password(wrong))
        XCTAssertEqual(error as? SSHSession.Refused, .init(takesPasswords: true))
        XCTAssertTrue(wrong.isSpent)
        server.mood = .hangsUp
        let cut = OneTimePassword(password)
        let hungUp = await refusal(.password(cut))
        XCTAssertEqual(hungUp as? SSHFailure, .signInCut)
        XCTAssertTrue(cut.isSpent)
        server.stop()
        let unreachable = OneTimePassword(password)
        _ = await refusal(.password(unreachable))
        XCTAssertTrue(unreachable.isSpent)

        XCTAssertEqual(server.offers.map(\.secret), ["wrong horse", password], "each at most once")
        let kept = String(decoding: store.kept ?? Data(), as: UTF8.self)
        XCTAssertFalse(kept.contains("horse"))
        for text in ["\(cut)", String(reflecting: cut), "\(SSHCredential.password(OneTimePassword("horse")))"] {
            XCTAssertFalse(text.contains("horse"), text)
        }
        var dumped = ""
        dump(SSHCredential.password(OneTimePassword("horse")), to: &dumped)
        XCTAssertFalse(dumped.contains("horse"), dumped)
    }

    func testAComputerThatTakesNoPasswordsSaysSo() async throws {
        server.takesPasswords = false
        try trust()
        let error = await refusal(.key(key))
        XCTAssertEqual(error as? SSHSession.Refused, .init(takesPasswords: false))
    }

    /// The person asked, so a kept refusal is no reason; a host key that changed is.
    func testAPersonsSignInPassesARefusalButNotAChangedKey() async throws {
        try trust()
        for n in 1...2 {
            let error = await refusal(.key(key))
            XCTAssertEqual(error as? SSHSession.Refused, .init(takesPasswords: true))
            XCTAssertEqual(server.offers.count, n)
        }
        try memory.trust(HostKey(blob: Data("another".utf8)), host: place.host, port: place.port)
        for credential in [SSHCredential.key(key), .password(password), .key(key)] {
            let error = await refusal(credential)
            XCTAssertEqual(error as? SSHFailure, .hostKeyChanged(server.shownKey))
        }
        XCTAssertEqual(server.offers.count, 2)
        XCTAssertEqual(memory.trustedKey(host: place.host, port: place.port), HostKey(blob: Data("another".utf8)))
        XCTAssertEqual(memory.shownKey(host: place.host, port: place.port), server.shownKey)
    }

    /// Rex moved: the computer is asked once, in the same attempt.
    func testASocketThatMovedIsFoundAgain() async throws {
        try trust()
        server.home = home
        let session = try await open(.password(password))
        _ = try await session.add(key, for: "App")
        session.close()
        try memory.found(place, socket: "/old/rex.sock")
        try tool(#"echo '{"endpoint":"unix:\#(TestSSHServer.path)"}'"#)
        server.answer(with: .script { _ in nil })
        let error = await outcome()
        XCTAssertNil(error)
        XCTAssertEqual(memory.socket(place), TestSSHServer.path)

        // Not there at all, each for its reason, and what was known stays known.
        server.answer(TestSSHServer.path, with: nil)
        let forbidden = await outcome()
        XCTAssertEqual(forbidden as? SSHFailure, .forwardingRefused)
        try tool("echo 'Error: rex server is not running' >&2; exit 1")
        let closed = await outcome()
        // With no socket there is nothing to open, and Rex's own words count.
        XCTAssertEqual(closed as? SSHFailure, .rexClosed)
        try tool("exit 1")
        let unclear = await outcome()
        XCTAssertEqual(unclear as? SSHFailure, .socketRefused)
        XCTAssertEqual(memory.socket(place), TestSSHServer.path)
    }

    func testAFileThatCanNotBeWrittenIsSaid() async throws {
        try trust()
        try Data().write(to: home.appending(path: ".ssh"))
        let session = try await open(.password(password))
        let added = try await session.add(key, for: "App")
        XCTAssertFalse(added)
        session.close()
        XCTAssertEqual(try Data(contentsOf: home.appending(path: ".ssh")), Data())
    }

    /// Cancel after the sign-in and before the command: the computer is asked nothing. During the
    /// command: the connection ends at once and not at the command's limit.
    func testACancelIsHeardBeforeAndDuringACommand() async throws {
        try trust()
        let key = key, server = server!
        for ask in [{ _ = try await $0.add(key, for: "App") }, { _ = try await $0.startRex() }] as [@Sendable (SSHSession) async throws -> Void] {
            let session = try await open(.password(password))
            let commands = server.commands
            let before = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await ask(session)
            }
            do { try await before.value; XCTFail("went on") } catch {}
            await until { server.open == 0 }
            XCTAssertEqual(server.commands, commands)
            XCTAssertFalse(FileManager.default.fileExists(atPath: home.appending(path: ".ssh").path))

            server.holdsCommands = true
            let second = try await open(.password(password))
            let during = Task { try await ask(second) }
            await until { server.commands == commands + 1 }
            let start = ContinuousClock.now
            during.cancel()
            do { try await during.value; XCTFail("went on") } catch {}
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(4), "well before the command's limit of 8 s")
            await until { server.open == 0 }
            server.holdsCommands = false
        }
    }

    func testOnlyTheComputersOfTheListAreKept() async throws {
        let other = SSHPlace(host: "Other", port: 22, user: "u")
        try trust()
        try memory.trust(server.shownKey, host: "other", port: 22)
        try memory.found(place, socket: "/a")
        try memory.found(other, socket: "/b")
        try memory.keepOnly([other])
        let launched = SSHMemory(store: store)
        XCTAssertEqual(try launched.pin(host: place.host, port: place.port), .none)
        XCTAssertNil(launched.socket(place))
        XCTAssertEqual(try launched.pin(host: "other", port: 22), .trusted(server.shownKey))
        XCTAssertEqual(launched.socket(other), "/b")
    }
}
