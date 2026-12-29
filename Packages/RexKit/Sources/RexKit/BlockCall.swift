/// How a terminal method reaches a block, by the creator that made it.
///
/// The app names every terminal method in full (`com.superlogical.terminal.write`). That name
/// answers only for the terminal creator's own blocks. A block of another creator that is drawn
/// as a terminal (`BlockInfo.drawsAsTerminal`) refuses it with `conflict`, and takes the same
/// method by its short name through `block.method`.
public enum BlockCall {
    public static let terminalCreator = "com.superlogical.terminal"
    static let prefix = terminalCreator + "."
    static let anyBlock = "block.method"

    /// Whether the terminal creator made a block. A server that names no creator has only its blocks.
    public static func isShell(creator: String) -> Bool { creator.isEmpty || creator == terminalCreator }

    /// The request for a block method. A name that isn't a terminal method stays as it is.
    static func request(_ method: String, creator: String, session: String, block: String,
                        args: JSONObject) -> (method: String, payload: JSONObject) {
        var payload: JSONObject = ["session_id": session, "block_id": block, "args": args]
        guard !isShell(creator: creator), method.hasPrefix(prefix) else { return (method, payload) }
        payload["method"] = String(method.dropFirst(prefix.count))
        return (anyBlock, payload)
    }

    /// Calls whose reply can be large: on a slow link it takes longer than the pong's deadline,
    /// and nothing of it shows before it is whole (`ReconnectPolicy.pongDeadlineLongCall`).
    private static let long: Set<String> = ["session.bootstrap", "session.attach", "session.list", "session.view",
                                            "block_creator.list", "client.keymap",
                                            prefix + "format", prefix + "blob_read", prefix + "list_dir"]
    /// The terminal's among them, by the short names `block.method` takes.
    private static let longOfTerminal: Set<String> = ["format", "blob_read", "list_dir"]
    /// What the app asks of a Beacon through `client.perform`.
    private static let longOfHelper: Set<String> = [ChangeList.action, FileDiff.action, "last_answer"]

    /// Whether a request is one of them.
    static func answersAtLength(_ method: String, _ payload: JSONObject?) -> Bool {
        switch method {
        case anyBlock: return longOfTerminal.contains(payload?.str("method") ?? "")
        case "client.perform": return longOfHelper.contains(payload?.str("action") ?? "")
        default: return long.contains(method)
        }
    }
}
