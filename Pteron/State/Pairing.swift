import Foundation
import GlanceModel
import Observation
import RexKit

/// A scanned pairing code. Rex's code (`rex server tailscale pair`) holds only the server's https
/// address, no credential, so reading one is parsing a URL.
enum PairingCode {
    /// The server address in a scanned code, normalized to `https://host[:port]`. Nil for anything
    /// that isn't an https address: other text, other schemes, addresses with a login in them.
    static func address(from payload: String) -> URL? {
        let text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains(where: \.isWhitespace), let c = URLComponents(string: text),
              c.scheme?.lowercased() == "https", c.user == nil, c.password == nil,
              let host = c.host.flatMap(validHost) else { return nil }
        var out = URLComponents()
        out.scheme = "https"
        out.host = host
        if let p = c.port, p != 443 { out.port = p }
        return out.url
    }

    /// Rex 1.x's other code, `rex://pair?…`, which pairs without Tailscale. Only its kind is read:
    /// the rest holds a one-time token, which the app never keeps, logs or shows.
    static func isDirect(_ payload: String) -> Bool {
        let text = payload.trimmingCharacters(in: .whitespacesAndNewlines).prefix(11).lowercased()
        return text == direct || text == direct + "?" || text == direct + "/"
    }

    /// What stands in for such a code wherever a payload is remembered.
    static let direct = "rex://pair"

