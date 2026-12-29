import Foundation
import NIOCore
import NIOHTTP1
import NIOSSH
import NIOWebSocket
import RexKit

/// A WebSocket to Rex over one channel of an SSH link: `ws://localhost/<path>` on Rex's Unix
/// socket, which is how a program on the computer itself reaches Rex. It behaves to its user as a
/// `URLSessionWebSocketTask` does, which is what `ControlSocket` asks for: nothing before
/// `resume()`, messages sent before it is open wait for that, one `receive` gets one message, and
/// `cancel` ends the wait of everything that waits. No compression: none is offered.
final class SSHWebSocket: ControlSocket, @unchecked Sendable {
    // `@unchecked`: what other threads read is in `shared`, under `lock`. Every other `var` is
    // read and written on `loop` only. Handlers are called on `loop`.

    typealias Message = URLSessionWebSocketTask.Message
    typealias CloseCode = URLSessionWebSocketTask.CloseCode

    /// Messages that wait for a `receive`, in bytes: with this much the socket reads no more, the
    /// channel's window fills, and the computer waits.
    static let readAhead = 256 * 1024
    /// How long a close waits for the other side's before the channel is dropped.
    private static let closeLimit = TimeAmount.milliseconds(1500)

    private typealias SendDone = @Sendable ((any Error)?) -> Void

    private struct Shared {
        var state = URLSessionTask.State.suspended
        var response: HTTPURLResponse?
        var closeCode = CloseCode.invalid
        var closeReason: Data?
        var maximumMessageSize = 1 << 20
    }

    private let lock = NSLock()
    private var shared = Shared()
    private func read<T>(_ key: KeyPath<Shared, T>) -> T { lock.withLock { shared[keyPath: key] } }
    private func set<T>(_ key: WritableKeyPath<Shared, T>, _ value: T) { lock.withLock { shared[keyPath: key] = value } }

    private enum Phase {
        case idle, opening
        case open(any Channel)
        /// Our close frame is out.
        case closing(any Channel)
        case ended(any Error)
    }

    private let link: SSHLink
    private let path: String
    private let subprotocol: String
    /// Whether the link ends with this socket: the control socket's does.
    private let ownsLink: Bool
    private var loop: any EventLoop { link.loop }

    private var phase = Phase.idle
    /// The channel, from the moment it is made, before the upgrade.
    private var channel: (any Channel)?
    /// How much more the answer to the upgrade may have, in bytes. Nil once it is there.
    private var answerLeft: Int? = 64 * 1024
    private var unsent: [(WebSocketOpcode, ByteBuffer, SendDone?)] = []
    /// Messages the channel has. It may keep one for as long as the computer reads nothing, even
    /// after a close, so the socket's end tells their senders and doesn't wait for the channel.
    private var onTheirWay: [UInt64: SendDone] = [:]
    private var lastSend: UInt64 = 0
    private var inbox = CircularBuffer<Message>()
    private var inboxBytes = 0
    private var receivers = CircularBuffer<@Sendable (Result<Message, any Error>) -> Void>()
    private var pings = CircularBuffer<(number: UInt64, behindMessages: Bool, done: @Sendable ((any Error)?) -> Void)>()
    /// Pongs that are here before their turn: each waits until `unread` messages were taken and
    /// another one was asked for.
    private(set) var heldPongs: [(unread: Int, done: @Sendable ((any Error)?) -> Void)] = []
    private var lastPing: UInt64 = 0
    /// A ping of the server's whose pong waits for room on the channel. The newest one only: its
    /// pong answers those before it.
    private var pongDue: ByteBuffer?
    /// Reading stopped at `readAhead`.
    private var holdsReads = false

    init(link: SSHLink, path: String, subprotocol: String, ownsLink: Bool) {
        self.link = link
        self.path = path
        self.subprotocol = subprotocol
        self.ownsLink = ownsLink
    }

    // MARK: ControlSocket

    var state: URLSessionTask.State { read(\.state) }
    var response: URLResponse? { read(\.response) }
    /// The server's close code. `.invalid` until it closed the socket.
    var closeCode: CloseCode { read(\.closeCode) }
    var closeReason: Data? { read(\.closeReason) }
    var maximumMessageSize: Int {
        get { read(\.maximumMessageSize) }
        set { set(\.maximumMessageSize, newValue) }
    }

