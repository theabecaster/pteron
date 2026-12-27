import RexKit
import Testing
@testable import Pteron

/// Which folder of a `terminal.process` answer a new shell starts in.
struct PaneFolderTests {
    private func process(front: String?, ancestors: [String?] = [], child: String? = nil) -> JSONObject {
        func program(_ cwd: String?) -> JSONObject { cwd.map { ["name": "p", "cwd": $0] } ?? ["name": "p"] }
        return ["foreground": program(front), "ancestors": ancestors.map(program), "child": program(child)]
    }

    @Test func theForegroundProgramsFolderComesFirst() {
        #expect(PaneFolder.choose(process(front: "/a", ancestors: ["/b"], child: "/c")) == "/a")
        #expect(PaneFolder.choose(process(front: nil, ancestors: [nil, "/b", "/d"], child: "/c")) == "/b")
        #expect(PaneFolder.choose(process(front: "", child: "/c")) == "/c")
        #expect(PaneFolder.choose(process(front: nil)) == nil)
        #expect(PaneFolder.choose([:]) == nil)
    }

    @Test func onlyAbsolutePathsCount() {
        for path in ["/", "/home/dev/my app", #"C:\Users\sam"#, "d:/work", #"\\server\share"#] {
            #expect(PaneFolder.isAbsolute(path), "\(path)")
        }
        for path in ["", "~", "~/code", "code", "C:", "C:code", "1:/x"] {
            #expect(!PaneFolder.isAbsolute(path), "\(path)")
        }
        #expect(PaneFolder.choose(process(front: "~/code", child: "/c")) == "/c")
    }

    @Test func aShellWithoutAFolderSendsNoOptions() {
        #expect(PaneFolder.shell(in: nil).obj("block")?["options"] == nil)
        #expect(PaneFolder.shell(in: "/a").obj("block")?.obj("options")?.str("cwd") == "/a")
    }
}
