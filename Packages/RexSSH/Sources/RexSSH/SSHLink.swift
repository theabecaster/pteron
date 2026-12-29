import Foundation
import NIOCore
import NIOSSH
import Network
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
    private let credential: SSHCredential
    private let gate: SignInGate
    /// How long the computer may take to open a channel to a socket, or to say no, and to run one
    /// of the app's scripts.
    private let limit: HeardLimit.Time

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
    private var finding: EventLoopFuture<RexFinder>?
    /// After a refusal: whether the computer takes passwords at all.
    private(set) var takesPasswords = true
    private var parent: (any Channel)?
    private var waiting: [@Sendable (Result<any Channel, any Error>) -> Void] = []
    /// The library's question for a credential, while another link has the account's turn.
    private var asked: EventLoopPromise<NIOSSHUserAuthenticationOffer.Offer>?
    /// The computer's end of the connection was reached. Nothing can have been sent before that.
    private(set) var isConnected = false
    /// The phone doesn't let the app onto the local network: said once `permissionTime` has passed.
    private var isHeld = false
    /// When the credential went out.
    private var offered: NIODeadline?

    /// An offer the computer had this long to answer, when this side gave the attempt up, counts
    /// as one that was never answered. Sooner, the phone changed its mind.
    private static let answerTime = TimeAmount.seconds(5)

    init(place: SSHPlace, credential: SSHCredential, memory: SSHMemory, permit: Permit = Permit(),
         limit: HeardLimit.Time = .standard) {
        self.place = place
        self.credential = credential
        self.limit = limit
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

    /// Gives up an attempt that hasn't reached the computer, so that another can take its place. One
    /// that has goes on.
    func startOver() {
        loop.execute { if !self.isConnected { self.end(URLError(.cancelled)) } }
    }

    /// Opens a channel to Rex's socket, once the sign-in is done, and sets it up with `setUp`
    /// before anything arrives on it. `failed` is called when that doesn't come about.
    /// Called on `loop`.
    ///
    /// The socket is where it was the last time. When it isn't there, or was never looked for, the
    /// computer is asked for it, at most once per link.
    func channel(setUp: @escaping @Sendable (any Channel) throws -> Void,
                 failed: @escaping @Sendable (any Error) -> Void) {
        let failed: @Sendable (any Error) -> Void = { failed(self.failure ?? SSHFailure.from($0)) }
        whenOpen { [self] result in
            let parent: any Channel
            switch result {
            case .success(let c): parent = c
            case .failure(let e): return failed(e)
            }
            guard let known = gate.memory.socket(place) else { return search(parent, setUp, failed) }
            open(known, on: parent, setUp).whenFailure { [self] error in
                guard SSHFailure.from(error) as? SSHFailure == .socketRefused else { return failed(error) }
                search(parent, setUp, failed)
            }
        }
    }

    private func search(_ parent: any Channel, _ setUp: @escaping @Sendable (any Channel) throws -> Void,
                        _ failed: @escaping @Sendable (any Error) -> Void) {
        findRex(on: parent).whenComplete { [self] result in
            let found = (try? result.get()) ?? RexFinder([])
            guard let path = found.socket else { return failed(found.failure) }
            open(path, on: parent, setUp).whenComplete { [self] result in
                switch result {
                case .success: try? gate.memory.found(place, socket: path)
                case .failure(let e): failed(SSHFailure.from(e) as? SSHFailure == .socketRefused ? found.failure : e)
                }
            }
        }
    }

    private func open(_ path: String, on parent: any Channel,
                      _ setUp: @escaping @Sendable (any Channel) throws -> Void) -> EventLoopFuture<any Channel> {
        let made = loop.makePromise(of: (any Channel).self), answer = loop.makePromise(of: (any Channel).self)
        let door = NIOLoopBound(Door(setUp), eventLoop: loop)
        do {
            try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                .createChannel(made, channelType: .directStreamLocal(socketPath: path)) { child, _ in
                    child.eventLoop.makeCompletedFuture { try child.pipeline.syncOperations.addHandler(door.value) }
                }
        } catch {
            made.fail(error)
        }
        let limit = startLimit {
            door.value.isShut = true
            answer.fail(URLError(.timedOut))
        }
        made.futureResult.whenComplete {
            limit.cancel()
            answer.completeWith($0)
        }
        return answer.futureResult
    }

    private func findRex(on parent: any Channel) -> EventLoopFuture<RexFinder> {
        if let finding { return finding }
        let new = RexFinder.look().run(on: parent, limit: startLimit).map(RexFinder.init)
        finding = new
        return new
    }

    /// Starts the wait for one answer. Called on `loop`.
    private func startLimit(_ passed: @escaping @Sendable () -> Void) -> HeardLimit {
        HeardLimit(limit, on: loop, heard: { [heardCount] in heardCount.value }, passed: passed)
    }

    /// Runs one of the app's scripts, once the sign-in is done.
    func run(_ command: SSHCommand) -> EventLoopFuture<[String]> {
        let answer = loop.makePromise(of: [String].self)
        loop.execute { [self] in
            whenOpen { result in
                switch result {
                case .success(let parent): answer.completeWith(command.run(on: parent, limit: self.startLimit))
                case .failure(let e): answer.fail(e)
                }
            }
        }
        return answer.futureResult
    }

    /// Connects and signs in, or says why not.
    func signIn(within time: TimeAmount) -> EventLoopFuture<Void> {
        let done = loop.makePromise(of: Void.self)
        loop.execute { [self] in
            let limit = loop.scheduleTask(in: time) { self.end(URLError(.timedOut)) }
            whenOpen {
                limit.cancel()
                done.completeWith($0.map { _ in })
            }
            connect()
        }
        return done.futureResult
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
            // A refused port or no route is an answer now and not a reason to wait for a better one
            // (`waits`). Only a missing permission is waited for.
            .channelOption(NIOTSChannelOptions.waitForActivity, value: true)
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

    /// How long an attempt waits for the permission: iOS may refuse the connection before the person
    /// has answered its question, and goes on with it by itself once they allow it (TN3179).
    private static let permissionTime = TimeAmount.seconds(2)

    /// The connection can't be made for now, says the system.
    fileprivate func waits(_ error: NWError) {
        guard case .opening = phase, !isConnected, let parent else { return }
        parent.getOption(NIOTSChannelOptions.currentPath).map(\.unsatisfiedReason).whenComplete { [self] reason in
            guard SSHFailure.isLocalNetworkOff(error, path: try? reason.get()) else { return end(error) }
            guard !isHeld else { return }
            isHeld = true
            loop.scheduleTask(in: Self.permissionTime) { if !self.isConnected { self.end(SSHFailure.localNetworkOff) } }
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
    fileprivate func offer(_ next: EventLoopPromise<NIOSSHUserAuthenticationOffer.Offer>, _ methods: NIOSSHAvailableUserAuthenticationMethods) {
        // The library asks again when the computer refused the credential, or wants more than
        // that: either way the sign-in is over. Another try could lock the person out.
        guard offered == nil else {
            takesPasswords = methods.contains(.password)
            end(SSHFailure.signInRefused)
            return next.fail(SSHFailure.signInRefused)
        }
        asked = next
        gate.memory.wait(place, turn: self) { [self] in
            loop.execute { [self] in
                guard case .opening = phase else { return }
                // Asked again: what another link learnt meanwhile holds for this one.
                if let why = gate.standstill(offersKey: offersKey) { return end(why) }
                let offer: NIOSSHUserAuthenticationOffer.Offer
                switch credential {
                case .key(let read):
                    do { offer = .privateKey(.init(privateKey: try read().key)) } catch { return end(error as? SSHFailure ?? .protocolBroken("key")) }
                    gate.permit.use()
                case .password(let p):
                    guard let password = p.take() else { return end(URLError(.cancelled)) }
                    offer = .password(.init(password: password))
                }
                offered = .now()
                asked = nil
                next.succeed(offer)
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
        isConnected = true
        guard let ip = address?.ipAddress, TailnetRange.isReached(at: ip) else { return }
        lock.withLock { onTailnet = true }
    }

    /// The connection is down, and nothing said why.
    private func closed() {
        end(SSHFailure.lost)
    }
}

/// Alone on a new channel until the computer has opened it, and sets it up then. So one that the
/// computer refuses says nothing to whom it was for, and another can take its place. One that opens
/// after its time was up is closed.
private final class Door: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = Any
    private let setUp: @Sendable (any Channel) throws -> Void
    var isShut = false
    init(_ setUp: @escaping @Sendable (any Channel) throws -> Void) { self.setUp = setUp }

    func channelActive(context: ChannelHandlerContext) {
        guard !isShut else { return context.close(promise: nil) }
        do { try setUp(context.channel) } catch { return context.close(promise: nil) }
        context.fireChannelActive()
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
    }

    /// The channel's promise says it.
    func errorCaught(context: ChannelHandlerContext, error: any Error) {}
}

/// Offers the credential, once.
private struct SSHSignIn: NIOSSHClientUserAuthenticationDelegate {
    let user: String
    let link: SSHLink

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise next: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        let offer = next.futureResult.eventLoop.makePromise(of: NIOSSHUserAuthenticationOffer.Offer.self)
        next.completeWith(offer.futureResult.map { [user] in .init(username: user, serviceName: "", offer: $0) })
        link.offer(offer, availableMethods)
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
        if let e = event as? NIOTSNetworkEvents.WaitingForConnectivity { link.waits(e.transientError) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) { link.end(error) }
}