    func resume() {
        lock.withLock { if shared.state == .suspended { shared.state = .running } }
        loop.execute {
            guard case .idle = self.phase else { return }
            self.phase = .opening
            self.link.channel { channel in
                try self.setUp(channel)
            } failed: { error in
                self.end(error)
            }
            self.link.open()
        }
    }

    func send(_ message: Message, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        let opcode: WebSocketOpcode, bytes: ByteBuffer
        switch message {
        case .string(let s): (opcode, bytes) = (.text, ByteBuffer(string: s))
        case .data(let d): (opcode, bytes) = (.binary, ByteBuffer(bytes: d))
        @unknown default: return completionHandler(SSHFailure.protocolBroken("message kind"))
        }
        loop.execute {
            switch self.phase {
            case .idle, .opening: self.unsent.append((opcode, bytes, completionHandler))
            case .open(let c): self.write(opcode, bytes, on: c, completionHandler)
            case .closing: completionHandler(SSHFailure.closed)
            case .ended(let e): completionHandler(e)
            }
        }
    }

    func receive(completionHandler: @escaping @Sendable (Result<Message, any Error>) -> Void) {
        loop.execute {
            self.passHeldPongs()
            // What arrived before the end is still read, as from URLSession.
            if let message = self.inbox.popFirst() {
                for i in self.heldPongs.indices { self.heldPongs[i].unread -= 1 }
                self.inboxBytes -= Self.size(message)
                completionHandler(.success(message))
                if self.holdsReads, self.inboxBytes < Self.readAhead {
                    self.holdsReads = false
                    self.channel?.read()
                }
                return
            }
            switch self.phase {
            case .idle, .opening, .open: self.receivers.append(completionHandler)
            case .closing: completionHandler(.failure(SSHFailure.closed))
            case .ended(let e): completionHandler(.failure(e))
            }
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable ((any Error)?) -> Void) {
        sendPing(behindMessages: false, pongReceiveHandler: pongReceiveHandler)
    }

    /// `behindMessages`: the pong is told only when every message that came before it was taken
    /// and the next one was asked for, so whoever reads has used them. Otherwise at once, past
    /// what waits in the inbox.
    func sendPing(behindMessages: Bool, pongReceiveHandler: @escaping @Sendable ((any Error)?) -> Void) {
        loop.execute {
            switch self.phase {
            case .closing: return pongReceiveHandler(SSHFailure.closed)
            case .ended(let e): return pongReceiveHandler(e)
            case .idle, .opening, .open: break
            }
            self.lastPing += 1
            self.pings.append((self.lastPing, behindMessages, pongReceiveHandler))
            let bytes = ByteBuffer(integer: self.lastPing)
            if case .open(let c) = self.phase { self.write(.ping, bytes, on: c, nil) } else { self.unsent.append((.ping, bytes, nil)) }
        }
    }

    func cancel() {
        stopping()
        loop.execute { self.end(URLError(.cancelled)) }
    }

    func cancel(with closeCode: CloseCode, reason: Data?) {
        stopping()
        loop.execute {
            // Nothing is open yet, so there is nothing to close: the same as `cancel()`.
            guard case .open(let c) = self.phase else {
                if case .closing = self.phase { return }
                return self.end(URLError(.cancelled))
            }
            self.phase = .closing(c)
            self.inbox.removeAll()
            self.inboxBytes = 0
            self.failWaiting(URLError(.cancelled))
            var frame = ByteBuffer(integer: UInt16(clamping: closeCode.rawValue))
            // A control frame carries at most 125 bytes.
            frame.writeBytes(reason?.prefix(123) ?? Data())
            self.write(.connectionClose, frame, on: c, nil)
            // The answer to it is still to be read.
            if self.holdsReads {
                self.holdsReads = false
                c.read()
            }
            self.loop.scheduleTask(in: Self.closeLimit) { self.end(URLError(.cancelled)) }
        }
    }

    private func stopping() {
        lock.withLock { if shared.state != .completed { shared.state = .canceling } }
    }

    // MARK: On the loop

    /// Sets a new channel up: the upgrade first, then this socket's messages.
    private func setUp(_ channel: any Channel) throws {
        if case .ended(let e) = phase { throw e }
        self.channel = channel
        let limit = maximumMessageSize
        // Read when there is room for it (`ChannelBytes`), so the channel's window does its work.
        try channel.syncOptions?.setOption(.autoRead, value: false)
        // The computer's "nothing more comes" is told after what came before it (`ChannelBytes`).
        // The library's own answer to it, a close, would wait for the computer to confirm that.
        try channel.syncOptions?.setOption(.allowRemoteHalfClosure, value: true)
        try channel.pipeline.syncOperations.addHandler(ChannelBytes(socket: self))

        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "localhost")
        headers.add(name: "Sec-WebSocket-Protocol", value: subprotocol)
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/" + path, headers: headers)
        let upgrader = NIOTypedWebSocketClientUpgrader<Void>(maxFrameSize: limit, enableAutomaticErrorHandling: false) { channel, head in
            channel.eventLoop.makeCompletedFuture {
                guard self.answered(head) else { throw URLError(.badServerResponse) }
                self.answerLeft = nil
                try channel.pipeline.syncOperations.addHandlers([
                    FrameRules(socket: self),
                    NIOWebSocketFrameAggregator(minNonFinalFragmentSize: 1, maxAccumulatedFrameCount: 65_536, maxAccumulatedFrameSize: limit),
                    Frames(socket: self),
                ])
            }
        }
        var configuration = NIOUpgradableHTTPClientPipelineConfiguration(upgradeConfiguration: .init(
            upgradeRequestHead: head, upgraders: [upgrader]
        ) { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(Refusal(socket: self))
            }
        })
        // The server's first message may come in one piece with its answer.
        configuration.leftOverBytesStrategy = .forwardBytes
        try channel.pipeline.syncOperations.configureUpgradableHTTPClientPipeline(configuration: configuration)
            // Only now: the upgrade takes no writes before it is over. What came behind the answer
            // is delivered after this.
            .whenComplete { result in
                switch result {
                case .success: self.opened(channel)
                case .failure(let e): self.end(e)
                }
            }
    }

    /// Keeps the answer for `response`. False when it is no answer to what was asked.
    private func answered(_ head: HTTPResponseHead) -> Bool {
        let fields = Dictionary(head.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { "\($0), \($1)" })
        set(\.response, HTTPURLResponse(url: URL(string: "ws://localhost/")!, statusCode: Int(head.status.code),
                                        httpVersion: "HTTP/1.1", headerFields: fields))
        guard head.status == .switchingProtocols else { return false }
        let chosen = head.headers["Sec-WebSocket-Protocol"]
        // Nothing but the subprotocol may be chosen for us, and no extension: none was offered.
        return chosen.allSatisfy { $0 == subprotocol } && head.headers["Sec-WebSocket-Extensions"].isEmpty
    }

    private func opened(_ channel: any Channel) {
        // Not after `end`; and the refusal's handler ends it itself.
        guard case .opening = phase, response.map({ ($0 as? HTTPURLResponse)?.statusCode == 101 }) == true else { return }
        phase = .open(channel)
        let waiting = unsent
        unsent = []
        for (opcode, bytes, done) in waiting { write(opcode, bytes, on: channel, done) }
    }

    private func write(_ opcode: WebSocketOpcode, _ bytes: ByteBuffer, on channel: any Channel, _ done: SendDone?) {
        var sent: EventLoopPromise<Void>?
        if let done {
            sent = loop.makePromise(of: Void.self)
            lastSend += 1
            let number = lastSend
            onTheirWay[number] = done
            sent?.futureResult.whenComplete { result in
                // Nothing here once the socket's end has told it.
                guard let done = self.onTheirWay.removeValue(forKey: number) else { return }
                if case .failure(let e) = result { done(SendFateUnknown(SSHFailure.from(e))) } else { done(nil) }
            }
        }
        // A client masks every frame (RFC 6455 §5.3).
        channel.writeAndFlush(WebSocketFrame(fin: true, opcode: opcode, maskKey: .random(), data: bytes), promise: sent)
    }

    fileprivate func arrived(_ frame: WebSocketFrame) {
        let closing: Bool
        switch phase {
        case .open: closing = false
        case .closing: closing = true
        case .idle, .opening, .ended: return
        }
        switch frame.opcode {
        case .text where !closing:
            guard let text = String(bytes: frame.data.readableBytesView, encoding: .utf8) else {
                return end(SSHFailure.protocolBroken("text"))
            }
            deliver(.string(text))
        case .binary where !closing:
            deliver(.data(Data(frame.data.readableBytesView)))
        case .ping where !closing:
            pongDue = frame.data
            answerPing()
        case .pong where !closing:
            var data = frame.data
            // Only the answer to one of ours counts. It answers the ones before it too.
            guard data.readableBytes == 8, let number = data.readInteger(as: UInt64.self),
                  pings.contains(where: { $0.number == number }) else { return }
            while let ping = pings.first, ping.number <= number {
                pings.removeFirst()
                // With a `receive` waiting, all messages were taken.
                if ping.behindMessages, receivers.isEmpty { heldPongs.append((inbox.count, ping.done)) } else { ping.done(nil) }
            }
        case .connectionClose:
            closedByServer(frame.data, answering: !closing)
        case .text, .binary, .ping, .pong:
            break
        default:
            end(SSHFailure.protocolBroken("opcode"))
        }
    }

    /// A message is asked for: the pongs with no message before them any more are told.
    private func passHeldPongs() {
        while let pong = heldPongs.first, pong.unread == 0 { heldPongs.removeFirst().done(nil) }
    }

    private func deliver(_ message: Message) {
        if let receiver = receivers.popFirst() { return receiver(.success(message)) }
        inbox.append(message)
        inboxBytes += Self.size(message)
    }

    private static func size(_ message: Message) -> Int {
        // An empty message counts too, or a flood of them would never fill the inbox.
        switch message {
        case .string(let s): s.utf8.count + 64
        case .data(let d): d.count + 64
        @unknown default: 64
        }
    }

    fileprivate var isOver: Bool { if case .ended = phase { true } else { false } }

    /// Whether to read on after what was just read.
    fileprivate func wantsMore() -> Bool {
        // What still comes is dropped. The window isn't opened again, so it is soon over.
        if isOver { return true }
        holdsReads = inboxBytes >= Self.readAhead
        return !holdsReads
    }

    fileprivate func answerPing() {
        guard case .open(let c) = phase, c.isWritable, let data = pongDue else { return }
        pongDue = nil
        write(.pong, data, on: c, nil)
    }

    private func closedByServer(_ data: ByteBuffer, answering: Bool) {
        var data = data
        // 1005: a close frame with no code (RFC 6455 §7.1.5).
        let code = data.readInteger(as: UInt16.self) ?? 1005
        let reason = Data(data.readableBytesView)
        lock.withLock {
            shared.closeCode = CloseCode(rawValue: Int(code)) ?? .invalid
            shared.closeReason = reason
        }
        if answering, let channel { write(.connectionClose, code == 1005 ? ByteBuffer() : ByteBuffer(integer: code), on: channel, nil) }
        end(SSHFailure.closed)
    }

    /// The channel failed or is gone: by itself, or because the link is.
    fileprivate func channelEnded(_ error: any Error) { end(link.failure ?? error) }

    /// The socket is over. The first reason counts. Everything that waits is told.
    fileprivate func end(_ error: any Error) {
        loop.assertInEventLoop()
        if case .ended = phase { return }
        let why = SSHFailure.from(error)
        phase = .ended(why)
        set(\.state, .completed)
        pongDue = nil
        // The channel's own close follows what was written on it, and the link's follows that.
        channel?.close(promise: nil)
        if holdsReads { channel?.read() }
        channel = nil
        if ownsLink { link.close() }
        failWaiting(why)
        let sends = onTheirWay
        onTheirWay = [:]
        // How much of them the computer got, no error says.
        for (_, done) in sends.sorted(by: { $0.key < $1.key }) { done(SendFateUnknown(why)) }
    }

    private func failWaiting(_ why: any Error) {
        let (sends, reads, pongs) = (unsent, receivers, heldPongs.map(\.done) + pings.map(\.done))
        unsent = []
        receivers.removeAll()
        pings.removeAll()
        heldPongs.removeAll()
        for (_, _, done) in sends { done?(why) }
        for r in reads { r(.failure(why)) }
        for p in pongs { p(why) }
    }

    // MARK: Handlers

    /// First on the channel: SSH's data messages to plain bytes and back, the reads, and the
    /// channel's end.
    private final class ChannelBytes: ChannelDuplexHandler {
        typealias InboundIn = SSHChannelData
        typealias InboundOut = ByteBuffer
        typealias OutboundIn = ByteBuffer
        typealias OutboundOut = SSHChannelData

        private let socket: SSHWebSocket
        init(socket: SSHWebSocket) { self.socket = socket }

        func channelActive(context: ChannelHandlerContext) {
            context.fireChannelActive()
            context.read()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if socket.isOver { return }
            let data = unwrapInboundIn(data)
            // `.stdErr` is nothing a socket's channel has.
            guard data.type == .channel, case .byteBuffer(let bytes) = data.data else { return }
            if let left = socket.answerLeft {
                guard bytes.readableBytes <= left else { return socket.end(SSHFailure.protocolBroken("answer")) }
                socket.answerLeft = left - bytes.readableBytes
            }
            context.fireChannelRead(wrapInboundOut(bytes))
        }

        func channelReadComplete(context: ChannelHandlerContext) {
            context.fireChannelReadComplete()
            if socket.wantsMore() { context.read() }
        }

        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
            context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))), promise: promise)
        }

        func channelWritabilityChanged(context: ChannelHandlerContext) {
            socket.answerPing()
            context.fireChannelWritabilityChanged()
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            // Nothing more comes, which ends a socket whatever becomes of the channel.
            if case .inputClosed = event as? ChannelEvent { noMoreComes() } else { context.fireUserInboundEventTriggered(event) }
        }

        func channelInactive(context: ChannelHandlerContext) { noMoreComes() }

        /// In the loop's next turn: only there does the upgrade hand on what came in one piece
        /// with its answer. The handlers after this one aren't told, for the HTTP decoder would
        /// then take those bytes for HTTP and drop them.
        private func noMoreComes() {
            let socket = socket
            socket.loop.execute { socket.channelEnded(SSHFailure.lost) }
        }
    }

    /// The upgrade was answered with something else than an upgrade.
    private final class Refusal: ChannelInboundHandler {
        typealias InboundIn = HTTPClientResponsePart
        private let socket: SSHWebSocket
        init(socket: SSHWebSocket) { self.socket = socket }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard case .head(let head) = unwrapInboundIn(data) else { return }
            _ = socket.answered(head)
            // As URLSession: the status is in `response`.
            socket.end(URLError(.badServerResponse))
        }
    }

    /// What every frame of the server's must be: not masked, and with no bit of an extension
    /// (RFC 6455 §5.1, §5.2). Before the aggregator, which makes one frame of a message's
    /// fragments and keeps neither.
    private final class FrameRules: ChannelInboundHandler {
        typealias InboundIn = WebSocketFrame
        typealias InboundOut = WebSocketFrame
        private let socket: SSHWebSocket
        init(socket: SSHWebSocket) { self.socket = socket }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            guard frame.maskKey == nil, !frame.rsv1, !frame.rsv2, !frame.rsv3 else {
                return socket.end(SSHFailure.protocolBroken("frame"))
            }
            context.fireChannelRead(data)
        }
    }

    /// Last on the channel, once it is a WebSocket.
    private final class Frames: ChannelInboundHandler {
        typealias InboundIn = WebSocketFrame
        private let socket: SSHWebSocket
        init(socket: SSHWebSocket) { self.socket = socket }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) { socket.arrived(unwrapInboundIn(data)) }
        func errorCaught(context: ChannelHandlerContext, error: any Error) { socket.channelEnded(error) }
    }
}
