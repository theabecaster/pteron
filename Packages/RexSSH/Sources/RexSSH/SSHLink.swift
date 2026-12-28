import Foundation
import NIOCore
import NIOSSH
import NIOTransportServices
import RexKit

/// One TCP and SSH connection to a computer. Every socket to that computer is a channel of it, and
/// ends with it. It connects once: another attempt is another link.
///
/// First the computer shows its host key. Only when that is the trusted one is anything sent that
/// is worth something, and then the one credential, once.
final class SSHLink: @unchecked Sendable {
    // `@unchecked`: the `var`s below are read and written on `loop` only, `onTailnet` under `lock`.

    /// 32 KiB is the smallest packet SSH allows and the size OpenSSH sends. Eight of them, 256 KiB,
    /// is what a computer may send on a channel before this side has read it: enough for full
    /// speed on an ordinary connection, and little enough that a pane's flood holds up a key's
    /// answer only for as long as that takes to arrive.
    private static let packet = 32_768
    private static let windowPackets = 8

    let loop: any EventLoop
    private let place: SSHPlace
    private let credential: SSHCredential?
    private let gate: SignInGate

    /// Grows with whatever comes from the computer (`RexTransport.heard`).
    private let heardCount = Count()
    var heard: UInt64 { heardCount.value }
    private let lock = NSLock()
    private var onTailnet = false
    /// The computer's address turned out to be the tailnet's.
    var isOnTailnet: Bool { lock.withLock { onTailnet } }

    private enum Phase {
        case idle, opening, open(any Channel), ended(any Error)
    }

    private var phase = Phase.idle
    private var parent: (any Channel)?
    private var waiting: [@Sendable (Result<any Channel, any Error>) -> Void] = []
    /// The library's question for a credential, while another link has the account's turn.
    private var asked: EventLoopPromise<SSHCredential>?
    /// When the credential went out.
    private var offered: NIODeadline?

    /// An offer the computer had this long to answer, when this side gave the attempt up, counts
    /// as one that was never answered. Sooner, the phone changed its mind.
    private static let answerTime = TimeAmount.seconds(5)

    /// `credential` nil: a link that only reads the host key, and has nothing it could send.
    init(place: SSHPlace, credential: SSHCredential?, memory: SSHMemory, permit: Permit = Permit()) {
        self.place = place
        self.credential = credential
        gate = SignInGate(place: place, memory: memory, permit: permit)
        // Process-wide loops that are never shut down: a link then has nothing to free. A link
        // and its channels stay on one of them.
        loop = NIOTSEventLoopGroup.singleton.next()
    }

    /// Starts connecting, the first time it is called.
    func open() {
        loop.execute { self.connect() }
    }

    /// Ends the link and every channel of it, now.
    func close() {
        loop.execute { self.end(URLError(.cancelled)) }
    }

    /// Opens a channel to Rex's socket, once the sign-in is done, and sets it up with `setUp`
    /// before anything arrives on it. `failed` is called when that doesn't come about.
    /// Called on `loop`.
    func channel(setUp: @escaping @Sendable (any Channel) throws -> Void,
                 failed: @escaping @Sendable (any Error) -> Void) {
        whenOpen { [place] result in
            let parent: any Channel
            switch result {
            case .success(let c): parent = c
            case .failure(let e): return failed(e)
            }
            let made = parent.eventLoop.makePromise(of: (any Channel).self)
            made.futureResult.whenFailure { failed(self.failure ?? SSHFailure.from($0)) }
            do {
                try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                    .createChannel(made, channelType: .directStreamLocal(socketPath: place.socketPath)) { child, _ in
                        child.eventLoop.makeCompletedFuture { try setUp(child) }
                    }
            } catch {
                made.fail(error)
            }
        }
    }

    /// Why the link ended, when that says more than that the connection is gone. Its sockets see
    /// only that, and ask here. Read on `loop`.
    var failure: (any Error)? {
        guard case .ended(let e) = phase, (e as? URLError)?.code != .cancelled else { return nil }
        return e
    }

    /// Calls `body` on `loop` when the sign-in is done or the link ended.
    private func whenOpen(_ body: @escaping @Sendable (Result<any Channel, any Error>) -> Void) {
        loop.assertInEventLoop()
        switch phase {
        case .idle, .opening: waiting.append(body)
        case .open(let c): body(.success(c))
        case .ended(let e): body(.failure(e))
        }
    }

