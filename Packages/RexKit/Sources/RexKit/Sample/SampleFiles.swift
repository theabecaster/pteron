import Foundation

/// The sample shell's home folder: a few folders, files with text, and two git projects. Made
/// up for the sample; nothing here is read from or written to the phone.
enum SampleFiles {
    static let user = "sample"
    static let home = "/Users/sample"

    /// Folders, by `~` path, and what each holds; a folder's name ends in `/`.
    static let folders: [String: [String]] = [
        "~": ["code/", "notes/"],
        "~/code": ["api/", "web-app/"],
        "~/code/web-app": ["README.md", "package.json", "src/", "tsconfig.json"],
        "~/code/web-app/src": ["App.tsx", "api/", "components/", "lib/", "main.tsx"],
        "~/code/web-app/src/api": ["tasks.ts"],
        "~/code/web-app/src/components": ["TaskFilters.tsx", "TaskItem.tsx", "TaskList.test.tsx", "TaskList.tsx"],
        "~/code/web-app/src/lib": ["date.test.ts", "date.ts"],
        "~/code/api": ["README.md", "package.json", "src/", "tests/", "tsconfig.json"],
        "~/code/api/src": ["db.ts", "index.ts", "routes/"],
        "~/code/api/src/routes": ["tasks.ts", "users.ts"],
        "~/code/api/tests": ["tasks.test.ts"],
        "~/notes": ["ideas.md", "todo.md"],
    ]

    /// The files that have text, by `~` path.
    static let files: [String: [String]] = [
        "~/code/web-app/README.md": [
            "‹b›# web-app‹/›",
            "",
            "A small task list in TypeScript and React.",
            "",
            "‹b›## Develop‹/›",
            "",
            "    npm install",
            "    npm run dev     ‹k›# http://localhost:5173‹/›",
            "    npm test",
        ],
        "~/code/web-app/package.json": [
            "{",
            "  ‹c›\"name\"‹/›: ‹g›\"web-app\"‹/›,",
            "  ‹c›\"version\"‹/›: ‹g›\"0.4.2\"‹/›,",
            "  ‹c›\"scripts\"‹/›: {",
            "    ‹c›\"dev\"‹/›: ‹g›\"devserve --port 5173\"‹/›,",
            "    ‹c›\"test\"‹/›: ‹g›\"testrun\"‹/›",
            "  }",
            "}",
        ],
        "~/code/web-app/src/lib/date.ts": [
            "‹m›export function‹/› ‹u›dueWithin‹/›(task: Task, days: number) {",
            "  ‹m›if‹/› (!task.dueDate) ‹m›return false‹/›",
            "  ‹m›const‹/› limit = addDays(startOfDay(‹m›new‹/› Date()), days)",
            "  ‹m›return‹/› task.dueDate <= limit",
            "}",
        ],
        "~/code/api/README.md": [
            "‹b›# api‹/›",
            "",
            "The task list's HTTP API.",
            "",
            "    npm run dev      ‹k›# http://localhost:8080‹/›",
            "    npm run db:migrate",
            "    npm test",
        ],
        "~/notes/todo.md": [
            "‹b›# This week‹/›",
            "",
            "- [x] Ship the task list redesign",
            "- [ ] Due-date filter ‹k›(agent is on it)‹/›",
            "- [ ] Rate limits for the API",
            "- [ ] Write the release notes",
        ],
        "~/notes/ideas.md": [
            "‹b›# Ideas‹/›",
            "",
            "- Keyboard shortcuts for the task list",
            "- A weekly summary of what got done",
            "- Dark mode for the print view",
        ],
    ]

    static func isDirectory(_ path: String) -> Bool { folders[path] != nil }
    static func list(_ path: String) -> [String]? { folders[path] ?? (files[path] != nil || isListedFile(path) ? [name(path)] : nil) }
    static func file(_ path: String) -> [String]? { files[path] ?? (isListedFile(path) ? [] : nil) }

    private static func isListedFile(_ path: String) -> Bool {
        guard let slash = path.lastIndex(of: "/") else { return false }
        return folders[String(path[..<slash])]?.contains(String(path[path.index(after: slash)...])) == true
    }

    private static func name(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// `target` from `cwd`, as a `~` path: `~`, `~/…`, the home folder's absolute path, `..`, `.`
    /// and plain names.
    static func resolve(_ target: String, from cwd: String) -> String {
        var t = target
        if t.hasPrefix(home) { t = "~" + t.dropFirst(home.count) }
        var parts: [Substring]
        if t == "~" || t.hasPrefix("~/") {
            parts = ["~"]
            t = String(t.dropFirst(min(2, t.count)))
        } else if t.hasPrefix("/") {
            // Outside the home folder there is nothing to see.
            return t
        } else {
            parts = cwd.split(separator: "/")
        }
        for p in t.split(separator: "/") {
            switch p {
            case ".": continue
            case "..": if parts.count > 1 { parts.removeLast() }
            default: parts.append(p)
            }
        }
        return parts.joined(separator: "/")
    }

    static func absolute(_ path: String) -> String {
        path == "~" ? home : path.hasPrefix("~/") ? home + path.dropFirst(1) : path
    }

    // MARK: Git

    static let repos = ["~/code/web-app", "~/code/api"]

    static func repo(of path: String) -> String? {
        repos.first { path == $0 || path.hasPrefix($0 + "/") }
    }

    static func branch(of path: String) -> String? { repo(of: path) == nil ? nil : "main" }

    static func gitStatus(_ repo: String) -> [String] {
        if repo == "~/code/web-app" {
            return [
                "On branch main",
                "Changes not staged for commit:",
                "  ‹r›modified:   src/components/TaskFilters.tsx‹/›",
                "  ‹r›modified:   src/lib/date.ts‹/›",
                "",
                "Untracked files:",
                "  ‹r›src/lib/date.test.ts‹/›",
            ]
        }
        return ["On branch main", "nothing to commit, working tree clean"]
    }

    static func gitLog(_ repo: String) -> [String] {
        let commits = repo == "~/code/web-app"
            ? [("a1c9e42", "Show task counts in the sidebar"), ("7d03b18", "Move date helpers into lib/date"),
               ("e52f6a0", "Add the empty state to the task list"), ("4b81c3d", "Set up the project")]
            : [("c8e1f07", "Return 404 for a missing task"), ("91ad3b2", "Add the users route"),
               ("5f2c6e9", "Store tasks in the database"), ("0b7d4a1", "Set up the project")]
        return commits.enumerated().map { i, c in
            "‹y›\(c.0)‹/› " + (i == 0 ? "‹y›(‹/›‹c›‹b›HEAD -> ‹/›‹g›‹b›main‹/›‹y›)‹/› " : "") + c.1
        }
    }
}
