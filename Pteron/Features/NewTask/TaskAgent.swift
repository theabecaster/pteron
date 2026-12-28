import Foundation
import RexKit

/// How New Task starts each agent (docs/new-task.md): the program, and how it takes a first
/// message on its command line.
enum TaskAgent {
    /// The program's name, found on the computer's PATH.
    static func program(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: "claude"
        case .codex: "codex"
        case .gemini: "gemini"
        case .opencode: "opencode"
        case .amp: "amp"
        case .aider: "aider"
        case .cursor: "cursor-agent"
        case .pi: "pi"
        case .qwen: "qwen"
        }
    }

    /// Whether the agent was seen to answer a message given at launch, its trust screen included.
    /// The others open without it, and the message waits in Compose.
    static func takesMessage(_ agent: AgentKind) -> Bool {
        switch agent {
        case .claude, .codex, .opencode: true
        case .gemini, .amp, .aider, .cursor, .pi, .qwen: false
        }
    }

    /// The program and its arguments. Rex hands each one over unchanged: no shell reads them.
    static func command(for agent: AgentKind, message: String?) -> [String] {
        guard let message, takesMessage(agent) else { return [program(agent)] }
        return agent == .opencode ? [program(agent), "--prompt", message] : [program(agent), message]
    }
}
