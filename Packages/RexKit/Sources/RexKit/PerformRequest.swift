import Foundation

/// `client_perform_requested`: another client asks this app to perform one of its own actions
/// (`client.perform`; `rex open` in a pane this app owns asks for `client.url.open`). The server
/// waits for one `client.reply`, 10 s by default, and holds later requests to this app behind it.
public struct PerformRequest: @unchecked Sendable {
    // `@unchecked`: `args` is an immutable JSON value (see `DecodedJSON`).
    public var callID: String
    public var action: String
    public var args: JSONObject
    /// The pane the action is about, when the request named one. The server hasn't checked it.
    public var blockID: String?

    /// Nil without a `call_id`: there is nothing to answer.
    public init?(_ p: JSONObject) {
        guard let id = p.str("call_id"), !id.isEmpty else { return nil }
        callID = id
        action = p.str("action") ?? ""
        args = p.obj("args") ?? [:]
        blockID = p.str("block_id")
    }

    public enum Answer: Equatable, Sendable {
        /// The app took it.
        case done
        /// The app has no such action.
        case notSupported(String)
        /// The app won't do this one now; the message says why, to whoever asked.
        case refused(String)

        public static let unknownAction = Answer.notSupported("This app doesn't have that action.")
    }

    /// The `client.reply` payload. `done` carries `"result": null`: a reply with neither a
    /// result nor an error is a `bad_request`.
    public func reply(_ answer: Answer) -> JSONObject {
        func failed(_ code: String, _ message: String) -> JSONObject {
            ["call_id": callID, "error": ["code": code, "message": message] as JSONObject]
        }
        return switch answer {
        case .done: ["call_id": callID, "result": NSNull()]
        case .notSupported(let m): failed("not_supported", m)
        case .refused(let m): failed("refused", m)
        }
    }
}
