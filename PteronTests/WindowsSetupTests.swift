import Foundation
import GlanceModel
import Testing
import RexKit
@testable import Pteron

/// Windows's bootstrap, next to the installer it runs.
private let bootstrapInRepository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Relay/install-bootstrap.ps1")

/// Installing Beacon on Windows from the phone: which computers take which installer, the
/// command that starts Windows's installer, when the setup code may be typed there, and what its
/// exit codes mean.
@MainActor
struct WindowsSetupTests {
    private static let consoleHash = String(repeating: "1a", count: 32)
    private static let runnerHash = String(repeating: "2b", count: 32)
    private static let scriptHash = String(repeating: "3c", count: 32)
    private static let key = "Yn851QvA2ZzvkX/TkpqQcsiIOqUd2wi0jAFRbh+0OP0="
    private static let otherKey = "p6Uwh2Qc232RxSymb4uFSkx/A/4Czn+/+QTz16RbLGE="

    private func release(version: String = "0.8.0", consoleSize: Int = 2_500_000, keys: [String] = [Self.key, Self.otherKey],
                         consoleHash: String = Self.consoleHash) -> VerifiedRelease {
        let v = ReleaseVersion(version)!
        return VerifiedRelease(version: v, minVersion: v, assets: [
            .windowsX64: ReleaseAsset(sha256: consoleHash, size: consoleSize),
            .windowsX64Run: ReleaseAsset(sha256: Self.runnerHash, size: 2_400_000),
        ], expiresAt: .distantFuture, keys: keys,
           installScript: InstallScript(url: HelperRelease.installScriptURL(version: v), sha256: Self.scriptHash))
    }

    /// The bootstrap the app bundles, or the repository's when this build has none.
    private func bootstrapText() throws -> String {
        if let bundled = SetupScript.bootstrap() { return bundled }
        return try String(contentsOf: bootstrapInRepository, encoding: .ascii)
    }

    /// What `-EncodedCommand` runs: the last element, base64 of UTF-16LE.
    private func decoded(_ command: [String]) throws -> String {
        let last = try #require(command.last)
        let data = try #require(Data(base64Encoded: last))
        return try #require(String(data: data, encoding: .utf16LittleEndian))
    }

    // MARK: Which installer

    @Test func theComputerSaysWhichInstallerItTakes() {
        #expect(SetupTarget.decide(platform: "darwin_arm64") == .target(.mac))
        #expect(SetupTarget.decide(platform: "darwin_amd64") == .target(.mac))
        #expect(SetupTarget.decide(platform: "linux_amd64") == .target(.linux))
        #expect(SetupTarget.decide(platform: "Linux_arm64") == .target(.linux))
        #expect(SetupTarget.decide(platform: "windows_amd64") == .target(.windows))
        #expect(SetupTarget.decide(platform: "WINDOWS_AMD64") == .target(.windows))
        #expect(SetupTarget.decide(platform: "windows_arm64") == .windowsOnArm)
        for other in ["windows_386", "windows", "windows_amd64 ", "freebsd_amd64", "darwin", "", nil] as [String?] {
            #expect(SetupTarget.decide(platform: other) == .unknown, "\(other ?? "nil")")
        }
        #expect(SetupTarget.windows.computer == .windows && SetupTarget.linux.computer == .linux && SetupTarget.mac.computer == .mac)
    }

    // MARK: The command