    private func connect() {
        guard case .idle = phase else { return }
        phase = .opening
        // Not even dialled: every sign-in there waits for the person. The transport asked this
        // before; another connection may have learnt it since.
        do {
            _ = try gate.memory.pin(host: place.host, port: place.port)
        } catch {
            return end(SSHFailure.protocolBroken("memory"))
        }
        if let why = gate.standstill(offersKey: offersKey) { return end(why) }
        NIOTSConnectionBootstrap(group: loop)
            // Longer than any deadline above it: `RexControl`'s says when an attempt is over.
            .connectTimeout(.seconds(60))
            // A refused port or no route is an answer now and not a reason to wait for a better one.
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if case .ended(let e) = self.phase { throw e }
                    self.parent = channel
                    // Not from the pipeline: the library's handler keeps `channelInactive` to itself.
                    channel.closeFuture.whenComplete { _ in self.closed() }
                    var config = SSHClientConfiguration(userAuthDelegate: SSHSignIn(user: self.place.user, link: self),
                                                        serverAuthDelegate: TrustedKeyOnly(place: self.place, memory: self.gate.memory, link: self))
                    config.maximumPacketSize = Self.packet
                    config.windowPacketMultiple = Self.windowPackets
                    try channel.pipeline.syncOperations.addHandlers([
                        Heard(count: self.heardCount),
                        NIOSSHHandler(role: .client(config), allocator: channel.allocator, inboundChildChannelInitializer: Self.refuse),
                        SSHLinkEvents(link: self),
                    ])
                }
            }
            .connect(host: place.host, port: place.port)
            .whenComplete { result in
                switch result {
                case .success(let channel): self.reached(channel.remoteAddress)
                case .failure(let e): self.end(e)
                }
            }
    }

    /// A channel the computer opens to this side: nobody here asks for one. With no initializer
    /// the library would take it.
    private static func refuse(_ channel: any Channel, _ type: SSHChannelType) -> EventLoopFuture<Void> {
        channel.eventLoop.makeFailedFuture(SSHFailure.protocolBroken("channel"))
    }

    fileprivate func signedIn() {
        guard case .opening = phase, let parent else { return }
        phase = .open(parent)
        if offersKey { try? gate.memory.offered(place, .accepted) }
        gate.memory.leave(place, turn: self)
        let ready = waiting
        waiting = []
        for w in ready { w(.success(parent)) }
    }

    /// The first reason counts: what follows it is only the connection going down.
    fileprivate func end(_ error: any Error) {
        loop.assertInEventLoop()
        if case .ended = phase { return }
        let why = signInEnd(SSHFailure.from(error))
        phase = .ended(why)
        gate.memory.leave(place, turn: self)
        asked?.fail(why)
        asked = nil
        parent?.close(promise: nil)
        parent = nil
        let left = waiting
        waiting = []
        for w in left { w(.failure(why)) }
    }

    private var offersKey: Bool {
        if case .key = credential { return true }
        return false
    }

    /// The credential, once no other link is signing in to the account, or why it isn't offered.
    fileprivate func offer(_ next: EventLoopPromise<SSHCredential>) {
        // The library asks again when the computer refused the credential, or wants more than
        // that: either way the sign-in is over. Another try could lock the person out.
        guard let credential, offered == nil else {
            end(SSHFailure.signInRefused)
            return next.fail(SSHFailure.signInRefused)
        }
        asked = next
        gate.memory.wait(place, turn: self) { [self] in
            loop.execute { [self] in
                guard case .opening = phase else { return }
                // Asked again: what another link learnt meanwhile holds for this one.
                if let why = gate.standstill(offersKey: offersKey) { return end(why) }
                if offersKey { gate.permit.use() }
                offered = .now()
                asked = nil
                next.succeed(credential)
            }
        }
    }

    /// What an end during the sign-in is. The computer's no is kept. No answer isn't one: the
    /// connection was lost as any other, until it happened so often that it may be how this
    /// computer says no. The phone's own reasons (its network went, the app gave the attempt up)
    /// are neither. A password is never offered again by itself, so nothing is kept of it.
    private func signInEnd(_ why: any Error) -> any Error {
        guard case .opening = phase, let offered else { return why }
        if why as? SSHFailure == .signInRefused {
            if offersKey { try? gate.memory.offered(place, .refused) }
            return why
        }
        guard Self.isUnanswered(why, after: .now() - offered) else { return why }
        guard offersKey else { return SSHFailure.signInCut }
        try? gate.memory.offered(place, .none)
        return (try? gate.memory.signInStop(place)) ?? why
    }

    private static func isUnanswered(_ why: any Error, after time: TimeAmount) -> Bool {
        guard let e = why as? URLError else { return false }
        switch e.code {
        case .cancelled: return time >= answerTime
        case .timedOut: return true
        case .networkConnectionLost:
            // Closed with no error, or reset: the other side did it.
            let posix = (e.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            return posix == nil || posix == Int(ECONNRESET) || posix == Int(EPIPE)
        default: return false
        }
    }

    /// Connected, to this address.
    private func reached(_ address: SocketAddress?) {
        guard let ip = address?.ipAddress, TailnetRange.isReached(at: ip) else { return }
        lock.withLock { onTailnet = true }
    }

    /// The connection is down, and nothing said why.
    private func closed() {
        end(SSHFailure.lost)
    }
}

