import Foundation

/// One line of the connection log: something that happened to a server's control connection, to
/// the phone's network or to the app, and when.
///
/// An event is numbers only. It has no text field, so it cannot hold a host name, an address, a
/// URL, a computer's label, a session or pane name, terminal content or a token: a server is a
/// salted hash (`ConnectionJournal.tag`), and a failure is a kind and its error codes, never its
/// message (`Cause.of`). Every event is `ConnectionEvent.size` bytes in the file.
public struct ConnectionEvent: Equatable, Sendable {
    public enum Kind: UInt8, Sendable, CaseIterable {
        /// The app's process started. `value`: the build number.
        case launch = 1
        /// The scene changed phase. `flags`: a `Scene`.
        case scene
        /// The phone's network path changed. `flags`: a `Network`.
        case network
        /// An attempt began: a socket was opened to the server. `flags`: the `AttemptTrigger`
        /// that asked for it, 0 when unknown.
        case connecting
        /// The server's welcome arrived. `value`: milliseconds since the attempt began.
        case connected
        /// The attempt or the connection ended. `cause`, `code` and `value` say how.
        case closed
        /// The next attempt was set. `value`: milliseconds from now, 0 for at once.
        case retry
        /// The app ended the connection itself: the server was removed or stopped.
        case stopped
        /// The server gave no answer time after time and retries stopped. The next `connecting`
        /// says what asked for the attempt that follows; a `connected` ends it.
        case dormant
        /// The tunnel breaker opened or closed (an event of the app). `flags`: 1 open, 0 closed.
        case breaker
        /// A TCP connection to Tailscale's own service on this phone was tried, as the breaker
        /// opened (an event of the app). `flags`: 1 it connected, 0 it did not. `value`:
        /// milliseconds it took. For the log only: nothing on screen depends on it.
        case probe
        /// A welcome said what became of the client that was to be continued. `flags`: 1 it
        /// goes on (its sessions stay attached, its streams stay), 0 a new client took its place.
        case client
        /// The server refused a pane's data handshake. `flags`: 1 a RESUME, 0 a HELLO. `code`:
        /// the REJECT's reason byte.
        case streamRefused
        /// The server refused the ticket for a pane's stream. `flags`: 1 with `conflict` (the
        /// pane's session is not attached on this connection yet), 0 with anything else.
        /// `value`: how many times in a row.
        case ticketRefused
        /// A pane's stream left its RESUME out: the client it was welcomed under is gone, so the
        /// server has stopped it.
        case resumeSkipped
        /// A pane on screen changed owner (`block_owner_changed`). `flags`: the
        /// `BlockOwnerChange.Reason`. `code`: who owned it before, `value`: who owns it now,
        /// each a `BlockOwnerChange.Party`: nobody, this phone or another client, never an id.
        /// Its number is fixed, so a kind added before it never moves it.
        case owner = 40
        /// What fit mode did with a pane on screen. `flags`: a `Fit`. `code`: for `lost`, a
        /// `FitLoss`.
        case fit
        /// A pane came on screen, recorded once a key could go to it or as it was left before. `flags`: from the low
        /// bits up a `Visit` (2), 1 on a link measured slow, 1 if the early socket was used, and the sockets dialled
        /// (3, seven at most). `code` and `value` hold six times of 16 bits each, from the low ones up: until a key
        /// could go and until the last socket was dialled, then until it was open, had the HELLO, its answer, and the
        /// snapshot's end. In milliseconds (`VisitTimes.most` at most), `VisitTimes.never` for what didn't happen.
        case visit
    }

    /// What the phone still had of a pane that came on screen.
    public enum Visit: UInt8, Sendable, CaseIterable {
        /// Nothing: its stream started from the beginning.
        case cold = 1
        /// Its last screen: its stream resumed.
        case parked
        /// Everything: its stream had gone on.
        case warm
    }

