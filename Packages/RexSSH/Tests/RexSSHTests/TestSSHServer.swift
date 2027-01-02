import CryptoKit
import Foundation
import NIOCore
@testable import NIOSSH
import NIOPosix
@testable import RexSSH

/// An SSH server in this process, on 127.0.0.1: the library's own server side. A channel to a
/// socket path leads to a TCP port of this Mac, or to a script that answers with bytes of its own.
final class TestSSHServer: @unchecked Sendable {
    // `@unchecked`: every `var` is read and written under `lock`.

    enum Socket: Sendable {
        /// A server on 127.0.0.1, as Rex's socket would be.
        case port(Int)
        /// A server on a Unix socket of this Mac. `hidesOffer`: the request for the upgrade gets
        /// there without its offer to take compressed messages.
        case unix(String, hidesOffer: Bool = false)
        /// Called with everything received so far, until it returns something, which is sent.
        /// Then comes `then`.
        case script(@Sendable (Data) -> Data?, then: Then = .nothing)
    }

    enum Then: Sendable {
        case nothing
        /// Reads no more of the channel: its window fills.
        case readsNoMore
        /// Says that nothing more comes, and then nothing at all, not even that the channel is
        /// closed when the client closes it.
        case endsItsSide
        /// Called with everything that came after what it answered first, until it returns
        /// something. That is sent, and `cuts` closes the channel behind it.
        case hears(@Sendable (Data) -> (Data, cuts: Bool)?)
    }

    struct Offer: Equatable {
        var user: String
        /// The public key's line, or the password.
        var secret: String
    }

    static let user = "someone"
    static let path = "/run/rex.sock"

    private let lock = NSLock()
    private var listener: (any Channel)?
    private var connections: [any Channel] = []
    private var _accepted = 0
    private var _open = 0
    private var _offers: [Offer] = []
    private var _sockets: [String: Socket] = [:]
    private var _opened: [String] = []
    private let hostKey: NIOSSHPrivateKey
    private let secret: String
    /// Forces new keys each time this many bytes went to the client. 0: never.
    private let rekeyEvery: Int
    private var _rekeys = 0
    /// The connection ends at the first wrong credential, as with `MaxAuthTries 1`.
    private let cutsAtRefusal: Bool
    /// What the server does at every offer, instead of judging it.
    enum Mood { case judges, hangsUp, waits }
    private var _mood = Mood.judges
    private var _waiting: [@Sendable () -> Void] = []
    var mood: Mood { get { lock.withLock { _mood } } set { lock.withLock { _mood = newValue } } }
    /// The account's home folder. With one, commands run there, and the keys in its
    /// `authorized_keys` sign in.
    private var _home: URL?
    var home: URL? { get { lock.withLock { _home } } set { lock.withLock { _home = newValue } } }
    private var _commands = 0
    var commands: Int { lock.withLock { _commands } }
    /// Commands are taken and never run.
    private var _holdsCommands = false
    var holdsCommands: Bool { get { lock.withLock { _holdsCommands } } set { lock.withLock { _holdsCommands = newValue } } }
    /// Channels to a socket are asked for and get no answer, until this is false again.
    private var _holdsChannels = false
    private var _held: [EventLoopPromise<Void>] = []
    var holdsChannels: Bool {
        get { lock.withLock { _holdsChannels } }
        set {
            let held = lock.withLock {
                _holdsChannels = newValue
                defer { if !newValue { _held = [] } }
                return newValue ? [] : _held
            }
            for h in held { h.succeed(()) }
        }
    }
    private var _socketsClosed = 0
    /// Channels to a script that were open and are closed.
    var socketsClosed: Int { lock.withLock { _socketsClosed } }
    private var _takesPasswords = true
    var takesPasswords: Bool { get { lock.withLock { _takesPasswords } } set { lock.withLock { _takesPasswords = newValue } } }

    private func allows(_ secret: String) -> Bool {
        guard let home, let file = try? String(contentsOf: home.appending(path: ".ssh/authorized_keys"), encoding: .utf8) else { return false }
        return !secret.isEmpty && file.split(separator: "\n").contains { $0.hasPrefix(secret + " ") }
    }