    /// A web link rather than a computer's code, which is an address alone: an https address off
    /// any tailnet with a path or a query, such as an App Store link.
    static func isWebLink(_ payload: String) -> Bool {
        guard let url = address(from: payload), tailnet(of: url) == nil,
              let c = URLComponents(string: payload.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return !["", "/"].contains(c.path) || c.query != nil
    }

    /// What answered at an address is a website, not Rex: Rex answers its control path with 426
    /// and never with a page or a redirect. A tailnet name's 404 can still be a computer whose Rex
    /// isn't up, so there it is no website.
    static func isWebsite(_ url: URL, status: Int?) -> Bool {
        guard let status else { return false }
        return (200..<400).contains(status) || status == 404 && tailnet(of: url) == nil
    }

    /// The host in lower case without a trailing dot, when it is a full name (`studio.tail1234.ts.net`)
    /// or an IP address. Nil for a single label, an empty or malformed label, or a last label that
    /// can't be a top-level domain.
    static func validHost(_ raw: String) -> String? {
        var host = raw.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        // An IPv6 literal; URLComponents has already checked its form.
        if host.contains(":") {
            let inner = host.hasPrefix("[") && host.hasSuffix("]") ? host.dropFirst().dropLast() : Substring(host)
            return !inner.isEmpty && inner.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." } ? host : nil
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, host.utf8.count <= 253 else { return nil }
        if labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
            return labels.count == 4 && labels.allSatisfy { Int($0).map { $0 <= 255 } == true } ? host : nil
        }
        let ok = labels.allSatisfy { l in
            (1...63).contains(l.utf8.count) && l.first != "-" && l.last != "-"
                && l.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
        guard ok, let tld = labels.last, tld.count >= 2, tld.contains(where: \.isLetter) else { return nil }
        return host
    }

    /// The saved server at the same host and port, however its address was typed.
    static func existing(_ url: URL, in servers: [ServerConfig]) -> ServerConfig? {
        guard let key = key(url) else { return nil }
        return servers.first { $0.address.flatMap(Self.key) == key }
    }

    private static func key(_ url: URL) -> String? {
        // Another account there is another computer to the app.
        if SSHAddress.isSSH(url.absoluteString) { return url.absoluteString }
        guard let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (url.scheme?.lowercased() == "http" ? 80 : 443)
        return "\(host):\(port)"
    }

    /// Where a computer on a server's host list can be reached, when that can be told.
    struct Candidate: Equatable {
        var url: URL
        /// Worked out from the listing server's own address, not stated by the host list. It may
        /// not exist, so a failed check says to pair with a code instead of offering to add it.
        var guessed: Bool
        /// Typed by hand (Settings, Add Computer), so a failed check says to look at the address.
        var typed = false
    }

    /// The address of a host a server lists (`hosts.list`). An endpoint that is an https address
    /// or a private-network name is taken as is. Otherwise, when the listing server's own address
    /// has Rex's form, `<computer>-rex.<network>`, the host is assumed to follow it under its
    /// label. Nil when neither applies: an ssh-only host listed by a server at some other address.
    static func candidate(label: String, endpoints: [String], listedBy server: URL) -> Candidate? {
        for endpoint in endpoints {
            if let url = address(from: endpoint) { return Candidate(url: url, guessed: false) }
            if !endpoint.contains("://"), !endpoint.contains("/"), let url = address(from: "https://" + endpoint), tailnet(of: url) != nil {
                return Candidate(url: url, guessed: false)
            }
        }
        guard let network = tailnet(of: server), server.host()?.split(separator: ".").first?.hasSuffix("-rex") == true,
              let url = address(from: "https://\(label.lowercased())-rex.\(network)") else { return nil }
        return Candidate(url: url, guessed: true)
    }

    /// The tailnet a host belongs to (`tail1234.ts.net` for `studio.tail1234.ts.net`), or nil when
    /// the host isn't a tailnet name.
    static func tailnet(of url: URL) -> String? {
        guard let labels = url.host()?.lowercased().split(separator: "."), labels.count >= 4,
              labels.suffix(2) == ["ts", "net"] else { return nil }
        return labels.suffix(3).joined(separator: ".")
    }

    /// The code's tailnet is none of the saved servers' tailnets: a hint that the computer is on a
    /// private network this iPhone isn't part of. False when either side has no tailnet to compare.
    static func isForeignTailnet(_ url: URL, servers: [ServerConfig]) -> Bool {
        guard let mine = tailnet(of: url) else { return false }
        let known = Set(servers.compactMap { ServerConfig.url(from: $0.url).flatMap(tailnet) })
        return !known.isEmpty && !known.contains(mine)
    }
}

/// Where a computer shows its pairing code, in the words every screen that says it uses: Rex's
/// Mac app first, then the command, which works on any computer.
enum PairingCopy {
    /// In Rex's Mac app (Rex 1.x; Remote Address is a row inside it).
    static let macPath = "Settings → Server → Pair from Another Device"
    static let command = "rex server tailscale pair"
    /// Markdown: the command in code type.
    static let showCode = "On your computer, in Rex: \(macPath). Or run `\(command)`."
    /// The same, as VoiceOver says it: pauses for the arrows, no backticks.
    static func spoken(_ text: String) -> String {
        text.replacingOccurrences(of: " → ", with: ", ").replacingOccurrences(of: "`", with: "")
    }
    /// Rex's own installation page, for Mac, Windows and Linux.
    static let getRex = URL(string: "https://www.superlogical.com/rex/docs/installation")
}

/// Why a scanned server wasn't added straight away, and what the person can do about it. Worded
/// like the offline screen: the app says what it can see.
struct PairingProblem: Equatable {
    enum Action: Equatable {
        case tryAgain, addAnyway, getTailscale, startRex
        /// Back to the camera, for a code from that computer.
        case scanCode
    }

    var symbol: String
    /// Nil for a problem that is one line.
    var title: String?
    var message: String
    /// A short technical line, shown collapsed. Only for a failure the app can't explain.
    var detail: String?
    /// Besides Cancel, which is always there. `offered(onTailnet:)` is what the card shows.
    var actions: [Action]
    /// The computer is on a tailnet and this iPhone is on none: Get Tailscale while that lasts,
    /// Try Again once the tailnet is up.
    var needsTailnet = false
    /// The address was typed by hand, so the tailnet may not be what is wrong: Try Again is there
    /// off the tailnet too.
    var typed = false

    /// What the card offers now. Only a problem that waits on the tailnet changes with it.
    func offered(onTailnet: Bool) -> [Action] {
        guard needsTailnet else { return actions }
        if onTailnet { return [.tryAgain] }
        return typed ? [.getTailscale, .tryAgain] : [.getTailscale]
    }

    /// A code's computer at a tailnet name didn't answer, and this iPhone is on no tailnet: the
    /// one thing to fix is here, so the card says so and names Tailscale. A first run has no
    /// saved servers for `isForeignTailnet` to compare with, so this doesn't depend on them.
    static let offTailnet = PairingProblem(
        symbol: "antenna.radiowaves.left.and.right.slash", title: nil,
        message: "This computer is on a private network this \(DeviceWord.current) isn't part of yet. Connect this \(DeviceWord.current) with Tailscale, then try again.",
        actions: [.getTailscale, .tryAgain], needsTailnet: true)

    /// The same for an address typed by hand, which may be mistyped.
    static let typedOffTailnet = PairingProblem(
        symbol: "antenna.radiowaves.left.and.right.slash", title: nil,
        message: "That address is on a private network this \(DeviceWord.current) isn't part of yet. Check the address and connect this \(DeviceWord.current) with Tailscale, then try again.",
        actions: [.getTailscale, .tryAgain], needsTailnet: true, typed: true)

    /// Whether a failed check is `offTailnet`'s case: a tailnet name, a failure that means it
    /// wasn't reached (a refusal, TLS, a version mismatch or no network at all keep their own
    /// words), and this iPhone not on a tailnet.
    static func needsTailnet(_ problem: ConnectionProblem, at url: URL, onTailnet: Bool) -> Bool {
        guard !onTailnet, PairingCode.tailnet(of: url) != nil else { return false }
        switch problem.kind {
        case .offPrivateNetwork, .hostNotFound, .notAnswering, .unknown, .tunnelDown: return true
        case .noInternet, .localNetworkOff, .notAllowed, .insecure, .updateServer, .updateApp, .badAddress,
             .signInRefused, .signInCut, .identityUnknown, .identityChanged, .sshTooOld,
             .rexClosed, .rexStopped, .forwardingRefused, .rexNotRunning: return false
        }
    }

    /// `tailnetName`: the computer's name when its address is a tailnet name, so the words can say
    /// what that means with Tailscale. Out of range and can't-find never offer Add Anyway: a
    /// computer saved there could never connect.
    static func of(_ problem: ConnectionProblem, foreignTailnet: Bool, tailnetName: String? = nil) -> PairingProblem {
        let offNetwork = PairingProblem(
            symbol: "antenna.radiowaves.left.and.right.slash", title: Messages.outOfRangeShort,
            message: Messages.outOfRange("that computer"),
            actions: [.tryAgain])
        switch problem.kind {
        case .noInternet:
            return PairingProblem(symbol: "wifi.slash", title: "No connection",
                                  message: "This \(DeviceWord.current) is offline right now. Connect it to a network, then try again.",
                                  actions: [.tryAgain])
        case .offPrivateNetwork:
            return offNetwork
        case .hostNotFound:
            return tailnetName.map(otherAccount) ?? offNetwork
        case .notAnswering:
            if foreignTailnet { return tailnetName.map(otherAccount) ?? offNetwork }
            return PairingProblem(symbol: "moon.zzz", title: Messages.asleepShort,
                                  message: Messages.asleep("that computer"),
                                  actions: [.tryAgain, .addAnyway])
        case .notAllowed:
            return PairingProblem(symbol: "lock", title: "Not allowed in",
                                  message: tailnetName.map { "Rex on \($0) only lets in devices on its Tailscale account." }
                                      ?? "That computer didn't let this \(DeviceWord.current) in. It may belong to a different account.",
                                  actions: [.scanCode])
        case .updateServer:
            return PairingProblem(symbol: "arrow.down.circle", title: "Update Rex on that computer",
                                  message: "Rex there is too old for this version of \(Brand.appName). Update Rex on that computer, then try again.",
                                  actions: [.tryAgain])
        case .updateApp:
            return PairingProblem(symbol: "arrow.down.circle", title: "Update \(Brand.appName)",
                                  message: "That computer runs a newer Rex than this version of \(Brand.appName) works with. Update \(Brand.appName), then try again.",
                                  actions: [.tryAgain])
        case .insecure:
            return PairingProblem(symbol: "lock.trianglebadge.exclamationmark", title: "Can't verify that computer",
                                  message: "The secure connection to that computer failed, so \(Brand.appName) stopped there.",
                                  detail: problem.detail, actions: [.tryAgain])
        case .signInRefused, .signInCut, .identityUnknown, .identityChanged, .sshTooOld,
             .rexClosed, .rexStopped, .forwardingRefused, .rexNotRunning, .localNetworkOff:
            return ssh(problem, name: "that computer", url: "")
        // A check of one address never finds `tunnelDown`.
        case .badAddress, .unknown, .tunnelDown:
            return PairingProblem(symbol: "antenna.radiowaves.left.and.right.slash", title: "Can't connect",
                                  message: "Something stopped this \(DeviceWord.current) from reaching that computer.",
                                  detail: problem.detail, actions: [.tryAgain, .addAnyway])
        }
    }

    /// A computer at an SSH address (Connect with SSH). It is never added without an answer: the
    /// sign-in is part of adding it. `typed`: the name in the address the person typed a moment ago.
    static func ssh(_ problem: ConnectionProblem, name: String, url: String, typed: String? = nil) -> PairingProblem {
        switch problem.kind {
        case .hostNotFound where typed != nil:
            // Nobody can tell a name that doesn't exist from a computer that is off. A `.local` name
            // is asked for on the local network, and iOS doesn't always say when it didn't allow that.
            let local = typed!.hasSuffix(".local")
                ? " Also check that \(Brand.appName) is on in Settings → Privacy & Security → Local Network." : ""
            return PairingProblem(symbol: "network.slash", title: "Can't find \(typed!)",
                                  message: "Nothing answered at that name. Try the computer's IP address instead, or check that it's awake "
                                      + "and on the same network or VPN as this \(DeviceWord.current).\(local)",
                                  actions: [.tryAgain])
        case .noInternet, .unknown:
            var plain = of(problem, foreignTailnet: false)
            plain.actions = [.tryAgain]
            return plain
        default:
            let copy = OfflineCopy.of(problem.kind, server: name, address: url)
            // The card shows the settings themselves, where the offline screen has them under Details.
            let refused = problem.kind == .forwardingRefused
            let hint = refused ? "These settings on \(name) decide it:" : copy.hint
            return PairingProblem(symbol: copy.symbol, title: copy.title, message: [copy.message, hint].compactMap { $0 }.joined(separator: " "),
                                  detail: refused ? problem.detail : nil,
                                  actions: problem.kind == .rexStopped ? [.startRex, .tryAgain] : [.tryAgain])
        }
    }

    /// A tailnet name typed by hand that this iPhone's tailnet doesn't have: mistyped, or on
    /// another account.
    static func typedNotFound(_ name: String) -> PairingProblem {
        var problem = otherAccount(name)
        problem.message = "Check the address. If it's right, " + problem.message
        return problem
    }

    /// The address belongs to a website.
    static let website = PairingProblem(
        symbol: "globe", title: "That's not a computer running Rex",
        message: "A website answered at that address. Scan the pairing code your computer shows.",
        actions: [.scanCode])

    /// This iPhone is on a tailnet, but not the one the computer's name is on.
    static func otherAccount(_ name: String) -> PairingProblem {
        PairingProblem(symbol: "network.slash", title: "Can't find \(name)",
                       message: Messages.otherTailscaleAccount(name) + " " + Messages.otherTailscaleAccountFix,
                       actions: [.tryAgain])
    }
}

/// What checking a scanned address found.
enum PairingCheck: Equatable {
    /// Rex answered. The identity is nil when it answered but wouldn't say who it is.
    case reachable(ServerIdentity?)
    case problem(ConnectionProblem)
    /// Something answered, and it is a website.
    case website
}

/// What the identity card says about a computer, under its name and address.
struct IdentityCopy: Equatable {
    /// How many session names the card shows before "+n".
    static let maxSessions = 3

    var symbol: String
    /// "alex · Mac · 3 sessions". Nil when the computer said nothing about itself.
    var summary: String?
    /// The first few session names.
    var sessions: [String]
    /// Sessions beyond the ones named.
    var more: Int
    /// Only when the computer's owner isn't the login this iPhone connects as.
    var owner: String?
    /// Only when no helper is running on the computer.
    var helper: String?
    /// The computer said it has no sessions: there is no tab to open, so the button only adds.
    var noSessions = false
    /// What shows under the name in place of the address: the sample computer has none.
    var place: String?
    var addTitle: String { noSessions ? "Add" : "Add & Open" }

    /// `sample`: the sample computer's card (`SampleComputer`), which says where it runs.
    static func of(_ id: ServerIdentity?, sample: Bool) -> IdentityCopy {
        var copy = of(id)
        if sample { copy.place = SampleComputer.place }
        return copy
    }

    /// Only what the computer said. A count or a helper it didn't report is left out, never
    /// shown as "none".
    static func of(_ id: ServerIdentity?) -> IdentityCopy {
        guard let id else { return IdentityCopy(symbol: "desktopcomputer", sessions: [], more: 0) }
        var parts: [String] = []
        if let account = id.account { parts.append(account) }
        switch id.platform {
        case .mac: parts.append("Mac")
        case .linux: parts.append("Linux")
        case .windows: parts.append("Windows")
        case .other, nil: break
        }
        switch id.sessionCount {
        case nil: break
        case 0: parts.append("No sessions yet")
        case 1: parts.append("1 session")
        case let n?: parts.append("\(n) sessions")
        }
        let shown = Array(id.sessions.prefix(maxSessions))
        let symbol = switch id.platform {
        case .mac: "laptopcomputer"
        case .linux: "server.rack"
        // The sidebar's glyph for a Windows computer (`MachineGlyph`).
        case .windows: "pc"
        case .other, nil: "desktopcomputer"
        }
        return IdentityCopy(
            symbol: symbol,
            summary: parts.isEmpty ? nil : parts.joined(separator: " · "),
            sessions: shown,
            more: shown.isEmpty ? 0 : max(0, (id.sessionCount ?? 0) - shown.count),
            owner: id.belongsToSomeoneElse ? id.owner.map { "This computer belongs to \($0)." } : nil,
            helper: id.hasHelper == false ? "Notifications need \(Brand.beaconName) on this computer." : nil,
            noSessions: id.sessionCount == 0)
    }
}

extension PairingProblem {
    /// An address that was only worked out didn't answer: it may not exist, so it is not offered
    /// for adding. A refusal or no network at all keeps its own message.
    static func guessed(_ problem: ConnectionProblem, foreignTailnet: Bool) -> PairingProblem {
        switch problem.kind {
        case .noInternet, .notAllowed:
            return of(problem, foreignTailnet: foreignTailnet)
        default:
            return PairingProblem(symbol: "qrcode.viewfinder", title: "Can't find that computer",
                                  message: "Pair it with a QR code from that computer.", actions: [.scanCode])
        }
    }
}

/// One run of "Pair via QR Code": a scanned code is parsed, matched against the saved servers,
/// checked for an answer, then named and added. It reaches the app only through the closures it
/// is given, so tests run it without a camera or a network.
@MainActor
@Observable
final class PairingModel {
    enum Step: Equatable {
        case scanning
        case checking(URL)
        /// The server answered: its identity card, with a name to confirm.
        case found(URL, ServerIdentity?)
        case problem(URL, PairingProblem)
        /// The same server is in the app already, reached another way.
        case already(ServerConfig)
        /// The server was added; its card stays up while the sheet leaves. Ends the run.
        case added(URL, ServerIdentity?)
        /// The server was already saved. Ends the run.
        case done
    }

    /// Nothing more happens in this run.
    var isFinished: Bool {
        switch step {
        case .added, .done: return true
        default: return false
        }
    }

    static let notACode = "That's not a Rex pairing code."
    /// Rex's code for pairing without Tailscale.
    static let directCode = "This code pairs without Tailscale, which \(Brand.appName) doesn't support yet. "
        + "Show the Tailscale code instead: run \(PairingCopy.command) on your computer."
    /// A code not seen for this long has left the camera's view.
    static let outOfView: TimeInterval = 1.5

    private(set) var step: Step = .scanning
    /// Shown over the camera while the code in view isn't a pairing code.
    private(set) var rejection: String?
    /// The new server's name, editable while it is `found`.
    var name = ""
    /// The code was the sample computer's (`SampleComputer.code`): the card is the sample's, and
    /// adding it turns the sample on instead of saving a computer.
    private(set) var sample = false

    @ObservationIgnored private let servers: () -> [ServerConfig]
    @ObservationIgnored private let probe: (URL) async -> PairingCheck
    @ObservationIgnored private let onExisting: (ServerConfig) -> Void
    @ObservationIgnored private let onAdd: (ServerConfig) -> Void
    /// Whether the sample computer is in the app now, and what adds it.
    @ObservationIgnored private let sampleAdded: () -> Bool
    @ObservationIgnored private let onSample: () -> Void
    /// The saved computer that is the one that answered at an address, reached another way.
    @ObservationIgnored private let same: (ServerIdentity, URL) -> ServerConfig?
    /// Whether this iPhone is on a tailnet now (`NetworkWatch`).
    @ObservationIgnored private let onTailnet: () -> Bool
    /// Counts checks, so an answer to one the person has left is dropped.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var check: Task<Void, Never>?
    /// The address being checked was worked out, not read from a code or a host list.
    @ObservationIgnored private var guessed = false
    /// The address being checked was typed by hand.
    @ObservationIgnored private var typed = false
    /// The code the camera last reported and when. The camera reports a code on every frame it is
    /// in view, so a code is handled once per stay in view: cancelling a check with the code still
    /// in front of the camera doesn't start the check again.
    @ObservationIgnored private var lastPayload: String?
    @ObservationIgnored private var lastSeen = Date.distantPast
    @ObservationIgnored private var rejectionWatch: Task<Void, Never>?

    init(servers: @escaping () -> [ServerConfig], probe: @escaping (URL) async -> PairingCheck,
         onExisting: @escaping (ServerConfig) -> Void, onAdd: @escaping (ServerConfig) -> Void,
         onTailnet: @escaping () -> Bool = { false },
         sampleAdded: @escaping () -> Bool = { false }, onSample: @escaping () -> Void = {},
         same: @escaping (ServerIdentity, URL) -> ServerConfig? = { _, _ in nil }) {
        self.servers = servers
        self.onTailnet = onTailnet
        self.sampleAdded = sampleAdded
        self.onSample = onSample
        self.same = same
        self.probe = probe
        self.onExisting = onExisting
        self.onAdd = onAdd
    }

    /// The camera sees a code. True when it was taken (the caller plays the haptic): not for a code
    /// that isn't a pairing code, one already handled while it stayed in view, or any code while
    /// not scanning.
    @discardableResult
    func scanned(_ code: String, at now: Date = Date()) -> Bool {
        // The token in a direct code goes no further than this line.
        let payload = PairingCode.isDirect(code) ? PairingCode.direct : code
        let fresh = payload != lastPayload || now.timeIntervalSince(lastSeen) > Self.outOfView
        lastPayload = payload
        lastSeen = now
        guard step == .scanning, fresh else { return false }
        // The sample's code: before any check or save, and whether or not this iPhone is on
        // a tailnet, since the sample needs none.
        if SampleComputer.isCode(payload) {
            clearRejection()
            takeSample()
            return true
        }
        guard let url = PairingCode.address(from: payload), !PairingCode.isWebLink(payload) else {
            rejection = payload == PairingCode.direct ? Self.directCode : Self.notACode
            watchRejection()
            return false
        }
        clearRejection()
        take(url, guessed: false)
        return true
    }

    /// A computer picked from a server's host list: the same run as a scanned code, from its
    /// address. `name` is what the list calls it.
    func start(_ candidate: PairingCode.Candidate, name: String) {
        guard step == .scanning else { return }
        take(candidate.url, guessed: candidate.guessed, typed: candidate.typed)
        if case .checking = step { self.name = name }
    }

    /// The sample's code typed in Settings → Add Computer: the same as scanning it.
    func startSample() {
        guard step == .scanning else { return }
        takeSample()
    }

    /// The sample computer's card at once: nothing is probed, nothing is saved.
    private func takeSample() {
        stopCheck()
        if sampleAdded() {
            step = .done
            onExisting(SampleComputer.config)
            return
        }
        sample = true
        name = SampleComputer.name
        step = .found(URL(string: SampleComputer.config.url)!, SampleComputer.identity)
    }

    private func take(_ url: URL, guessed: Bool, typed: Bool = false) {
        // A server that is already saved keeps the name its owner gave it.
        if let saved = PairingCode.existing(url, in: servers()) {
            step = .done
            onExisting(saved)
            return
        }
        self.guessed = guessed
        self.typed = typed
        name = ServerConfig.name(for: url)
        check(url)
    }

    /// Drops the "not a pairing code" message once that code has left the view. True when it did.
    @discardableResult
    func expireRejection(at now: Date = Date()) -> Bool {
        guard rejection != nil, now.timeIntervalSince(lastSeen) > Self.outOfView else { return false }
        clearRejection()
        return true
    }

    /// Checks the same address again, keeping the code. For a problem that waits on the tailnet,
    /// only once it is up.
    func tryAgain() {
        guard case .problem(let url, let problem) = step, problem.offered(onTailnet: onTailnet()).contains(.tryAgain) else { return }
        check(url)
    }

    /// Saves the server though it didn't answer; it shows as offline until it does. Only for a
    /// problem that offers it.
    func addAnyway() {
        guard case .problem(let url, let problem) = step, problem.offered(onTailnet: onTailnet()).contains(.addAnyway) else { return }
        add(url, nil)
    }

    func add() {
        guard case .found(let url, let identity) = step else { return }
        add(url, identity)
    }

    /// Back to the camera, dropping any check still running.
    func rescan() {
        guard !isFinished else { return }
        stopCheck()
        clearRejection()
        sample = false
        step = .scanning
    }

    /// The sheet is gone: stop whatever is still running.
    func cancel() {
        stopCheck()
        clearRejection()
    }

    private func check(_ url: URL) {
        stopCheck()
        let mine = attempt
        step = .checking(url)
        check = Task { [weak self, probe] in
            let result = await probe(url)
            guard let self, mine == self.attempt, !Task.isCancelled else { return }
            switch result {
            case .problem(let problem) where !self.guessed && PairingProblem.needsTailnet(problem, at: url, onTailnet: self.onTailnet()):
                self.step = .problem(url, self.typed ? .typedOffTailnet : .offTailnet)
            case .problem(let problem):
                let foreign = PairingCode.isForeignTailnet(url, servers: self.servers())
                let tailnetName = PairingCode.tailnet(of: url) != nil ? self.displayName(url) : nil
                if self.typed, let tailnetName, problem.kind == .hostNotFound {
                    self.step = .problem(url, .typedNotFound(tailnetName))
                    return
                }
                self.step = .problem(url, self.guessed ? .guessed(problem, foreignTailnet: foreign)
                                                        : .of(problem, foreignTailnet: foreign, tailnetName: tailnetName))
            case .website:
                self.step = .problem(url, .website)
            case .reachable(let identity):
                self.show(url, identity)
            }
        }
    }

    /// A computer reached over SSH, which the person signed in to (`SSHModel`): its card.
    /// `name`: what the person typed for it, if anything.
    func found(_ url: URL, _ identity: ServerIdentity?, name typed: String = "") {
        guard step == .scanning else { return }
        name = typed
        name = displayName(url)
        show(url, identity)
    }

    private func show(_ url: URL, _ identity: ServerIdentity?) {
        step = identity.flatMap { same($0, url) }.map(Step.already) ?? .found(url, identity)
    }

    /// Open, for a computer that is in the app already.
    func open(_ saved: ServerConfig) {
        guard !isFinished else { return }
        step = .done
        onExisting(saved)
    }

    /// What the cards call the computer: the name being given to it, else its host's.
    private func displayName(_ url: URL) -> String {
        let typed = name.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? ServerConfig.name(for: url) : typed
    }

    private func stopCheck() {
        attempt += 1
        check?.cancel()
        check = nil
    }

    private func add(_ url: URL, _ identity: ServerIdentity?) {
        stopCheck()
        if sample {
            step = .added(url, identity)
            onSample()
            return
        }
        // Saved in the meantime (another window, a second device syncing): open it, add nothing.
        if let saved = PairingCode.existing(url, in: servers()) {
            step = .done
            onExisting(saved)
            return
        }
        // Or saved another way: its card says so, as it would have when it was found.
        if let saved = identity.flatMap({ same($0, url) }) {
            step = .already(saved)
            return
        }
        step = .added(url, identity)
        let typed = name.trimmingCharacters(in: .whitespaces)
        onAdd(ServerConfig(name: typed.isEmpty ? ServerConfig.name(for: url) : typed, url: url.absoluteString))
    }

    private func clearRejection() {
        rejectionWatch?.cancel()
        rejectionWatch = nil
        rejection = nil
    }

    /// The camera reports nothing when no code is in view, so a timer notices the code is gone.
    private func watchRejection() {
        guard rejectionWatch == nil else { return }
        rejectionWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                if self.expireRejection() { return }
            }
        }
    }
}