    /// When things happened after a pane came on screen, in milliseconds. Nil: they didn't.
    public struct VisitTimes: Sendable, Equatable {
        /// A key could go. Nil: the pane was left first.
        public var key: Int64?
        /// Of the last data socket: it was dialled, was open, was handed the HELLO or RESUME, its answer was read, and
        /// a fresh stream's snapshot had ended.
        public var dialled: Int64?, open: Int64?, hello: Int64?, welcome: Int64?, end: Int64?
        /// How many data sockets were dialled, and whether the HELLO went on the one opened beside the ticket's request.
        public var sockets = 0, early = false

        public init(key: Int64? = nil) { self.key = key }

        static let most: Int64 = 0xfffe, never: UInt64 = 0xffff

        static func packed(_ times: [Int64?]) -> UInt64 {
            times.reversed().reduce(0) { $0 << 16 | ($1.map { UInt64(min(max(0, $0), most)) } ?? never) }
        }

        static func at(_ place: Int, in packed: UInt64) -> Int64? {
            let time = packed >> (16 * UInt64(place)) & 0xffff
            return time == never ? nil : Int64(time)
        }
    }

    /// Why a connection ended, as far as the error's codes say.
    public enum Cause: UInt8, Sendable, CaseIterable {
        case none = 0
        /// No answer in time: the system's timeout, or the app's own deadline for a welcome or a pong.
        case timeout
        /// The connection was lost with no more detail.
        case lost
        /// The other side reset the connection.
        case reset
        /// The address answered and refused the connection.
        case refused
        /// No route to the host or the network.
        case unreachable
        /// The name didn't resolve.
        case dns
        /// TLS failed.
        case tls
        /// The upgrade was answered with an HTTP status. `code`: the status.
        case http
        /// The server turned the client away: HTTP 401, 403 or 407, or a certificate it asked for.
        case auth
        /// The server closed the socket. `code`: the close code.
        case closed
        /// The server closed with a policy code. `code`: the close code.
        case policy
        /// The server closed because the two sides share no API revision.
        case revision
        /// The phone has no network, or may not use it.
        case noInternet
        case cancelled
        /// The configured address isn't a server address.
        case badAddress
        /// A failure the app made itself.
        case local
        /// Anything else. `code`: the error's code.
        case other
        /// SSH's own failure. `code`: the `ConnectionFailure.SSHReason`.
        case ssh
    }

    public enum Scene: UInt8, Sendable {
        case inactive = 1
        case active
        case background
    }

    /// What fit mode did with a pane.
    public enum Fit: UInt8, Sendable {
        /// Another client has the pane: the chip shows. `code` says how it was found.
        case lost = 1
        /// The pane passed to another client only because this phone dropped or left: it was
        /// taken again, with no chip.
        case takenBack
        /// The server gave the pane back to this phone when it reconnected.
        case givenBack
    }

    /// How a fitted pane found that another client has it.
    public enum FitLoss: Int32, Sendable, CaseIterable {
        /// Another client's size came in the stream.
        case resize = 1
        /// The claim was answered and the server kept another size.
        case unapplied
        /// The session's view names another owner.
        case owner
        /// The server refused the claim.
        case refused
        /// Nothing was claimed, one claim was made, and it did not hold.
        case `guard`
    }

    /// What the phone's network path looks like: four yes-or-no facts and nothing else.
    public struct Network: OptionSet, Sendable, Equatable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        /// The system has a usable path.
        public static let satisfied = Network(rawValue: 1)
        /// The path is cellular or a hotspot.
        public static let expensive = Network(rawValue: 2)
        /// Low Data Mode.
        public static let constrained = Network(rawValue: 4)
        /// An interface that is up holds an address in the tailnet's ranges.
        public static let tailnet = Network(rawValue: 8)