    /// Judges what waits.
    func answerWaiting() {
        let all = lock.withLock {
            defer { _waiting = [] }
            return _waiting
        }
        for w in all { w() }
    }

    var accepted: Int { lock.withLock { _accepted } }
    /// The connections that are up now.
    var open: Int { lock.withLock { _open } }
    var offers: [Offer] { lock.withLock { _offers } }
    var opened: [String] { lock.withLock { _opened } }
    var rekeys: Int { lock.withLock { _rekeys } }
    var shownKey: HostKey { HostKey(hostKey.publicKey) }

    /// `secret`: the one public key line or password that signs in.
    init(secret: String, hostKey: P256.Signing.PrivateKey = .init(), rekeyEvery: Int = 0, cutsAtRefusal: Bool = false) {
        self.secret = secret
        self.hostKey = NIOSSHPrivateKey(p256Key: hostKey)
        self.rekeyEvery = rekeyEvery
        self.cutsAtRefusal = cutsAtRefusal
    }

    func answer(_ path: String = TestSSHServer.path, with socket: Socket?) { lock.withLock { _sockets[path] = socket } }

    func socket(at path: String = TestSSHServer.path) -> Socket? { lock.withLock { _sockets[path] } }

    /// Starts listening and returns the port.
    func start(port: Int = 0) async throws -> Int {
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    self.lock.withLock { self.connections.append(channel); self._accepted += 1; self._open += 1 }
                    channel.closeFuture.whenComplete { _ in self.lock.withLock { self._open -= 1 } }
                    let config = SSHServerConfiguration(hostKeys: [self.hostKey], userAuthDelegate: Judge(server: self, channel: channel))
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSHHandler(role: .server(config), allocator: channel.allocator) { child, type in
                            self.open(child, type)
                        },
                        CloseOnError(),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: port).get()
        lock.withLock { self.listener = listener }
        return listener.localAddress!.port!
    }

    /// Cuts every connection, with nothing said.
    func dropAll() {
        let all = lock.withLock {
            defer { connections = [] }
            return connections
        }
        for c in all { c.close(promise: nil) }
    }

    /// Nobody can connect any more once this returns.
    func stop() {
        try? lock.withLock { listener }?.close().wait()
        dropAll()
    }

    /// Opens a channel to the client on its newest connection. Nobody asked for it.
    func openChannelToClient() async throws {
        let connection = lock.withLock { connections.last! }
        try await connection.eventLoop.flatSubmit {
            let opened = connection.eventLoop.makePromise(of: (any Channel).self)
            do {
                try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                    .createChannel(opened, channelType: .directStreamLocal(socketPath: "/x")) { child, _ in child.eventLoop.makeSucceededVoidFuture() }
            } catch {
                opened.fail(error)
            }
            return opened.futureResult.map { _ in }
        }.get()
    }

    private struct NoSuchSocket: Error {}

    private func open(_ child: any Channel, _ type: SSHChannelType) -> EventLoopFuture<Void> {
        if case .session = type, let home {
            lock.withLock { _commands += 1 }
            return child.setOption(.allowRemoteHalfClosure, value: true).flatMapThrowing {
                if !self.holdsCommands { try child.pipeline.syncOperations.addHandler(Shell(home: home)) }
            }
        }
        guard case .directStreamLocal(let path) = type, let socket = lock.withLock({ _sockets[path] }) else {
            return child.eventLoop.makeFailedFuture(NoSuchSocket())
        }
        lock.withLock { _opened.append(path) }
        switch socket {
        case .script(let script, let then):
            child.closeFuture.whenComplete { _ in self.lock.withLock { self._socketsClosed += 1 } }
            let go = child.eventLoop.makePromise(of: Void.self)
            let held = lock.withLock {
                if _holdsChannels { _held.append(go) }
                return _holdsChannels
            }
            if !held { go.succeed(()) }
            return go.futureResult.flatMap { child.setOption(.autoRead, value: false) }.flatMapThrowing {
                let sender = Script(script, then: then) { n in self.lock.withLock { self._sentToClient += n } }
                try child.pipeline.syncOperations.addHandlers([SSHBytes(), sender])
            }
        case .port, .unix:
            let bootstrap = ClientBootstrap(group: child.eventLoop).channelOption(.autoRead, value: false)
            let connected: EventLoopFuture<any Channel>, hidesOffer: Bool
            switch socket {
            case .unix(let path, let hides): (connected, hidesOffer) = (bootstrap.connect(unixDomainSocketPath: path), hides)
            case .port(let port): (connected, hidesOffer) = (bootstrap.connect(host: "127.0.0.1", port: port), false)
            case .script: return child.eventLoop.makeFailedFuture(NoSuchSocket())
            }
            return connected
                .flatMap { target in
                    child.setOption(.autoRead, value: false).flatMapThrowing {
                        let (a, b) = Glue.pair()
                        if hidesOffer {
                            // A header nobody knows, in the first bytes and as long as it was.
                            a.changesFirst = { b in
                                ByteBuffer(string: String(buffer: b).replacingOccurrences(of: "Sec-WebSocket-Extensions:", with: "X-Hidden-From-The-Server:"))
                            }
                        }
                        b.passed = { n in self.passed(n, child.parent!) }
                        try child.pipeline.syncOperations.addHandlers([SSHBytes(), a])
                        try target.pipeline.syncOperations.addHandler(b)
                        target.read()
                    }
                }
        }
    }

    /// Bytes for the client went out on `connection`: new keys when it is time.
    private func passed(_ n: Int, _ connection: any Channel) {
        lock.withLock { _sentToClient += n }
        guard rekeyEvery > 0 else { return }
        let due = lock.withLock {
            sent += n
            return sent >= rekeyEvery
        }
        if due { renewKeys(connection) }
    }

    /// Asks for new keys on the newest connection, now.
    func rekey() {
        guard let connection = lock.withLock({ connections.last }) else { return }
        connection.eventLoop.execute { self.renewKeys(connection) }
    }

    private func renewKeys(_ connection: any Channel) {
        guard let ssh = try? connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self) else { return }
        // The library's test-only call stops the process in any state but this one.
        let state = Mirror(reflecting: ssh).children.first { $0.label == "stateMachine" }?.value as? SSHConnectionStateMachine
        guard state?.isActive == true, (try? ssh._rekey()) != nil else { return }
        lock.withLock { sent = 0; _rekeys += 1 }
    }
    private var sent = 0
    private var _sentToClient = 0
    /// The bytes that servers and scripts sent through the channels to the client. A script's count
    /// once the channel's window took them.
    var sentToClient: Int { lock.withLock { _sentToClient } }

    private struct Judge: NIOSSHServerUserAuthenticationDelegate {
        let server: TestSSHServer
        let channel: any Channel
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { server.takesPasswords ? [.publicKey, .password] : .publicKey }

        func requestReceived(request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
            let secret: String
            switch request.request {
            case .publicKey(let k): secret = String(openSSHPublicKey: k.publicKey)
            case .password(let p): secret = p.password
            default: secret = ""
            }
            server.lock.withLock { server._offers.append(Offer(user: request.username, secret: secret)) }
            let good = request.username == TestSSHServer.user && (secret == server.secret || server.allows(secret))
            switch server.mood {
            case .hangsUp: return channel.close(promise: nil)
            case .waits: return server.lock.withLock { server._waiting.append { responsePromise.succeed(good ? .success : .failure) } }
            case .judges: break
            }
            if !good, server.cutsAtRefusal { return channel.close(promise: nil) }
            responsePromise.succeed(good ? .success : .failure)
        }
    }
}

