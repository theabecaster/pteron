import Foundation
import Network
import RexKit

/// Watches the phone's network with `NWPathMonitor`, off the main thread, and reports a
/// `NetworkSnapshot` on the main actor when it changes. A change is the cue to retry servers that
/// are down, since a new path (Wi-Fi back, a VPN coming up) is when a retry can succeed.
@MainActor
@Observable
final class NetworkWatch {
    private(set) var snapshot = NetworkSnapshot.unknown
    /// Called on the main actor after `snapshot` changes.
    @ObservationIgnored var onChange: ((NetworkSnapshot) -> Void)?
    /// Called once on the main actor with the first report: the path the app started on.
    @ObservationIgnored var onStart: ((NetworkSnapshot) -> Void)?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private let override: NetworkSnapshot?
    @ObservationIgnored private var primed = false
    /// The path has been reported at least once: `snapshot` is the phone's, not the placeholder.
    var isKnown: Bool { primed }

    /// `log`: the connection log, which gets a line when the path's facts change.
    init(log: ConnectionLog? = nil) {
        override = Self.debugOverride
        if let override {
            snapshot = override
            primed = true
            #if DEBUG
            // `-simulateTailnetAfter <seconds>` (testing): an `offPrivate` iPhone joins the tailnet
            // that long after launch, as when Tailscale is turned on.
            let after = UserDefaults.standard.double(forKey: "simulateTailnetAfter")
            if after > 0, override.onPrivateNetwork == false {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
                    self?.apply(NetworkSnapshot(reachable: true, onPrivateNetwork: true))
                }
            }
            #endif
            return
        }
        monitor.pathUpdateHandler = { [weak self] path in
            // On the monitor's queue: the interface scan stays off the main thread.
            let tunnel = PrivateNetwork.tunnelAddresses()
            let tailnet = !tunnel.isEmpty
            // Under a VPN the system doesn't call a cellular path expensive, nor say its kind for sure.
            let cellular = path.status == .satisfied && CellularOnly.now()
            let expensive = path.isExpensive || cellular
            let kind: PathFacts.Interface = path.usesInterfaceType(.wifi) ? .wifi
                : path.usesInterfaceType(.cellular) ? .cellular
                : path.usesInterfaceType(.wiredEthernet) ? .wired : cellular ? .cellular : .other
            let snap = NetworkSnapshot(reachable: path.status == .satisfied, onPrivateNetwork: tailnet,
                                       route: path.availableInterfaces.map(\.name).joined(separator: ","),
                                       expensive: expensive, constrained: path.isConstrained, interface: kind, tunnel: tunnel)
            // Four yes-or-no facts and no interface name; the log leaves out a repeat.
            log?.record(.network(.init(satisfied: path.status == .satisfied, expensive: expensive,
                                       constrained: path.isConstrained, tailnet: tailnet)))
            Task { @MainActor in self?.apply(snap) }
        }
        monitor.start(queue: DispatchQueue(label: "dev.abrahamgonzalez.rexduo.network", qos: .utility))
    }

    deinit { monitor.cancel() }

    private func apply(_ snap: NetworkSnapshot) {
        // The first report is the starting state, not a change; the first connect is already on it.
        defer { primed = true }
        // Low Data Mode is no news of the way to a computer.
        var was = snapshot
        was.constrained = snap.constrained
        let changed = snap != was
        if snap != snapshot { snapshot = snap }
        if !primed {
            onStart?(snap)
        } else if changed {
            onChange?(snap)
        }
    }

    /// `-simulateNetwork offline|offPrivate|onPrivate` (Debug builds): pretend the phone's network is
    /// in that state, so the matching offline screens show with real connection errors.
    private static var debugOverride: NetworkSnapshot? {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: "simulateNetwork") {
        case "offline": return NetworkSnapshot(reachable: false, onPrivateNetwork: false)
        case "offPrivate": return NetworkSnapshot(reachable: true, onPrivateNetwork: false)
        case "onPrivate": return NetworkSnapshot(reachable: true, onPrivateNetwork: true)
        default: return nil
        }
        #else
        return nil
        #endif
    }
}