        public init(satisfied: Bool, expensive: Bool, constrained: Bool, tailnet: Bool) {
            var n: Network = []
            if satisfied { n.insert(.satisfied) }
            if expensive { n.insert(.expensive) }
            if constrained { n.insert(.constrained) }
            if tailnet { n.insert(.tailnet) }
            self = n
        }
    }

    /// Milliseconds since 1970. Set by the log.
    public var time: Int64 = 0
    /// The server's tag, 0 for an event of the app or the phone. Set by the log.
    public var server: UInt64 = 0
    public var kind: Kind
    public var cause: Cause = .none
    public var flags: UInt8 = 0
    /// The number behind `cause`: an HTTP status, a close code or an error code.
    public var code: Int32 = 0
    /// See `Kind`. For `closed`: the POSIX or TLS code under the error, 0 for none.
    public var value: Int64 = 0

    public init(kind: Kind) { self.kind = kind }

    // MARK: Making one

    public static func launch(build: Int64) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .launch)
        e.value = build
        return e
    }

    public static func scene(_ scene: Scene) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .scene)
        e.flags = scene.rawValue
        return e
    }

    public static func network(_ network: Network) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .network)
        e.flags = network.rawValue
        return e
    }

    public static let connecting = ConnectionEvent(kind: .connecting)
    public static let stopped = ConnectionEvent(kind: .stopped)
    public static let dormant = ConnectionEvent(kind: .dormant)

    public static func breaker(open: Bool) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .breaker)
        e.flags = open ? 1 : 0
        return e
    }

    public static func tunnelProbe(reachable: Bool, milliseconds: Int64) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .probe)
        e.flags = reachable ? 1 : 0
        e.value = max(0, milliseconds)
        return e
    }

    /// The change's reason and who the two clients are to `me`, this client's id. No id is kept.
    public static func owner(_ change: BlockOwnerChange, me: String?) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .owner)
        e.flags = change.reason.rawValue
        e.code = Int32(BlockOwnerChange.party(change.previous, me: me).rawValue)
        e.value = Int64(BlockOwnerChange.party(change.owner, me: me).rawValue)
        return e
    }

    public static func fit(_ what: Fit, loss: FitLoss? = nil) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .fit)
        e.flags = what.rawValue
        e.code = loss?.rawValue ?? 0
        return e
    }

    public static func visit(_ how: Visit, slow: Bool, _ t: VisitTimes) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .visit)
        e.flags = how.rawValue | (slow ? 4 : 0) | (t.early ? 8 : 0) | UInt8(min(max(0, t.sockets), 7)) << 4
        e.code = Int32(truncatingIfNeeded: VisitTimes.packed([t.key, t.dialled]))
        e.value = Int64(bitPattern: VisitTimes.packed([t.open, t.hello, t.welcome, t.end]))
        return e
    }

    public static func connecting(by trigger: AttemptTrigger) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .connecting)
        e.flags = trigger.rawValue
        return e
    }

    public static func connected(afterMilliseconds ms: Int64) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .connected)
        e.value = ms
        return e
    }

    /// The failure's kind and codes. Its message, its domain and the server's close reason are
    /// left behind: they may name the server.
    public static func closed(_ failure: ConnectionFailure) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .closed)
        let c = Cause.of(failure)
        e.cause = c.cause
        e.code = Int32(clamping: c.code)
        e.value = Int64(c.under)
        return e
    }

    public static func client(continued: Bool) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .client)
        e.flags = continued ? 1 : 0
        return e
    }

    public static func streamRefused(resume: Bool, reason: UInt8) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .streamRefused)
        e.flags = resume ? 1 : 0
        e.code = Int32(reason)
        return e
    }

    public static func ticketRefused(conflict: Bool, inARow: Int) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .ticketRefused)
        e.flags = conflict ? 1 : 0
        e.value = Int64(inARow)
        return e
    }

    public static let resumeSkipped = ConnectionEvent(kind: .resumeSkipped)

    public static func retry(after seconds: Double) -> ConnectionEvent {
        var e = ConnectionEvent(kind: .retry)
        e.value = Int64((max(0, min(seconds, 86400)) * 1000).rounded())
        return e
    }

    // MARK: Bytes

    /// The size of an event in the file.
    public static let size = 32

    /// Little-endian: time (8), server (8), value (8), code (4), kind, cause, flags, and a check
    /// byte that is the XOR of the other 31 with `0xA5`.
    func encoded() -> [UInt8] {
        var b = [UInt8]()
        b.reserveCapacity(Self.size)
        Self.put(UInt64(bitPattern: time), into: &b)
        Self.put(server, into: &b)
        Self.put(UInt64(bitPattern: value), into: &b)
        let c = UInt32(bitPattern: code)
        for i in 0..<4 { b.append(UInt8(truncatingIfNeeded: c >> (8 * UInt32(i)))) }
        b.append(kind.rawValue)
        b.append(cause.rawValue)
        b.append(flags)
        b.append(Self.check(b))
        return b
    }

    /// Nil when the bytes are not an event: a wrong length, a wrong check byte, or a kind or
    /// cause this build doesn't know.
    init?(bytes: ArraySlice<UInt8>) {
        guard bytes.count == Self.size else { return nil }
        let at = bytes.startIndex
        guard bytes[at..<(at + 31)].reduce(0xA5, ^) == bytes[at + 31],
              let kind = Kind(rawValue: bytes[at + 28]), let cause = Cause(rawValue: bytes[at + 29]) else { return nil }
        self.kind = kind
        self.cause = cause
        time = Int64(bitPattern: Self.take(bytes, at))
        server = Self.take(bytes, at + 8)
        value = Int64(bitPattern: Self.take(bytes, at + 16))
        var c: UInt32 = 0
        for i in 0..<4 { c |= UInt32(bytes[at + 24 + i]) << (8 * UInt32(i)) }
        code = Int32(bitPattern: c)
        flags = bytes[at + 30]
    }

    init?(bytes: [UInt8]) { self.init(bytes: bytes[...]) }

    static func put(_ v: UInt64, into b: inout [UInt8]) {
        for i in 0..<8 { b.append(UInt8(truncatingIfNeeded: v >> (8 * UInt64(i)))) }
    }

    /// The little-endian number in the eight bytes from `at`.
    static func take(_ b: ArraySlice<UInt8>, _ at: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(b[at + i]) << (8 * UInt64(i)) }
        return v
    }

    private static func check(_ b: [UInt8]) -> UInt8 { b.reduce(0xA5, ^) }

    // MARK: Text

    /// The event without its time and server, for the exported file: words and numbers.
    public var summary: String {
        switch kind {
        case .launch: return "launch build=\(value)"
        case .scene:
            let name: String
            switch Scene(rawValue: flags) {
            case .inactive: name = "inactive"
            case .active: name = "active"
            case .background: name = "background"
            case nil: name = "\(flags)"
            }
            return "scene \(name)"
        case .network:
            let n = Network(rawValue: flags)
            func yn(_ f: Network) -> String { n.contains(f) ? "yes" : "no" }
            return "network satisfied=\(yn(.satisfied)) expensive=\(yn(.expensive)) constrained=\(yn(.constrained)) tailnet=\(yn(.tailnet))"
        case .connecting:
            guard let by = AttemptTrigger(rawValue: flags) else { return "connecting" }
            return "connecting by=\(by)"
        case .connected: return "connected after=\(value)ms"
        case .closed:
            var s = "closed \(cause)"
            if code != 0 { s += " code=\(code)" }
            if value != 0 { s += " under=\(value)" }
            return s
        case .retry: return "retry in=\(value)ms"
        case .stopped: return "stopped"
        case .dormant: return "dormant"
        case .breaker: return flags == 1 ? "breaker open" : "breaker closed"
        case .probe: return "probe tailscale reachable=\(flags == 1 ? "yes" : "no") after=\(value)ms"
        case .client: return flags == 1 ? "client continued" : "client new"
        case .streamRefused: return "stream refused \(flags == 1 ? "resume" : "hello") reason=\(code)"
        case .ticketRefused: return "ticket refused \(flags == 1 ? "conflict" : "other") times=\(value)"
        case .resumeSkipped: return "resume skipped"
        case .owner:
            func who(_ n: Int64) -> String {
                switch BlockOwnerChange.Party(rawValue: UInt8(clamping: n)) {
                case .me: return "phone"
                case .other: return "other"
                default: return "none"
                }
            }
            let reason = BlockOwnerChange.Reason(rawValue: flags) ?? .unknown
            return "pane owner reason=\(reason) previous=\(who(Int64(code))) owner=\(who(value))"
        case .fit:
            switch Fit(rawValue: flags) {
            case .lost: return "pane fit lost how=\(FitLoss(rawValue: code).map { "\($0)" } ?? "\(code)")"
            case .takenBack: return "pane fit taken back"
            case .givenBack: return "pane fit given back"
            case nil: return "pane fit \(flags)"
            }
        case .visit:
            let how = Visit(rawValue: flags & 3).map { "\($0)" } ?? "\(flags & 3)"
            let first = UInt64(UInt32(bitPattern: code)), rest = UInt64(bitPattern: value), sockets = flags >> 4 & 7
            func at(_ name: String, _ time: Int64?) -> String { " \(name)=\(time.map { "\($0)ms" } ?? "never")" }
            let key = VisitTimes.at(0, in: first).map { "key after=\($0)ms" } ?? "left before a key could go"
            let shown = "pane shown \(how) slow=\(flags & 4 != 0 ? "yes" : "no") \(key)"
            guard sockets > 0 else { return shown }
            return shown + at("dialled", VisitTimes.at(1, in: first)) + at("open", VisitTimes.at(0, in: rest))
                + at("hello", VisitTimes.at(1, in: rest)) + at("welcome", VisitTimes.at(2, in: rest)) + at("end", VisitTimes.at(3, in: rest))
                + " sockets=\(sockets) early=\(flags & 8 != 0 ? "yes" : "no")"
        }
    }
}

