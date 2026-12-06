import Foundation
import GlanceModel
import RexKit

// Installing and removing Beacon on a Windows computer from the phone, without the network or
// Rex in it: which installer a computer takes, the command that starts Windows's installer in a
// tab, when the setup code may be typed there, and what its exit codes mean. The flow is in
// docs/notifications.md, and the installer's side in docs/helper.md ("The app's bootstrap").

// MARK: - Which installer

/// The installer a computer takes, from `server.version`'s platform: `setup.sh` on a Mac or on
/// Linux, `install.ps1` on 64-bit Windows on an Intel or AMD processor.
enum SetupTarget: Equatable {
    case mac, linux, windows

    enum Decision: Equatable {
        case target(SetupTarget)
        /// Windows on an Arm processor, which Beacon has no build for yet.
        case windowsOnArm
        /// A system Beacon doesn't run on, or one not known yet.
        case unknown
    }

    /// `platform` is `server.version`'s, such as `darwin_arm64` or `windows_amd64`, in any case.
    static func decide(platform: String?) -> Decision {
        guard let p = platform?.lowercased() else { return .unknown }
        if p.hasPrefix("darwin_") { return .target(.mac) }
        if p.hasPrefix("linux_") { return .target(.linux) }
        if p == "windows_amd64" { return .target(.windows) }
        if p == "windows_arm64" { return .windowsOnArm }
        return .unknown
    }

    /// The computer the install sheet words itself for.
    var computer: SetupState.Computer {
        switch self {
        case .mac: .mac
        case .linux: .linux
        case .windows: .windows
        }
    }
}

// MARK: - The command

/// The command that starts Windows's installer in a tab: Windows PowerShell, by its absolute
/// path, runs the bootstrap (`Relay/install-bootstrap.ps1`, in the app bundle) given as
/// `-EncodedCommand`, which downloads `install.ps1` of the release, checks its SHA-256 against the
/// one the signed release list names, and runs it with the arguments the phone checked. The setup
/// code is in nothing here: Beacon reads it from the tab (`WindowsCodeGate`).
enum WindowsBootstrap {
    /// By its absolute path, so a `powershell.exe` put on the search path is never the one run.
    /// Rex reports no system root, and Windows is on `C:` on every computer the app knows.
    static let powershell = #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#
    /// The most the bootstrap's text may weigh.
    static let maxTemplate = 8 << 10
    /// The most characters the whole command may have; Windows takes 32,767.
    static let maxCommand = 30_000
    /// install.ps1's arguments for a removal: it downloads nothing then.
    static let removeArgs = "-Uninstall"
    static let placeholders = ["@URL@", "@SHA256@", "@ARGS@"]

    /// The bootstrap's text when it is one: ASCII, at most `maxTemplate` bytes, with each
    /// placeholder exactly once.
    static func template(_ text: String) -> String? {
        guard !text.isEmpty, text.utf8.count <= maxTemplate, text.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        guard placeholders.allSatisfy({ text.components(separatedBy: $0).count == 2 }) else { return nil }
        return text
    }

    /// install.ps1's arguments for an install of a release checked for Windows. Each value is in
    /// its own pattern, and none can hold a `'`, so single quotes keep each one whole.
    static func installArgs(release: VerifiedRelease) -> String? {
        guard let console = release.assets[.windowsX64], let runner = release.assets[.windowsX64Run] else { return nil }
        let version = release.version.description, keys = release.keys.joined(separator: ",")
        let consoleSize = String(console.size), runnerSize = String(runner.size)
        guard SetupArgs.isVersion(version), HelperRelease.isHex64(console.sha256), HelperRelease.isHex64(runner.sha256),
              SetupArgs.isSize(consoleSize), SetupArgs.isSize(runnerSize), SetupArgs.isKeyList(keys) else { return nil }
        return "-Version '\(version)' -ConsoleSha256 '\(console.sha256)' -ConsoleSize '\(consoleSize)' "
            + "-RunnerSha256 '\(runner.sha256)' -RunnerSize '\(runnerSize)' -Keys '\(keys)'"
    }

