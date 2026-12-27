import Testing
@testable import Pteron

/// The folders New Task lists and the session its tab opens in.
struct TaskFoldersTests {
    private let open = [TaskFolders.Open(session: "s1", path: "/w/a"), .init(session: "s2", path: "/w/b"),
                        .init(session: "s3", path: "/w/b"), .init(session: "s1", path: "/home/sam")]

    @Test func usedFoldersComeFirstEachOnce() {
        #expect(TaskFolders.list(recent: ["/w/c", "/w/b"], open: open, home: "/home/sam") == ["/w/c", "/w/b", "/w/a"])
        #expect(TaskFolders.list(recent: ["code", "~"], open: open, home: nil) == ["/w/a", "/w/b", "/home/sam"])
        #expect(TaskFolders.list(recent: (0..<20).map { "/r/\($0)" }, open: open, home: nil).count == TaskFolders.limit)
    }

    @Test func theTabOpensWhereTheFolderIs() {
        #expect(TaskFolders.session(for: "/w/b", home: "/home/sam", open: open, shown: "s1") == "s2")
        #expect(TaskFolders.session(for: "/w/b", home: "/home/sam", open: open, shown: "s3") == "s3", "the one on screen first")
        #expect(TaskFolders.session(for: "/w/z", home: "/home/sam", open: open, shown: "s3") == "s3")
        #expect(TaskFolders.session(for: nil, home: "/home/sam", open: open, shown: "s2") == "s1", "the home folder is a folder too")
        #expect(TaskFolders.session(for: nil, home: nil, open: open, shown: "s2") == "s2")
        #expect(TaskFolders.session(for: "/w/z", home: "/home/sam", open: open, shown: nil) == nil, "a new session")
    }

    @Test func foldersReadShort() {
        #expect(TaskFolders.label("/home/sam/web", home: "/home/sam") == "~/web")
        #expect(TaskFolders.label("/home/alex/web", home: "/home/sam") == "/home/alex/web")
        // Two people's folders never read alike while it isn't known whose home is whose.
        #expect(TaskFolders.label("/home/sam/web", home: nil) == "/home/sam/web")
        #expect(TaskFolders.label("/home/alex/web", home: nil) == "/home/alex/web")
        #expect(TaskFolders.label(#"C:\work\web"#, home: nil) == #"C:\work\web"#)
    }
}
