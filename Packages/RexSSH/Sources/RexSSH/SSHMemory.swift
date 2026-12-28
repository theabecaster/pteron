import Foundation
import RexKit

/// Where `SSHMemory` is kept between launches: the app's Keychain.
public protocol SSHStore: Sendable {
    /// Nil: nothing was kept yet. Throws when it can't be read now, as before the phone's first
    /// unlock after a restart.
    func read() throws -> Data?
    func write(_ data: Data) throws
}

/// What a phone remembers of the computers it reaches over SSH, one for every connection of the
/// app: a changed host key or a refused sign-in seen by one ends the attempts of all, a watch
/// action's too. It outlives the app's process, since iOS ends the app while it is away and a
/// launch must not offer a refused key again. Called from the main actor and from connections'
/// event loops.
public final class SSHMemory: @unchecked Sendable {
    // `@unchecked`: the `var`s are read and written under `lock`.

    /// Offers of the key in a row that the computer never answered, after which nothing is offered
    /// until the person asks. One is a lost connection; a computer that says no by hanging up
    /// does it every time.
    static let unansweredOffers = 3

    /// All that is kept. Fields are only added, and optional: an older app's data stays readable.
    private struct Known: Codable {
        struct Host: Codable {
            var trusted: Data?
            /// Another key than the trusted one that the computer showed.
            var shown: Data?
        }
        struct Account: Codable {
            var refused: Bool?
            var unanswered: Int?
            /// Where Rex's socket was.
            var socket: String?
            static let new = Account()
            var isNew: Bool { refused == nil && unanswered == nil && socket == nil }
        }
        var hosts: [String: Host] = [:]
        var accounts: [String: Account] = [:]
    }

    /// The Keychain can't be read now. Nothing is known then, so nothing is dialled either.
    struct Unreadable: Error {}

    private let store: (any SSHStore)?
    private let lock = NSLock()
    private var known: Known?
    /// The links that want to sign in to an account, in order. The first one has the turn.
    private var turns: [String: [(turn: ObjectIdentifier, go: @Sendable () -> Void)]] = [:]

    /// `store` nil: nothing outlives this object.
    public init(store: (any SSHStore)?) { self.store = store }

    // MARK: Host keys

    func pin(host: String, port: Int) throws -> HostPin {
        guard let h = try read({ $0.hosts[Self.key(host, port)] }) else { return .none }
        if let shown = h.shown { return .changed(HostKey(blob: shown)) }
        return h.trusted.map { .trusted(HostKey(blob: $0)) } ?? .none
    }

    /// The person looked at `key` and trusts it from now on, whatever was trusted before.
    public func trust(_ key: HostKey, host: String, port: Int) throws {
        try change { $0.hosts[Self.key(host, port)] = Known.Host(trusted: key.blob) }
    }

    /// The key that was trusted before the computer showed another one, for the person to compare.
    public func trustedKey(host: String, port: Int) -> HostKey? {
        (try? read { $0.hosts[Self.key(host, port)]?.trusted }).flatMap { $0 }.map(HostKey.init)
    }

    /// The other key the computer there showed, which nobody trusts yet.
    public func shownKey(host: String, port: Int) -> HostKey? {
        guard case .changed(let key)? = try? pin(host: host, port: port) else { return nil }
        return key
    }

    /// The computer there showed `key` and not the trusted one: `pin` is `.changed(key)` from now on.
    func keyChanged(host: String, port: Int, to key: HostKey) throws {
        try change { $0.hosts[Self.key(host, port), default: Known.Host()].shown = key.blob }
    }

    // MARK: Sign-ins

    /// Why the phone's key isn't offered there again until the person asks.
    func signInStop(_ place: SSHPlace) throws -> SSHFailure? {
        guard let a = try read({ $0.accounts[Self.key(place)] }) else { return nil }
        if a.refused == true { return .signInRefused }
        return (a.unanswered ?? 0) >= Self.unansweredOffers ? .signInCut : nil
    }

    enum Answer { case accepted, refused, none }

    /// How an offer of the phone's key ended. A success forgets what was before it.
    func offered(_ place: SSHPlace, _ answer: Answer) throws {
        try change(place) { a in
            switch answer {
            case .accepted: a.refused = nil; a.unanswered = nil
            case .refused: a.refused = true; a.unanswered = nil
            case .none: a.unanswered = (a.unanswered ?? 0) + 1
            }
        }
    }

