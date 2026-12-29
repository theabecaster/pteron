import Foundation
import NIOCore
import NIOSSH

/// A script of the app's own that runs once on the computer, over a channel of a link.
///
/// The account's login shell gets the command line, and that may be sh, bash, zsh or fish. So the
/// script is one word in single quotes for `/bin/sh`, in which nothing means anything to any of
/// them: a script has no single quote, no backslash, no `!` and no line break. What the phone has
/// to say besides goes to the script's input. Shells also print things of their own at the start,
/// so what the script says is only what comes between two lines nobody can guess.
struct SSHCommand: Sendable {
    let line: String
    let input: String
    private let marker: String
    /// Bytes the computer may say in all.
    private static let limit = 256 * 1024

    /// `steps` are joined into one line, so each ends as a line of sh would before the next.
    /// In the script `say` prints one of its answers and `end` stops it.
    init(_ steps: [String], input: (_ marker: String) -> String = { _ in "" }) {
        let marker = (0..<4).map { _ in String(UInt32.random(in: .min ... .max), radix: 16) }.joined(separator: "x")
        let script = (["m=$1", #"end() { echo; echo "$m end"; exit 0; }"#, #"echo; echo "$m""#] + steps + ["end"])
            .joined(separator: "; ")
        precondition(script.allSatisfy { !"'\\!\n\r".contains($0) }, "a script that a shell could read in another way")
        self.marker = marker
        line = "/bin/sh -c '\(script)' pteron \(marker)"
        self.input = input(marker)
    }

    /// The lines the script printed, or nil while it hasn't ended.
    func answer(in output: String) -> [String]? {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(of: marker),
              let end = lines[start...].firstIndex(of: marker + " end") else { return nil }
        return Array(lines[(start + 1)..<end]).filter { !$0.isEmpty }
    }

    /// Runs it on a new channel of `parent`, on its loop. Fails when the computer runs no commands,
    /// says something else, or takes too long: `limit` starts that wait and calls back at its end.
    func run(on parent: any Channel, limit: (@escaping @Sendable () -> Void) -> HeardLimit) -> EventLoopFuture<[String]> {
        let answer = parent.eventLoop.makePromise(of: [String].self)
        let opened = parent.eventLoop.makePromise(of: (any Channel).self)
        opened.futureResult.whenFailure { answer.fail(SSHFailure.from($0)) }
        do {
            try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                .createChannel(opened, channelType: .session) { child, _ in
                    child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(Conversation(self, answer))
                    }
                }
        } catch {
            opened.fail(error)
        }
        let limit = limit { answer.fail(URLError(.timedOut)) }
        answer.futureResult.whenComplete { _ in
            limit.cancel()
            // The channel ends with the answer: a program the script started may keep it open.
            opened.futureResult.whenSuccess { $0.close(promise: nil) }
        }
        return answer.futureResult
    }

    private final class Conversation: ChannelInboundHandler {
        typealias InboundIn = SSHChannelData
        typealias OutboundOut = SSHChannelData

        private let command: SSHCommand
        private let answer: EventLoopPromise<[String]>
        private var output = ByteBuffer()

        init(_ command: SSHCommand, _ answer: EventLoopPromise<[String]>) {
            self.command = command
            self.answer = answer
        }

        func channelActive(context: ChannelHandlerContext) {
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command.line, wantReply: true), promise: nil)
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            switch event {
            case is ChannelSuccessEvent:
                if !command.input.isEmpty {
                    context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: command.input)))), promise: nil)
                }
                context.close(mode: .output, promise: nil)
            case is ChannelFailureEvent:
                answer.fail(SSHFailure.protocolBroken("command"))
            default:
                context.fireUserInboundEventTriggered(event)
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let data = unwrapInboundIn(data)
            guard data.type == .channel, case .byteBuffer(var bytes) = data.data else { return }
            guard output.readableBytes + bytes.readableBytes <= SSHCommand.limit else {
                return answer.fail(SSHFailure.protocolBroken("answer"))
            }
            output.writeBuffer(&bytes)
        }

        func channelReadComplete(context: ChannelHandlerContext) {
            if let lines = command.answer(in: String(buffer: output)) { answer.succeed(lines) }
        }

        func channelInactive(context: ChannelHandlerContext) { answer.fail(SSHFailure.protocolBroken("command")) }
        func errorCaught(context: ChannelHandlerContext, error: any Error) { answer.fail(SSHFailure.from(error)) }
    }
}
