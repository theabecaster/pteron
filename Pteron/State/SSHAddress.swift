import Foundation
import RexSSH

/// The address of a computer reached over SSH, as a person types it or as `ServerConfig` keeps it:
/// `studio.local`, `alex@studio.local:2222`, `[fd00::7]:22`, `ssh://alex@studio.local`.
struct SSHAddress: Equatable {
    /// In lower case; an IPv6 address without its brackets.
    var host: String
    var port = 22
    var user: String?

    private static let scheme = "ssh://"

    static func isSSH(_ address: String) -> Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(scheme)
    }

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// Nil for what is no such address, one with a password in it too: that would be kept with it.
    init?(_ typed: String) {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        let isURL = Self.isSSH(typed)
        if isURL { text = text.dropFirst(Self.scheme.count).prefix { $0 != "/" } }
        if let at = text.lastIndex(of: "@") {
            let name = String(text[..<at])
            guard let user = Self.user(isURL ? name.removingPercentEncoding : name), !(isURL && name.contains(":")) else { return nil }
            self.user = user
            text = text[text.index(after: at)...]
        }
        var number: Substring?
        if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
            let rest = text[text.index(after: end)...]
            guard rest.isEmpty || rest.hasPrefix(":") else { return nil }
            if !rest.isEmpty { number = rest.dropFirst() }
            text = text[text.index(after: text.startIndex)..<end]
            guard text.contains(":") else { return nil }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            number = text[text.index(after: colon)...]
            text = text[..<colon]
        }
        if let number {
            guard number.allSatisfy({ $0.isASCII && $0.isNumber }), let port = Int(number), (1...65535).contains(port) else { return nil }
            self.port = port
        }
        host = text.lowercased()
        guard Self.isHost(host) else { return nil }
    }

    /// A user name as it can be sent: no spaces and nothing that isn't printed.
    static func user(_ typed: String?) -> String? {
        guard let name = typed?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name.utf8.count <= 256,
              !name.contains(where: \.isWhitespace), name.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else { return nil }
        return name
    }

    /// A name (one label is enough: `studio`) or an IP address.
    private static func isHost(_ host: String) -> Bool {
        if host.contains(":") { return host.allSatisfy { $0.isASCII && $0.isHexDigit || $0 == ":" || $0 == "." } }
        return host.utf8.count <= 253 && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.first != "-" && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }

    /// The host, and the port unless it is SSH's own, as the Address field takes them.
    var typed: String { (host.contains(":") ? "[\(host)]" : host) + (port == 22 ? "" : ":\(port)") }

    /// Nil without a user name.
    var place: SSHPlace? { user.map { SSHPlace(host: host, port: port, user: $0) } }
}

extension SSHPlace {
    private var hostAndPort: String { SSHAddress(host: host, port: port).typed }

    /// As `ServerConfig` keeps it. One account has one such address.
    var url: String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return "ssh://\(user.addingPercentEncoding(withAllowedCharacters: plain) ?? user)@\(hostAndPort)"
    }

    /// `alex@studio.local`.
    var shown: String { "\(user)@\(hostAndPort)" }

    /// The host when it is a name: not an IP address, nor a name of Tailscale's, which has its own words.
    var hostName: String? {
        let isIP = host.contains(":") || host.allSatisfy { $0 == "." || $0.isASCII && $0.isNumber }
        return isIP || TailscaleApp.isTailnetAddress(url) ? nil : host
    }

    /// What the computer is called until the person names it.
    var name: String { URL(string: url).map(ServerConfig.name) ?? host }
}