extension ConnectionEvent.Cause {
    /// Sorts a failure by its codes alone. `code` is the number that says most (the HTTP status,
    /// the close code, else the error's code) and `under` the POSIX or TLS code beneath it.
    public static func of(_ f: ConnectionFailure) -> (cause: ConnectionEvent.Cause, code: Int, under: Int32) {
        let under = Int32(clamping: f.posixCode ?? f.streamCode ?? f.underlyingCode ?? 0)
        if f.isInvalidAddress { return (.badAddress, 0, 0) }
        if f.sshReason != nil { return (.ssh, f.code, 0) }
        if f.revisionRefusal != nil { return (.revision, f.closeCode ?? 0, under) }
        if let s = f.httpStatus { return ([401, 403, 407].contains(s) ? .auth : .http, s, under) }
        if let c = f.closeCode { return ([1008, 4001, 4003, 4401, 4403].contains(c) ? .policy : .closed, c, under) }
        let tls = (-9899 ... -9800).contains(f.streamCode ?? 0) || (-9899 ... -9800).contains(f.underlyingCode ?? 0)
        if f.domain == NSURLErrorDomain {
            switch f.code {
            case NSURLErrorTimedOut: return (.timeout, f.code, under)
            case NSURLErrorNetworkConnectionLost:
                return (f.posixCode == Int(ECONNRESET) ? .reset : .lost, f.code, under)
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return (.dns, f.code, under)
            case NSURLErrorNotConnectedToInternet, NSURLErrorInternationalRoamingOff,
                 NSURLErrorCallIsActive, NSURLErrorDataNotAllowed:
                return (.noInternet, f.code, under)
            case NSURLErrorCannotConnectToHost:
                switch f.posixCode.map(Int32.init(clamping:)) {
                case ECONNREFUSED: return (.refused, f.code, under)
                case ETIMEDOUT: return (.timeout, f.code, under)
                default: return (.unreachable, f.code, under)
                }
            case NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication,
                 NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
                return (.auth, f.code, under)
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid, NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return (.tls, f.code, under)
            case NSURLErrorCancelled: return (.cancelled, f.code, under)
            default: break
            }
        }
        if tls { return (.tls, f.code, under) }
        if let p = f.posixCode {
            switch Int32(clamping: p) {
            case ECONNREFUSED: return (.refused, f.code, under)
            case ETIMEDOUT: return (.timeout, f.code, under)
            case ECONNRESET: return (.reset, f.code, under)
            case EPIPE, ENOTCONN, ECONNABORTED: return (.lost, f.code, under)
            case EHOSTUNREACH, ENETUNREACH: return (.unreachable, f.code, under)
            case ENETDOWN: return (.noInternet, f.code, under)
            default: break
            }
        }
        if f.domain == ConnectionFailure.rexDomain { return (.local, f.code, under) }
        return (.other, f.code, under)
    }
}
