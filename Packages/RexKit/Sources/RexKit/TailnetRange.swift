import Foundation

/// The addresses and names Tailscale gives out.
public enum TailnetRange {
    /// 100.64.0.0/10, the carrier-grade NAT range Tailscale assigns from.
    public static func contains(ipv4 a: UInt32) -> Bool { a & 0xFFC0_0000 == 0x6440_0000 }

    /// fd7a:115c:a1e0::/48, Tailscale's IPv6 range.
    public static func contains(ipv6 b: [UInt8]) -> Bool {
        b.count == 16 && Array(b.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
    }

    /// Whether a computer named so is reached through the tailnet, as far as the name says: a
    /// `ts.net` name, a bare label (a tailnet completes those), or an address in the ranges.
    /// Another name may still lead there: its address says so once it is known.
    public static func isReached(at host: String) -> Bool {
        var host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        // An interface's name after an IPv6 address.
        let address = host.prefix { $0 != "%" }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, String(address), &v4) == 1 { return contains(ipv4: UInt32(bigEndian: v4.s_addr)) }
        if inet_pton(AF_INET6, String(address), &v6) == 1 { return contains(ipv6: withUnsafeBytes(of: v6) { Array($0) }) }
        return host.hasSuffix(".ts.net") || !host.isEmpty && !host.contains(".")
    }
}
