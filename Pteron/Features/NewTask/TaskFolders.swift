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
    /// Nil makes a new one. `path` nil is the home folder.
    static func session(for path: String?, open: [Open], shown: String?) -> String? {
        let holding = open.filter { $0.path == path }.map(\.session)
        if let shown, holding.contains(shown) { return shown }
        return holding.first ?? shown
    }

    /// A folder as the sheet writes it: `~/web-app`.
    static func label(_ path: String, home: String?) -> String {
        guard let home else { return ComposePlaceholder.folder(path) ?? path }
        return DirPath.display(path, home: home)
    }
}
