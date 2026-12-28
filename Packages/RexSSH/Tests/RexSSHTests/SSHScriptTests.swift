import CryptoKit
import XCTest
@testable import RexSSH

/// The scripts the app runs on a computer, each run by every login shell that is here, in a home
/// folder of its own. `scripts/ssh-linux-check.sh` runs these on Linux too, in a container
/// (`SSH_CHECK_RUN`: a program that takes the home folder, the shell and the command).
final class SSHScriptTests: XCTestCase {
    private static let runner = ProcessInfo.processInfo.environment["SSH_CHECK_RUN"]
    private static let shells = runner != nil ? ["sh", "bash", "zsh", "fish", "dash"]
        : ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh", "/bin/tcsh"].filter(FileManager.default.isExecutableFile)

    private var home = URL(fileURLWithPath: "/")
    private var file: URL { home.appending(path: ".ssh/authorized_keys") }
    private let line = SSHKey(P256.Signing.PrivateKey()).publicLine
    private let installer = KeyInstaller(app: "App")
    private let computer = HostKey(blob: Data("a host key + / of this computer".utf8))
    /// The person's command, on a computer whose host keys are in the home folder's `host`.
    private var personal: String { installer.command(line, on: computer, at: "studio.local", folder: #""$HOME"/host"#) }
    private var added: String { "\(line) \(installer.comment(line))\n" }
    private var b64: Substring { line.split(separator: " ")[1] }
    /// Lines that hold the key for sshd, and lines that only look so.
    private var holds: [String] {
        let tabs = line.replacingOccurrences(of: " ", with: "\t")
        return ["\(line)", "\(line) my phone\n", "restrict,port-forwarding \(line)\nssh-rsa B\n", "ssh-rsa B\n \t\(tabs)\tmy phone\n",
                "from=\"192.0.2.1\"\t\(line)\n", "command=\"echo \\\"a b\\\" # c\",no-pty   \(tabs)\r\n"]
    }
    private var looksSo: [String] {
        ["#\(line) off\n", " \t# \(line) off\n", "\t#\(line)\n", "ssh-rsa \(b64)x\n", "ssh-rsa BBBB my \(b64) key\n", "ssh-rsa BBBB \(line)\n",
         "command=\"x \(line) y\" ssh-rsa BBBB\n", "command=\"x\\\" \(line) \" ssh-rsa BBBB\n"]
    }

    override func setUpWithError() throws {
        // The name has what a shell trips over.
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "a home $(x) \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        _ = try? Self.output("/bin/chmod", ["-R", "u+rwX", home.path], [:], Data())
        try FileManager.default.removeItem(at: home)
    }

    private static func output(_ program: String, _ arguments: [String], _ environment: [String: String], _ input: Data) throws -> String {
        let p = Process(), out = Pipe(), feed = Pipe()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = arguments
        if !environment.isEmpty { p.environment = environment }
        (p.standardOutput, p.standardInput, p.standardError) = (out, feed, FileHandle.nullDevice)
        try p.run()
        try? feed.fileHandleForWriting.write(contentsOf: input)
        try? feed.fileHandleForWriting.close()
        let said = try out.fileHandleForReading.readToEnd() ?? Data()
        p.waitUntilExit()
        return String(decoding: said, as: UTF8.self)
    }

    /// As `sshd` runs a command: the login shell with `-c`. `sent`: how much of the input arrives.
    @discardableResult
    private func run(_ command: SSHCommand, by shell: String, sent: Int? = nil) throws -> [String]? {
        let input = Data(command.input.utf8)
        return command.answer(in: try said(command.line, by: shell, sent.map { input.prefix($0) } ?? input))
    }

    private func said(_ line: String, by shell: String, _ input: Data = Data()) throws -> String {
        if let runner = Self.runner {
            return try Self.output(runner, [home.path, shell, line], ProcessInfo.processInfo.environment, input)
        }
        return try Self.output(shell, ["-c", line], ["HOME": home.path, "PATH": "/usr/bin:/bin"], input)
    }

    private func write(_ text: String, mode: Int = 0o600) throws {
        try? FileManager.default.removeItem(at: home.appending(path: ".ssh"))
        try FileManager.default.createDirectory(at: home.appending(path: ".ssh"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    /// This computer's host keys, `mine` among them.
    private func host(_ mine: HostKey) throws {
        let folder = home.appending(path: "host")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("ssh-rsa QUJD root@box\n".utf8).write(to: folder.appending(path: "ssh_host_rsa_key.pub"))
        try Data("ssh-ed25519 \(mine.blob.base64EncodedString()) root@box\n".utf8).write(to: folder.appending(path: "ssh_host_ed25519_key.pub"))
    }

    private func content() -> String? { (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } }
    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    // MARK: The key

    func testTheFirstKeyMakesTheFolderAndTheFileForTheAccountAlone() throws {
        for shell in Self.shells {
            try? FileManager.default.removeItem(at: home.appending(path: ".ssh"))
            XCTAssertEqual(try run(installer.add(line), by: shell), ["added"], shell)
            XCTAssertEqual(content(), added, shell)
            XCTAssertEqual(try mode(file.deletingLastPathComponent()), 0o700, shell)
            XCTAssertEqual(try mode(file), 0o600, shell)
            XCTAssertEqual(try run(installer.add(line), by: shell), ["present"], shell)
            XCTAssertEqual(content(), added, "once: \(shell)")
        }
    }

    func testEveryOtherLineStaysAsItWasByteForByte() throws {
        for old in ["ssh-ed25519 AAAA someone@desk\n", "no end", "# a comment \\n $(x) `y` 'z' \"q\" !\n\n\t \r\n", "\u{feff}ünï\n\n",
                    "from=\"*.example\",command=\"echo \\\"hi\\\"\" ssh-rsa BBBB x"] + looksSo {
            for shell in Self.shells {
                try write(old, mode: 0o640)
                XCTAssertEqual(try run(installer.add(line), by: shell), ["added"], "\(shell) \(old)")
                XCTAssertEqual(content(), old + (old.utf8.last == 10 ? "" : "\n") + added, "\(shell) \(old)")
                XCTAssertEqual(try mode(file), 0o640, "what is there isn't the app's to change")
            }
        }
    }

    func testAKeyThatIsThereWithOptionsOrAnotherNameIsNotAddedAgain() throws {
        for old in holds {
            for shell in Self.shells {
                try write(old)
                XCTAssertEqual(try run(installer.add(line), by: shell), ["present"], shell)
                XCTAssertEqual(content(), old, shell)
            }
        }
    }

    /// The connection is cut while the line is on its way: at every byte of it nothing is written,
    /// or the whole line.
    func testAnInputThatIsCutWritesNothing() throws {
        let shell = Self.shells[0]
        let old = "ssh-rsa B\n"
        try write(old)
        let command = installer.add(line), whole = command.input.utf8.count
        for sent in Array(stride(from: 0, to: whole - 2, by: 7)) + [whole - 2] {
            XCTAssertEqual(try run(command, by: shell, sent: sent), [], "\(sent)")
            XCTAssertEqual(content(), old, "\(sent)")
        }
        // Only the last line break is missing.
        XCTAssertEqual(try run(command, by: shell, sent: whole - 1), ["added"])
        XCTAssertEqual(content(), old + added)
    }

    func testLinksAndWhatCanNotBeWrittenAreLeftAlone() throws {
        let fm = FileManager.default
        for shell in Self.shells {
            // A link to a file elsewhere stays a link, and the file it leads to gets the line.
            try write("")
            let real = home.appending(path: "keys")
            try Data("ssh-rsa B\n".utf8).write(to: real)
            try fm.removeItem(at: file)
            try fm.createSymbolicLink(atPath: file.path, withDestinationPath: "../keys")
            XCTAssertEqual(try run(installer.add(line), by: shell), ["added"], shell)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: file.path), "../keys")
            XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "ssh-rsa B\n" + added)

            // A link to nothing.
            try fm.removeItem(at: real)
            XCTAssertEqual(try run(installer.add(line), by: shell), ["refused"], shell)
            XCTAssertFalse(fm.fileExists(atPath: real.path))

            // A folder in the file's place, and a file in the folder's.
            try fm.removeItem(at: file)
            try fm.createDirectory(at: file, withIntermediateDirectories: false)
            XCTAssertEqual(try run(installer.add(line), by: shell), ["refused"], shell)
            try fm.removeItem(at: file.deletingLastPathComponent())
            try Data("x".utf8).write(to: file.deletingLastPathComponent())
            XCTAssertEqual(try run(installer.add(line), by: shell), ["refused"], shell)
            XCTAssertEqual(try Data(contentsOf: file.deletingLastPathComponent()), Data("x".utf8))
            try fm.removeItem(at: file.deletingLastPathComponent())

            // Read only.
            try write("ssh-rsa B\n", mode: 0o400)
            XCTAssertEqual(try run(installer.add(line), by: shell), ["refused"], shell)
            XCTAssertEqual(content(), "ssh-rsa B\n")
            XCTAssertEqual(try mode(file), 0o400)
        }
    }

    /// The command the person runs by themselves does the same in their shell, and opens a file
    /// that was read-only.
    func testTheCommandForThePersonAddsTheLineOnce() throws {
        try host(computer)
        for shell in Self.shells {
            for (old, mode) in [(nil, 0), ("ssh-rsa B\n", 0o600), ("no end", 0o644), ("ssh-rsa B\n", 0o400)] as [(String?, Int)] {
                try? FileManager.default.removeItem(at: home.appending(path: ".ssh"))
                if let old { try write(old, mode: mode) }
                for said in ["added", "already"] {
                    XCTAssertTrue(try self.said(personal, by: shell).contains(said), "\(shell) \(old ?? "") \(said)")
                    XCTAssertEqual(content(), (old ?? "") + "\n" + added, shell)
                    XCTAssertEqual(try self.mode(file), 0o600)
                    XCTAssertEqual(try self.mode(file.deletingLastPathComponent()), 0o700)
                }
            }
        }
    }

    /// A key that is there in any way, restricted or in a comment, never gets a second line, which
    /// would lift what the first one restricts.
    func testTheCommandForThePersonLeavesAKeyThatIsThere() throws {
        try host(computer)
        for shell in Self.shells {
            for old in holds + looksSo {
                try write(old, mode: 0o400)
                XCTAssertTrue(try said(personal, by: shell).contains("already"), "\(shell) \(old)")
                XCTAssertEqual(content(), old, shell)
                XCTAssertEqual(try mode(file), 0o600)
            }
        }
    }

    /// `cd` looks in `CDPATH` first, for a name that doesn't say where it is.
    func testTheCommandForThePersonStaysInTheHomeFolder() throws {
        try host(computer)
        let other = home.appending(path: "other/.ssh")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        for shell in Self.shells {
            try? FileManager.default.removeItem(at: home.appending(path: ".ssh"))
            XCTAssertTrue(try said(#"env CDPATH="$HOME/other" "# + personal, by: shell).contains("added"), shell)
            XCTAssertEqual(content(), "\n" + added, shell)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), [], shell)
        }
    }

    /// An address that a shell could read as something else is not in the command.
    func testTheCommandNamesOnlyAPlainAddress() {
        for host in ["studio.local", "10.0.0.139", "fd00::7"] {
            XCTAssertTrue(installer.command(line, on: computer, at: host).contains("look like \(host). "))
        }
        for host in ["$(x)", "a\"b", "a'b", "a`b", "a b"] {
            XCTAssertTrue(installer.command(line, on: computer, at: host).contains("look like that computer. "))
        }
    }

    /// Pasted on another computer it changes nothing and says so: one with other host keys, and one
    /// with none, as a Mac whose Remote Login was never on.
    func testTheCommandForThePersonDoesNothingOnAnotherComputer() throws {
        for shell in Self.shells {
            for others in [true, false] {
                try? FileManager.default.removeItem(at: home.appending(path: "host"))
                if others {
                    try host(HostKey(blob: Data("another host key".utf8)))
                    // A key it only knows of is not its own.
                    try Data("ssh-ed25519 \(computer.blob.base64EncodedString())\n".utf8).write(to: home.appending(path: "host/old-server.pub"))
                }
                try? FileManager.default.removeItem(at: home.appending(path: ".ssh"))
                for _ in 0..<2 {
                    XCTAssertEqual(try said(personal, by: shell), "This does not look like studio.local. Nothing was added.\n", shell)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: home.appending(path: ".ssh").path), shell)
                }
                try write("ssh-rsa B", mode: 0o640)
                XCTAssertEqual(try said(personal, by: shell), "This does not look like studio.local. Nothing was added.\n", shell)
                XCTAssertEqual(content(), "ssh-rsa B", shell)
                XCTAssertEqual(try mode(file), 0o640, shell)
            }
        }
    }

