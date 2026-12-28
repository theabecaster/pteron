import dnssd
import Foundation
import NIOCore
import NIOHTTP1
import NIOSSH
import NIOWebSocket
import Network
import RexKit

/// Why SSH, and not the network, ended a connection. The network's failures are the `URLError`s
/// URLSession reports for the same thing, with the POSIX code beneath, so the reconnect rules, the
/// connection log and the problem texts sort them as they always did (`ConnectionFailure`).
public enum SSHFailure: Error, Equatable, Sendable {
    /// Nobody trusted this computer's key yet. Nothing was sent to it.
    case hostKeyUnknown(HostKey)
    /// The computer showed another key than the trusted one. Nothing was sent to it.
    case hostKeyChanged(HostKey)
    /// The computer said no to the one credential it was offered.
    case signInRefused
    /// The computer ended the connection after it was offered the password, or the phone's key
    /// several times in a row, with no answer. An `sshd` that allows a single try says no this way.
    case signInCut
    /// The two sides share no key exchange, cipher or host key type.
    case noCommonAlgorithm
    /// No way to Rex, and nothing says why: SSH says the same whether the socket is not there or
    /// `sshd` doesn't allow forwarding to it, and the computer couldn't be asked (`RexFinder`).
    case socketRefused
    /// Rex isn't open on this Mac.
    case rexClosed
    /// Rex's server isn't running on this computer with Linux.
    case rexStopped
    /// Rex runs there, but `sshd` doesn't lead to its socket.
    case forwardingRefused
    /// The other side broke SSH's or WebSocket's rules, or is no SSH server.
    case protocolBroken(String)
}

extension SSHFailure: CustomNSError, LocalizedError {
    public static let errorDomain = ConnectionFailure.sshDomain
    public var errorCode: Int { reason.rawValue }

    /// What the reconnect rules, the log and the app's words go by.
    var reason: ConnectionFailure.SSHReason {
        switch self {
        case .hostKeyUnknown: .hostKeyUnknown
        case .hostKeyChanged: .hostKeyChanged
        case .signInRefused: .signInRefused
        case .signInCut: .signInCut
        case .noCommonAlgorithm: .noCommonAlgorithm
        case .socketRefused: .socketRefused
        case .rexClosed: .rexClosed
        case .rexStopped: .rexStopped
        case .forwardingRefused: .forwardingRefused
        case .protocolBroken: .protocolBroken
        }
    }

    /// A technical line, as `ConnectionFailure.message`. It names no computer, user or key.
    public var errorDescription: String? {
        switch self {
        case .hostKeyUnknown: "The host key isn't trusted yet."
        case .hostKeyChanged: "The host key isn't the trusted one."
        case .signInRefused: "The sign-in was refused."
        case .signInCut: "The connection ended during the sign-in."
        case .noCommonAlgorithm: "No common algorithm."
        case .socketRefused: "No channel to the socket."
        case .rexClosed, .rexStopped: "Rex isn't running."
        case .forwardingRefused: "Forwarding refused: AllowTcpForwarding, AllowStreamLocalForwarding or PermitOpen."
        case .protocolBroken(let what): "Protocol error: \(what)"
        }
    }
}

extension SSHFailure {
    /// What the connection's owner is told for an error of the libraries underneath.
    static func from(_ error: any Error) -> any Error {
        switch error {
        case is SSHFailure, is URLError:
            return error
        case let e as NWError:
            return network(e)
        case let e as NIOSSHError:
            switch e.type {
            case .keyExchangeNegotiationFailure, .invalidHostKeyForKeyExchange: return noCommonAlgorithm
            case .channelSetupRejected: return socketRefused
            case .tcpShutdown, .creatingChannelAfterClosure: return lost
            default: return protocolBroken("\(e.type)")
            }
        case NIOWebSocketError.invalidFrameLength, NIOWebSocketFrameAggregator.Error.accumulatedFrameSizeIsTooLarge:
            return messageTooLong
        case is NIOWebSocketError, is NIOWebSocketFrameAggregator.Error:
            return protocolBroken("\(error)")
        case is NIOHTTPClientUpgradeError, is HTTPParserError:
            // No WebSocket, or no HTTP, behind the socket: as URLSession says it.
            return url(.badServerResponse)
        case let e as NSError where e.domain == NSPOSIXErrorDomain:
            // `closed` and `messageTooLong`, on their way through a second time.
            return e
        case ChannelError.connectTimeout:
            return url(.timedOut)
        case is ChannelError:
            return lost
        default:
            return protocolBroken("\(type(of: error))")
        }
    }

    /// Whether an attempt waits because the app may not use the local network: refused by the person,
    /// or not answered yet. Apple's TN3179 names both signs, the path's for a connection and the
    /// error for a `.local` name.
    static func isLocalNetworkOff(_ error: NWError, path: NWPath.UnsatisfiedReason?) -> Bool {
        if case .dns(let code) = error, Int(code) == kDNSServiceErr_PolicyDenied { return true }
        return path == .localNetworkDenied
    }

    /// As URLSession says it, no connection, with the reason beneath.
    static var localNetworkOff: any Error {
        URLError(.notConnectedToInternet, userInfo: [NSUnderlyingErrorKey: NSError(domain: ConnectionFailure.localNetworkDomain, code: 1)])
    }

    static var lost: any Error { url(.networkConnectionLost) }
    /// The socket is closed: what a read of a closed `URLSessionWebSocketTask` ends with.
    static var closed: any Error { NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN)) }
    /// A message over the socket's limit, as URLSession reports one.
    static var messageTooLong: any Error { NSError(domain: NSPOSIXErrorDomain, code: Int(EMSGSIZE)) }

    private static func network(_ e: NWError) -> any Error {
        guard case .posix(let code) = e else {
            if case .dns = e { return url(.cannotFindHost) }
            return url(.cannotConnectToHost)
        }
        switch code {
        case .ETIMEDOUT: return url(.timedOut, code)
        case .ENETDOWN: return url(.notConnectedToInternet, code)
        case .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN: return url(.cannotConnectToHost, code)
        default: return url(.networkConnectionLost, code)
        }
    }

    private static func url(_ code: URLError.Code, _ posix: POSIXErrorCode? = nil) -> any Error {
        URLError(code, userInfo: posix.map {
            [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int($0.rawValue))]
        } ?? [:])
    }
}
