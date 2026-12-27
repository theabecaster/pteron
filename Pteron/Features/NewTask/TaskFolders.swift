import Foundation

/// The folders New Task offers, and the session a task's tab opens in.
enum TaskFolders {
    static let limit = 8

    /// A local shell pane and the folder it works in.
    struct Open: Equatable {
        var session: String
        var path: String
    }

    /// The folders tasks started in, newest first, then those of the open panes in the sidebar's
    /// order, each once. `home` has a row of its own.
    static func list(recent: [String], open: [Open], home: String?) -> [String] {
        var out: [String] = []
        for path in recent + open.map(\.path) where path != home && PaneFolder.isAbsolute(path) && !out.contains(path) {
            out.append(path)
        }
        return Array(out.prefix(limit))
    }

    /// The session that has a pane in `path`, the one on screen first; else the one on screen.
    /// Nil makes a new one. `path` nil is the home folder, matched once it is known where that is.
    static func session(for path: String?, home: String?, open: [Open], shown: String?) -> String? {
        let folder = path ?? home
        let holding = open.filter { $0.path == folder }.map(\.session)
        if let shown, holding.contains(shown) { return shown }
        return holding.first ?? shown
    }

    /// A folder as the sheet writes it: `~/web-app`. Whole until the computer has said where its
    /// home folder is: a guess would write two people's folders alike.
    static func label(_ path: String, home: String?) -> String { DirPath.display(path, home: home ?? "") }
}