/// Runs one command as `sshd` does, by the login shell, with everything said to it as its input.
private final class Shell: ChannelInboundHandler, @unchecked Sendable {
    // `@unchecked`: used on the channel's loop only, but for the process, which is made in `run`.
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData
    private let home: URL
    private var command = ""
    private var input = Data()
    init(home: URL) { self.home = home }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .byteBuffer(let b) = unwrapInboundIn(data).data { input.append(contentsOf: b.readableBytesView) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let exec = event as? SSHChannelRequestEvent.ExecRequest {
            command = exec.command
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        } else if case .inputClosed = event as? ChannelEvent {
            let (channel, command, input, home) = (context.channel, command, input, home)
            DispatchQueue.global().async {
                let said = Self.run(command, input, home)
                channel.eventLoop.execute {
                    channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: said))), promise: nil)
                    channel.close(promise: nil)
                }
            }
        }
    }

    private static func run(_ command: String, _ input: Data, _ home: URL) -> Data {
        let p = Process(), out = Pipe(), feed = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", command]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        (p.standardOutput, p.standardInput, p.standardError) = (out, feed, FileHandle.nullDevice)
        guard (try? p.run()) != nil else { return Data() }
        try? feed.fileHandleForWriting.write(contentsOf: input)
        try? feed.fileHandleForWriting.close()
        let said = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        return said
    }
}