    /// The whole command for the block, nil when a value isn't in its form or the command would be
    /// too long. `template` is the bootstrap's text, `args` `installArgs` or `removeArgs`.
    static func command(template text: String, script: InstallScript, args: String) -> [String]? {
        guard let text = template(text), isURL(script.url), HelperRelease.isHex64(script.sha256), isArgs(args) else { return nil }
        let filled = text.replacingOccurrences(of: "@URL@", with: script.url)
            .replacingOccurrences(of: "@SHA256@", with: script.sha256)
            .replacingOccurrences(of: "@ARGS@", with: args)
        guard let utf16 = filled.data(using: .utf16LittleEndian) else { return nil }
        let command = [powershell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand", utf16.base64EncodedString()]
        guard command.reduce(command.count - 1, { $0 + $1.utf16.count }) <= maxCommand else { return nil }
        return command
    }

    /// The release's own install.ps1: under the release address, in letters, digits and `/ . : -`.
    private static func isURL(_ url: String) -> Bool {
        url.hasPrefix(HelperRelease.base) && url.hasSuffix("/install.ps1")
            && url.utf8.allSatisfy { isAlphanumeric($0) || [0x2F, 0x2E, 0x3A, 0x2D].contains($0) }
    }

    /// Arguments as `installArgs` and `removeArgs` make them: letters, digits, spaces and
    /// `' + / = , . -`, and nothing PowerShell reads as code.
    private static func isArgs(_ args: String) -> Bool {
        !args.isEmpty && args.utf8.allSatisfy { isAlphanumeric($0) || [0x20, 0x27, 0x2B, 0x2F, 0x3D, 0x2C, 0x2E, 0x2D].contains($0) }
    }

    private static func isAlphanumeric(_ c: UInt8) -> Bool {
        (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c)
    }
}

// MARK: - When the code may be typed

/// Whether the setup code may be typed into the installer's tab on Windows, where Rex can't say
/// whether a terminal echoes (`input_mode` is unsupported there). Beacon reads the code itself
/// with the echo off, and asks for it with the `code` record once the echo is off and earlier
/// keys are thrown away. Rex names the record's writer (`SetupRecord.owner`), and the request
/// belongs to that one program (`Request`): the app types only while Rex's `process` shows it in
/// front, as the direct child of the block's own PowerShell, and never into any other program.
enum WindowsCodeGate {
    static let program = "rex-duo-helper.exe"
    /// Where Beacon's console program is installed, at the end of its path.
    static let programPath = #"\Programs\"# + Brand.beaconName + #"\rex-duo-helper.exe"#
    static let shell = "powershell.exe"
    static let shellPath = #"\WindowsPowerShell\v1.0\powershell.exe"#
    /// How long Beacon has to come to the front once it asked, and the pause between two looks.
    /// Defender may scan a new program before it starts.
    static let timeout: TimeInterval = 15
    static let pause: TimeInterval = 0.3
    /// How long a refused run leaves the installer to end by itself before its tab is closed.
    /// The installer may be putting the earlier Beacon back (install.ps1, Restore-BeaconInstalled),
    /// and closing the tab ends it part way.
    static let settle: TimeInterval = 60

    /// The pid of Beacon in front when one `process` reply allows the code, else nil. A reply
    /// missing a field is a no. Names and paths are compared without case, as Windows does.
    static func allows(process: JSONObject?) -> Int? {
        guard let process, process["last_exit"] == nil || process["last_exit"] is NSNull,
              let child = process.obj("child"), let front = process.obj("foreground"),
              let started = child.int("pid"), let pid = front.int("pid"), pid != started,
              same(child.str("name"), shell), ends(child.str("path"), shellPath),
              same(front.str("name"), program), ends(front.str("path"), programPath) else { return nil }
        // Beacon's parent is the block's own PowerShell and nothing else: Rex lists the
        // foreground's parents nearest first, ending with the block's program.
        let ancestors = process.arr("ancestors")
        guard ancestors.count == 1, ancestors[0].int("pid") == started else { return nil }
        return pid
    }

