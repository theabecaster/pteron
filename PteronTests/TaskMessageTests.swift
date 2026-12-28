import Foundation
import RexKit
import Testing
@testable import Pteron

/// What an agent is started with: never an option or a command of the program by accident, never
/// anything on Windows, and only for agents seen to answer it.
struct TaskMessageTests {
    private func argument(_ typed: String, platform: String? = "darwin_arm64", folder: String? = "/work/app") -> String? {
        TaskMessage.argument(typed, platform: platform, folder: folder)
    }

    @Test func aMessageIsNeverAnOptionOrACommandOfTheProgram() {
        #expect(argument("-p x") == " -p x")
        #expect(argument("--help") == " --help ")
        #expect(argument("- one\n- two") == " - one\n- two")
        #expect(argument("update") == "update ")
        #expect(argument("  resume\n") == "  resume\n")
        #expect(argument("Fix the tests") == "Fix the tests")
    }

    @Test func whatAShellWouldReadStaysAsTyped() {
        let text = #"Run $(rm -rf x) `id` "a" 'b' $HOME & ; | > %PATH% \ *"#
        #expect(argument(text) == text)
        #expect(TaskAgent.command(for: .claude, message: argument(text)) == ["claude", text])
    }

    @Test func controlCharactersGoAndLineEndsStay() {
        #expect(TaskMessage.clean("a\u{1b}[31m\u{0}b\r\nc\rd\te\u{7f}\u{9b}") == "a[31mb\nc\nd\te")
        #expect(TaskMessage.clean("    if x {\n        y()\n    }\n") == "    if x {\n        y()\n    }\n", "indentation stays")
        #expect(TaskMessage.isBlank(" \n\t \u{1b}"))
        #expect(!TaskMessage.isBlank(" a "))
        #expect(TaskMessage.clean("naïve 👩‍💻 日本") == "naïve 👩‍💻 日本")
    }

    @Test func itWaitsInComposeWhereItCantBePassedSafely() {
        for platform in ["windows_amd64", "Windows_arm64", "unknown", "", nil] {
            #expect(argument("Fix it", platform: platform, folder: nil) == nil, "\(platform ?? "none"), in the home folder")
        }
        #expect(argument("Fix it", platform: "linux_amd64", folder: nil) == "Fix it")
        #expect(argument("Fix it", folder: #"C:\work"#) == nil)
        #expect(argument("  \n") == nil)
        let long = String(repeating: "a", count: TaskMessage.limit - 2) + " b"
        #expect(argument(long) == long)
        #expect(argument(long + "c") == nil)
        // The limit is for what is passed, the added space included.
        #expect(argument(String(repeating: "a", count: TaskMessage.limit - 1))?.utf8.count == TaskMessage.limit)
        #expect(argument(String(repeating: "a", count: TaskMessage.limit)) == nil)
    }

    @Test func eachAgentsCommand() {
        #expect(TaskAgent.command(for: .claude, message: "Do it now") == ["claude", "Do it now"])
        #expect(TaskAgent.command(for: .codex, message: "Do it now") == ["codex", "Do it now"])
        #expect(TaskAgent.command(for: .opencode, message: "Do it now") == ["opencode", "--prompt", "Do it now"])
        #expect(TaskAgent.command(for: .pi, message: "Do it now") == ["pi"])
        #expect(TaskAgent.command(for: .qwen, message: "Do it now") == ["qwen"])
        for agent in AgentKind.allCases {
            #expect(TaskAgent.command(for: agent, message: nil) == [TaskAgent.program(agent)])
            #expect(AgentKind.fromProgram(TaskAgent.program(agent)) == agent)
            if !TaskAgent.takesMessage(agent) {
                #expect(TaskAgent.command(for: agent, message: "Do it now") == [TaskAgent.program(agent)])
            }
        }
        #expect(AgentKind.allCases.filter(TaskAgent.takesMessage) == [.claude, .codex, .opencode])
    }
}