private final class CloseOnError: ChannelInboundHandler {
    typealias InboundIn = Any
    func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
}

/// SSH's data messages to plain bytes and back.
private final class SSHBytes: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .byteBuffer(let b) = unwrapInboundIn(data).data else { return }
        context.fireChannelRead(wrapInboundOut(b))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))), promise: promise)
    }
}

private final class Script: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let script: @Sendable (Data) -> Data?
    private let then: TestSSHServer.Then
    private let passed: @Sendable (Int) -> Void
    private var got = Data()
    private var answered = false
    private var heard = false
    init(_ script: @escaping @Sendable (Data) -> Data?, then: TestSSHServer.Then, passed: @escaping @Sendable (Int) -> Void) {
        self.script = script
        self.then = then
        self.passed = passed
    }

    func channelActive(context: ChannelHandlerContext) {
        context.fireChannelActive()
        context.read()
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        switch then {
        case .nothing, .hears: context.read()
        case .readsNoMore, .endsItsSide: if !answered { context.read() }
        }
    }

    /// In pieces, so that `passed` says how far the client let it come.
    private func send(_ out: Data, _ context: ChannelHandlerContext) {
        var left = ByteBuffer(bytes: out)
        while let piece = left.readSlice(length: min(left.readableBytes, 16_384)), piece.readableBytes > 0 {
            let (passed, n) = (passed, piece.readableBytes)
            context.write(wrapOutboundOut(piece)).whenSuccess { passed(n) }
        }
        context.flush()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        got.append(contentsOf: unwrapInboundIn(data).readableBytesView)
        if answered {
            guard !heard, case .hears(let hears) = then, let (out, cuts) = hears(got) else { return }
            heard = true
            send(out, context)
            if cuts { context.close(promise: nil) }
            return
        }
        guard let out = script(got) else { return }
        answered = true
        got = Data()
        send(out, context)
        guard case .endsItsSide = then else { return }
        context.close(mode: .output, promise: nil)
        context.channel.parent?.setOption(.autoRead, value: false).whenFailure { _ in }
    }
}

