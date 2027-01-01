import XCTest
@testable import RexKit
@testable import RexSSH

/// Against a real Rex, whose program `SSH_CHECK_REX` names; skipped without it. The test starts a
/// server of its own, on a Unix socket in a temporary folder, with its own state, an empty
/// configuration and an environment that names no other server, and stops it at the end.
@MainActor
final class SSHRexTests: XCTestCase {
    private var rex: Process?
    private var program = "", folder = URL(fileURLWithPath: "/")
    private var rig: Rig!
    private struct NotStarted: Error {}
    private static let lastLine = "the end of the text"
    private var socket: String { folder.path + "/rex.sock" }
    private var environment: [String: String] {
        ["HOME": folder.path + "/home", "TMPDIR": folder.path + "/tmp", "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh",
         "USER": NSUserName(), "LOGNAME": NSUserName(), "LANG": "en_US.UTF-8"]
    }

    override func setUp() async throws {
        guard let p = ProcessInfo.processInfo.environment["SSH_CHECK_REX"] else { throw XCTSkip("needs SSH_CHECK_REX") }
        program = p
        let folder = FileManager.default.temporaryDirectory.appending(path: "zz-\(UInt32.random(in: 0 ... .max))")
        self.folder = folder
        // Also when the rest of this fails.
        addTeardownBlock { @MainActor in
            self.rig?.server.stop()
            if let rex = self.rex { await self.end(rex) }
            try FileManager.default.removeItem(at: folder)
        }
        for d in ["home", "tmp", "state"] {
            try FileManager.default.createDirectory(at: folder.appending(path: d), withIntermediateDirectories: true)
        }
        try Data().write(to: folder.appending(path: "init.lua"))
        let lines = (0..<6000).map { "\u{1b}[3\($0 % 8)m\($0)\u{1b}[0m a line of \u{1b}[1mcoloured\u{1b}[0m output, number \($0 * 7919 % 10_007)" }
        try Data((lines + [Self.lastLine]).joined(separator: "\n").utf8).write(to: folder.appending(path: "text"))
        rex = try run(["server", "run", "--listen", "unix://" + socket, "--state-dir", folder.path + "/state",
                       "--config", folder.path + "/init.lua", "--restore=false"])
        await until { FileManager.default.fileExists(atPath: self.socket) }
        // `cat` at the end shows what is typed, and nothing of the user's is read.
        let new = try run(["-S", "unix://" + socket, "--autostart=false", "new", "zz-ssh", "--shell=none", "--",
                           "/bin/sh", "-c", "cat \(folder.path)/text; exec cat"])
        await until { !new.isRunning }
        if new.isRunning { await end(new) }
        guard new.terminationReason == .exit, new.terminationStatus == 0 else { throw NotStarted() }
        rig = try await Rig()
    }

    /// Asks it to stop, and stops it when it doesn't. It is gone after this.
    private func end(_ p: Process) async {
        p.terminate()
        await until(20) { !p.isRunning }
        guard p.isRunning else { return }
        kill(p.processIdentifier, SIGKILL)
        await until { !p.isRunning }
    }

    private func run(_ arguments: [String]) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = arguments
        p.environment = environment
        p.currentDirectoryURL = folder
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    private struct Pane { var session: String, block: String }

    private func connect() async throws -> (RexControl, Pane) {
        let control = RexControl(address: "ssh://someone@127.0.0.1", client: ClientInfo(name: "test", version: "0", label: "test"),
                                 transport: rig.transport())
        try await control.connect()
        let list = try await control.callAny("session.list")
        let session = try XCTUnwrap(Self.first("session:", in: list))
        let view = try await control.call("session.attach", ["session_id": session])
        let pane = Pane(session: session, block: try XCTUnwrap(Self.first("block:", in: view)))
        // `cat` may still be writing: from here on the terminal has all of the text.
        await until {
            let screen = try? await control.call("com.superlogical.terminal.format", ["session_id": pane.session, "block_id": pane.block])
            return screen?.str("content")?.contains(Self.lastLine) == true
        }
        return (control, pane)
    }

    /// The first ID of a kind anywhere in an answer.
    private static func first(_ prefix: String, in any: Any) -> String? {
        switch any {
        case let s as String: s.hasPrefix(prefix) ? s : nil
        case let a as [Any]: a.lazy.compactMap { first(prefix, in: $0) }.first
        case let o as JSONObject: o.keys.sorted().lazy.compactMap { k in first(prefix, in: k) ?? o[k].flatMap { first(prefix, in: $0) } }.first
        default: nil
        }
    }