    // MARK: Rex's socket

    /// Where Rex's socket was the last time.
    func socket(_ place: SSHPlace) -> String? { (try? read { $0.accounts[Self.key(place)]?.socket }).flatMap { $0 } }
    func found(_ place: SSHPlace, socket: String) throws { try change(place) { $0.socket = socket } }

    /// Forgets every computer that isn't among `places`: one that was removed, or never added.
    public func keepOnly(_ places: [SSHPlace]) throws {
        let hosts = Set(places.map { Self.key($0.host, $0.port) }), accounts = Set(places.map { Self.key($0) })
        try change { known in
            known.hosts = known.hosts.filter { hosts.contains($0.key) }
            known.accounts = known.accounts.filter { accounts.contains($0.key) }
        }
    }

    /// Calls `go` when no other link is signing in to that account. So the computer's answer to one
    /// is known before another offers anything. The turn lasts until `leave`.
    func wait(_ place: SSHPlace, turn: AnyObject, _ go: @escaping @Sendable () -> Void) {
        let first = lock.withLock {
            turns[Self.key(place), default: []].append((ObjectIdentifier(turn), go))
            return turns[Self.key(place)]!.count == 1
        }
        if first { go() }
    }

    /// The sign-in is over, or the link gave up its place among those that wait.
    func leave(_ place: SSHPlace, turn: AnyObject) {
        let next: (@Sendable () -> Void)? = lock.withLock {
            guard var waiting = turns[Self.key(place)],
                  let i = waiting.firstIndex(where: { $0.turn == ObjectIdentifier(turn) }) else { return nil }
            waiting.remove(at: i)
            turns[Self.key(place)] = waiting.isEmpty ? nil : waiting
            return i == 0 ? waiting.first?.go : nil
        }
        next?()
    }

    // MARK: The store

    private static func key(_ host: String, _ port: Int) -> String { "\(host.lowercased()):\(port)" }
    private static func key(_ p: SSHPlace) -> String { "\(p.user)@\(key(p.host, p.port))" }

    private func read<T>(_ body: (Known) -> T) throws -> T { try lock.withLock { body(try load()) } }

    /// Under `lock`. Data that makes no sense is no memory: every computer then has to be looked at anew.
    private func load() throws -> Known {
        if let known { return known }
        let data: Data?
        do { data = try store?.read() } catch { throw Unreadable() }
        let all = data.flatMap { try? JSONDecoder().decode(Known.self, from: $0) } ?? Known()
        known = all
        return all
    }

    private func change(_ place: SSHPlace, _ body: (inout Known.Account) -> Void) throws {
        try change { known in
            var a = known.accounts[Self.key(place)] ?? .new
            body(&a)
            known.accounts[Self.key(place)] = a.isNew ? nil : a
        }
    }

    /// What can't be written still holds for as long as the app runs.
    private func change(_ body: (inout Known) -> Void) throws {
        try lock.withLock {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var all = try load()
            let before = try encoder.encode(all)
            body(&all)
            known = all
            let after = try encoder.encode(all)
            if after != before { try store?.write(after) }
        }
    }
}

/// The person's tap on Try Again: good for one offer of the key, whatever stopped it. It is not
/// kept, so a launch never finds one.
final class Permit: @unchecked Sendable {
    // `@unchecked`: `given` is read and written under `lock`.
    private let lock = NSLock()
    private var given = false
    var isGiven: Bool { lock.withLock { given } }
    func give() { lock.withLock { given = true } }
    func use() { lock.withLock { given = false } }
}

/// One computer's part of the memory, as a link and its transport ask it.
struct SignInGate: Sendable {
    let place: SSHPlace
    let memory: SSHMemory
    let permit: Permit

    /// Why nothing is dialled until the person does something. A host nobody trusts yet is
    /// dialled: its key is what the person has to look at. `offersKey` false: only a password
    /// would be sent, which the person typed a moment ago.
    func standstill(offersKey: Bool = true) -> SSHFailure? {
        do {
            if case .changed(let key) = try memory.pin(host: place.host, port: place.port) { return .hostKeyChanged(key) }
            return offersKey && !permit.isGiven ? try memory.signInStop(place) : nil
        } catch {
            // Not for good, and nothing to say to the computer: the link ends itself (`SSHLink`).
            return nil
        }
    }
}
