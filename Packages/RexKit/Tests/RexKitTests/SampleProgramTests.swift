import XCTest
@testable import RexKit

/// The sample's programs on their own: the shell's commands, the agent's script, the screen.
@MainActor
final class SampleProgramTests: XCTestCase {
    /// A shell in `cwd`, with what it showed after each typed line.
    private func shell(_ cwd: String = "~/code/web-app", opening: [String] = []) -> (SampleShell, SampleScreen) {
        let sh = SampleShell(cwd: cwd, opening: opening)
        let screen = SampleScreen(cols: 80, rows: 24)
        sh.start(screen)
        return (sh, screen)
    }

    private func type(_ line: String, _ sh: SampleShell, _ screen: SampleScreen) -> String {
        let before = screen.text(trim: true)
        sh.input(SampleKey.parse(line + "\r"), screen)
        let after = screen.text(trim: true)
        // What the command added: the screen after it, past what was there before.
        let common = before.split(separator: "\n", omittingEmptySubsequences: false).count - 1
        return after.split(separator: "\n", omittingEmptySubsequences: false).dropFirst(max(common, 0)).joined(separator: "\n")
    }

    func testShellCommands() {
        let (sh, screen) = shell()
        XCTAssertEqual(sh.process, "zsh")
        XCTAssertTrue(screen.text(trim: true).hasSuffix("~/code/web-app main ❯"), screen.text(trim: true))

        XCTAssertTrue(type("ls", sh, screen).contains("README.md  package.json  src  tsconfig.json"))
        XCTAssertTrue(type("pwd", sh, screen).contains("/Users/sample/code/web-app"))
        XCTAssertTrue(type("echo \"hi there\"", sh, screen).contains("hi there"))
        XCTAssertTrue(type("whoami", sh, screen).contains("sample"))
        XCTAssertTrue(type("cat package.json", sh, screen).contains("\"dev\": \"devserve --port 5173\""))
        XCTAssertTrue(type("cat src", sh, screen).contains("cat: src: Is a directory"))
        XCTAssertTrue(type("cat nope.txt", sh, screen).contains("cat: nope.txt: No such file or directory"))
        XCTAssertTrue(type("git status", sh, screen).contains("modified:   src/lib/date.ts"))
        XCTAssertTrue(type("git log", sh, screen).contains("(HEAD -> main) Show task counts in the sidebar"))
        XCTAssertTrue(type("frobnicate --now", sh, screen).contains("zsh: command not found: frobnicate"))
        XCTAssertTrue(type("rex", sh, screen).contains("Setup Guide"))
        XCTAssertTrue(type("help", sh, screen).contains("This shell knows a few commands"))
        XCTAssertTrue(type("uname -a", sh, screen).contains("Darwin"))

        _ = type("cd src/lib", sh, screen)
        XCTAssertEqual(sh.title, "~/code/web-app/src/lib")
        XCTAssertTrue(type("ls", sh, screen).contains("date.test.ts  date.ts"))
        XCTAssertTrue(type("cd nowhere", sh, screen).contains("cd: no such file or directory: nowhere"))
        _ = type("cd ~/notes", sh, screen)
        XCTAssertTrue(type("git status", sh, screen).contains("fatal: not a git repository"))
        XCTAssertTrue(screen.text(trim: true).hasSuffix("~/notes ❯"), "no branch outside a repo")
        _ = type("cd", sh, screen)
        XCTAssertEqual(sh.title, "~")

        _ = type("clear", sh, screen)
        XCTAssertEqual(screen.text(trim: true), "~ ❯")
    }

    func testShellLineEditing() {
        let (sh, screen) = shell("~")
        sh.input(SampleKey.parse("whoamx\u{7f}i"), screen)
        XCTAssertTrue(screen.text(trim: true).hasSuffix("❯ whoami"))
        // Arrow keys and other sequences are skipped, not typed.
        sh.input(SampleKey.parse("\u{1b}[A\u{1b}OB"), screen)
        XCTAssertTrue(screen.text(trim: true).hasSuffix("❯ whoami"))
        sh.input(SampleKey.parse("\u{03}"), screen)
        XCTAssertTrue(screen.text(trim: true).contains("❯ whoami^C"))
        XCTAssertTrue(screen.text(trim: true).hasSuffix("~ ❯"))
        // Typed markup is shown as typed, not as style.
        sh.input(SampleKey.parse("echo ‹r›red\r"), screen)
        XCTAssertTrue(screen.text(trim: true).contains("<r>red"))
        XCTAssertFalse(String(decoding: screen.takeOutput(), as: UTF8.self).contains("\u{1b}[31m"))
    }

