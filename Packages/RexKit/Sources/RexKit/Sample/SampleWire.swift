import Foundation

/// The sample's wire contract: every message it puts on a control connection, in the shapes
/// the app's decoders read (`RexControl.handle`, `SessionView`, `ProgramStatus`, `CreatorInfo`,
/// `ServerConnection`'s sync and events) and Rex's `/llms.txt` gives. `SampleWireTests` holds the
/// same shapes as fixtures and runs the decoders over both.
enum SampleWire {
    /// The revision the sample speaks: the app's own, so nothing is gated.
    static let revision = RexControl.apiRevision
    static let maxMessageBytes = 1 << 20
    static let hostID = "host:sample"
    static let instanceID = "sample-instance"
    static let terminalCreator = "com.superlogical.terminal"
    static let shellFlavor = "com.superlogical.terminal.shell"

    /// What a server says when a call fails.
    struct Failure: Error, Equatable {
        var code: String
        var message: String
        var status: Int

        static func methodNotFound(_ method: String) -> Failure {
            Failure(code: "method_not_found", message: "unknown method \(method)", status: 404)
        }
        static func notFound(_ what: String) -> Failure { Failure(code: "not_found", message: "\(what) not found", status: 404) }
        static func sessionNotFound(_ id: String) -> Failure {
            Failure(code: "session_not_found", message: "session \(id) not found", status: 404)
        }
        static func badRequest(_ why: String) -> Failure { Failure(code: "bad_request", message: why, status: 400) }
    }

    static func welcome(clientID: String, token: String) -> JSONObject {
        [
            "type": "welcome", "protocol": "rex.control.v1",
            "api_revision": revision, "api_server_revision": revision,
            "features": [String](),
            "limits": ["max_message_bytes": maxMessageBytes] as JSONObject,
            "client": ["id": clientID, "reconnect_token": token] as JSONObject,
        ]
    }

    static func response(id: String, _ result: Result<JSONObject, Failure>) -> JSONObject {
        switch result {
        case .success(let payload):
            return ["type": "response", "id": id, "payload": payload]
        case .failure(let f):
            return ["type": "response", "id": id, "error": ["code": f.code, "message": f.message, "status": f.status] as JSONObject]
        }
    }

    /// `payload` is the event itself: `{type, payload}`.
    static func event(seq: Int, _ payload: JSONObject) -> JSONObject {
        ["type": "event", "seq": seq, "payload": payload]
    }

    static func top(_ type: String, _ payload: JSONObject) -> JSONObject { ["type": type, "payload": payload] }

    /// An event inside a session: `session_event {session_id, event: {type, payload}}`.
    static func inSession(_ session: String, _ type: String, _ payload: JSONObject) -> JSONObject {
        top("session_event", ["session_id": session, "event": ["type": type, "payload": payload] as JSONObject])
    }

    static func blockEvent(_ session: String, block: String, name: String, _ payload: JSONObject) -> JSONObject {
        inSession(session, "block_event", ["block_id": block, "name": name, "payload": payload])
    }

    static func block(_ id: String, label: String, owner: String?) -> JSONObject {
        var b: JSONObject = [
            "block_id": id, "label": label, "creator_name": terminalCreator, "flavor": shellFlavor, "host_id": hostID,
            "ui": ["terminal"],
        ]
        if let owner { b["owner"] = owner }
        return b
    }

    static func serverStatus(sessions: Int) -> JSONObject {
        ["instance_id": instanceID, "host_id": hostID, "session_count": sessions]
    }

    /// The terminal creator, with the methods and events the sample has. Ports, files,
    /// folders, tunnels and notices are left out, so the app hides them as for an older Rex.
    static var creators: JSONObject {
        let methods = ["size", "format", "write", "resize", "clear", "title", "process", "program_status", "input_mode"]
        let events = ["title_changed", "process_changed", "program_status_changed", "program_status_removed", "bell", "child_exited"]
        return ["creators": [[
            "name": terminalCreator, "host_id": hostID, "label": "Terminal",
            "flavors": [["flavor": shellFlavor, "label": "Shell", "ui": ["terminal"],
                         "options_schema": ["properties": ["cwd": ["type": "string"] as JSONObject] as JSONObject] as JSONObject] as JSONObject],
            "api": [
                "methods": Dictionary(uniqueKeysWithValues: methods.map { ($0, [:] as JSONObject) }),
                "events": Dictionary(uniqueKeysWithValues: events.map { ($0, [:] as JSONObject) }),
            ] as JSONObject,
        ] as JSONObject]]
    }

    static var hosts: JSONObject { ["hosts": [["id": hostID, "label": "sample", "endpoints": [String]()] as JSONObject]] }
    /// No system the app knows: the sample is no Mac, Linux or Windows computer, so the app
    /// draws its plain computer glyph and offers nothing made for a system (Beacon, the Mac's
    /// paths), as for a computer it doesn't know.
    static var version: JSONObject { ["version": "1.0.0", "platform": "unknown"] }
    static var whoami: JSONObject { ["account": SampleFiles.user, "principal": ["kind": "peer"] as JSONObject] }
}
