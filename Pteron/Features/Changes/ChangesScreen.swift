import RexKit
import SwiftUI

/// The changes in a pane's folder, shown as a sheet: the files, and a file's diff. Styled like the
/// file browser, from the theme's chrome.
struct ChangesScreen: View {
    @Bindable var model: ChangesModel
    let prefs: Prefs
    let onClose: () -> Void

    var body: some View {
        let theme = prefs.theme
        let facts = model.facts()
        NavigationStack {
            ChangesList(model: model, theme: theme, onClose: onClose)
                .navigationDestination(isPresented: Binding { model.file != nil } set: { if !$0 { model.closeFile() } }) {
                    FileScreen(model: model, theme: theme, fontSize: prefs.fontSize)
                }
        }
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .sheet(isPresented: $model.showsChanged) { ChangedComments(model: model, theme: theme) }
        .task { model.load() }
        .onChange(of: facts.online) { _, online in if online { model.reconnected() } }
    }
}

/// The changed files.
struct ChangesList: View {
    let model: ChangesModel
    let theme: TermTheme
    let onClose: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let base = model.base {
                    Picker("Compare With", selection: Binding { model.scope } set: { model.choose($0) }) {
                        Text("Uncommitted").tag(ChangesScope.uncommitted)
                        Text("Since \(ChangesCopy.name(base))").tag(ChangesScope.branch)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                if let list = model.list {
                    if list.total > 0 {
                        if case .failed(let p) = model.listPhase { ProblemLine(problem: p, model: model, theme: theme) { model.load() } }
                        note(ChangesCopy.summary(list))
                    }
                    ForEach(list.files) { f in
                        let comments = model.comments(on: f).count
                        Button { model.open(f) } label: { ChangedFileRow(file: f, comments: comments, theme: theme) }
                            .buttonStyle(.plain)
                            .disabled(!f.canOpen)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(ChangesCopy.rowLabel(f) + (comments > 0 ? ", \(ChangesCopy.count(comments, "comment"))" : ""))
                            .accessibilityAddTraits(f.canOpen ? .isButton : [])
                    }
                    ForEach(ChangesCopy.left(list), id: \.self) { note($0) }
                }
            }
        }
        .overlay { status }
        .safeAreaInset(edge: .bottom, spacing: 0) { ReviewBar(model: model, theme: theme) }
        .refreshable {
            model.load()
            await model.work?.value
        }
        .noticeHost(theme: theme)
        .background(theme.chrome.sidebar)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                SheetTitle(title: model.list.map { ChangesCopy.name(DirPath.name($0.root)) } ?? "Changes",
                           detail: ["on \(model.computer)", model.list?.branch.map(ChangesCopy.name)].compactMap { $0 }.joined(separator: " · "),
                           theme: theme)
            }
            ToolbarItem(placement: .confirmationAction) { Button("Done", action: onClose) }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(theme.chrome.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var status: some View {
        if let list = model.list {
            if list.total == 0 {
                let glyph = ChangesCopy.left(list).isEmpty ? "checkmark" : "eye.slash"
                if case .failed(let p) = model.listPhase {
                    problem(p)
                } else if let base = model.base, model.scope == .uncommitted {
                    StatusLine(glyph: glyph, text: ChangesCopy.empty(list), theme: theme,
                               button: ("Show Since \(ChangesCopy.name(base))", { model.choose(.branch) }))
                } else {
                    StatusLine(glyph: glyph, text: ChangesCopy.empty(list), theme: theme)
                }
            }
        } else if case .failed(let p) = model.listPhase {
            problem(p)
        } else {
            SlowSpinner()
        }
    }

    private func problem(_ p: ChangesProblem) -> some View {
        StatusLine(glyph: "exclamationmark.triangle", text: ChangesCopy.problem(p, computer: model.computer), theme: theme,
                   button: ("Try Again", { model.load() }))
    }
}

