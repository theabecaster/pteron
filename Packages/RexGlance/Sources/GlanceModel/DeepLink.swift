import Foundation

/// A link that opens the app: what a control hands the system, and what the app reads back in
/// `onOpenURL`. Links only navigate. None types, resizes or changes anything on a server beyond
/// what a tapped notification for the same pane does, and the one that names an action only asks
/// whether to run it.
///
/// | URL | Effect |
/// |---|---|
/// | `rexduo://open` | brings the app forward, nothing else |
/// | `rexduo://waiting` | opens the agent that has waited longest |
/// | `rexduo://pair` | opens "Pair via QR Code", unless a sheet is up |
/// | `rexduo://sample` | shows the sample computer: its card, or its tab once it is added |
/// | `rexduo://pane?server=…&session=…&window=…&block=…` | opens that pane (`PaneLink`) |
/// | `rexduo://action?server=…&name=…&title=…` | asks whether to run that action (`ActionLink`) |
/// | any other `rexduo:` URL | `open` |
///
/// A URL of another scheme is no link at all (`init` returns nil), so nothing a web page or
/// another app passes in under `http:`, `javascript:` or `file:` is ever acted on.
public enum DeepLink: String, Equatable, Sendable, CaseIterable {
    case open
    case waiting
    case pair
    /// The sample computer's pairing code, opened as a link: iOS's own Camera reads the QR code.
    case sample

    public static let scheme = "rexduo"

    /// The link a URL stands for. Nil unless the scheme is `rexduo`. Within the scheme, only an
    /// exact host (not a percent-encoded spelling of it) with no path, user, password or port
    /// names a link; everything else is `open`, the link with no effect. A query and a fragment
    /// are ignored: no link here takes parameters (`PaneLink` reads its own).
    public init?(_ url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/",
              let host = parts.encodedHost?.lowercased(), let link = DeepLink(rawValue: host) else {
            self = .open
            return
        }
        self = link
    }

    /// `rexduo://<link>`.
    public var url: URL {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.host = rawValue
        // A scheme and a host from this file's own constants always make a URL.
        return parts.url ?? URL(fileURLWithPath: "/")
    }
}

/// The link a widget's row opens: one pane, named by the server's id in the app and Rex's ids.
/// The server id is a random UUID that only the app and its own extensions know (it is in the
/// App Group's snapshot and nowhere else), so another app or a web page can't make a link that
/// the app accepts. The app still opens only a pane it has loaded, or one the snapshot lists
/// as waiting (`OpenPaneLink`).
public struct PaneLink: Equatable, Sendable {
    public static let host = "pane"

    public var server: String
    public var session: String
    public var window: String
    public var block: String

    public init(server: String, session: String, window: String, block: String) {
        self.server = server
        self.session = session
        self.window = window
        self.block = block
    }

    /// Nil unless the URL is exactly `rexduo://pane?…` with all four values, each given once
    /// and not empty, and nothing else in the URL.
    public init?(_ url: URL) {
        guard let v = DeepLink.values(of: url, host: Self.host, names: ["server", "session", "window", "block"]) else { return nil }
        self.init(server: v[0], session: v[1], window: v[2], block: v[3])
    }

    public var url: URL {
        DeepLink.url(host: Self.host, [("server", server), ("session", session), ("window", window), ("block", block)])
    }
}

/// The link of a control, a widget or a shortcut that was given one of a computer's Rex actions.
/// Opening it runs nothing: the app shows a card that asks, and only the card's Run button does.
/// That card is what protects the action, not the server's id in the link, which can be guessed.
public struct ActionLink: Equatable, Sendable {
    public static let host = "action"

    public var server: String
    /// The action, as Rex names it.
    public var name: String
    /// What the control called it when it was tapped, so the app can say that it has another name
    /// now. Nil for one that wasn't listed then: what it was called isn't known.
    public var called: String?

    public init(server: String, name: String, title: String?) {
        self.server = server
        self.name = name
        called = title
    }

    /// Nil unless the URL is exactly `rexduo://action?…` with these values, each given once and not
    /// empty, and nothing else in the URL. Only the title may be left out.
    public init?(_ url: URL) {
        if let v = DeepLink.values(of: url, host: Self.host, names: ["server", "name", "title"]) {
            self.init(server: v[0], name: v[1], title: v[2])
        } else if let v = DeepLink.values(of: url, host: Self.host, names: ["server", "name"]) {
            self.init(server: v[0], name: v[1], title: nil)
        } else {
            return nil
        }
    }

    public var title: String { called ?? Self.title(name) }

    /// The same action of the same computer, whatever it is called.
    public var id: String { "\(server)/\(name)" }

    public var url: URL {
        DeepLink.url(host: Self.host, [("server", server), ("name", name)] + (called.map { [("title", $0)] } ?? []))
    }

    /// `dev_layout` as `Dev Layout`, for an action without a title.
    public static func title(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ").capitalized
    }
}

extension DeepLink {
    /// The longest value a link may carry. Rex's ids and a UUID are far shorter.
    static let limit = 200

    /// The values of a link that takes some, in the order of `names`. Nil unless the URL is exactly
    /// `rexduo://<host>?…` with each of them once and not empty, and nothing else in it.
    static func values(of url: URL, host: String, names: [String]) -> [String]? {
        guard url.scheme?.lowercased() == scheme,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.encodedHost?.lowercased() == host,
              let items = parts.queryItems, items.count == names.count else { return nil }
        let values = names.compactMap { name -> String? in
            let found = items.filter { $0.name == name }
            guard found.count == 1, let v = found[0].value, !v.isEmpty, v.count <= limit else { return nil }
            return v
        }
        return values.count == names.count ? values : nil
    }

    static func url(host: String, _ values: [(String, String)]) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.queryItems = values.map { URLQueryItem(name: $0.0, value: $0.1) }
        return parts.url ?? DeepLink.open.url
    }
}
