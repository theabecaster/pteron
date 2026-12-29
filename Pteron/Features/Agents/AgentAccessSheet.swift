import GlanceModel
import RexKit
import SwiftUI

/// What the app says where a computer is asked to let this phone at its agents (docs/agent-choices.md).
enum AccessCopy {
    static func title(_ offer: AgentAccess.Offer, _ computer: String) -> String {
        switch offer {
        case .answers: "Read Answers From \(computer)?"
        case .all: "Answer Agents From This \(DeviceWord.current)?"
        }
    }

    /// The question's paragraphs. They name what is asked for, all of it and nothing else.
    static func about(_ offer: AgentAccess.Offer, _ computer: String) -> [AttributedString] {
        switch offer {
        case .answers:
            return [AttributedString("\(Brand.appName) can show an agent's last answer as plain text. Beacon reads it on this computer only when you ask, and doesn't keep it.")]
        case .all:
            var name = AttributedString(computer)
            name.inlinePresentationIntent = .stronglyEmphasized
            return [
                AttributedString("\(Brand.appName) can show the permissions and questions your agents wait with on ") + name
                    + AttributedString(", and give them your answer. It can also show an agent's last answer as text. \(Brand.beaconName) on that computer sends them to this \(DeviceWord.current) and keeps none of them."),
                AttributedString("A short request is shown whole in its notification, with the command and a line that says what it does. It then passes through \(Brand.appName)'s notification service and Apple, as every notification does. With Require Face ID on, notifications leave it out."),
                AttributedString("For Claude Code and Qwen Code, Beacon adds one entry to their settings on \(computer), and takes it out when you stop allowing this or remove Beacon. Qwen Code's requests can be answered only from their notifications, and only when those show them whole."),
            ]
        }
    }

    static func allowing(_ computer: String) -> String { "\(computer) takes a code from this \(DeviceWord.current) here. It is typed without being shown." }
    static func notAllowed(_ computer: String) -> String { "Couldn't allow it on \(computer). Try again." }
    static func unsupported(_ computer: String) -> String { "This can't be allowed on \(computer) from here. Update Rex and Beacon there." }
    /// Allowed, and Beacon says what it could not change in an agent's settings.
    static func allowed(note: String) -> String { "Allowed. \(note)" }

    /// Why a try to allow it didn't work.
    static func problem(_ outcome: AllowOutcome, _ computer: String) -> String? {
        switch outcome {
        case .allowed: nil
        case .unsupported: unsupported(computer)
        case .failed: notAllowed(computer)
        }
    }
}

/// The one question for a computer and all its agents, shown at the first tap that needs it.
struct AgentAccessQuestion: View {
    let offer: AgentAccess.Offer
    let computer: String
    let problem: String?
    let theme: TermTheme
    let onAllow: () -> Void
    let onNotNow: () -> Void

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 14) {
                    Text(verbatim: AccessCopy.title(offer, computer)).font(.title3.weight(.semibold)).foregroundStyle(theme.fg)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(Array(AccessCopy.about(offer, computer).enumerated()), id: \.offset) { _, text in
                        Text(text).font(.callout).foregroundStyle(theme.chrome.secondary)
                            .frame(maxWidth: .infinity, alignment: offer == .all ? .leading : .center)
                    }
                    if let problem { Text(verbatim: problem).font(.callout).foregroundStyle(theme.chrome.blocked).multilineTextAlignment(.center) }
                    Button(action: onAllow) {
                        Text("Allow").fontWeight(.semibold)
                            .foregroundStyle(theme.bg)
                            .frame(maxWidth: 280, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 8)
                    Button("Not Now", action: onNotNow).frame(minHeight: 44)
                }
                .multilineTextAlignment(offer == .all ? .leading : .center)
                .frame(maxWidth: 420)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// The tab of the computer in which Allow runs, live, while it does. It takes no touches, so nothing
/// can be typed into it.
struct AllowPane: View {
    let server: ServerConnection
    let tab: AllowTab?
    let text: String
    let theme: TermTheme
    let onNotNow: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).accessibilityLabel("Allowing")
                Text(text).font(.callout).foregroundStyle(theme.chrome.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ZStack {
                theme.bg
                if let tab {
                    SetupDetailsTerminal.Mirror(server: server, sessionID: tab.session, blockID: tab.block, theme: theme)
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(shape)
            .overlay(shape.stroke(theme.chrome.divider, lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("The tab on the computer")
            Button("Not Now", action: onNotNow).frame(minHeight: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }
}