/// Whether cellular is the phone's only way out, read from its interfaces. `NWPath.isExpensive` says no
/// for that same path while a VPN such as Tailscale is on: the path is the tunnel's then.
enum CellularOnly {
    /// An address of an interface that is up.
    struct Address: Equatable {
        var interface: String
        /// It leads no further than the cable or the room (169.254/16, fe80::/10): a phone on a computer's
        /// USB port has one on an `en` interface with Wi-Fi off.
        var linkLocal: Bool
    }

    /// Cellular (`pdp_ip`) has an address, and no Wi-Fi or wired interface (`en`) has one that leads out.
    nonisolated static func holds(_ addresses: [Address]) -> Bool {
        let out = addresses.filter { !$0.linkLocal }
        return out.contains { $0.interface.hasPrefix("pdp_ip") } && !out.contains { $0.interface.hasPrefix("en") }
    }

    nonisolated static func now() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(head) }
        var found: [Address] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(p.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let sa = p.pointee.ifa_addr else { continue }
            let name = String(cString: p.pointee.ifa_name)
            switch Int32(sa.pointee.sa_family) {
            case AF_INET:
                let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                found.append(.init(interface: name, linkLocal: a >> 16 == 0xA9FE))
            case AF_INET6:
                let b = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { s in
                    withUnsafeBytes(of: s.pointee.sin6_addr) { ($0[0], $0[1]) }
                }
                found.append(.init(interface: name, linkLocal: b.0 == 0xFE && b.1 & 0xC0 == 0x80))
            default:
                break
            }
        }
        return holds(found)
    }
}

/// Whether the phone looks like it's on a Tailscale network: an interface that's up with an address
/// in Tailscale's ranges. IPv6 fd7a:115c:a1e0::/48 is Tailscale's own and counts on any interface.
/// IPv4 100.64.0.0/10 counts only on a tunnel (`utun*`, where the Tailscale app puts it): it is also
/// the carrier-grade NAT range, which a cellular network can give the phone itself.
enum PrivateNetwork {
    nonisolated static func isConnected() -> Bool { !tunnelAddresses().isEmpty }

    /// The phone's Tailscale addresses, as text. They stay in memory and are only compared: a
    /// different set is a different tunnel.
    nonisolated static func tunnelAddresses() -> Set<String> {
        var found: Set<String> = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return found }
        defer { freeifaddrs(head) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            defer { cur = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let sa = p.pointee.ifa_addr else { continue }
            switch Int32(sa.pointee.sa_family) {
            case AF_INET:
                let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                if isTailnet(interface: String(cString: p.pointee.ifa_name), ipv4: a) { found.insert(String(a, radix: 16)) }
            case AF_INET6:
                let bytes = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { s in
                    withUnsafeBytes(of: s.pointee.sin6_addr) { Array($0) }
                }
                if isTailnet(ipv6: bytes) { found.insert(bytes.map { String($0, radix: 16) }.joined(separator: ":")) }
            default:
                break
            }
        }
        return found
    }

    /// The phone's own tailnet address, as text, or nil when it has none: what a computer's
    /// Beacon holds a port it shares to (docs/terminal.md, Ports). Read when asked, on a tap.
    nonisolated static func address() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var found: [TailnetAddress.Candidate] = []
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            defer { cur = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let sa = p.pointee.ifa_addr else { continue }
            switch Int32(sa.pointee.sa_family) {
            case AF_INET:
                let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                found.append(.v4(interface: String(cString: p.pointee.ifa_name), a))
            case AF_INET6:
                let bytes = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { s in
                    withUnsafeBytes(of: s.pointee.sin6_addr) { Array($0) }
                }
                found.append(.v6(bytes))
            default:
                break
            }
        }
        return TailnetAddress.pick(found)
    }

    /// An IPv4 address of the interface `name`: Tailscale's only on a tunnel.
    nonisolated static func isTailnet(interface name: String, ipv4 a: UInt32) -> Bool {
        name.hasPrefix("utun") && isTailnet(ipv4: a)
    }

    nonisolated static func isTailnet(ipv4 a: UInt32) -> Bool { TailnetRange.contains(ipv4: a) }
    nonisolated static func isTailnet(ipv6 b: [UInt8]) -> Bool { TailnetRange.contains(ipv6: b) }
}
