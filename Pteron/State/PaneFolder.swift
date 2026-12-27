import Foundation
import RexKit

/// The folder a new shell starts in: the one the pane the person is in works in, as on the Mac
/// (docs/terminal.md, New tabs and splits).
enum PaneFolder {
    static let shellFlavor = "com.superlogical.terminal.shell"
    /// How long a new tab or split waits for the folder. After that it opens in the home folder.
    static let wait: Duration = .milliseconds(800)

    /// The folder in a `terminal.process` answer: the foreground program's, else the nearest of its
    /// ancestors' that has one, else the pane's own program's. A program of another user (`sudo`)
    /// may show none. Never the shell's reported `pwd`: over ssh it names a folder of another computer.
    static func choose(_ process: JSONObject) -> String? {
        var programs = process.arr("ancestors")
        if let front = process.obj("foreground") { programs.insert(front, at: 0) }
        if let child = process.obj("child") { programs.append(child) }
        return programs.compactMap { $0.str("cwd") }.first(where: isAbsolute)
    }

    /// `/…`, or on Windows `C:\…`, `C:/…` or `\\server\…`.
    static func isAbsolute(_ path: String) -> Bool {
        if path.hasPrefix("/") || path.hasPrefix(#"\\"#) { return true }
        let start = Array(path.unicodeScalars.prefix(3))
        return start.count == 3 && start[0].isASCII && start[0].properties.isAlphabetic && start[1] == ":"
            && (start[2] == "\\" || start[2] == "/")
    }

    /// The layout of one new shell, in `folder` or, with none, wherever the server starts it.
    static func shell(in folder: String?) -> JSONObject {
        var block: JSONObject = ["flavor": shellFlavor]
        if let folder { block["options"] = ["cwd": folder] as JSONObject }
        return ["block": block]
    }
}

extension ServerConnection {
    /// The folder `block` works in, asked now. Nil when a new shell can't start there (another
    /// host's pane, no shell, a server whose terminal takes no `cwd`), and when no answer came
    /// within `PaneFolder.wait`.
    func folder(of block: String, in sid: String) async -> String? {
        guard capabilities.hasOption("cwd", flavor: PaneFolder.shellFlavor, host: capabilities.hostID),
              let b = blockInfo(session: sid, block: block), b.isShell, isLocal(b) else { return nil }
        // The first of the answer and the limit counts. A call can't be taken back, so it isn't
        // waited for (a task group would).
        let (first, out) = AsyncStream.makeStream(of: String?.self)
        Task {
            let process = try? await control.blockCall("com.superlogical.terminal.process", session: sid, block: block)
            out.yield(process.flatMap(PaneFolder.choose))
        }
        let limit = Task {
            try? await Task.sleep(for: PaneFolder.wait)
            out.yield(nil)
        }
        defer { limit.cancel() }
        for await folder in first { return folder }
        return nil
    }

    /// The pane a new tab starts from when none is named: the focused one of the session's active tab.
    func currentPane(in sid: String) -> String? {
        views[sid]?.activeWindow.flatMap { ActivePane.of($0, phone: nil) }
    }
}

extension AppModel {
    /// Makes a tab in `pane`'s folder (default: the session's current pane) and returns it once the
    /// session's view holds it, for the caller to show. Nil when it wasn't made, and when the
    /// person went to another tab meanwhile: the new one then waits in the session, not focused if
    /// they left before the request.
    func newTab(_ server: ServerConnection, session sid: String, from pane: String? = nil) async -> Selection? {
        let shown = selection
        guard let wid = await server.newWindow(sid, from: pane, focus: { selection == shown }),
              await Poll.until({ server.views[sid]?.window(wid) }) != nil, selection == shown else { return nil }
        return Selection(serverID: server.id, sessionID: sid, windowID: wid)
    }

    /// New Tab in the sidebar: makes a tab as `newTab` does, but leaves what the phone shows as it
    /// is. The pane and the tab on screen are those of the tap.
    func addTab(_ server: ServerConnection, session sid: String, from pane: String? = nil) {
        let pane = pane ?? server.currentPane(in: sid), shown = selection
        Task { await server.newWindow(sid, from: pane, focus: { selection == shown }) }
    }
}
