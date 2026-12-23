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
}
