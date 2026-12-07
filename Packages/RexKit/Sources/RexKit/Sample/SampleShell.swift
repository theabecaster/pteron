import Foundation

/// The sample's shell: a prompt, a line editor (printable keys, Backspace, Control-C, -L, -U,
/// Return) and a few commands over a small made-up home folder. Everything else is "command not
/// found". Nothing it runs leaves the app.
@MainActor
final class SampleShell: SampleProgram {
    /// The working folder, as `~/…`.
    private(set) var cwd: String
    private var line = SampleInputLine()
    /// Commands typed and their output, drawn before the first prompt.
    private let opening: [String]

    let status: SampleStatus? = nil
    var animating: Bool { false }
    var process: String { "zsh" }
    var title: String { cwd }

    init(cwd: String, opening: [String] = []) {
        self.cwd = SampleFiles.isDirectory(cwd) ? cwd : "~"
        self.opening = opening
    }

    func start(_ screen: SampleScreen) {
        var lines: [SampleLine] = []
        for command in opening {
            lines.append(SampleLine(prompt + SampleInputLine.escape(command)))
            lines += run(command, screen)
        }
        screen.update(commit: lines, live: liveLines, cursor: liveCursor)
    }

    func input(_ keys: [SampleKey], _ screen: SampleScreen) {
        var commit: [SampleLine] = []
        var changed = false
        for key in keys {
            switch key {
            case .enter:
                let command = line.text
                commit.append(SampleLine(prompt + line.markup))
                line.text = ""
                let out = run(command, screen)
                if out == Self.clearMarker {
                    // What was to be added would be cleared at once with the rest.
                    commit = []
                    screen.clear(live: liveLines, cursor: liveCursor)
                    changed = false
                    continue
                }
                commit += out
                changed = true
            case .interrupt:
                commit.append(SampleLine(prompt + line.markup + "‹k›^C‹/›"))
                line.text = ""
                changed = true
            case .clearScreen:
                commit = []
                screen.clear(live: liveLines, cursor: liveCursor)
                changed = false
            case .char, .backspace, .clearLine:
                line.apply(key)
                changed = true
            case .escape:
                break
            }
        }
        if changed || !commit.isEmpty { screen.update(commit: commit, live: liveLines, cursor: liveCursor) }
    }

    func tick(_ screen: SampleScreen) {}

    func clear(_ screen: SampleScreen) { screen.clear(live: liveLines, cursor: liveCursor) }

    // MARK: Prompt

    var prompt: String {
        var p = "‹c›\(cwd)‹/›"
        if let branch = SampleFiles.branch(of: cwd) { p += " ‹m›\(branch)‹/›" }
        return p + " ‹g›❯‹/› "
    }

    private var liveLines: [SampleLine] { [SampleLine(prompt + line.markup)] }
    private var liveCursor: (line: Int, col: Int) {
        (0, SampleWidth.cells(SampleLine.strip(prompt + line.markup)))
    }

    // MARK: Commands

    /// Stands for `clear`'s output: the screen is cleared instead.
    static let clearMarker = [SampleLine("\u{0}clear")]

