import SwiftUI
import UIKit

/// Recent Messages on screen. It says when it has gone, however it went.
final class RecentMessagesScreen: UIHostingController<RecentMessagesList> {
    var onGone: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        let gone = onGone
        onGone = nil
        gone?()
    }
}

/// The messages sent to agents: the kept ones, then the recent ones. A tap picks one. The rows
/// change only by what the person does here, so a message that arrives meanwhile moves none
/// under a finger.
struct RecentMessagesList: View {
    let messages: RecentMessages
    let theme: TermTheme
    let pick: (String) -> Void
    let done: () -> Void
    @State private var shown: MessageLog
    @State private var confirmClear = false

    init(messages: RecentMessages, theme: TermTheme, pick: @escaping (String) -> Void, done: @escaping () -> Void) {
        self.messages = messages
        self.theme = theme
        self.pick = pick
        self.done = done
        _shown = State(initialValue: messages.log)
    }

    var body: some View {
        NavigationStack {
            List {
                if shown.isEmpty {
                    Text("Messages you send to agents show up here.")
                        .foregroundStyle(theme.chrome.secondary)
                        .settingsRows(theme)
                }
                if !shown.kept.isEmpty {
                    Section {
                        ForEach(shown.kept) { row($0, kept: true) }
                    } header: {
                        Text("Kept").foregroundStyle(theme.chrome.secondary)
                    }
                    .settingsRows(theme)
                }
                if !shown.recent.isEmpty {
                    Section {
                        ForEach(shown.recent) { row($0, kept: false) }
                    } header: {
                        Text("Recent").foregroundStyle(theme.chrome.secondary)
                    } footer: {
                        SettingsFooter("Recent messages go after 7 days. Swipe one to keep it.", theme)
                    }
                    .settingsRows(theme)
                    Button("Clear Recent", role: .destructive) { confirmClear = true }
                        .confirmationDialog("Clear Recent Messages?", isPresented: $confirmClear, titleVisibility: .visible) {
                            Button("Clear Recent", role: .destructive) { change { $0.clearRecent() } }
                        }
                        .settingsRows(theme)
                }
            }
            .scrollContentBackground(.hidden)
            .settingsBar(theme)
            .navigationTitle("Recent Messages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: done) } }
        }
        .foregroundStyle(theme.fg)
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .noticeHost(theme: theme)
    }

    private func row(_ message: SentMessage, kept: Bool) -> some View {
        Button { pick(message.text) } label: {
            // Two lines show; a long text is not laid out whole for them.
            Text(message.text.prefix(400))
                .lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Adds it to your message")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Delete", role: .destructive) { change { $0.delete(message.id) } }
            Button(kept ? "Don't Keep" : "Keep") {
                if kept {
                    change { $0.dontKeep(message.id, now: Date()) }
                } else if !change({ $0.keep(message.id) }) {
                    Notice.shared.show("You can keep up to \(MessageLog.keptLimit) messages. Delete one first.", style: .neutral)
                }
            }
            .tint(theme.accent)
        }
    }

    @discardableResult
    private func change<T>(_ body: (inout MessageLog) -> T) -> T {
        let result = messages.change(body)
        withAnimation { shown = messages.log }
        return result
    }
}
