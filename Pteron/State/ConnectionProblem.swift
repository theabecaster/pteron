import Foundation
import RexKit

/// What the phone knows about its own network: whether any path is up, and whether it appears to be
/// on a Tailscale network (nil when it can't tell).
struct NetworkSnapshot: Equatable, Sendable {
    var reachable: Bool
    var onPrivateNetwork: Bool?
    /// The interfaces the path can use, so a switch from Wi-Fi to cellular counts as a change.
    var route = ""
    /// The path is cellular or a hotspot (`NWPath.isExpensive`).
    var expensive = false
    /// Low Data Mode (`NWPath.isConstrained`): nothing is loaded that nobody asked for.
    var constrained = false
    /// The kind of interface the path uses, and the phone's tunnel addresses: what tells a real
    /// change of route from a path update that changes nothing (`RouteWatch`).
    var interface = PathFacts.Interface.other
    var tunnel: Set<String> = []

    /// What reconnecting reads of the path.
    var facts: PathFacts {
        PathFacts(satisfied: reachable, expensive: expensive, interface: reachable ? interface : .none, tunnel: tunnel)
    }

    static let unknown = NetworkSnapshot(reachable: true, onPrivateNetwork: nil)
}

/// Why a server can't be reached, sorted into the few cases a person can act on. `classify` turns
/// a raw `ConnectionFailure` into one; the offline screen and the sidebar word it.
struct ConnectionProblem: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        /// The phone has no network at all, or cellular data is off for the app.
        case noInternet
        /// The private address doesn't resolve or answer, and the phone isn't on a tailnet.
        case offPrivateNetwork
        /// SSH: the person hasn't allowed the app to use the local network.
        case localNetworkOff
        /// The phone is on a tailnet, but the server's name isn't on it.
        case hostNotFound
        /// The server's address answers with a refusal, a non-Rex reply, or not at all while the
        /// phone is on the tailnet: the Mac is asleep, or Rex isn't running.
        case notAnswering
        /// The server turned the device away (401/403, or a policy close).
        case notAllowed
        /// TLS failed: the certificate couldn't be verified, or the address isn't https.
        case insecure
        /// The server closed with "no common API revision" and named itself: its Rex is too old
        /// for this app. Retrying can't help until Rex is updated there.
        case updateServer
        /// The same close, naming the client: this app is too old for the server's Rex.
        case updateApp
        /// The configured address isn't a server address; retrying can't help.
        case badAddress
        /// SSH: the computer said no to this iPhone's key or the password. Offered again only when
        /// the person asks.
        case signInRefused
        /// SSH: the computer hung up at each sign-in. It may be a no as well.
        case signInCut
        /// SSH: nobody trusted the computer's host key yet.
        case identityUnknown
        /// SSH: the computer shows another host key than the trusted one.
        case identityChanged
        /// SSH: the two sides share no algorithm.
        case sshTooOld
        /// SSH: signed in, and Rex isn't open on that Mac. The rules go on trying here and in the
        /// next three: Rex may start.
        case rexClosed
        /// SSH: signed in, and Rex's server isn't running on that computer with Linux.
        case rexStopped
        /// SSH: Rex runs there, and the computer's SSH settings don't lead to it.
        case forwardingRefused
        /// SSH: signed in, and no way to Rex there, for a reason nobody could tell.
        case rexNotRunning
        case unknown
        /// Every computer stopped answering together while the phone has a network: the way to
        /// them, not this server, looks down. `classify` never gives it: it stands in for a
        /// server's own problem while `TunnelSuspicion` shows (`under(tunnel:host:tailnetAddress:)`).
        case tunnelDown

        /// Shown at once, without waiting for a second failure of the same kind.
        var isDecisive: Bool {
            switch self {
            case .noInternet, .notAllowed, .insecure, .badAddress, .updateServer, .updateApp, .localNetworkOff,
                 .signInRefused, .signInCut, .identityUnknown, .identityChanged, .sshTooOld: return true
            default: return false
            }
        }
    }

    var kind: Kind
    /// A short technical line (error domain, code, HTTP status) for the collapsed details.
    var detail: String

    // MARK: The tunnel

    /// What is shown for a server whose own problem is this one. While the app says the tunnel
    /// is down (`tunnel`), a server that is silent says that instead, with its own detail kept.
    /// Not a server that answered, was turned away or failed TLS (`host`, as
    /// `TunnelSuspicion.covers` rules), not one whose problem is decisive, and not one whose
    /// address is no Tailscale address: the message names Tailscale. Nor while the phone has no
    /// Tailscale address at all (`offPrivateNetwork`): that screen already says to turn it on.
    func under(tunnel: Bool, host: TunnelSuspicion.Host, tailnetAddress: Bool) -> ConnectionProblem {
        guard tunnel, tailnetAddress, !kind.isDecisive, kind != .offPrivateNetwork,
              TunnelSuspicion.covers(host) else { return self }
        return ConnectionProblem(kind: .tunnelDown, detail: detail)
    }

    // MARK: Classification

    private static let forwardingSettings = "sshd_config: AllowTcpForwarding, AllowStreamLocalForwarding, PermitOpen"

    #if DEBUG
    /// What a launch argument shows, with the detail of the real one where the page points to it.
    static func simulated(_ kind: Kind) -> ConnectionProblem {
        ConnectionProblem(kind: kind, detail: kind == .forwardingRefused ? forwardingSettings : "simulated")
    }
    #endif

    static func classify(_ f: ConnectionFailure, network: NetworkSnapshot) -> ConnectionProblem {
        let kind = kind(of: f, network: network)
        // What to change there, for the person who can.
        let detail = kind == .forwardingRefused ? forwardingSettings : f.detail
        return ConnectionProblem(kind: kind, detail: detail)
    }

    private static func kind(of f: ConnectionFailure, network: NetworkSnapshot) -> Kind {
        if f.isInvalidAddress { return .badAddress }
        // What only the person can mend, before the network: nothing is tried again when that is back.
        switch f.sshReason {
        case .hostKeyUnknown: return .identityUnknown
        case .hostKeyChanged: return .identityChanged
        case .signInRefused: return .signInRefused
        case .signInCut: return .signInCut
        case .noCommonAlgorithm: return .sshTooOld
        case .socketRefused, .rexClosed, .rexStopped, .forwardingRefused, .protocolBroken, nil: break
        }
        if !network.reachable { return .noInternet }
        if f.isLocalNetworkOff { return .localNetworkOff }

        switch f.sshReason {
        case .socketRefused: return .rexNotRunning
        case .rexClosed: return .rexClosed
        case .rexStopped: return .rexStopped
        case .forwardingRefused: return .forwardingRefused
        case .protocolBroken: return .unknown
        default: break
        }

        // The server answered over HTTP but didn't upgrade to Rex's socket.
        if let s = f.httpStatus {
            switch s {
            case 401, 403, 407: return .notAllowed
            case 404, 426, 500...599: return .notAnswering
            default: break
            }
        }
        // The two sides share no API revision. A reason that names neither side reads as before.
        switch f.revisionRefusal {
        case .updateServer: return .updateServer
        case .updateClient: return .updateApp
        case .unclear, nil: break
        }
        // Closed with a policy or auth code after the upgrade.
        if let c = f.closeCode, [1008, 4001, 4003, 4401, 4403].contains(c) { return .notAllowed }

        // Unreachable: off the tailnet, unless the phone is clearly on one.
        let unreachable: Kind = network.onPrivateNetwork == true ? .notAnswering : .offPrivateNetwork

        if f.domain == NSURLErrorDomain {
            switch f.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorInternationalRoamingOff,
                 NSURLErrorCallIsActive, NSURLErrorDataNotAllowed:
                return .noInternet
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return network.onPrivateNetwork == true ? .hostNotFound : .offPrivateNetwork
            case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost:
                return unreachable
            case NSURLErrorCannotConnectToHost:
                if let p = f.posixCode {
                    if p == Int(ECONNREFUSED) { return .notAnswering }
                    if [Int(EHOSTUNREACH), Int(ENETUNREACH), Int(ETIMEDOUT)].contains(p) { return unreachable }
                }
                return network.onPrivateNetwork == false ? .offPrivateNetwork : .notAnswering
            case NSURLErrorBadServerResponse, NSURLErrorZeroByteResource, NSURLErrorCannotParseResponse:
                return .notAnswering
            case NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication,
                 NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
                return .notAllowed
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid, NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return .insecure
            default:
                break
            }
        }
        // Secure Transport / Network framework TLS status codes (errSSL…, -9800 to -9899).
        if (-9899 ... -9800).contains(f.streamCode ?? 0) || (-9899 ... -9800).contains(f.underlyingCode ?? 0) {
            return .insecure
        }
        if let p = f.posixCode {
            switch Int32(p) {
            case ECONNREFUSED: return .notAnswering
            case ENETDOWN: return .noInternet
            case EHOSTUNREACH, ENETUNREACH, ETIMEDOUT, ENOTCONN, ECONNRESET, EPIPE: return unreachable
            default: break
            }
        }
        return .unknown
    }
}

/// Hysteresis for the problem on screen. The same kind keeps what's shown (no re-render for a new
/// error string), a decisive kind replaces it at once, and any other kind must show up on two
/// failures in a row first, so alternating errors don't make the screen jump between messages.
struct ProblemGate: Equatable {
    private(set) var shown: ConnectionProblem?
    private var candidate: ConnectionProblem.Kind?
    /// Set when the network changed: the next problem is taken as is.
    private var fresh = false

    mutating func observe(_ p: ConnectionProblem) -> ConnectionProblem {
        guard let cur = shown else { return accept(p) }
        if p.kind == cur.kind { candidate = nil; fresh = false; return cur }
        if fresh || p.kind.isDecisive || candidate == p.kind { return accept(p) }
        candidate = p.kind
        return cur
    }

    /// The phone's network changed, so the old diagnosis may be stale.
    mutating func networkChanged() { fresh = true }

    mutating func reset() { self = ProblemGate() }

    private mutating func accept(_ p: ConnectionProblem) -> ConnectionProblem {
        shown = p
        candidate = nil
        fresh = false
        return p
    }
}
