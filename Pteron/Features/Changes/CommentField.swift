import RexKit
import SwiftUI

/// Writes a comment on the selected lines, under the diff.
struct CommentField: View {
    let model: ChangesModel
    let comment: ChangesReview.Unfinished
    let theme: TermTheme
    @FocusState private var focused: Bool

    var body: some View {
        let isCurrent = comment.entry.comment.state == .current
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(isCurrent ? ChangesCopy.lines(comment.entry.comment) : "These lines changed.")
                    .font(.footnote)
                    .foregroundStyle(theme.chrome.secondary)
                Spacer()
                if !comment.isNew {
                    Button("Delete Comment", role: .destructive) { model.deleteComment() }.font(.footnote)
                }
            }
            TextField("Comment", text: Binding { comment.entry.comment.text } set: { model.write($0) }, axis: .vertical)
                .lineLimit(1...6)
                .foregroundStyle(theme.fg)
                .focused($focused)
                .padding(10)
                .background(theme.chrome.rowSelected, in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Button(role: .cancel) { model.cancelComment() } label: { Text("Cancel").frame(minHeight: 44).contentShape(Rectangle()) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button { model.finishComment() } label: {
                    // With the style's own margins, 44 points.
                    Text(comment.isNew ? "Add Comment" : "Save Comment").onAccent(theme).frame(minHeight: 30)
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(comment.isBlank)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(theme.chrome.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(theme.chrome.divider).frame(height: 1) }
        .onAppear { focused = true }
    }
}

/// What to do with the comments, at the bottom of the sheet once there is one.
struct ReviewBar: View {
    let model: ChangesModel
    let theme: TermTheme

    var body: some View {
        let comments = model.comments, facts = model.facts()
        let going = comments.filter(\.comment.isSent).count
        let changed = comments.filter { $0.comment.state != .current }
        if !comments.isEmpty {
            VStack(spacing: 8) {
                if !changed.isEmpty {
                    Button { model.showsChanged = true } label: {
                        Text("Lines of \(ChangesCopy.count(changed.count, "comment")) changed").font(.footnote)
                    }
                    .frame(minHeight: 32)
                }
                if facts.agentKnown, let why = ChangesCopy.onlyCopied(comments.filter(\.comment.isSent), now: facts.agent) {
                    Text(why).font(.footnote).foregroundStyle(theme.chrome.secondary)
                }
                if going > 0 {
                    let what = ChangesCopy.count(going, "Comment")
                    Button { model.handOver() } label: {
                        Text(model.reachesAgent || !facts.agentKnown ? "Add \(what) to Compose" : "Copy \(what)")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .onAccent(theme)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isHanding || !facts.agentKnown)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(theme.chrome.sidebar)
            .overlay(alignment: .top) { Rectangle().fill(theme.chrome.divider).frame(height: 1) }
        }
    }
}

/// The comments whose lines aren't as they were: none of them goes to the agent until the user
/// keeps it.
struct ChangedComments: View {
    let model: ChangesModel
    let theme: TermTheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let changed = model.comments.filter { $0.comment.state != .current }
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    Text("The lines of these comments changed. A comment you keep goes along with the lines it was made on.")
                        .font(.footnote)
                        .foregroundStyle(theme.chrome.secondary)
                    ForEach(changed) { e in card(e) }
                }
                .padding(16)
            }
            .background(theme.chrome.sidebar)
            .navigationTitle("Changed Lines")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onChange(of: changed.isEmpty) { _, none in if none { dismiss() } }
    }

    private func card(_ e: ChangesReview.Entry) -> some View {
        let code = e.comment.lines.prefix(6).map { ChangesCopy.name(String($0.text.prefix(200))) }.joined(separator: "\n")
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(ChangesCopy.name(e.file.path)) · \(ChangesCopy.lines(e.comment))").font(.footnote).foregroundStyle(theme.chrome.secondary)
            Text(code).font(.footnote.monospaced()).foregroundStyle(theme.chrome.secondary)
            Text(e.comment.text).foregroundStyle(theme.fg)
            HStack(spacing: 16) {
                if e.comment.isSent {
                    Text("Kept").foregroundStyle(theme.chrome.secondary)
                } else {
                    Button("Keep Comment") { model.review.keep(e.id) }
                }
                Button("Delete Comment", role: .destructive) { model.review.remove([e.id]) }
            }
            .font(.footnote)
            .frame(minHeight: 32)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