    /// What `command` prints, as lines; it may change the working folder.
    func run(_ command: String, _ screen: SampleScreen) -> [SampleLine] {
        let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let name = words.first else { return [] }
        let args = Array(words.dropFirst())
        switch name {
        case "help":
            return [
                SampleLine("This shell knows a few commands:"),
                SampleLine("  ‹b›ls‹/›  ‹b›cd‹/›  ‹b›pwd‹/›  ‹b›cat‹/›  ‹b›echo‹/›  ‹b›date‹/›  ‹b›clear‹/›"),
                SampleLine("  ‹b›whoami‹/›  ‹b›uname‹/›  ‹b›rex‹/›  ‹b›npm test‹/›"),
                SampleLine("  ‹b›git status‹/›  ‹b›git log‹/›"),
            ]
        case "ls":
            let target = args.first { !$0.hasPrefix("-") }
            let path = target.map { SampleFiles.resolve($0, from: cwd) } ?? cwd
            guard let entries = SampleFiles.list(path) else {
                return [SampleLine("ls: \(SampleInputLine.escape(target ?? path)): No such file or directory")]
            }
            return Self.columns(entries, width: screen.cols).map(SampleLine.init)
        case "pwd":
            return [SampleLine(SampleFiles.absolute(cwd))]
        case "cd":
            let target = args.first ?? "~"
            let path = SampleFiles.resolve(target, from: cwd)
            guard SampleFiles.isDirectory(path) else {
                return [SampleLine("cd: no such file or directory: \(SampleInputLine.escape(target))")]
            }
            cwd = path
            return []
        case "cat":
            guard let target = args.first else { return [] }
            let path = SampleFiles.resolve(target, from: cwd)
            guard let text = SampleFiles.file(path) else {
                let why = SampleFiles.isDirectory(path) ? "Is a directory" : "No such file or directory"
                return [SampleLine("cat: \(SampleInputLine.escape(target)): \(why)")]
            }
            return text.map(SampleLine.init)
        case "echo":
            let text = args.joined(separator: " ").replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "")
            return [SampleLine(SampleInputLine.escape(text))]
        case "date":
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "EEE MMM d HH:mm:ss zzz yyyy"
            return [SampleLine(f.string(from: Date()))]
        case "clear":
            return Self.clearMarker
        case "whoami":
            return [SampleLine(SampleFiles.user)]
        case "uname":
            return [SampleLine(args.contains("-a") ? "Darwin sample.local 25.1.0 arm64" : "Darwin")]
        case "git":
            return git(args)
        case "rex":
            return [
                SampleLine("Rex runs on your own computer and keeps"),
                SampleLine("sessions like these. This is a sample"),
                SampleLine("computer. To use your own, set it up"),
                SampleLine("from the Setup Guide."),
            ]
        case "npm":
            guard args.first == "test" || args.first == "t" else {
                return [SampleLine("Only ‹b›npm test‹/› runs here.")]
            }
            guard let repo = SampleFiles.repo(of: cwd), let out = SampleFiles.npmTest(repo) else {
                return [SampleLine("‹r›npm error‹/› Missing script: \"test\"")]
            }
            return out.map(SampleLine.init)
        default:
            return [SampleLine("zsh: command not found: \(SampleInputLine.escape(name))")]
        }
    }

    /// Names laid out as `ls` lays them out: in columns down, as many as fit `width` cells,
    /// folders in bold blue.
    static func columns(_ names: [String], width: Int) -> [String] {
        guard !names.isEmpty else { return [] }
        let plain = names.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        let column = (plain.map(\.count).max() ?? 0) + 2
        let across = max(1, min(names.count, (width + 2) / column))
        let down = (names.count + across - 1) / across
        return (0..<down).map { row in
            var line = ""
            for c in 0..<across {
                let i = c * down + row
                guard i < names.count else { break }
                let shown = names[i].hasSuffix("/") ? "‹b›‹u›\(plain[i])‹/›" : plain[i]
                let last = c == across - 1 || i + down >= names.count
                line += last ? shown : shown + String(repeating: " ", count: column - plain[i].count)
            }
            return line
        }
    }

    private func git(_ args: [String]) -> [SampleLine] {
        guard let repo = SampleFiles.repo(of: cwd) else {
            return [SampleLine("fatal: not a git repository")]
        }
        switch args.first {
        case "status":
            return SampleFiles.gitStatus(repo).map(SampleLine.init)
        case "log":
            return SampleFiles.gitLog(repo).map(SampleLine.init)
        case nil:
            return [SampleLine("usage: git status | git log")]
        default:
            return [SampleLine("git: '\(SampleInputLine.escape(args[0]))' is not available here."),
                    SampleLine("Try git status or git log.")]
        }
    }
}