/// Copies between two channels of one loop, reading one only while the other takes more.
final class Glue: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var partner: Glue?
    private var context: ChannelHandlerContext?
    private var wantsRead = false
    var passed: ((Int) -> Void)?
    var changesFirst: ((ByteBuffer) -> ByteBuffer)?

    static func pair() -> (Glue, Glue) {
        let a = Glue(), b = Glue()
        a.partner = b
        b.partner = a
        return (a, b)
    }

    /// Connects `channel`, which reads nothing by itself, to a port on 127.0.0.1.
    static func join(_ channel: any Channel, toPort port: Int) -> EventLoopFuture<Void> {
        ClientBootstrap(group: channel.eventLoop)
            .channelOption(.autoRead, value: false)
            .connect(host: "127.0.0.1", port: port)
            .flatMapThrowing { target in
                let (a, b) = pair()
                try channel.pipeline.syncOperations.addHandler(a)
                try target.pipeline.syncOperations.addHandler(b)
                target.read()
            }
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil; partner = nil }
    func channelActive(context: ChannelHandlerContext) { context.read(); context.fireChannelActive() }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        if let change = changesFirst { (bytes, changesFirst) = (change(bytes), nil) }
        guard let other = partner?.context else { return }
        other.write(wrapOutboundOut(bytes), promise: nil)
        passed?(bytes.readableBytes)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.context?.flush()
        readOn()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable, let p = partner, p.wantsRead { p.readOn() }
        context.fireChannelWritabilityChanged()
    }

    private func readOn() {
        wantsRead = partner?.context?.channel.isWritable != true
        if !wantsRead { context?.read() }
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.context?.close(promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
}

/// A TCP relay on 127.0.0.1 that lets at most `rate` bytes a second through to the client, and
/// holds little itself: a slow link.
final class SlowLink: @unchecked Sendable {
    // `@unchecked`: `listener` is written once, before anything reads it; `isHeld` and `held` are
    // read and written under `lock`.
    private var listener: (any Channel)?
    private let lock = NSLock()
    private var isHeld = false
    private var held: [any Channel] = []

    /// From now on nothing gets through, either way, and nobody is told: the other end is gone.
    /// What a read that is under way still brings is dropped.
    func hold() { lock.withLock { isHeld = true } }
    private var isSilent: Bool { lock.withLock { isHeld } }

    private func readOn(_ channel: any Channel) {
        let goesOn = lock.withLock {
            if isHeld { held.append(channel) }
            return !isHeld
        }
        if goesOn { channel.read() }
    }

    func start(to port: Int, bytesPerSecond rate: Int) async throws -> Int {
        let l = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.autoRead, value: false)
            .childChannelOption(.socketOption(.so_sndbuf), value: 16_384)
            .childChannelInitializer { client in
                ClientBootstrap(group: client.eventLoop)
                    .channelOption(.autoRead, value: false)
                    .channelOption(.socketOption(.so_rcvbuf), value: 16_384)
                    .channelOption(.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: 4096))
                    .connect(host: "127.0.0.1", port: port)
                    .flatMapThrowing { server in
                        try client.pipeline.syncOperations.addHandler(Slow(self, to: server, rate: nil))
                        try server.pipeline.syncOperations.addHandler(Slow(self, to: client, rate: rate))
                        server.read()
                    }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        listener = l
        return l.localAddress!.port!
    }

    func stop() {
        listener?.close(promise: nil)
        let all = lock.withLock {
            defer { held = [] }
            return held
        }
        for c in all { c.close(promise: nil) }
    }

    private final class Slow: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        private let link: SlowLink
        private let to: any Channel
        private let rate: Int?
        private var got = 0
        init(_ link: SlowLink, to: any Channel, rate: Int?) { self.link = link; self.to = to; self.rate = rate }

        func channelActive(context: ChannelHandlerContext) { context.read() }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if link.isSilent { return }
            let b = unwrapInboundIn(data)
            got += b.readableBytes
            to.write(b, promise: nil)
        }

        func channelReadComplete(context: ChannelHandlerContext) {
            to.flush()
            let wait = rate.map { TimeAmount.microseconds(Int64(got) * 1_000_000 / Int64($0)) } ?? .zero
            got = 0
            let channel = context.channel, link = link
            context.eventLoop.scheduleTask(in: wait) { link.readOn(channel) }
        }

        func channelInactive(context: ChannelHandlerContext) { to.close(promise: nil) }
        func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
    }
}

/// Takes connections and never says a word, or only `greeting`.
final class Silent: @unchecked Sendable {
    // `@unchecked`: `count` is read and written under `lock`.
    private let lock = NSLock()
    private var count = 0
    private var listener: (any Channel)!
    var accepted: Int { lock.withLock { count } }
    var port: Int { listener.localAddress!.port! }

    init(greeting: Data? = nil) async throws {
        listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                self.lock.withLock { self.count += 1 }
                return channel.eventLoop.makeCompletedFuture {
                    if let greeting { try channel.pipeline.syncOperations.addHandler(Greeter(greeting)) }
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
    }

    private final class Greeter: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        private let greeting: Data
        init(_ g: Data) { greeting = g }
        func channelActive(context: ChannelHandlerContext) {
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: greeting)), promise: nil)
        }
    }

    func stop() { listener.close(promise: nil) }
}
