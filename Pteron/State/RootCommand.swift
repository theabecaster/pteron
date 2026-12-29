import Foundation

/// What a command does, in one plain sentence for somebody who doesn't know Linux. It goes above the command
/// and never in its place. Nil unless every word of the command was understood: a newer root program may know
/// commands that this app doesn't.
///
/// It promises no more than is known. `dnf` and `pacman` may find another package under a name than the one
/// that is called so, so the sentence says who looks.
struct RootCommand {
    static func sentence(_ request: RootRequest) -> String? {
        guard let name = request.arguments.first, let tool = Tool(rawValue: name), tool.files.contains(request.file) else { return nil }
        let words = request.arguments.dropFirst()
        let options = words.filter { $0.hasPrefix("-") }, rest = words.filter { !$0.hasPrefix("-") }
        guard rest.allSatisfy(isName) else { return nil }
        return switch tool {
        case .apt: apt(options, rest)
        case .dnf: dnf(options, rest)
        case .pacman: pacman(options, rest)
        case .systemctl: systemctl(options, rest)
        }
    }

    private enum Tool: String {
        case apt = "apt-get", dnf, pacman, systemctl

        var files: [String] {
            self == .dnf ? ["/usr/bin/dnf5", "/usr/bin/dnf"] : ["/usr/bin/\(rawValue)"]
        }
    }

    /// A letter or digit first, and nothing that could be read as part of the sentence.
    private static func isName(_ word: String) -> Bool {
        func plain(_ c: UInt8) -> Bool { (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) }
        return word.utf8.first.map(plain) == true && word.utf8.allSatisfy { plain($0) || "+-._:~^=@".utf8.contains($0) }
    }

    /// Longer lists are counted: the names stand in the command.
    private static let mostNames = 5

    private static let updatesAll = "Updates the installed packages."
    private static let removesUnused = "Removes packages that came with others and aren't needed any more."

    private static func apt(_ options: [String], _ rest: [String]) -> String? {
        let bare = "--no-install-recommends", quiet = ["-y", "-q", "-qq"]
        guard let verb = rest.first, options.allSatisfy({ (quiet + [bare]).contains($0) }) else { return nil }
        let names = rest.dropFirst().map(package)
        // A sign at the end turns installing and removing around.
        guard rest.dropFirst().allSatisfy({ !$0.hasSuffix("-") && !(verb == "remove" && $0.hasSuffix("+")) }) else { return nil }
        let less = options.contains(bare) ? " Leaves out what they only recommend." : ""
        switch (verb, names.isEmpty) {
        case ("update", true): return less.isEmpty ? "Gets the newest list of packages. Installs nothing." : nil
        case ("install", false): return "Installs or updates \(list(names, "packages"))." + less
        case ("upgrade", true): return updatesAll + less
        case ("remove", false): return less.isEmpty ? "Removes \(list(names, "packages")), and what needs \(names.count == 1 ? "it" : "them")." : nil
        case ("autoremove", true): return less.isEmpty ? removesUnused : nil
        default: return nil
        }
    }

    /// `name:arch=version`, as somebody would say it: one computer can have the same package for two architectures.
    private static func package(_ word: String) -> String {
        let parts = word.split(separator: "=", maxSplits: 1)
        guard let name = parts.first?.split(separator: ":", maxSplits: 1).joined(separator: " for ") else { return word }
        return parts.count == 2 ? "\(name) (version \(parts[1]))" : name
    }

    private static func dnf(_ options: [String], _ rest: [String]) -> String? {
        guard let verb = rest.first, options.allSatisfy({ ["-y", "-q"].contains($0) }) else { return nil }
        let names = Array(rest.dropFirst())
        switch (verb, names.isEmpty) {
        case ("install", false): return "Installs or updates \(found(names, by: "dnf"))."
        case ("remove", false): return "Removes \(found(names, by: "dnf")), and what needs it."
        case ("upgrade", true): return updatesAll
        case ("upgrade", false): return "Updates \(found(names, by: "dnf"))."
        case ("autoremove", true): return removesUnused
        default: return nil
        }
    }

    private static func pacman(_ options: [String], _ names: [String]) -> String? {
        let operations = options.filter { !["--noconfirm", "--needed"].contains($0) }
        guard operations.count == 1 else { return nil }
        switch (operations[0], names.isEmpty) {
        case ("-S", false): return "Installs or updates \(found(names, by: "pacman"))."
        case ("-Syu", true): return updatesAll
        case ("-Syu", false): return "Updates the installed packages, and installs \(found(names, by: "pacman"))."
        case ("-R", false): return "Removes \(found(names, by: "pacman"))."
        case ("-Rs", false): return "Removes \(found(names, by: "pacman")), and what only it needed."
        default: return nil
        }
    }

    private static func systemctl(_ options: [String], _ rest: [String]) -> String? {
        guard let verb = rest.first, rest.count > 1, options.allSatisfy({ $0 == "--now" }) else { return nil }
        let units = Array(rest.dropFirst()), now = !options.isEmpty
        guard units.allSatisfy({ unit in [".service", ".socket", ".timer"].contains { unit.hasSuffix($0) && unit != $0 } }) else { return nil }
        let what = self.units(units), it = units.count == 1 ? "it" : "them"
        switch verb {
        case "start" where !now: return "Starts \(what)."
        case "stop" where !now: return "Stops \(what)."
        case "restart" where !now: return "Stops \(what) and starts \(it) again."
        case "reload" where !now: return "Has \(what) read \(units.count == 1 ? "its" : "their") settings again."
        case "enable": return "From now on, starts \(what) when the computer starts." + (now ? " Also starts \(it) now." : "")
        case "disable": return "No longer starts \(what) when the computer starts." + (now ? " Also stops \(it) now." : "")
        default: return nil
        }
    }

    private static func units(_ all: [String]) -> String {
        for (ending, one, many) in [(".service", "service", "services"), (".timer", "timer", "timers")] where all.allSatisfy({ $0.hasSuffix(ending) }) {
            let names = all.map { String($0.dropLast(ending.count)) }
            return all.count > mostNames ? list(names, many) : "the \(all.count == 1 ? one : many) \(list(names, many))"
        }
        return list(all, "units")
    }

    private static func found(_ names: [String], by tool: String) -> String {
        "what \(tool) finds under \(names.count == 1 ? "the name" : names.count > mostNames ? "" : "the names")".trimmingCharacters(in: .whitespaces)
            + " \(list(names, "names"))"
    }

    private static func list(_ names: [String], _ noun: String) -> String {
        if names.count > mostNames { return "\(names.count) \(noun)" }
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
}