extension SSHLink {
    /// The host key a computer shows, for the person to look at before they trust it. The link
    /// has no credential, and ends as soon as it has seen the key.
    static func hostKey(host: String, port: Int, within seconds: Double) async throws -> HostKey {
        let link = SSHLink(place: SSHPlace(host: host, port: port, user: "", socketPath: ""), credential: nil, memory: SSHMemory(store: nil))
        let limit = link.loop.scheduleTask(in: .milliseconds(Int64(seconds * 1000))) { link.end(URLError(.timedOut)) }
        defer { limit.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                    link.loop.execute {
                        link.whenOpen { c.resume(with: $0.map { _ in }) }
                        link.connect()
                    }
                }
            } onCancel: {
                link.close()
            }
        } catch SSHFailure.hostKeyUnknown(let key) {
            return key
        }
        // Not reached: with no pin, no key is ever accepted.
        link.close()
        throw SSHFailure.protocolBroken("no host key")
    }
}

/// Offers the credential, once.
private struct SSHSignIn: NIOSSHClientUserAuthenticationDelegate {
    let user: String
    let link: SSHLink

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise next: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        let credential = next.futureResult.eventLoop.makePromise(of: SSHCredential.self)
        next.completeWith(credential.futureResult.map { [user] in
            switch $0 {
            case .key(let k): .init(username: user, serviceName: "", offer: .privateKey(.init(privateKey: k.key)))
            case .password(let p): .init(username: user, serviceName: "", offer: .password(.init(password: p)))
            }
        })
        link.offer(credential)
    }
}

/// Lets the connection go on only with the trusted key. The library asks at the first key exchange
/// and at every later one, so the answer comes at once and never waits for a person.
private struct TrustedKeyOnly: NIOSSHClientServerAuthenticationDelegate {
    let place: SSHPlace
    let memory: SSHMemory
    let link: SSHLink

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise done: EventLoopPromise<Void>) {
        let shown = HostKey(hostKey)
        let failure: SSHFailure
        switch HostKeyCheck(shown: shown, pin: (try? memory.pin(host: place.host, port: place.port)) ?? .none) {
        case .trusted:
            return done.succeed(())
        case .firstUse:
            failure = .hostKeyUnknown(shown)
        case .changed:
            try? memory.keyChanged(host: place.host, port: place.port, to: shown)
            failure = .hostKeyChanged(shown)
        }
        link.end(failure)
        done.fail(failure)
    }
}

/// A number that many threads read and one adds to.
private final class Count: @unchecked Sendable {
    // `@unchecked`: `count` is read and written under `lock`.
    private let lock = NSLock()
    private var count: UInt64 = 0
    var value: UInt64 { lock.withLock { count } }
    func add() { lock.withLock { count &+= 1 } }
}

/// First in the connection's pipeline: counts what comes from the computer.
private final class Heard: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let count: Count
    init(count: Count) { self.count = count }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        count.add()
        context.fireChannelRead(data)
    }
}

/// Last in the connection's pipeline: tells the link what became of it.
private final class SSHLinkEvents: ChannelInboundHandler {
    typealias InboundIn = Any

    private let link: SSHLink
    init(link: SSHLink) { self.link = link }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { link.signedIn() }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) { link.end(error) }
}
