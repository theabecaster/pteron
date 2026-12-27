import Foundation

/// The first message of a task, made safe to hand to a program as one argument.
enum TaskMessage {
    /// The longest message passed along, in bytes. A longer one waits in Compose.
    static let limit = 16 << 10

    /// What was typed without control characters, except line ends and tabs. The space around it
    /// stays: the first line's indentation may matter. Compose gets this text.
    static func clean(_ typed: String) -> String {
        let lines = typed.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let kept = lines.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control }
        return String(String.UnicodeScalarView(kept))
    }

    /// Nothing to send.
    static func isBlank(_ typed: String) -> Bool {
        clean(typed).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The message as an argument, or nil when it must wait in Compose: it is empty or too long,
    /// or the computer isn't known to be a Mac or Linux. On Windows an agent often starts through
    /// a `.cmd` file, where `cmd.exe` would read `%`, `&` and quotes in it once more.
    static func argument(_ typed: String, platform: String?, folder: String?) -> String? {
        var message = clean(typed)
        guard isUnix(platform), folder?.hasPrefix("/") != false, !isBlank(typed) else { return nil }
        // One word could be one of the program's own commands ("update").
        if !message.contains(where: \.isWhitespace) { message += " " }
        // A dash in front would make it an option.
        if message.hasPrefix("-") { message = " " + message }
        return message.utf8.count <= limit ? message : nil
    }

    /// `platform` is `server.version`'s, such as `darwin_arm64`.
    static func isUnix(_ platform: String?) -> Bool {
        guard let p = platform?.lowercased() else { return false }
        return p.hasPrefix("darwin") || p.hasPrefix("linux")
    }
}
