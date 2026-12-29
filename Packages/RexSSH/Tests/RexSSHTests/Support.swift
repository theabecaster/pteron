import CryptoKit
import Foundation
@testable import RexKit
@testable import RexSSH
import XCTest

/// The Keychain, in memory.
final class MemoryStore: SSHStore, @unchecked Sendable {
    // `@unchecked`: the `var`s are read and written under `lock`.
    private let lock = NSLock()
    private var data: Data?
    private var locked = false
    struct Locked: Error {}

    var kept: Data? { lock.withLock { data } }
    func lock(_ on: Bool) { lock.withLock { locked = on } }
    func read() throws -> Data? { try lock.withLock { if locked { throw Locked() }; return data } }
    func write(_ d: Data) throws { try lock.withLock { if locked { throw Locked() }; data = d } }
}

extension SSHCredential {
    static func key(_ k: SSHKey) -> SSHCredential { .key { k } }
    static func password(_ p: String) -> SSHCredential { .password(OneTimePassword(p)) }
}

extension SSHMemory {
    /// Trusts `key` at a port of this Mac, and knows where Rex's socket is there.
    func trust(_ key: HostKey, port: Int, user: String = TestSSHServer.user, socket: String = TestSSHServer.path) {
        try! trust(key, host: "127.0.0.1", port: port)
        try! found(SSHPlace(host: "127.0.0.1", port: port, user: user), socket: socket)
    }
}

/// An SSH server, a phone's key it takes, and the trust in its host key.
struct Rig {
    let key = P256.Signing.PrivateKey()
    let store = MemoryStore()
    let memory: SSHMemory
    let server: TestSSHServer
    let port: Int

    init(rekeyEvery: Int = 0, cutsAtRefusal: Bool = false) async throws {
        server = TestSSHServer(secret: SSHKey(key).publicLine, rekeyEvery: rekeyEvery, cutsAtRefusal: cutsAtRefusal)
        port = try await server.start()
        memory = SSHMemory(store: store)
        memory.trust(server.shownKey, port: port)
    }

    func place(port: Int? = nil) -> SSHPlace {
        SSHPlace(host: "127.0.0.1", port: port ?? self.port, user: TestSSHServer.user)
    }

    /// What the next launch of the app remembers.
    func launchedAgain() -> SSHMemory { SSHMemory(store: store) }

    @MainActor func transport(_ key: SSHKey? = nil, port: Int? = nil, memory: SSHMemory? = nil) -> SSHTransport {
        SSHTransport(place: place(port: port), key: { [key = key ?? SSHKey(self.key)] in key }, memory: memory ?? self.memory)
    }

    func link(_ credential: SSHCredential? = nil, port: Int? = nil, limit: HeardLimit.Time = .standard) -> SSHLink {
        SSHLink(place: place(port: port), credential: credential ?? .key(SSHKey(key)), memory: memory, limit: limit)
    }

    /// A data socket on a link of its own, opening.
    func socket(on link: SSHLink? = nil, limit: Int = 1 << 20) -> SSHDataSocket {
        let s = SSHWebSocket(link: link ?? self.link(), path: "api/data", subprotocol: "rex.data.terminal.v1", ownsLink: link == nil)
        s.maximumMessageSize = limit
        s.resume()
        return SSHDataSocket(s)
    }
}

struct TookTooLong: Error {}

/// `body`'s result, or `TookTooLong`, which fails the test whatever is made of the error. For a
/// wait that a fault would make endless. `body` is cancelled then.
func within<T: Sendable>(_ seconds: Double, file: StaticString = #filePath, line: UInt = #line,
                         _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let box = ResultBox<T>()
    let work = Task {
        do { box.put(.success(try await body())) } catch { box.put(.failure(error)) }
    }
    defer { work.cancel() }
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end {
        if let r = box.take() { return try r.get() }
        try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("not over within \(seconds) s", file: file, line: line)
    throw TookTooLong()
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    // `@unchecked`: `value` is read and written under `lock`.
    private let lock = NSLock()
    private var value: Result<T, any Error>?
    func put(_ v: Result<T, any Error>) { lock.withLock { value = v } }
    func take() -> Result<T, any Error>? { lock.withLock { value } }
}

/// Waits until `body` is true.
func until(_ seconds: Double = 10, isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath,
           line: UInt = #line, _ body: () async -> Bool) async {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end {
        if await body() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("not within \(seconds) s", file: file, line: line)
}

/// The error `body` ends with, or nil. Taking too long fails the test.
func failure(within seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line,
             _ body: @escaping @Sendable () async throws -> Void) async -> (any Error)? {
    do { try await within(seconds, file: file, line: line, body); return nil } catch { return error }
}
