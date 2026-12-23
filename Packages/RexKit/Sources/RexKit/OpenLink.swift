import Foundation

/// The link of a `client.url.open` request, checked before anything shows. A program chose it,
/// so what the person sees is the host the browser will really go to, and nothing else of it.
public struct OpenLink: Equatable, Sendable {
    public static let action = "client.url.open"
    /// Bytes. A sign-in link with its scopes and state is a few thousand at most.
    public static let longest = 16_384

    /// A sign-in page that sends the browser back to a port on the computer.
    public struct Callback: Equatable, Sendable {
        public var port: Int
        /// What the page calls the computer: `localhost`, `127.0.0.1` or `::1`.
        public var host: String
        /// Where the computer dials: always its own loopback.
        public var dialHost: String

        public init(port: Int, host: String, dialHost: String) {
            self.port = port
            self.host = host
            self.dialHost = dialHost
        }
    }

    public var url: URL
    /// The host as the browser resolves it, a name in another script in its `xn--` form, with
    /// the port when the link has one. Never a user name or password in front of it.
    public var shown: String
    public var callback: Callback?

    public enum Refusal: Error, Equatable, Sendable {
        case missing, tooLong, scheme, malformed

        public var message: String {
            switch self {
            case .missing: "The request has no link."
            case .tooLong: "The link is too long."
            case .scheme: "This app opens only http and https links."
            case .malformed: "The link isn't a web address this app can open."
            }
        }
    }

    public init(args: JSONObject) throws(Refusal) {
        guard let text = args.str("url")?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { throw .missing }
        guard text.utf8.count <= Self.longest else { throw .tooLong }
        // Browsers read `\` as `/`, `URL` doesn't, so the two could name different hosts.
        guard !text.contains("\\"), !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == " " }) else {
            throw .malformed
        }
        guard let url = URL(string: text) else { throw .malformed }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { throw .scheme }
        guard let host = Self.host(url), url.port.map({ (1...65_535).contains($0) }) ?? true else { throw .malformed }
        self.url = url
        let name = host.contains(":") ? "[\(host)]" : host
        shown = url.port.map { "\(name):\($0)" } ?? name
        callback = Self.callback(url, forward: args.obj("forward"))
    }

    private static func host(_ url: URL) -> String? {
        guard let h = url.host?.lowercased(), h.count <= 253, h.contains(where: { $0.isLetter || $0.isNumber || $0 == ":" }),
              h.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._:".contains($0)) }) else { return nil }
        return h
    }

    /// The host is this device to whoever opens the link, however it is spelled: `localhost`,
    /// `app.localhost`, `127.1`, `0x7f.1`, `0.0.0.0`, `::1`.
    public var isLoopback: Bool { url.host.map(Self.isLoopback) ?? false }

    public static func isLoopback(_ host: String) -> Bool {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        if h == "localhost" || h.hasSuffix(".localhost") { return true }
        var v4 = in_addr()
        if inet_aton(h, &v4) != 0 {
            let first = UInt32(bigEndian: v4.s_addr) >> 24
            return first == 127 || first == 0
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, h, &v6) == 1 else { return false }
        let b = withUnsafeBytes(of: &v6) { [UInt8]($0) }
        // `::`, `::1`, and an IPv4 address inside (`::ffff:127.0.0.1`).
        if b[0..<15].allSatisfy({ $0 == 0 }), b[15] <= 1 { return true }
        return b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xFF && b[11] == 0xFF && (b[12] == 127 || b[12] == 0)
    }

    /// Where the page sends the browser back. `rex open` finds it from Rex 1.1 on and names it
    /// in `forward`: `{port, host}`, with `address` and `pid` when a program listens there
    /// already. Before that it is read from the link itself.
    private static func callback(_ url: URL, forward: JSONObject?) -> Callback? {
        if let forward, let port = forward.int("port") {
            guard (1...65_535).contains(port) else { return nil }
            let dial = forward.str("address").flatMap(PortRules.dialHost).flatMap { isLoopback($0) ? $0 : nil }
            let host = forward.str("host") ?? "localhost"
            return Callback(port: port, host: bare(host), dialHost: dial ?? "localhost")
        }
        let names: Set<String> = ["redirect_uri", "redirect_url"]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] where names.contains(item.name) {
            guard let back = item.value.flatMap(URL.init(string:)), back.scheme?.lowercased() == "http",
                  let host = back.host, isLoopback(host) else { continue }
            return Callback(port: back.port ?? 80, host: bare(host), dialHost: "localhost")
        }
        return nil
    }

    private static func bare(_ host: String) -> String {
        host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
}

/// How many links may ask for attention: a program that floods requests gets a few notices and
/// then none until a minute has passed.
public struct LinkLimiter: Sendable {
    public static let most = 3
    public static let window: TimeInterval = 60
    private var taken: [Date] = []

    public init() {}

    /// Counts one more link, unless too many came lately.
    public mutating func take(now: Date) -> Bool {
        taken.removeAll { now.timeIntervalSince($0) >= Self.window || $0 > now }
        guard taken.count < Self.most else { return false }
        taken.append(now)
        return true
    }
}