    /// Nobody should run what they can't read.
    func testTheCommandForThePersonIsShortAndHasTheKeyOnce() {
        let command = installer.command(line, on: computer, at: "studio.local"), host = computer.blob.base64EncodedString()
        XCTAssertEqual(command.components(separatedBy: b64).count, 2)
        XCTAssertEqual(command.components(separatedBy: host).count, 2)
        XCTAssertTrue(command.contains("/etc/ssh/ssh_host_*.pub"))
        XCTAssertLessThan(command.count - b64.count - host.count, 450)
    }

    func testTheLinesOfTwoDevicesEndDifferently() {
        let other = SSHKey(P256.Signing.PrivateKey()), mine = installer.comment(line)
        XCTAssertNotNil(mine.wholeMatch(of: /App-[0-9a-f]{8}/), mine)
        XCTAssertEqual(installer.comment(line), mine)
        XCTAssertNotEqual(other.lineEnd(for: "App"), mine)
        XCTAssertTrue(other.command(for: "App", on: computer, at: "studio.local").contains(other.lineEnd(for: "App")))
    }

    // MARK: Rex

    /// A made-up `rex` where the Mac app keeps its own, which is looked at first.
    private func tool(_ script: String) throws {
        let folder = home.appending(path: "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "rex")
        try Data("#!/bin/sh\necho \"$@\" >>\"$HOME/asked\"\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    private var asked: Set<String> {
        Set(((try? String(contentsOf: home.appending(path: "asked"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
    }

    func testRexIsFoundThroughItsTool() throws {
        let path = "/x y/ü \"q\"/rex.sock"
        let json = try String(decoding: JSONSerialization.data(withJSONObject: ["endpoint": "unix:\(path)", "pid": 1], options: .prettyPrinted), as: UTF8.self)
        try tool("echo a warning >&2\ncat <<'X'\n\(json)\nX")
        for shell in Self.shells {
            let found = RexFinder(try XCTUnwrap(run(RexFinder.look(), by: shell), shell))
            XCTAssertEqual(found.system, Self.runner == nil ? .mac : .linux)
            XCTAssertEqual(found.server, .running)
            XCTAssertEqual(found.socket, path)
        }
        XCTAssertEqual(asked, ["--autostart=false --timeout 3s server status --json"], "nothing is started")
    }

    func testAServerThatIsNotRunningIsSaidOnlyWhenRexSaysIt() throws {
        for (script, server) in [("echo 'Error: rex server is not running: dial' >&2; exit 1", RexFinder.Server.stopped),
                                 ("echo 'Error: timed out' >&2; exit 1", .unknown), ("exit 0", .unknown),
                                 ("echo 'it is not running'; exit 3", .unknown), ("echo '{\"pid\":1}'", .unknown)] {
            try tool(script)
            for shell in Self.shells {
                XCTAssertEqual(RexFinder(try XCTUnwrap(run(RexFinder.look(), by: shell))).server, server, "\(shell) \(script)")
            }
        }
        XCTAssertEqual(asked.count, 1)
    }

    /// On a Mac the script does nothing, even if it is run by mistake.
    func testStartRexIsForLinux() throws {
        try tool("exit 0")
        for shell in Self.shells {
            XCTAssertEqual(try run(RexFinder.start(), by: shell), Self.runner == nil ? [] : ["started"])
        }
        XCTAssertEqual(asked, Self.runner == nil ? [] : ["server start"])
    }

    func testTheReasonFollowsWhatRexSays() {
        let running = ["tool", #"{"endpoint":"unix:///run/a%20b/rex.sock"}"#, "status 0"], stopped = ["tool", "Error: rex server is not running", "status 1"]
        XCTAssertEqual(RexFinder(["system Linux"] + running).socket, "/run/a b/rex.sock")
        XCTAssertEqual(RexFinder(["system Linux"] + running).failure, .forwardingRefused)
        XCTAssertEqual(RexFinder(["system Linux"] + stopped).failure, .rexStopped)
        XCTAssertEqual(RexFinder(["system Darwin"] + stopped).failure, .rexClosed)
        XCTAssertEqual(RexFinder(["system FreeBSD"] + stopped).failure, .socketRefused)
        XCTAssertEqual(RexFinder(["system Linux"]).failure, .socketRefused, "no tool: nobody can tell")
        XCTAssertEqual(RexFinder([]).failure, .socketRefused)
        for bad in ["relative", "/a\tb", "/" + String(repeating: "x", count: 2000)] {
            XCTAssertNil(RexFinder(["system Linux", "socket \(bad)"]).socket)
        }
    }

    /// What a shell prints of its own, before and after, is not an answer, and neither is half of one.
    func testOnlyWhatIsBetweenTheMarkersCounts() throws {
        let command = RexFinder.look()
        let marker = try XCTUnwrap(command.line.split(separator: " ").last)
        XCTAssertEqual(command.answer(in: "Welcome\nsystem Linux\n\(marker)\nsystem Darwin\n\n\(marker) end\nbye"), ["system Darwin"])
        XCTAssertNil(command.answer(in: "\(marker)\nsystem Darwin\n"))
        XCTAssertNil(command.answer(in: "system Darwin\n\(marker) end"))
        XCTAssertNotEqual(RexFinder.look().line, command.line, "a new marker each time")
        XCTAssertFalse(installer.add(line).line.contains(line.split(separator: " ")[1]), "the key is no part of a command")
    }
}
