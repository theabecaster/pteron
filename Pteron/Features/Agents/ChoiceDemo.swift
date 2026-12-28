#if DEBUG
import RexKit
import SwiftUI

/// `-choiceDemo <state>` (testing, screenshots; docs/debug-args.md): an agent's request over the tab on
/// screen, made up here in the place of the computer's Beacon, so it runs over the sample computer
/// (`-sample web-app/filters`). Nothing is asked of a computer and nothing is answered.
struct ChoiceAtLaunch: ViewModifier {
    @Environment(WindowModel.self) private var appWindow
    @State private var opened = false

    func body(content: Content) -> some View {
        let state = UserDefaults.standard.string(forKey: "choiceDemo")
        // Nothing is read without the argument.
        let server = state == nil || opened ? nil : appWindow.current.flatMap { $0.server.synced ? $0.server : nil }
        content.onChange(of: server?.id, initial: true) { _, _ in
            guard let server, let state, let target = appWindow.palette.currentTarget(), let block = target.blockID else { return }
            opened = true
            appWindow.choices.present(server, .pane(session: target.sessionID, block: block), session: target.sessionID, block: block,
                                      ChoiceDemo.parts(state, tab: AllowTab(session: target.sessionID, block: block)), agent: "Claude")
        }
    }
}

enum ChoiceDemo {
    /// Every state there is a picture of.
    static let states = ["short", "danger", "edit", "everywhere", "always", "long", "question", "partly", "ask", "allowed", "note", "unread", "unsent",
                         "ended", "unsure", "pane"]

    @MainActor
    static func parts(_ state: String, tab: AllowTab? = nil) -> ChoiceLook.Parts {
        let choice = requests[state].flatMap(AgentChoice.init) ?? requests["short"].flatMap(AgentChoice.init)
        return ChoiceLook.Parts(
            isAllowed: { !["ask", "allowed", "note"].contains(state) },
            offer: { .all },
            allow: { _, opened in
                if let tab { opened(tab) }
                try? await Task.sleep(for: .seconds(1))
                return .allowed(note: state == "note" ? "Claude: Its settings file couldn't be read, so nothing was changed." : nil)
            },
            read: { _ in
                switch state {
                case "unread": .unreached
                case "pane": .onlyInPane
                case "ask", "allowed", "note": .none
                default: choice.map { .choice($0) } ?? .onlyInPane
                }
            },
            answer: { _, _, _ in
                try? await Task.sleep(for: .milliseconds(600))
                return switch state {
                case "unsent": .unreached
                case "ended": .ended
                case "unsure": .unsure
                default: .sent
                }
            })
    }

    private static func permission(_ line: String, _ details: [(String, String)], findings: [(String, String)] = [], always: String? = nil,
                                   whole: Bool = true) -> JSONObject {
        var decisions: [JSONObject] = [["id": "d0", "label": "Allow Once", "role": "allow"]]
        if let always { decisions.append(["id": "d1", "label": always, "role": "allow_always"]) }
        decisions.append(["id": "d2", "label": "Deny", "role": "deny"])
        return base("permission", line).merging([
            "details": details.map { ["name": $0.0, "text": $0.1] as JSONObject }, "decisions": decisions, "questions": [JSONObject](), "whole": whole,
            "summary": ["text": line, "findings": findings.map { ["name": $0.0, "text": $0.1] as JSONObject }] as JSONObject,
        ]) { $1 }
    }

    private static func base(_ kind: String, _ title: String) -> JSONObject {
        ["id": "00112233445566ff", "agent": "claude-code", "session": "s", "block": "b", "kind": kind, "title": title, "asked_at": "2026-12-27T10:00:00Z"]
    }

    static var requests: [String: JSONObject] { [
        "short": permission("Install the package ripgrep with Homebrew",
                            [("command", "brew install ripgrep"), ("folder", "/Users/me/pteron"), ("reason", "Install ripgrep for searching")]),
        "danger": permission("Delete ~/Documents/old and everything in it",
                             [("command", "rm -rf ~/Documents/old"), ("folder", "/Users/me/pteron"), ("reason", "Remove old files")],
                             findings: [("deletes_outside", "Deletes outside pteron")]),
        "edit": permission("Change src/login.ts: 1 line out, 2 lines in",
                           [("file", "/Users/me/pteron/src/login.ts"), ("change", "- const user = await find(name)"),
                            ("change", "+ const user = await find(name.trim())\n+ if (!user) return unknown(name)")]),
        "everywhere": permission("Change src/login.ts: 1 line out, 1 line in, everywhere they are",
                                 [("file", "/Users/me/pteron/src/login.ts"), ("change", "- find(name)"), ("change", "+ find(name.trim())"),
                                  ("input", "replace_all: true")]),
        "always": permission("Run a command",
                             [("command", "terraform plan -out tf.plan"), ("folder", "/Users/me/pteron"), ("reason", "Preview the infrastructure changes")],
                             always: "Always Allow Commands That Start with `terraform plan`"),
        "long": permission("Run a command",
                           [("command", "docker run --rm --name web --network edge -p 8080:80 -v /Users/me/pteron/site:/srv:ro "
                               + (1...14).map { "-e SETTING_\($0)=value-\($0)-of-the-long-command" }.joined(separator: " ") + " nginx:1.27 nginx -g 'daemon off;'"),
                            ("folder", "/Users/me/pteron")]),
        "partly": permission("Run a command", [("command", "python3 import.py --all"), ("folder", "/Users/me/pteron")], whole: false),
        "question": base("question", "Claude has a question.").merging([
            "details": [JSONObject](), "decisions": [JSONObject](), "whole": true,
            "questions": [
                ["id": "q0", "header": "Database", "text": "Which database?", "multiple": false, "other": true, "options": [
                    ["id": "o0", "label": "SQLite", "description": "One file, no server"], ["id": "o1", "label": "Postgres", "description": "For several users"],
                ] as [JSONObject]] as JSONObject,
                ["id": "q1", "header": "", "text": "What should the first version have?", "multiple": true, "other": false, "options": [
                    ["id": "o0", "label": "Sign in", "description": ""], ["id": "o1", "label": "Export", "description": "As CSV"],
                ] as [JSONObject]] as JSONObject,
            ] as [JSONObject],
        ]) { $1 },
    ] }
}
#endif
