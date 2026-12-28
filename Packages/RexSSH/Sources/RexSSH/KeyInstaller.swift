import CryptoKit
import Foundation

/// Adds the phone's public key to the account's `~/.ssh/authorized_keys`. The file is only ever
/// appended to, with one write of one line: a connection that is cut leaves it as it was or with
/// the whole line. The key goes to the script's input and never into a command.
struct KeyInstaller {
    /// The app's name, which the line ends with.
    let app: String

    /// What the line of a key ends with, for the person who looks at the file: made from the public
    /// key, so the lines of two devices don't look alike.
    func comment(_ line: String) -> String {
        let blob = line.split(separator: " ").dropFirst().first.flatMap { Data(base64Encoded: String($0)) } ?? Data()
        return "\(app)-" + SHA256.hash(data: blob).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// A line of the file that holds the key, read as sshd reads it (for `grep -E`): blanks, options
    /// if there are any, blanks, the algorithm, blanks, the key. An option may hold blanks and `\"`
    /// between quotes. A comment holds no key, whether it is the line or comes after another key.
    static func pattern(_ line: String) -> String {
        let quoted = #""([^"\]|[\]+[^\])*""#
        let options = ##"([^[:blank:]"#\]|[\]+[^[:blank:]\]|\##(quoted))+"##
        let key = line.replacingOccurrences(of: "+", with: "[+]").replacingOccurrences(of: " ", with: "[[:blank:]]+")
        return "^[[:blank:]]*(\(options)[[:blank:]]+)?\(key)([[:space:]]|$)"
    }

    enum Outcome: String {
        case added, present
        /// The file or the folder can't be written, or is something else than a file or a folder.
        case refused
    }

    /// `line`: "algorithm base64", without a comment.
    func add(_ line: String) -> SSHCommand {
        SSHCommand([
            // The whole line and the marker after it, or nothing was asked.
            "IFS= read -r k", "IFS= read -r r", "IFS= read -r e", #"if [ "$e" = "$m" ]; then :; else end; fi"#,
            #"no() { echo refused; end; }"#,
            #"if [ -z "$HOME" ]; then no; fi"#,
            #"d="$HOME/.ssh""#, #"a="$d/authorized_keys""#, "umask 077",
            #"if [ -d "$d" ]; then :; else mkdir "$d" 2>/dev/null || no; fi"#,
            // A link to nothing: making its target is nobody's wish.
            #"if [ -L "$a" ] && [ -e "$a" ]; then :; elif [ -L "$a" ]; then no; fi"#,
            #"has() { LC_ALL=C grep -Eq -e "$r" "$a" 2>/dev/null; }"#,
            "n=1",
            #"if [ -e "$a" ]; then n=0; if [ -f "$a" ] && [ -r "$a" ] && [ -w "$a" ]; then :; else no; fi; "# +
                #"if has; then echo present; end; fi; fi"#,
            // A last line without its end gets one first.
            #"t="#, #"if [ -s "$a" ]; then t=$(tail -c 1 "$a"); fi"#,
            #"if [ -n "$t" ]; then k=$(echo; echo "$k"; echo .); k=${k%.}; else k=$(echo "$k"; echo .); k=${k%.}; fi"#,
            #"printf %s "$k" 2>/dev/null >>"$a" || no"#,
            #"if [ $n = 1 ] && command -v restorecon >/dev/null 2>&1; then restorecon -R "$d" >/dev/null 2>&1; fi"#,
            #"if has; then echo added; else no; fi"#,
        ], input: { "\(line) \(comment(line))\n\(Self.pattern(line))\n\($0)\n" })
    }

    /// For the person to run on the computer, in any of its shells: one word in single quotes for
    /// `/bin/sh`, as `SSHCommand`'s, and the key after it. Short, because nobody should run what they
    /// can't read. They are the account's owner, so it also sets the modes sshd wants, which opens a
    /// file that was read-only. It adds nothing where the key stands in the file in any way, even in
    /// a comment: a second line would undo what the first one restricts, and the person can look.
    /// The empty line before it ends a last line that has no end.
    ///
    /// First it looks for `computer`, the host key the person trusted, among the computer's own, so on
    /// another computer it changes nothing. It can't tell another one from one that keeps its host keys
    /// elsewhere, so it only says what it looks like. `host`: the computer's address, for that.
    /// `folder`: where sshd keeps the host keys, on a Mac and on Linux.
    func command(_ line: String, on computer: HostKey, at host: String, folder: String = "/etc/ssh") -> String {
        let parts = line.split(separator: " ")
        // Only what means nothing to a shell between quotes.
        let name = host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_:".contains($0)) } ? host : "that computer"
        let check = #"grep -qsF "$2" \#(folder)/ssh_host_*.pub || { echo "This does not look like \#(name). Nothing was added."; exit 1; }; "#
        let script = check + ["cd", "mkdir -p .ssh", "chmod 700 .ssh", "cd ./.ssh", "touch authorized_keys", "chmod 600 authorized_keys",
                      #"if grep -qF "$1" authorized_keys; then echo "The key is there already."; "# +
                          #"else printf "\n%s\n" "\#(parts[0]) $1 \#(comment(line))" >>authorized_keys && echo "The key was added."; fi"#]
            .joined(separator: " && ")
        // Two backslashes are one to fish.
        precondition(!script.contains(where: "'!\n\r".contains) && !script.contains(#"\\"#), "a command that a shell could read in another way")
        return "/bin/sh -c '\(script)' sh \(parts[1]) \(computer.blob.base64EncodedString())"
    }
}