    private func stream(_ control: RexControl, _ hello: [UInt8]) async throws -> (SSHDataSocket, DataFrame.Welcome) {
        let s = try XCTUnwrap(control.openDataSocket(subprotocol: "rex.data.terminal.v1") as? SSHDataSocket)
        let answer = try await within(10) { try await s.send(Data(hello)); return try await s.receive() }
        return (s, try DataFrame.welcome([UInt8](XCTUnwrap(answer))))
    }

    private func start(_ control: RexControl, _ pane: Pane) async throws -> (SSHDataSocket, DataFrame.Welcome) {
        let answer = try await control.call("data.connect", ["session_id": pane.session, "block_id": pane.block,
                                                             "data_ref_id": "terminal", "subprotocol": "rex.data.terminal.v1"])
        return try await stream(control, try XCTUnwrap(DataFrame.ticketHello(XCTUnwrap(answer.str("ticket")))))
    }

    private final class Heard: @unchecked Sendable {
        // `@unchecked`: `data` is read and written under `lock`.
        private let lock = NSLock()
        private var data = Data()
        var all: Data { lock.withLock { data } }
        func add(_ d: Data) { lock.withLock { data += d } }
    }

    /// Everything the stream has to say, until it is quiet for a second. Then its connection is
    /// dropped, and what came until that moment is all there is.
    private func hear(_ s: SSHDataSocket) async throws -> Data {
        let heard = Heard()
        let reader = Task { while let d = try? await s.receive() { heard.add(d) } }
        await until(30) {
            let before = heard.all.count
            try? await Task.sleep(for: .seconds(1))
            return before > 0 && heard.all.count == before
        }
        s.abort()
        try await within(10) { await reader.value }
        return heard.all
    }

    /// The stream's bytes without its channel nonce, a number that Rex makes for each stream, with
    /// more digits or fewer.
    private func content(_ d: Data, _ w: DataFrame.Welcome) -> Data {
        var out = d
        while let mark = out.range(of: Data("rex1;\(w.nonce);".utf8)) { out.replaceSubrange(mark, with: Data("rex1".utf8)) }
        return out
    }

    func testASnapshotIsTheSameCompressedAndAResumeCountsItInflated() async throws {
        // Without the offer in the request, as a server that takes none sees it.
        rig.server.answer(with: .unix(socket, hidesOffer: true))
        var (control, pane) = try await connect()
        let creators = try await control.callAny("block_creator.list")
        var before = rig.server.sentToClient
        _ = try await control.callAny("block_creator.list")
        let plainList = rig.server.sentToClient - before
        before = rig.server.sentToClient
        var (s, welcome) = try await start(control, pane)
        let plain = try await hear(s)
        let plainWire = rig.server.sentToClient - before
        let expected = content(plain, welcome)
        control.invalidate()

        rig.server.answer(with: .unix(socket))
        (control, pane) = try await connect()
        before = rig.server.sentToClient
        let list = try await control.callAny("block_creator.list")
        let packedList = rig.server.sentToClient - before
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: list, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: creators, options: .sortedKeys))
        before = rig.server.sentToClient
        (s, welcome) = try await start(control, pane)
        let first = try await hear(s)
        let packedWire = rig.server.sentToClient - before
        XCTAssertGreaterThan(first.count, 100_000)
        XCTAssertNotEqual(content(first, welcome), first, "the nonce is where it is looked for")
        XCTAssertTrue(content(first, welcome) == expected, "the snapshots differ")
        XCTAssertLessThan(packedWire * 2, plainWire)
        XCTAssertLessThan(packedList * 2, plainList)
        print("snapshot of \(first.count) bytes: \(plainWire) on the wire plain, \(packedWire) compressed; creators' list: \(plainList), \(packedList)")

        // Cut between two messages by now, and more is written while nobody listens.
        try await Task.sleep(for: .milliseconds(300))
        _ = try await control.call("com.superlogical.terminal.write", ["session_id": pane.session, "block_id": pane.block,
                                                                       "args": ["data": "after the cut\n"] as JSONObject])
        let (again, resumed) = try await stream(control, DataFrame.resumeHello(token: welcome.token, received: UInt64(first.count)))
        XCTAssertEqual(resumed.nonce, welcome.nonce)
        let rest = try await hear(again)
        XCTAssertTrue(String(decoding: rest, as: UTF8.self).hasPrefix("after the cut\r\n"), String(decoding: rest.prefix(200), as: UTF8.self))
        control.invalidate()
    }
}