    @Test func theCommandIsPowerShellByItsPathWithTheBootstrapEncoded() throws {
        let text = try bootstrapText()
        let release = release()
        let args = try #require(WindowsBootstrap.installArgs(release: release))
        let script = try #require(release.installScript)
        let command = try #require(WindowsBootstrap.command(template: text, script: script, args: args))
        #expect(Array(command.dropLast()) == [#"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#, "-NoProfile",
                                              "-ExecutionPolicy", "Bypass", "-EncodedCommand"])
        // No element has a space or a quote, so Rex's Windows quoting leaves each one as it is.
        for part in command.dropFirst() { #expect(!part.contains(" ") && !part.contains("\"") && !part.contains("'"), "\(part)") }
        #expect(!command[0].contains("\""))

        let filled = try decoded(command)
        #expect(filled == text.replacingOccurrences(of: "@URL@", with: "https://github.com/theabecaster/rexduo/releases/download/helper-v0.8.0/install.ps1")
            .replacingOccurrences(of: "@SHA256@", with: Self.scriptHash).replacingOccurrences(of: "@ARGS@", with: args))
        #expect(!filled.contains("@URL@") && !filled.contains("@SHA256@") && !filled.contains("@ARGS@"))
        #expect(filled.utf8.allSatisfy { $0 < 0x80 })
        #expect(filled.contains("& $installer " + args + " -Exit"))
        #expect(args == "-Version '0.8.0' -ConsoleSha256 '\(Self.consoleHash)' -ConsoleSize '2500000' "
            + "-RunnerSha256 '\(Self.runnerHash)' -RunnerSize '2400000' -Keys '\(Self.key),\(Self.otherKey)'")
        #expect(command.reduce(command.count - 1) { $0 + $1.count } < 16_000)
    }

    @Test func aRemovalCarriesOnlyUninstall() throws {
        let text = try bootstrapText()
        let script = try #require(release().installScript)
        let command = try #require(WindowsBootstrap.command(template: text, script: script, args: WindowsBootstrap.removeArgs))
        let filled = try decoded(command)
        #expect(filled.contains("& $installer -Uninstall -Exit"))
        #expect(!filled.contains("-Version") && !filled.contains("-Keys"))
    }

    @Test func aValueOutOfItsFormMakesNoCommand() throws {
        let text = try bootstrapText()
        // Each value of the arguments.
        #expect(WindowsBootstrap.installArgs(release: release(consoleHash: String(repeating: "A1", count: 32))) == nil)
        #expect(WindowsBootstrap.installArgs(release: release(consoleHash: "1a")) == nil)
        #expect(WindowsBootstrap.installArgs(release: release(consoleSize: 0)) == nil)
        #expect(WindowsBootstrap.installArgs(release: release(consoleSize: 123_456_789)) == nil)
        #expect(WindowsBootstrap.installArgs(release: release(keys: [])) == nil)
        #expect(WindowsBootstrap.installArgs(release: release(keys: ["not'a key"])) == nil)
        #expect(WindowsBootstrap.installArgs(release: release(version: "10000.0.0")) == nil)
        var macOnly = release()
        macOnly.assets = [.mac: ReleaseAsset(sha256: Self.consoleHash, size: 10)]
        #expect(WindowsBootstrap.installArgs(release: macOnly) == nil)
        // The installer's address and hash.
        let good = try #require(release().installScript)
        let args = try #require(WindowsBootstrap.installArgs(release: release()))
        for url in ["https://example.com/helper-v0.8.0/install.ps1", HelperRelease.base + "helper-v0.8.0/setup.sh",
                    HelperRelease.base + "helper-v0.8.0/install.ps1'; calc #/install.ps1", HelperRelease.base + "helper v0.8.0/install.ps1"] {
            #expect(WindowsBootstrap.command(template: text, script: InstallScript(url: url, sha256: good.sha256), args: args) == nil, "\(url)")
        }
        #expect(WindowsBootstrap.command(template: text, script: InstallScript(url: good.url, sha256: "3C" + Self.scriptHash.dropFirst(2)), args: args) == nil)
        // Arguments that would be code, not values.
        for bad in ["", "-Version '1'; Remove-Item x", "-Version \"$x\"", "-Uninstall`n", "-Version '1' | iex", "@ARGS@"] {
            #expect(WindowsBootstrap.command(template: text, script: good, args: bad) == nil, "\(bad)")
        }
        // A bootstrap that isn't one: a placeholder missing or twice, not ASCII, too big.
        #expect(WindowsBootstrap.command(template: text.replacingOccurrences(of: "@SHA256@", with: "x"), script: good, args: args) == nil)
        #expect(WindowsBootstrap.command(template: text + "\n# @URL@", script: good, args: args) == nil)
        #expect(WindowsBootstrap.command(template: text + "\n# é", script: good, args: args) == nil)
        #expect(WindowsBootstrap.command(template: text + String(repeating: "#", count: 8 << 10), script: good, args: args) == nil)
        #expect(WindowsBootstrap.template("") == nil)
        // A command over the limit is none: Windows takes 32,767 characters.
        let padded = text + "\n#" + String(repeating: "x", count: 7_000 - text.utf8.count)
        #expect(padded.utf8.count <= WindowsBootstrap.maxTemplate)
        let long = String(repeating: "-Keys 'abc' ", count: 1_000)
        #expect(WindowsBootstrap.command(template: padded, script: good, args: long) == nil)
        #expect(WindowsBootstrap.maxCommand == 30_000)
    }

    @Test func theSetupCodeIsInNothingTheBlockIsCreatedWith() throws {
        let code = SetupCode.make()
        let release = release()
        let text = try bootstrapText()
        let script = try #require(release.installScript)
        let args = try #require(WindowsBootstrap.installArgs(release: release))
        let command = try #require(WindowsBootstrap.command(template: text, script: script, args: args))
        let payload = SetupBlock.session(command: command, theme: ThemeStore.fallback)
        let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let sent = try #require(String(data: json, encoding: .utf8))
        let filled = try decoded(command)
        #expect(!sent.contains(code) && !filled.contains(code))
        let options = try #require(payload.arr("initial_windows").first?.obj("layout")?.obj("block")?.obj("options"))
        // Rex starts the program itself, with no shell around it (the probe: `none` is what its
        // options document, on Windows as elsewhere).
        #expect(options.str("shell") == "none")
        #expect(options["command"] as? [String] == command)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: bootstrapInRepository.path), "Relay/install-bootstrap.ps1 is not in the source tree"))
    func theBundledBootstrapIsTheRepositoryFileByteForByte() throws {
        let source = try Data(contentsOf: bootstrapInRepository)
        let url = try #require(Bundle.main.url(forResource: "install-bootstrap", withExtension: "ps1"))
        #expect(try Data(contentsOf: url) == source)
        #expect(SetupScript.bootstrap() == String(data: source, encoding: .ascii))
        #expect(SetupScript.bundled(for: .windows) == SetupScript.bootstrap())
        #expect(SetupScript.bundled(for: .mac) == SetupScript.bundled() && SetupScript.bundled(for: .linux) == SetupScript.bundled())
    }

    // MARK: When the code may be typed

    private static let shellPath = #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#
    /// Where install.ps1 puts Beacon: `%LOCALAPPDATA%\Programs\<Beacon's name>` (Get-BeaconPlaces).
    private static let folder = #"C:\Users\sam\AppData\Local\Programs\"# + Brand.beaconName
    private static let beaconPath = folder + #"\rex-duo-helper.exe"#

    private static func program(_ pid: Int, _ name: String, _ path: String?) -> JSONObject {
        var p: JSONObject = ["pid": pid, "user_id": 0, "user": #"BOX\sam"#, "name": name, "invoked_path": path ?? name,
                             "argv0": path ?? name, "cwd": #"C:\Users\sam"#]
        if let path { p["path"] = path }
        return p
    }

    /// A `process` reply as Rex for Windows gives it while install.ps1 runs Beacon (the probe's
    /// shape: `ancestors` nearest first, ending with the child; `last_exit` null while running).
    private static func reply(front: JSONObject? = program(4410, "rex-duo-helper.exe", beaconPath),
                              ancestors: [JSONObject]? = [program(3120, "powershell.exe", shellPath)],
                              child: JSONObject? = program(3120, "powershell.exe", shellPath),
                              lastExit: Any = NSNull()) -> JSONObject {
        var r: JSONObject = ["last_exit": lastExit, "home": #"C:\Users\sam"#]
        if let front { r["foreground"] = front }
        if let ancestors { r["ancestors"] = ancestors }
        if let child { r["child"] = child }
        return r
    }

    @Test func theCodeIsTypedOnlyWhileBeaconIsInFrontAsTheBlocksPowerShellsChild() {
        #expect(WindowsCodeGate.allows(process: Self.reply()) == 4410)
        // Windows doesn't care about case, nor does the gate.
        let upper = Self.reply(front: Self.program(4410, WindowsCodeGate.program.uppercased(), Self.beaconPath.uppercased()),
                               child: Self.program(3120, "PowerShell.exe", Self.shellPath.lowercased()))
        #expect(WindowsCodeGate.allows(process: upper) == 4410)

        let refused: [(String, JSONObject?)] = [
            ("PowerShell in front", Self.reply(front: Self.program(3120, "powershell.exe", Self.shellPath), ancestors: nil)),
            ("another program in front", Self.reply(front: Self.program(4410, "PING.EXE", #"C:\Windows\System32\PING.EXE"#))),
            ("a name that only starts like Beacon's", Self.reply(front: Self.program(4410, "rex-duo-helper.exe.bak", Self.beaconPath + ".bak"))),
            ("a name that only ends like Beacon's", Self.reply(front: Self.program(4410, "x-rex-duo-helper.exe", Self.folder + #"\x-rex-duo-helper.exe"#))),
            ("Beacon's name outside its folder", Self.reply(front: Self.program(4410, "rex-duo-helper.exe", #"C:\Users\sam\Downloads\rex-duo-helper.exe"#))),
            ("Beacon's name with no path", Self.reply(front: Self.program(4410, "rex-duo-helper.exe", nil))),
            ("the background program", Self.reply(front: Self.program(4410, "rex-duo-helperw.exe", Self.folder + #"\rex-duo-helperw.exe"#))),
            ("the front is the child", Self.reply(front: Self.program(3120, "rex-duo-helper.exe", Self.beaconPath),
                                                  child: Self.program(3120, "rex-duo-helper.exe", Self.beaconPath))),
            ("no ancestors", Self.reply(ancestors: nil)),
            ("empty ancestors", Self.reply(ancestors: [])),
            ("a program between Beacon and PowerShell", Self.reply(ancestors: [Self.program(5000, "cmd.exe", #"C:\Windows\System32\cmd.exe"#),
                                                                              Self.program(3120, "powershell.exe", Self.shellPath)])),
            ("another parent", Self.reply(ancestors: [Self.program(5000, "powershell.exe", Self.shellPath)])),
            ("no child", Self.reply(child: nil)),
            ("a child that isn't PowerShell", Self.reply(child: Self.program(3120, "cmd.exe", #"C:\Windows\System32\cmd.exe"#))),
            ("a PowerShell from elsewhere", Self.reply(child: Self.program(3120, "powershell.exe", #"C:\Users\sam\powershell.exe"#))),
            ("the block's program exited", Self.reply(lastExit: ["exit_code": 0, "error": NSNull()] as JSONObject)),
            ("no front", Self.reply(front: nil)),
            ("a front without a pid", Self.reply(front: ["name": "rex-duo-helper.exe", "path": Self.beaconPath])),
            ("no reply", nil),
            ("an empty reply", [:]),
        ]
        for (what, process) in refused { #expect(WindowsCodeGate.allows(process: process) == nil, "\(what)") }
        #expect(WindowsCodeGate.programPath == #"\Programs\"# + Brand.beaconName + #"\rex-duo-helper.exe"#)
    }

    @Test func twoLooksInARowWithNoChangeOfTheFrontAllowTheCode() {
        let ok = Self.reply()
        var watch = WindowsCodeGate.Watch()
        let look1 = watch.look(ok, changes: 3)
        #expect(!look1)
        let look2 = watch.look(ok, changes: 3)
        #expect(look2)
        #expect(watch.steady(changes: 3) && !watch.steady(changes: 4))

        // Rex said the front changed between the two looks: the count starts again.
        var changed = WindowsCodeGate.Watch()
        let look3 = changed.look(ok, changes: 3)
        #expect(!look3)
        let look4 = changed.look(ok, changes: 4)
        #expect(!look4)
        let look5 = changed.look(ok, changes: 4)
        #expect(look5)

        // Another Beacon in front the second time.
        var other = WindowsCodeGate.Watch()
        let look6 = other.look(ok, changes: 1)
        #expect(!look6)
        let look7 = other.look(Self.reply(front: Self.program(4999, "rex-duo-helper.exe", Self.beaconPath)), changes: 1)
        #expect(!look7)
        let look8 = other.look(Self.reply(front: Self.program(4999, "rex-duo-helper.exe", Self.beaconPath)), changes: 1)
        #expect(look8)

        // A look that refuses in between starts it again too.
        var gap = WindowsCodeGate.Watch()
        let look9 = gap.look(ok, changes: 1)
        #expect(!look9)
        let look10 = gap.look(nil, changes: 1)
        #expect(!look10)
        let look11 = gap.look(ok, changes: 1)
        #expect(!look11)
        let look12 = gap.look(ok, changes: 1)
        #expect(look12)
        #expect(WindowsCodeGate.timeout == 15 && WindowsCodeGate.pause == 0.3)
    }

    @Test func onlyTheCodeStepAsksForTheCode() {
        // Beacon asks with `code` itself once its echo is off; `start` comes after it took the code.
        #expect(SetupCode.isRequest(SetupRecord(state: "working", token: "code", progress: 75), answered: false))
        #expect(!SetupCode.isRequest(SetupRecord(state: "working", token: "start", progress: 85), answered: false))
        #expect(!SetupCode.isRequest(SetupRecord(state: "working", token: "install", progress: 70), answered: false))
    }

    // MARK: Exit codes

    @Test func windowsExitCodesSayWhatInstallPs1Means() {
        let table: [(Int, SetupError?, String?)] = [
            (0, nil, nil),
            (10, .interrupted, "The install stopped before it finished."),
            (11, .unsupportedComputer, "\(Brand.beaconName) isn't available for this computer yet."),
            (13, .network, "studio couldn't download \(Brand.beaconName). Check the internet connection on studio, then try again."),
            (14, .verify, "The download didn't pass its security check, so nothing was installed. Try again later."),
            (15, .write, "studio couldn't put \(Brand.beaconName) in place. Show Details says why."),
            (16, .busy, "Another install is already running on studio."),
            (17, .notStarted, "\(Brand.beaconName) is installed but didn't start."),
            (21, .interrupted, "The install stopped before it finished."),
            (22, .blocked, "Windows Security on studio blocked \(Brand.beaconName). Nothing was installed."),
            (23, .restricted, "studio's security settings don't let \(Brand.beaconName) install from here. Show Details says how to install it by hand."),
            (12, .interrupted, nil), (18, .interrupted, nil), (19, .interrupted, nil), (20, .interrupted, nil),
            (-1, .interrupted, nil), (1, .interrupted, nil), (137, .interrupted, nil),
        ]
        for (code, error, sentence) in table {
            #expect(SetupError(exitCode: code, computer: .windows) == error, "\(code)")
            if let error, let sentence { #expect(error.message(name: "studio", computer: .windows) == sentence, "\(code)") }
            var s = SetupState(kind: .install, computer: .windows)
            s.handle(.release(version: "0.8.0"))
            s.handle(.started)
            s.handle(.exited(code: code))
            #expect(s.error == error, "\(code)")
        }
        #expect(SetupError.blocked.actions(hasTab: true) == [.tryAgain, .showDetails, .close])
        #expect(SetupError.restricted.actions(hasTab: true) == [.showDetails, .close])
        #expect(SetupError.windowsOnArm.actions(hasTab: false) == [.close])
        #expect(SetupError.windowsOnArm.message(name: "studio") == "\(Brand.beaconName) isn't available for Windows on Arm yet.")
    }

    @Test func aMacOrLinuxReadsItsExitCodesAsBefore() {
        for code in [-1, 0, 1, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 137] {
            #expect(SetupError(exitCode: code, computer: .mac) == SetupError(exitCode: code), "\(code)")
            #expect(SetupError(exitCode: code, computer: .linux) == SetupError(exitCode: code), "\(code)")
        }
        // 21 is an old macOS on a Mac, and an unexpected stop on Windows.
        #expect(SetupError(exitCode: 21, computer: .mac) == .oldMacOS)
        #expect(SetupError(exitCode: 21, computer: .windows) == .interrupted)
        // Only `write` and `manual` say something else on Windows.
        for error in [SetupError.network, .verify, .release, .unsupportedComputer, .busy, .notStarted, .interrupted, .identityChanged] {
            #expect(error.message(name: "studio", computer: .windows) == error.message(name: "studio"))
        }
        #expect(SetupError.write.message(name: "studio", computer: .linux) == SetupError.write.message(name: "studio"))
    }

    // MARK: The sheet

    @Test func aWindowsRunAsksNobodyToClickAllow() {
        var s = SetupState(kind: .install, computer: .windows)
        s.handle(.release(version: "0.8.0"))
        s.handle(.started)
        for token in ["download", "verify", "install", "code", "start"] { s.handle(.record(SetupRecord(state: "working", token: token))) }
        #expect(s.step == .installing && s.isStarting)
        s.handle(.notices("undetermined"))
        s.handle(.record(SetupRecord(state: "done", token: "done")))
        s.handle(.exited(code: 0))
        #expect(s.phase == .connecting && s.human == nil)
    }

    @Test func theComputerIsSetOnlyWhileTheRunPrepares() {
        var s = SetupState(kind: .install, computer: .mac)
        s.handle(.target(.windows))
        #expect(s.computer == .windows)
        s.handle(.release(version: "0.8.0"))
        s.handle(.started)
        s.handle(.target(.linux))
        #expect(s.computer == .windows)
        // A Linux guess that was right stays.
        var linux = SetupState(kind: .install, computer: .linux)
        linux.handle(.target(.linux))
        #expect(linux.computer == .linux)
    }
}
