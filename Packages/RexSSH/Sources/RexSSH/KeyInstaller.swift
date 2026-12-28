import Foundation

/// Adds the phone's public key to the account's `~/.ssh/authorized_keys`. The file is only ever
/// appended to, with one write of one line: a connection that is cut leaves it as it was or with
/// the whole line. The key goes to the script's input and never into a command.
enum KeyInstaller {
    /// What a sign-in line ends with, for the person who looks at the file.
    static let comment = "Pteron"

    enum Outcome: String {
        case added, present
        /// The file or the folder can't be written, or is something else than a file or a folder.
        case refused
    }

    /// `line`: "algorithm base64", without a comment.
    static func add(_ line: String) -> SSHCommand {
        SSHCommand([
            // The whole line and the marker after it, or nothing was asked.
            "IFS= read -r k", "IFS= read -r e", #"if [ "$e" = "$m" ]; then :; else end; fi"#,
            #"no() { echo refused; end; }"#,
            #"if [ -z "$HOME" ]; then no; fi"#,
            #"d="$HOME/.ssh""#, #"a="$d/authorized_keys""#, #"b=${k#* }"#, #"b=${b%% *}"#, "umask 077",
            #"if [ -d "$d" ]; then :; else mkdir "$d" 2>/dev/null || no; fi"#,
            // A link to nothing: making its target is nobody's wish.
            #"if [ -L "$a" ] && [ -e "$a" ]; then :; elif [ -L "$a" ]; then no; fi"#,
            // Whether a line that isn't a comment holds the key.
            ##"has() { while IFS= read -r l || [ -n "$l" ]; do case $l in "#"*) ;; *" $b"|*" $b "*) return 0;; esac; done <"$a"; return 1; }"##,
            "n=1",
            #"if [ -e "$a" ]; then n=0; if [ -f "$a" ] && [ -r "$a" ] && [ -w "$a" ]; then :; else no; fi; "# +
                #"if has; then echo present; end; fi; fi"#,
            // A last line without its end gets one first.
            #"t="#, #"if [ -s "$a" ]; then t=$(tail -c 1 "$a"); fi"#,
            #"if [ -n "$t" ]; then k=$(echo; echo "$k"; echo .); k=${k%.}; else k=$(echo "$k"; echo .); k=${k%.}; fi"#,
            #"printf %s "$k" 2>/dev/null >>"$a" || no"#,
            #"if [ $n = 1 ] && command -v restorecon >/dev/null 2>&1; then restorecon -R "$d" >/dev/null 2>&1; fi"#,
            #"if has; then echo added; else no; fi"#,
        ], input: { "\(line) \(comment)\n\($0)\n" })
    }

    /// The same for the person to run on the computer, in any of its shells. The empty line before
    /// it ends a last line that has no end.
    static func command(_ line: String) -> String {
        #"mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '\n%s\n' '\#(line) \#(comment)' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"#
    }
}
