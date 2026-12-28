import Foundation

/// Where Rex is on a computer, as a script there says. The script only looks: it starts, stops
/// and changes nothing.
struct RexFinder: Equatable, Sendable {
    enum System: String { case mac = "Darwin", linux = "Linux" }

    var system: System?
    enum Server { case running, stopped, unknown }

    /// What Rex's own command line tool says of its server. `unknown` when the tool isn't found,
    /// takes too long or fails in another way: then nobody claims anything.
    var server = Server.unknown
    /// Rex's Unix socket, when there is one.
    var socket: String?

    /// The first `rex` that can run, as `$r`. The places are those Beacon looks in
    /// (Relay/src/discovery.rs, `cli_candidates`), since a command over SSH gets a short PATH.
    private static let tool = #"r=; for c in "$(command -v rex 2>/dev/null)" "# +
        #""$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex" "# +
        #"/opt/homebrew/bin/rex /usr/local/bin/rex "$HOME/.local/bin/rex" "$HOME/bin/rex" /usr/bin/rex; "# +
        #"do if [ -z "$r" ] && [ -f "$c" ] && [ -x "$c" ]; then r=$c; fi; done"#

    static func look() -> SSHCommand {
        SSHCommand([
            #"s=$(uname -s)"#, #"echo "system $s""#,
            #"case $s in Darwin) d="$HOME/Library/Application Support/rex/server.sock";; "# +
                #"*) d="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/rex/server.sock";; esac"#,
            #"if [ -S "$d" ]; then echo "socket $d"; fi"#,
            tool,
            #"if [ -z "$r" ]; then end; fi"#, "echo tool",
            // `autostart` is on by default, and would start a server.
            #""$r" --autostart=false --timeout 3s server status --json </dev/null 2>&1"#,
            "x=$?", "echo", #"echo "status $x""#,
        ])
    }

    /// Starts Rex's server, which does nothing when one runs already. Only for a computer with
    /// Linux and only when the person taps Start Rex: on a Mac the server belongs to the app.
    static func start() -> SSHCommand {
        SSHCommand([
            #"if [ "$(uname -s)" = Linux ]; then :; else end; fi"#, tool,
            #"if [ -z "$r" ]; then end; fi"#,
            #""$r" server start </dev/null >/dev/null 2>&1 && echo started"#,
        ])
    }

    init(_ lines: [String]) {
        var lines = lines[...]
        func word(_ key: String) -> String? {
            guard let line = lines.first, line.hasPrefix(key + " ") else { return nil }
            lines.removeFirst()
            return String(line.dropFirst(key.count + 1))
        }
        system = word("system").flatMap(System.init)
        socket = word("socket").flatMap(Self.path)
        // What the tool said is between its two lines: JSON when it exited with 0, else its reason.
        guard lines.popFirst() == "tool", let code = lines.popLast(), code.hasPrefix("status ") else { return }
        let said = lines.joined(separator: "\n")
        if code == "status 1", said.contains("is not running") { server = .stopped }
        guard code == "status 0", let start = said.firstIndex(of: "{"),
              let status = try? JSONSerialization.jsonObject(with: Data(said[start...].utf8)) as? [String: Any],
              let endpoint = status["endpoint"] as? String, !endpoint.isEmpty else { return }
        server = .running
        guard endpoint.hasPrefix("unix:") else { return }
        // `unix:/path`, or `unix:///path` with percent escapes.
        let rest = String(endpoint.dropFirst(5))
        let named = rest.hasPrefix("//") ? String(rest.dropFirst(2)).removingPercentEncoding : rest
        if let p = named.flatMap(Self.path) { socket = p }
    }

    /// A path is only ever sent back to the computer it came from, as the name of a socket. One
    /// that no socket can have is none.
    private static func path(_ s: String) -> String? {
        s.hasPrefix("/") && s.utf8.count < 1024 && s.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 } ? s : nil
    }

    /// Why no channel to Rex came about.
    var failure: SSHFailure {
        switch (server, system) {
        case (.running, _) where socket != nil: .forwardingRefused
        case (.stopped, .mac): .rexClosed
        case (.stopped, .linux): .rexStopped
        default: .socketRefused
        }
    }
}