    private static func same(_ a: String?, _ b: String) -> Bool {
        a?.caseInsensitiveCompare(b) == .orderedSame
    }

    private static func ends(_ path: String?, _ suffix: String) -> Bool {
        guard let path, path.utf16.count > suffix.utf16.count else { return false }
        return path.lowercased().hasSuffix(suffix.lowercased())
    }

    enum Verdict: Equatable {
        /// Look again after `pause`.
        case wait
        /// Type the code now, once.
        case type
        /// Never type: the request is over.
        case refuse
    }

    /// A run's one request for the code, bound to the Beacon that made it: the pid Rex gave as
    /// the `code` record's owner. Two looks in a row must show that Beacon in front
    /// (`allows`), and nothing else. Once it was seen there, any other program in front, or a
    /// change of the front (`process_changed`) to another, ends the request for good, as does
    /// its record going away with it (`program_status_removed`). A later Beacon, such as the one
    /// install.ps1 starts again when it puts the earlier one back, never gets the code: it
    /// didn't ask, and a run asks once.
    struct Request: Equatable {
        /// The Beacon that asked.
        let pid: Int
        /// It was seen in front, as `allows` wants it.
        private(set) var seen = false
        private var passes = 0
        /// The request is over; nothing is typed.
        private(set) var over = false

        /// The request in a `code` record, when Rex names Beacon's console program as its
        /// writer. Nil for a record without an owner, or written by anything else.
        init?(_ record: SetupRecord) {
            guard let owner = record.owner, owner.name.caseInsensitiveCompare(WindowsCodeGate.program) == .orderedSame else { return nil }
            pid = owner.pid
        }

        /// One `process` reply.
        mutating func look(_ process: JSONObject?) -> Verdict {
            guard !over else { return .refuse }
            if WindowsCodeGate.allows(process: process) == pid {
                seen = true
                passes += 1
                return passes >= 2 ? .type : .wait
            }
            passes = 0
            // A look that failed says nothing about the front: the next one decides.
            guard let process else { return .wait }
            let front = process.obj("foreground")?.int("pid")
            let exited = !(process["last_exit"] == nil || process["last_exit"] is NSNull)
            // Beacon left the front, or is there but not as the block's PowerShell's child.
            // Before it was seen, Rex may still show what was in front before it.
            if seen || front == pid || exited { over = true }
            return over ? .refuse : .wait
        }

        /// Rex says the program in front changed (`process_changed`), to the one of this pid, or
        /// to none. Before Beacon was seen in front this may be Rex catching up with it.
        mutating func changed(front: Int?) {
            guard front != pid else { return }
            passes = 0
            if seen { over = true }
        }

        /// The request's record went away: Rex removes a program's records when it leaves the front.
        mutating func ended() {
            over = true
        }
    }
}

// MARK: - Exit codes

extension SetupError {
    /// The installer's exit code on this computer. On a Mac or Linux it is `setup.sh`'s
    /// (`init(exitCode:)`); on Windows `install.ps1`'s or the bootstrap's, where 21 is an
    /// unexpected stop, not an old macOS.
    init?(exitCode: Int, computer: SetupState.Computer) {
        guard computer == .windows else {
            self.init(exitCode: exitCode)
            return
        }
        switch exitCode {
        case 0: return nil
        case 11: self = .unsupportedComputer
        case 13: self = .network
        case 14: self = .verify
        case 15: self = .write
        case 16: self = .busy
        case 17: self = .notStarted
        case 22: self = .blocked
        case 23: self = .restricted
        // 10: arguments or a garbled code; 21: the bootstrap fell through or an error nobody
        // expected. Anything else too.
        default: self = .interrupted
        }
    }
}