/// One file's diff.
private struct FileScreen: View {
    let model: ChangesModel
    let theme: TermTheme
    let fontSize: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            if let diff = model.diff {
                if case .failed(let p) = model.filePhase { ProblemLine(problem: p, model: model, theme: theme) { retry() } }
                content(diff)
            } else if case .failed(let p) = model.filePhase {
                problem(p)
            } else {
                SlowSpinner()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Under the diff, not over it: the lines a comment is about stay in view.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let comment = model.unfinished {
                CommentField(model: model, comment: comment, theme: theme).id(comment.entry.id)
            } else {
                ReviewBar(model: model, theme: theme)
            }
        }
        .noticeHost(theme: theme)
        .background(theme.chrome.sidebar)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let path = model.file?.path {
                    Menu {
                        Button { UIPasteboard.general.string = path } label: { Label("Copy Path", systemImage: "doc.on.doc") }
                    } label: {
                        SheetTitle(title: ChangesCopy.name(DirPath.name(path)), detail: ChangesCopy.name(ChangedFileRow.folder(path)), theme: theme)
                    }
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                step(-1, "Previous File", "chevron.up")
                step(1, "Next File", "chevron.down")
            }
        }
    }

    @ViewBuilder
    private func content(_ diff: FileDiff) -> some View {
        let facts = ChangesCopy.facts(diff)
        if diff.diff.lines.isEmpty {
            StatusLine(glyph: "doc", text: facts.joined(separator: "\n"), theme: theme)
        } else {
            ForEach(facts + (diff.diff.isComplete ? [] : [ChangesCopy.cut]), id: \.self) { fact in
                Text(fact)
                    .font(.footnote)
                    .foregroundStyle(theme.chrome.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            DiffView(model: model, diff: diff, notes: notes(diff), selection: model.selection, theme: theme, fontSize: fontSize)
        }
    }

    @ViewBuilder
    private func problem(_ p: ChangesProblem) -> some View {
        let text = ChangesCopy.problem(p, computer: model.computer)
        switch p {
        case .computer(.gone): StatusLine(glyph: "checkmark", text: text, theme: theme)
        case .moved: StatusLine(glyph: "folder", text: text, theme: theme)
        default: StatusLine(glyph: "exclamationmark.triangle", text: text, theme: theme, button: ("Try Again", { retry() }))
        }
    }

    private func notes(_ diff: FileDiff) -> [DiffNote] {
        guard let file = model.file else { return [] }
        return model.comments(on: file).compactMap { e in
            e.comment.rows(in: diff.diff).map { DiffNote(id: e.id, row: $0.upperBound, text: e.comment.text) }
        }
    }

    private func retry() {
        if let file = model.file { model.open(file) }
    }

    private func step(_ n: Int, _ title: String, _ symbol: String) -> some View {
        let file = model.neighbor(n)
        return Button { if let file { model.open(file) } } label: { Label(title, systemImage: symbol) }
            .disabled(file == nil)
    }
}

/// `DiffTable` in the sheet.
private struct DiffView: UIViewRepresentable {
    let model: ChangesModel
    let diff: FileDiff
    let notes: [DiffNote]
    let selection: ClosedRange<Int>?
    let theme: TermTheme
    let fontSize: CGFloat

    @MainActor
    final class Coordinator: NSObject {
        var shown: FileDiff?
        var theme: TermTheme?
        var fontSize: CGFloat = 0
        /// Where the user was in each file of this visit.
        var places: [Data: DiffPlace] = [:]
        var refresh: (() -> Void)?

        @objc func pulled() { refresh?() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> DiffTable {
        let view = DiffTable(theme: theme, fontSize: fontSize)
        let pull = UIRefreshControl()
        pull.addTarget(context.coordinator, action: #selector(Coordinator.pulled), for: .valueChanged)
        view.table.refreshControl = pull
        view.onSelect = { [weak model, weak view] rows in
            model?.select(rows)
            view?.select(model?.selection)
        }
        view.onNote = { [weak model] in model?.edit($0) }
        return view
    }

    func updateUIView(_ view: DiffTable, context: Context) {
        let c = context.coordinator
        c.refresh = { [weak model] in if let model, let file = model.file { model.open(file) } }
        if c.theme != theme || c.fontSize != fontSize {
            view.apply(theme: theme, fontSize: fontSize)
            (c.theme, c.fontSize) = (theme, fontSize)
        }
        if c.shown != diff {
            if let old = c.shown { c.places[ChangedFile.key(old.path)] = view.place }
            c.shown = diff
            view.show(diff.diff, notes: notes, at: c.places[ChangedFile.key(diff.path)])
        } else {
            view.show(notes: notes)
        }
        view.select(selection)
        if model.filePhase != .loading, let pull = view.table.refreshControl, pull.isRefreshing { pull.endRefreshing() }
    }
}

/// A title with a quieter line under it.
struct SheetTitle: View {
    let title: String
    let detail: String
    /// The computer it is on, said after the detail. It keeps its room, and the detail gives way.
    var computer: String?
    let theme: TermTheme

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.headline).foregroundStyle(theme.fg).lineLimit(1).truncationMode(.middle)
            if let computer {
                HStack(spacing: 0) {
                    if !detail.isEmpty { Text(verbatim: detail) }
                    Text(verbatim: detail.isEmpty ? computer : "\u{a0}on \(computer)").layoutPriority(1)
                }
                .font(.caption).foregroundStyle(theme.chrome.secondary).lineLimit(1).truncationMode(.tail)
            } else if !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(theme.chrome.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// What went wrong, above what was read before.
private struct ProblemLine: View {
    let problem: ChangesProblem
    let model: ChangesModel
    let theme: TermTheme
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(ChangesCopy.problem(problem, computer: model.computer)).foregroundStyle(theme.chrome.secondary)
            Spacer(minLength: 12)
            Button("Try Again", action: retry)
        }
        .font(.footnote)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// An answer that comes at once shows no spinner.
struct SlowSpinner: View {
    @State private var slow = false

    var body: some View {
        ProgressView()
            .opacity(slow ? 1 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task {
                try? await Task.sleep(for: .milliseconds(400))
                slow = true
            }
    }
}

/// A file in the list: its name, its folder, and what happened to it.
struct ChangedFileRow: View {
    let file: ChangedFile
    let comments: Int
    let theme: TermTheme

    static func folder(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }

    var body: some View {
        let folder = Self.folder(file.path)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(ChangesCopy.name(DirPath.name(file.path))).foregroundStyle(theme.fg).lineLimit(1).truncationMode(.middle)
                if !folder.isEmpty {
                    Text(ChangesCopy.name(folder)).font(.footnote).foregroundStyle(theme.chrome.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 8)
            if comments > 0 {
                Label("\(comments)", systemImage: "text.bubble").font(.footnote).foregroundStyle(theme.accent).labelStyle(.titleAndIcon)
            }
            VStack(alignment: .trailing, spacing: 2) {
                if file.added != nil || file.removed != nil {
                    HStack(spacing: 6) {
                        if let n = file.added, n > 0 { Text("+\(n)").foregroundStyle(theme.chrome.done) }
                        if let n = file.removed, n > 0 { Text("−\(n)").foregroundStyle(theme.chrome.error) }
                    }
                    .font(.footnote.monospacedDigit())
                }
                if let word = ChangesCopy.word(file) { Text(word).font(.caption).foregroundStyle(theme.chrome.secondary) }
            }
            .lineLimit(1)
            .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { Rectangle().fill(theme.chrome.divider).frame(height: 1).padding(.leading, 16) }
        .contentShape(Rectangle())
    }
}