    func testOpeningCommandsRunBeforeThePrompt() {
        let (_, screen) = shell("~/notes", opening: ["cat todo.md"])
        let text = screen.text(trim: true)
        XCTAssertTrue(text.hasPrefix("~/notes ❯ cat todo.md"), text)
        XCTAssertTrue(text.contains("- [ ] Rate limits for the API"))
        XCTAssertTrue(text.hasSuffix("~/notes ❯"))
    }

    func testAgentAsksThenAnswers() {
        let agent = SampleContent.webAppAgent()
        let screen = SampleScreen(cols: 60, rows: 30)
        agent.start(screen)
        XCTAssertEqual(agent.status?.state, "working")
        XCTAssertTrue(agent.animating)
        var ticks = 0
        while agent.animating, ticks < 1000 {
            agent.tick(screen)
            ticks += 1
        }
        XCTAssertEqual(ticks, 45, "4.5 s at 10 ticks a second")
        XCTAssertEqual(agent.status, SampleStatus(state: "blocked", msg: "Show the filter on mobile too?", kind: "question"))
        let asking = screen.text(trim: true)
        XCTAssertTrue(asking.contains("1. Yes, on both layouts") || asking.contains("Yes, on both layouts"))
        XCTAssertTrue(asking.contains("44 passed"))

        agent.input(SampleKey.parse("1"), screen)
        XCTAssertEqual(agent.status?.state, "working")
        while agent.animating { agent.tick(screen) }
        XCTAssertEqual(agent.status?.state, "done")
        XCTAssertTrue(screen.text(trim: true).contains("shows on both"))

        // A follow-up is answered from the replies.
        agent.input(SampleKey.parse("thanks\r"), screen)
        XCTAssertEqual(agent.status?.state, "working")
        XCTAssertTrue(screen.text(trim: true).contains("› thanks"))
        while agent.animating { agent.tick(screen) }
        XCTAssertEqual(agent.status?.state, "done")
    }

    func testAgentPermissionAndInterrupt() {
        let agent = SampleContent.apiAgent()
        let screen = SampleScreen(cols: 60, rows: 30)
        agent.start(screen)
        XCTAssertEqual(agent.status?.kind, "permission")
        XCTAssertFalse(agent.animating, "an agent that waits needs no timer")
        XCTAssertTrue(screen.text(trim: true).contains("npm run db:migrate"))
        // Enter takes the first choice.
        agent.input([.enter], screen)
        XCTAssertEqual(agent.status?.state, "working")
        agent.input([.interrupt], screen)
        XCTAssertEqual(agent.status, SampleStatus(state: "idle", msg: "Stopped"))
        XCTAssertFalse(agent.animating)
        XCTAssertTrue(screen.text(trim: true).contains("Stopped."))
    }

    func testScreenWrapsAndRendersWholeScreen() {
        let screen = SampleScreen(cols: 10, rows: 5)
        screen.update(commit: [SampleLine("0123456789abc")], live: [SampleLine("› ")], cursor: (0, 2))
        XCTAssertEqual(SampleLine("0123456789abc").rows(10), 2)
        let full = screen.render()
        XCTAssertTrue(full.hasPrefix("\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[3J"))
        XCTAssertTrue(full.contains("0123456789abc"))
        screen.resize(cols: 20, rows: 5)
        XCTAssertEqual(screen.text(trim: true), "0123456789abc\n›")
    }

    func testContentIsSmallAndGeneric() {
        // Nothing in the content names a real person's address or a key.
        let all = (SampleFiles.files.values.flatMap { $0 } + SampleContent.devLog).joined(separator: "\n")
        XCTAssertNil(all.range(of: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", options: .regularExpression),
                     "an email address in the sample's content")
        XCTAssertFalse(all.lowercased().contains("secret"))
        XCTAssertFalse(all.lowercased().contains("token="))
    }
}
