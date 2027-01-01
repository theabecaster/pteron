import GlanceModel
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import RexKit

/// What a pane's files offer by name: the attach menu's browse rows, the keymap's four actions
/// (`pane.go_to_directory`, `pane.insert_path`, `pane.insert_file`, `pane.insert_photo`) and
/// anything else that lists commands for a pane.
enum FilesCommand: String, CaseIterable, Sendable {
    case browse, insertPath, insertFile, insertPhoto

    /// The Rex action a key is bound to.
    var action: String {
        switch self {
        case .browse: return "pane.go_to_directory"
        case .insertPath: return "pane.insert_path"
        case .insertFile: return "pane.insert_file"
        case .insertPhoto: return "pane.insert_photo"
        }
    }

    static func forAction(_ name: String) -> FilesCommand? { allCases.first { $0.action == name } }

    /// As a menu names it.
    var title: String {
        switch self {
        case .browse: return "Browse Files…"
        case .insertPath: return "Insert Path…"
        case .insertFile: return "Insert File…"
        case .insertPhoto: return "Insert Photo…"
        }
    }

    var symbol: String {
        switch self {
        case .browse: return "folder"
        case .insertPath: return "text.insert"
        case .insertFile: return "doc"
        case .insertPhoto: return "photo"
        }
    }

    /// Words the palette also finds the row by, so "attach" or "screenshot" leads to sending one.
    var keywords: String { "image photo picture screenshot attach upload file send" }

    /// The file method the pane's host must have.
    var needs: FileMethod {
        switch self {
        case .browse, .insertPath: return .listDir
        case .insertFile, .insertPhoto: return .upload
        }
    }
}

/// The paths last inserted, newest first, per server and host.
enum PathRecents {
    static let limit = 8

    static func key(server: UUID, host: String?) -> String { server.uuidString + "|" + (host ?? "") }

    /// `path` at the front of its list, once; lists of servers that are no longer saved go.
    static func adding(_ path: String, key: String, to all: [String: [String]], servers: [UUID],
                       limit: Int = PathRecents.limit) -> [String: [String]] {
        let kept = Set(servers.map(\.uuidString))
        var out = all.filter { kept.contains(String($0.key.prefix(36))) || $0.key == key }
        out[key] = Array(([path] + (out[key] ?? []).filter { $0 != path }).prefix(limit))
        return out
    }
}

/// Files for one pane: the attach menu, Paste of an image or a file, the send, the file browser
/// and Insert Path. Everything sent lands on the pane's computer and its path is typed into the
/// pane, so every send starts from an explicit action and its notice says where it went.
@MainActor
final class PaneFiles {
    let server: ServerConnection
    /// The session the pane is in now (`TerminalHost.moved`).
    var sessionID: String { didSet { sender.sessionID = sessionID } }
    let blockID: String
    /// The pane's view: pickers, the browser and questions show over it.
    weak var view: UIView?
    /// Called when what the pane's host can do with files may have changed.
    var onSupportChanged: (() -> Void)?
    /// Writes text into the pane as a paste does (`TerminalHost.paste`).
    var insertText: ((String) -> Void)?
    /// Called as a question about text is shown, with how the program takes it. What it returns writes
    /// the text after a yes, only while the pane is still the one the person was asked about.
    var insertAfterQuestion: ((PathInsert.Decision) -> (String) -> Void)?
    /// The pane as it is now: whether its screen is current, and what says later why input meant for
    /// this moment can't go any more, nil while it can (`TerminalHost.changed`).
    var moment: (() -> (isCurrent: Bool, changed: @MainActor () -> String?))?
    /// Counts `close()`.
    private var closes = 0
    /// Runs its argument once the pane's stream has caught up: at once when it is current.
    var whenCurrent: ((@escaping @MainActor () -> Void) -> Void)?
    /// The tab's saved text (`TerminalHost.underSaved`) or an early picture lies over the pane: nothing is
    /// sent to it. The catch-up fence alone doesn't count: a large upload makes a slow link's pong
    /// late, which raises it, and the upload would end for that. A new send waits for it (`whenCurrent`).
    var isBehind: () -> Bool = { false } { didSet { sender.isBehind = isBehind } }
    /// True, and the person is told, while they see something else than the pane's live screen, or another one
    /// than `since`: nothing is picked, pasted, dropped or sent for it now (`TerminalHost.refusesUnseen`).
    var refusesUnseen: (_ since: Int?) -> Bool = { _ in false }
    /// Which screen the person has in front of them (`GhosttyInputState.screens`).
    var screen: () -> Int = { 0 }
    /// The pane is parked: it has no fence to wait for, and nobody sees what a send would type.
    var isParked: () -> Bool = { false }
    /// How long a send waits for that before it is given up, and the wait itself (tests skip it).
    var currentWait: Duration = .seconds(10)
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// What waits for the pane to be current, and what its notice's Try Again does if it doesn't go.
    private var waiting: (id: Int, hold: SendHold, again: @MainActor ([Outgoing]) -> Void)?
    private var waitSerial = 0
    /// Whether the pane's program asked for bracketed paste.
    var bracketedPaste: () -> Bool = { false }
    /// Asks before an insert into a program that didn't ask for text. Nil: an alert. Tests put
    /// their own here.
    var confirmInsert: ((_ title: String, _ text: String, _ answer: @escaping @MainActor (Bool) -> Void) -> Void)?
    /// Notes who holds the pane's keyboard, and gives what hands it back (`TerminalHost.lendKeyboard`).
    var lendKeyboard: (() -> @MainActor () -> Void)?

    private let sender: FileSender
    private let opener: FileOpener
    private let lister: DirLister
    /// Internal for tests.
    let picker = AttachPicker()
    private var drop: PaneDrop?
    private var probing: Set<FileMethod> = []
    /// The creator list usually answers without a call: probes wait this long for it.
    static let creatorWait: Duration = .seconds(3)
    private var creatorWaitOver = false
    private var creatorWaitSerial = -1
    /// The browser, while it is up.
    private(set) weak var browser: UIViewController?
    private(set) weak var browserModel: BrowserModel?

    /// Turns each picked, pasted or dropped file into what is sent (`ImagePrep`). It runs off the
    /// main thread, as it may read a large photo. Tests put their own here.
    var prepare: @Sendable (StagedFile) -> ImagePrep.Result {
        get { picker.prepare }
        set { picker.prepare = newValue }
    }

    init(server: ServerConnection, sessionID: String, blockID: String) {
        self.server = server
        self.sessionID = sessionID
        self.blockID = blockID
        sender = FileSender(control: server.control, sessionID: sessionID, blockID: blockID)
        opener = FileOpener(control: server.control, sessionID: sessionID, blockID: blockID)
        lister = DirLister(control: server.control, sessionID: sessionID, blockID: blockID)
        sender.target = { [weak self] in self?.target ?? "this computer" }
        sender.computer = { [weak self] in self?.machineName ?? "this computer" }
        sender.sendAgain = { [weak self] files in self?.sendAsFiles(files) }
        sender.sendTreeAgain = { [weak self] items in
            if let self { self.sendTree(items) } else { Outgoing.release(items) }
        }
        picker.screen = { [weak self] in self?.screen() ?? 0 }
        picker.onPicked = { [weak self] files, screen in self?.send(files, at: screen) }
        picker.onPickedInPlace = { [weak self] urls, screen in
            guard let self else { return Outgoing.release(urls) }
            self.send(urls, staged: [], at: screen)
        }
        let withFsBlock: (_ body: @escaping @MainActor (String, @escaping FsOpen) async throws -> Void) async throws -> Void = {
            [weak self, weak server] body in
            guard let self, let server, let keeper = server.treeBlocks else { throw RexError.local("no fs block") }
            try await keeper.with(server, session: self.sessionID) { blockID in
                let tunnels = server.makeTunnelSession()
                defer { tunnels?.invalidate() }
                try await body(blockID) { ticket in try await server.openTunnel(ticket: ticket, in: tunnels) }
            }
        }
        sender.withFsBlock = withFsBlock
        opener.withFsBlock = withFsBlock
        prepare = { ImagePrep.prepare($0) }
        opener.onFolder = { [weak self] path in self?.browse(.browse, at: path) ?? false }
        watchSupport()
    }

    // MARK: Support

    private var block: BlockInfo? { server.blockInfo(session: sessionID, block: blockID) }

    /// What the pane's host can do with files, each method on its own; nil while not known.
    var support: FileSupport { server.fileSupport(host: block?.hostID) }

    /// The pane's computer takes folders, and several items in one stream (`SendRoute`).
    var takesFolders: Bool { support.upload == true && server.takesTrees("upload_begin", block: block) }

    /// The pane's computer sends folders: Share and Save to Files on a folder in the browser.
    var savesFolders: Bool { server.takesTrees("download_begin", block: block) }

    /// The attach key shows where there is something behind it: sending, or browsing.
    var showsAttachKey: Bool {
        let s = support
        return s.upload == true || s.listDir == true
    }

    /// Follows the server's capabilities, so the attach key and its rows come and go when the
    /// answer does (a creator list that arrives, a reconnect to another server version).
    private func watchSupport() {
        withObservationTracking {
            _ = support
            _ = server.phase
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watchSupport()
                self.onSupportChanged?()
            }
        }
    }

    /// Asks the server for each method nobody has an answer for, each on its own. The creator
    /// list answers first when it can; a probe that gave no answer is asked again as
    /// `ServerCapabilities.shouldProbe` allows (once more per connection, a minute later).
    /// Returns the methods it started asking about now.
    @discardableResult
    func checkSupport() -> Set<FileMethod> {
        guard server.phase == .online, let block else { return [] }
        let host = block.hostID
        let caps = server.capabilities
        let serial = server.connectionSerial
        if case .unknown = caps.creators, !(creatorWaitOver && creatorWaitSerial == serial) {
            // The list is on its way. If it never comes, ask anyway.
            guard creatorWaitSerial != serial else { return [] }
            creatorWaitSerial = serial
            creatorWaitOver = false
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.creatorWait)
                guard let self, self.creatorWaitSerial == serial else { return }
                self.creatorWaitOver = true
                self.checkSupport()
            }
            return []
        }
        let remote = !server.isLocal(block)
        var asked: Set<FileMethod> = []
        for method in FileMethod.allCases where server.has(method, host: host) == nil && !probing.contains(method)
            && caps.shouldProbe(method: method.full, host: host) {
            probing.insert(method)
            asked.insert(method)
            Task { @MainActor in
                let answer = await FileProbe.ask(method, control: self.server.control, sessionID: self.sessionID,
                                                 blockID: self.blockID, remote: remote)
                self.probing.remove(method)
                self.server.capabilities.record(method: method.full, host: host, answer, serial: serial)
            }
        }
        return asked
    }

    // MARK: Destination

    /// The agent working in the pane, else the pane's computer.
    var target: String {
        SendTarget.name(agent: server.meta[blockID]?.agentKind, machine: machine)
    }

    private var machineName: String { machine ?? "this computer" }

    private var machine: String? {
        if let host = block?.hostID, let label = server.hosts.first(where: { $0.id == host })?.label { return label }
        return server.config.name
    }

    // MARK: Menu

    /// One row of the attach menu. The attach key draws the rows as a `UIMenu` (`menu()`), the
    /// pane menu's Attach as SwiftUI (`AttachMenuItem`): one list, so the two never differ.
    struct Row {
        var title: String
        var symbol: String
        /// A submenu's rows; nil for a row that runs.
        var children: [Row]?
        var run: @MainActor () -> Void

        init(title: String, symbol: String, children: [Row]? = nil, run: @escaping @MainActor () -> Void = {}) {
            self.title = title
            self.symbol = symbol
            self.children = children
            self.run = run
        }
    }

    /// A group of rows, drawn with a divider before the next. No title: the menu has none.
    struct Section {
        var rows: [Row]
    }

    /// The attach menu's rows, read when it opens so Paste Image is current. One short list of what
    /// sends from the phone, where the host takes uploads: Paste Image (when the clipboard holds
    /// one), Photos, Camera (where the device has one), Files. Then, after a divider and where the
    /// host lists folders, one row for the computer's own files: Browse Files… and Insert Path….
    /// Where the files go is said by the send's notice, not here.
    func sections() -> [Section] {
        var sections: [Section] = []
        if support.upload == true { sections.append(Section(rows: sendRows())) }
        let browse = [FilesCommand.browse, .insertPath].filter(offers).map { c in
            Row(title: c.title, symbol: c.symbol) { [weak self] in self?.run(c) }
        }
        if !browse.isEmpty {
            sections.append(Section(rows: [Row(title: Self.computerFilesTitle(machine), symbol: "desktopcomputer", children: browse)]))
        }
        return sections
    }

    /// The row for the computer's files: "Files on studio".
    nonisolated static func computerFilesTitle(_ machine: String?) -> String {
        let name = machine?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "Files on " + (name.isEmpty ? "the computer" : name)
    }

    /// The attach key's menu.
    func menu() -> UIMenu {
        UIMenu(children: sections().map { s in UIMenu(options: .displayInline, children: s.rows.map(Self.element)) })
    }

    private static func element(_ r: Row) -> UIMenuElement {
        let image = UIImage(systemName: r.symbol)
        if let children = r.children { return UIMenu(title: r.title, image: image, children: children.map(element)) }
        return UIAction(title: r.title, image: image) { _ in r.run() }
    }

    private func sendRows() -> [Row] {
        var rows: [Row] = []
        if let title = pasteFileTitle {
            rows.append(Row(title: title, symbol: "doc.on.clipboard") { [weak self] in self?.pasteFiles() })
        }
        rows.append(Row(title: FilesCommand.insertPhoto.title, symbol: "photo") { [weak self] in self?.pickPhotos() })
        if AttachPicker.cameraAvailable {
            rows.append(Row(title: "Camera", symbol: "camera") { [weak self] in
                guard let self, let view = self.view, !self.refusesUnseen(nil) else { return }
                self.picker.takePhoto(over: view)
            })
        }
        rows.append(Row(title: FilesCommand.insertFile.title, symbol: "folder") { [weak self] in self?.pickFiles() })
        return rows
    }

    /// "Paste Image" or "Paste File" where the clipboard holds one and the host takes uploads,
    /// else nil. It checks the clipboard's types only, which asks nothing of the user; the
    /// clipboard is read when the row is picked (`pasteFiles`).
    var pasteFileTitle: String? {
        let b = UIPasteboard.general
        return ClipboardChoice.pasteFileTitle(hasImage: b.hasImages, hasFiles: Self.hasFiles(b), canSend: support.upload == true)
    }

    /// The Photos picker. Its pick is sent to the pane, prepared (`ImagePrep`).
    func pickPhotos() {
        guard support.upload == true, let view, !refusesUnseen(nil) else { return }
        picker.pickPhotos(over: view)
    }

    /// The Files picker. Its pick is sent to the pane as it is.
    func pickFiles() {
        guard support.upload == true, let view, !refusesUnseen(nil) else { return }
        picker.pickFiles(over: view, folders: takesFolders)
    }

    // MARK: Commands

    /// Whether a command applies to this pane now: its host has the method, and for Insert Path
    /// the pane's program is one a path can be written to.
    func offers(_ command: FilesCommand) -> Bool {
        server.offers(command, host: block?.hostID, block: blockID)
    }

    /// Runs a command, from the attach menu or a bound key. Nothing happens where it doesn't apply.
    func run(_ command: FilesCommand) {
        guard offers(command) else { return }
        switch command {
        case .browse: browse(.browse)
        case .insertPath: browse(.insert)
        case .insertFile: pickFiles()
        case .insertPhoto: pickPhotos()
        }
    }

    // MARK: Paste

    /// What Paste does now. Text always pastes as text; only a clipboard without text sends.
    var pasteChoice: ClipboardChoice {
        let b = UIPasteboard.general
        return ClipboardChoice.paste(hasText: b.hasStrings, hasImage: b.hasImages, hasFiles: Self.hasFiles(b),
                                     canSend: support.upload == true)
    }

    static func hasFiles(_ b: UIPasteboard) -> Bool { b.types.contains(UTType.fileURL.identifier) }

    /// Sends what the clipboard holds as files: copied files, or else an image.
    func pasteFiles() {
        send(providers: UIPasteboard.general.itemProviders, unnamed: "Pasted Image", empty: "Nothing on the clipboard to send.")
    }

    /// Sends the items of a paste or a drop as one batch, prepared as picked photos are.
    func send(providers: [NSItemProvider], unnamed: String, empty: String) {
        guard !refusesUnseen(nil) else { return }
        let prepare = picker.prepare, screen = self.screen()
        let folders = takesFolders
        Task { @MainActor in
            var files: [ImagePrep.Result] = []
            var trees: [Outgoing] = []
            for p in providers {
                if folders, let folder = await Self.loadFolder(p) {
                    trees.append(folder)
                } else if let f = await Self.load(p, unnamed: unnamed) {
                    files.append(await Task.detached { prepare(f) }.value)
                }
            }
            if files.isEmpty, trees.isEmpty { Notice.shared.show(empty) } else { self.send(files, folders: trees, at: screen) }
        }
    }

    /// A folder among a drop's or a paste's items, as a copy the app owns; nil for anything else.
    static func loadFolder(_ p: NSItemProvider) async -> Outgoing? {
        guard let type = p.registeredContentTypes.first(where: { $0.conforms(to: .directory) }) else { return nil }
        let suggested = p.suggestedName
        return await withCheckedContinuation { (c: CheckedContinuation<Outgoing?, Never>) in
            _ = p.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                // The system's copy goes when this returns: it is moved in first.
                guard let url else { return c.resume(returning: nil) }
                c.resume(returning: try? FileStaging.stageFolder(moving: url, as: suggested ?? url.lastPathComponent))
            }
        }
    }

    /// An item as a staged file: a file keeps its name; an image without one gets a readable one
    /// ("Pasted Image 2026-11-17 17.31.png").
    static func load(_ p: NSItemProvider, unnamed: String) async -> StagedFile? {
        guard let type = FileItemType.pick(p.registeredContentTypes,
                                           fileBacked: p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)) else { return nil }
        let suggested = p.suggestedName
        return await withCheckedContinuation { (c: CheckedContinuation<StagedFile?, Never>) in
            _ = p.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                guard let url else { return c.resume(returning: nil) }
                let ext = url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "bin") : url.pathExtension
                let name = suggested.map { $0.lowercased().hasSuffix("." + ext.lowercased()) ? $0 : $0 + "." + ext }
                    ?? UploadName.stamped(unnamed, at: Date(), ext: ext)
                c.resume(returning: try? FileStaging.stage(copying: url, as: name))
            }
        }
    }

    // MARK: Open

    /// The pane let go of its stream (closed, or long off screen): stop a download and drop its copy.
    func close() {
        closes += 1
        opener.close()
        drafts.cancel()
        notSent()
    }

    /// Whether the pane's host can send files here: Open, Preview, Share and Save.
    var canOpen: Bool { support.download == true }

    /// The path selected text names, where the server can send files; the edit menu offers Open for it.
    func openablePath(in selection: String) -> String? {
        guard canOpen else { return nil }
        return PathGuess.path(in: selection)
    }

    /// Opens the file `selection` names, from the pane's computer, in Quick Look.
    func open(selection: String) {
        guard let path = openablePath(in: selection) else { return }
        opener.open(path, machine: machineName, over: view)
    }

    /// Lets files from other apps be dropped on `view`, the pane.
    func installDrop(on view: UIView) {
        guard drop == nil else { return }
        drop = PaneDrop(files: self, view: view)
    }

    // MARK: Send

    /// Sends prepared files. An image whose location couldn't be removed goes only if the user
    /// says so; without a yes it is left out. `screen`: the one they were picked at, if that was before now.
    func send(_ results: [ImagePrep.Result], folders: [Outgoing] = [], at screen: Int? = nil) {
        let ready = results.compactMap { if case .ready(let f) = $0 { f } else { nil } }
        let kept = results.compactMap { if case .locationKept(let f) = $0 { f } else { nil } }
        guard !kept.isEmpty else { return send(ready, folders: folders, at: screen) }
        guard let view else {
            FileStaging.discard(kept)
            return send(ready, folders: folders, at: screen)
        }
        let what = kept.count == 1 ? kept[0].name : "\(kept.count) images"
        TerminalPrompt.ask(over: view, title: "Couldn't remove location. Send anyway?",
                           message: "\(what) would go with its location and other details.",
                           confirm: "Send Anyway") { [weak self] yes in
            if !yes { FileStaging.discard(kept) }
            let files = yes ? results.map(\.file) : ready
            guard let self else { return Outgoing.release(folders) }
            if !files.isEmpty || !folders.isEmpty { self.send(files, folders: folders, at: screen) }
        }
    }

    /// Sends staged files and folders. A single file goes as it always has; a folder, several
    /// items or a file larger than a terminal takes go as one archive where the pane's computer
    /// takes folders (`SendRoute`).
    func send(_ files: [StagedFile], folders: [Outgoing] = [], at screen: Int? = nil) {
        let largest = files.map(\.size).max() ?? 0
        let route = SendRoute.pick(count: files.count + folders.count, folders: !folders.isEmpty, largest: largest, trees: takesFolders)
        guard route == .files else { return send(files.map(Outgoing.init) + folders, staged: [], at: screen) }
        if !folders.isEmpty {
            Outgoing.release(folders)
            Notice.shared.show(Messages.updateRex(machineName, to: "send folders"))
            if files.isEmpty { return }
        }
        sendAsFiles(files, at: screen)
    }

    /// Sends items picked in Files (read where they are) together with staged ones, by
    /// `SendRoute`: a single file is copied in and sent as files always are.
    func send(_ items: [Outgoing], staged: [StagedFile], at screen: Int? = nil) {
        let all = items + staged.map(Outgoing.init), screen = screen ?? self.screen()
        guard !all.isEmpty else { return }
        Task { @MainActor in
            let sizes = await Task.detached(priority: .userInitiated) { () -> [Int64] in
                all.map { (try? $0.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0 }
            }.value
            let route = SendRoute.pick(count: all.count, folders: all.contains(where: \.isFolder), largest: sizes.max() ?? 0,
                                       trees: self.takesFolders)
            if route == .tree { return self.sendTree(all, at: screen) }
            // Plain files where the computer takes no folders: copies, sent as files.
            if all.contains(where: \.isFolder) {
                Notice.shared.show(Messages.updateRex(self.machineName, to: "send folders"))
            }
            let plain = all.filter { !$0.isFolder }
            let files = await Task.detached(priority: .userInitiated) { () -> [StagedFile] in
                plain.compactMap { i in i.owned ? StagedFile(url: i.url, name: i.name, size: Self.size(i.url))
                    : try? FileStaging.stage(copying: i.url, as: i.name) }
            }.value
            // The copies are made: the picker's originals are let go; owned copies travel on.
            Outgoing.release(all.filter { !$0.owned || $0.isFolder })
            if files.count < plain.count { Notice.shared.show("Couldn't read some of the files.") }
            if !files.isEmpty { self.sendAsFiles(files, at: screen) }
        }
    }

    nonisolated static func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0)
    }

    /// One archive through an fs block (`FileSender.sendTree`), then the items' paths are
    /// inserted into the pane as Insert Path writes them.
    func sendTree(_ items: [Outgoing], at screen: Int? = nil) {
        let again: @MainActor ([Outgoing]) -> Void = { [weak self] items in
            if let self { self.sendTree(items) } else { Outgoing.release(items) }
        }
        onceCurrent(items, at: screen, again: again) { [weak self] items in
            guard let self else { return Outgoing.release(items) }
            guard !self.isBehind() else { return self.sayNotSent(items, again: again) }
            self.sender.sendTree(items, over: self.view) { [weak self] paths, done in
                self?.insertSent(paths, done: done)
            }
        }
    }

    /// Writes the paths that just landed into the pane, by `PathInsert`'s rules for the program
    /// there now. Where it takes no path (an ssh in front, a Windows computer), while a message is
    /// being saved, and while the pane isn't current or something lies over it, the notice says where
    /// they are and offers to copy them.
    func insertSent(_ paths: [String], done: String) {
        let decision = insertDecision
        let texts = paths.compactMap { p -> String? in
            if case .success(let t) = PathInsert.text(for: p, cwd: nil, home: "", quoting: decision.quoting) { return t }
            return nil
        }
        let copy = Notice.Action(title: "Copy Path") { UIPasteboard.general.string = paths.joined(separator: " ") }
        guard decision.offered, texts.count == paths.count, !isBehind(), moment?().isCurrent != false,
              !server.control.inputActivity.expects(in: blockID) else {
            return Notice.shared.show(done + ".", style: .neutral, action: copy)
        }
        let text = texts.joined()
        Notice.shared.show(done, style: .neutral)
        if case .ask(let program) = decision {
            let title = PathInsert.question(program: program)
            let insert = insertAfterQuestion?(decision) ?? insertText
            let answer: @MainActor (Bool) -> Void = { yes in if yes { insert?(text) } }
            if let confirmInsert {
                confirmInsert(title, text, answer)
            } else if let view {
                TerminalPrompt.ask(over: view, title: title, message: text, confirm: "Insert", answer: answer)
            }
        } else {
            insertText?(text)
        }
    }

    /// Today's send: one `upload_begin` batch of the pane's terminal, which types the paths.
    func sendAsFiles(_ files: [StagedFile], at screen: Int? = nil) {
        guard support.upload == true else {
            FileStaging.discard(files)
            Notice.shared.show(Messages.updateRex(machineName, to: "send files"))
            return
        }
        onceCurrent(files.map(Outgoing.init), at: screen, again: { [weak self] items in
            if let self { self.send(files) } else { Outgoing.release(items) }
        }, send: { [weak self] items in
            if let self { self.sender.send(files, over: self.view) } else { Outgoing.release(items) }
        })
    }

    /// Sends `items` once the pane is current: the user picked files, not a place on the screen. Until
    /// then they are `waiting`'s, one send at a time; if they don't go, `again` is their Try Again. They go
    /// only to the `screen` they were picked at.
    private func onceCurrent(_ items: [Outgoing], at screen: Int?, again: @escaping @MainActor ([Outgoing]) -> Void,
                             send: @escaping @MainActor ([Outgoing]) -> Void) {
        let screen = screen ?? self.screen()
        guard !isParked(), !refusesUnseen(screen) else { return sayNotSent(items, again: again) }
        guard let whenCurrent else { return send(items) }
        guard waiting == nil else {
            Outgoing.release(items)
            Notice.shared.show("Wait for the files on their way to finish.")
            return
        }
        waitSerial += 1
        let id = waitSerial
        waiting = (id, SendHold(items), again)
        whenCurrent { [weak self] in
            guard let self, let hold = self.waiting?.hold, self.waiting?.id == id else { return }
            self.waiting = nil
            if self.refusesUnseen(screen) { return self.sayNotSent(hold.take(), again: again) }
            send(hold.take())
        }
        guard waiting?.id == id else { return }
        // Not for ever: a pane that stays behind says so, and the user sends again when it is back.
        let wait = currentWait, sleep = self.sleep
        Task { @MainActor [weak self] in
            await sleep(wait)
            guard let self, self.waiting?.id == id else { return }
            self.notSent()
        }
    }

    /// The files that waited for the pane to be current don't go: the pane left the screen,
    /// closed, or stayed behind for `currentWait`. Said as any send that didn't happen, with Try Again.
    private func notSent() {
        guard let w = waiting else { return }
        waiting = nil
        sayNotSent(w.hold.take(), again: w.again)
    }

    private func sayNotSent(_ items: [Outgoing], again: @escaping @MainActor ([Outgoing]) -> Void) {
        Notice.shared.show(Self.notSentText(items.map(\.name)), style: .neutral, action: .tryAgain(items, send: again))
    }

    /// `messageFirst`: a message was being saved, which their paths would have become part of.
    static func notSentText(_ names: [String], messageFirst: Bool = false) -> String {
        "Didn't send \(SendTarget.what(names)): "
            + (messageFirst ? "a message was on its way to this pane. Try again." : "the pane was still reconnecting. Try again in a moment.")
    }

    func cancel() { sender.cancel() }

    // MARK: A draft's files

    /// The files of the pane's draft, on their way while its Compose is open. The host hands it
    /// the slot.
    private(set) lazy var drafts: DraftUploader = {
        let d = DraftUploader()
        d.route = { [weak self] in self?.draftRoute }
        d.upload = { [weak self] file, name, job, progress in
            guard let self else { throw RexError.local("the pane is gone") }
            return try await self.uploadForDraft(file, name: name, job: job, progress: progress)
        }
        return d
    }()

    private var draftRoute: DraftUploader.Route? {
        guard server.phase == .online, block != nil else { return nil }
        if takesFolders { return .upload }
        // Not known yet, or an older Rex that never says: then `checkSupport` stops waiting.
        if case .unknown = server.capabilities.creators, !creatorWaitOver { return nil }
        return support.upload == nil ? nil : .insert
    }

    /// Uploads one file into a new folder under `/tmp`, through an fs block in the session the
    /// pane is in now, and returns its path. Apart from the other sends: no notice, and it doesn't
    /// keep the attach key busy.
    private func uploadForDraft(_ file: URL, name: String, job: DraftUploader.Job,
                                progress: @escaping @MainActor (Double) -> Void) async throws -> String {
        guard let keeper = server.treeBlocks else { throw RexError.local("no fs block") }
        let landing = FileSender.landingName(), server = self.server
        let plan = try await Task.detached(priority: .userInitiated) {
            try TarPlan.build([TarPlan.Root(url: file, name: name)], inside: landing)
        }.value
        let dest = try await inPanesSession { sessionID, begins in
            try await keeper.with(server, session: sessionID) { blockID in
                if job.cancelled { throw FsUploader.Failure.cancelled }
                // The tab moved while the block was made: nothing goes through the session it left.
                try begins()
                let tunnels = server.makeTunnelSession()
                defer { tunnels?.invalidate() }
                let up = FsUploader(control: server.control, sessionID: sessionID, blockID: blockID) { ticket in
                    try await server.openTunnel(ticket: ticket, in: tunnels)
                }
                job.stop = { up.cancel() }
                defer { job.stop = nil }
                return try await up.send(plan, to: ServerConnection.treeLanding) { sent, total in
                    progress(total > 0 ? Double(sent) / Double(total) : 1)
                }
            }
        }
        return dest + "/" + landing + "/" + name
    }

    /// One try of a transfer through a session.
    @MainActor
    private final class Try {
        var begun = false
    }

    /// Runs `body` with the session the pane is in now. It calls `begins` right before anything
    /// goes: where the pane's tab changed sessions by then, or the session it left was gone
    /// already, `body` runs again with the new one.
    func inPanesSession<T>(_ body: @MainActor (_ session: String, _ begins: @escaping @MainActor () throws -> Void) async throws -> T) async throws -> T {
        while true {
            let session = sessionID, this = Try()
            do {
                return try await body(session) {
                    guard self.sessionID == session else { throw RexError.local("the pane moved") }
                    this.begun = true
                }
            } catch {
                guard sessionID != session, !this.begun, error as? FsUploader.Failure != .cancelled else { throw error }
            }
        }
    }

    /// The capsule's Insert, where the computer only takes files that it types the path of: a copy
    /// goes as any file sent to the pane, but once, and the draft's own leaves the draft with it: a
    /// message of its own, on disk before the upload starts. It is one of the draft's again when
    /// nothing of it was typed, and a draft that says so when that isn't known.
    /// It goes only to the program the person saw in front at the tap, looked at again until the
    /// computer is told to type, and to none that runs somewhere else: Rex types the computer's own path.
    /// The upload starts only while the pane is as it was at the tap; it may take minutes, so after that
    /// the program alone counts.
    func insert(_ file: DraftFile, of slot: ComposeSlot) {
        let seen = programShown, moment = self.moment?(), closes = self.closes
        let refusal: @MainActor () -> String? = { [weak self] in
            guard let self else { return Messages.otherProgram }
            if let why = self.refusal(seen, withFiles: true) { return why }
            return seen.name.flatMap { ProcessNames.isRemoteWrapper($0) ? Messages.cantInsert(into: $0) : nil }
        }
        if let why = moment?.isCurrent == false ? Messages.stillReconnecting : refusal() { return Notice.shared.show(why, style: .neutral) }
        guard support.upload == true else { return Notice.shared.show(Messages.updateRex(machineName, to: "send files")) }
        guard let copy = try? FileStaging.stage(copying: slot.url(of: file), as: file.name) else {
            return Notice.shared.show("Couldn't read \(file.name) on this \(DeviceWord.current).")
        }
        guard let message = slot.startSend(file: file.id) else { return FileStaging.discard([copy]) }
        // The copy and the message end well also when the pane is gone by then.
        let stays: @MainActor (String) -> Void = { why in
            FileStaging.discard([copy])
            _ = slot.sendEnded(message, .unsent, joins: true)
            Notice.shared.show(why, style: .neutral)
        }
        let send: @MainActor (Bool) -> Void = { [weak self] saved in
            guard saved else { return stays(Messages.messageNotSaved) }
            guard let self, self.closes == closes else { return stays(Messages.paneChanged) }
            if let why = moment?.changed() ?? refusal() { return stays(why) }
            self.sender.send([copy], over: self.view, for: .init(starts: { [weak self] in
                                                                     self?.closes == closes ? moment?.changed() : Messages.paneChanged
                                                                 }, refusal: refusal,
                                                                 ended: { _ = slot.sendEnded(message, $0, joins: true) }))
        }
        guard slot.kept else { return send(true) }
        Task { send(await slot.secure()) }
    }

    /// The message with its files' paths under it, one a line, as the pane's program takes them.
    /// Nil where it takes none (an ssh in front, a Windows computer): a notice says where they are.
    func message(_ draft: ComposeDraft) -> String? {
        guard !draft.files.isEmpty else { return draft.text }
        let paths = draft.files.compactMap(\.remotePath), decision = insertDecision
        guard decision.offered else {
            let copy = Notice.Action(title: "Copy Path") { UIPasteboard.general.string = paths.joined(separator: " ") }
            Notice.shared.show(SendTarget.done(draft.files.map(\.name), to: machineName) + ".", style: .neutral, action: copy)
            return nil
        }
        var lines: [String] = []
        for p in paths {
            switch PathInsert.text(for: p, cwd: nil, home: "", quoting: decision.quoting) {
            // Without the space it ends with, which is for typing on.
            case .success(let t): lines.append(String(t.dropLast()))
            case .failure(let refusal):
                Notice.shared.show(refusal.message)
                return nil
            }
        }
        return draft.text + DraftInsert.suffix(for: [.text(lines.joined(separator: "\n"))], after: draft.text)
    }

    // MARK: Browse and insert

    /// The program in front as the app shows it, which may be a moment behind.
    var programShown: FrontProgram { FrontProgram(server.meta[blockID]) }

    /// Why nothing may be typed for the program the person saw in front: another is there by the
    /// newest word of it, or, for files, that isn't known now. Nil when it is there. A message of
    /// text alone goes over an exact screen too (the catch-up fence), before all is read again.
    func refusal(_ seen: FrontProgram, withFiles: Bool) -> String? {
        if withFiles, !server.programsKnown { return Messages.stillReconnecting }
        return FrontProgram(server.currentMeta(blockID)) == seen ? nil : Messages.otherProgram
    }

    /// What an insert into this pane would do now (`PathInsert.decide`), by the newest word of
    /// what is in front.
    var insertDecision: PathInsert.Decision {
        // Read for whoever draws from this: what is on its way to the screen isn't observed.
        let shown = server.meta[blockID]
        return PathInsert.decide(foreground: (server.currentMeta(blockID) ?? shown)?.foreground, bracketedPaste: bracketedPaste(),
                          windows: server.platform?.hasPrefix("windows") == true)
    }

    private var recentsKey: String { PathRecents.key(server: server.config.id, host: block?.hostID) }

    /// What the browser may do right now. It reads this each time it draws.
    private var browserFacts: BrowserModel.Facts {
        let s = support
        // Without `list_dir` the listing on screen is only to read: nothing in it is fetched or inserted.
        let lists = s.listDir == true
        return BrowserModel.Facts(canList: lists, canFetch: lists && s.download == true,
                                  canFetchFolders: lists && savesFolders,
                                  insert: lists ? insertDecision : .unavailable,
                                  paneOpen: block != nil && server.meta[blockID]?.exited != true,
                                  online: server.phase == .online)
    }

    /// Shows the file browser over the pane, at `start` (empty: the folder the pane's program is
    /// in). It takes the keyboard as any sheet does and gives it back, when it goes, to whoever
    /// held it: the terminal shown or quiet, nobody, or the pane's find field. False when it
    /// can't show.
    @discardableResult
    func browse(_ mode: BrowserModel.Mode, at start: String = "") -> Bool {
        guard support.listDir == true, browser == nil, let view, var top = view.window?.rootViewController else { return false }
        if mode == .insert, refusesUnseen(nil) { return false }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let prefs = server.prefs, opened = screen()
        let handBack = lendKeyboard?(), place = PanePlace(of: view)
        var source: any DirSource = lister
        #if DEBUG
        source = DelayedFolders.wrap(lister)  // `-filesListDelay` (testing, FilesTest.swift)
        #endif
        let model = BrowserModel(mode: mode, machine: machineName, computer: machine, mac: server.platform?.hasPrefix("darwin") == true,
                                 start: start, source: source, recents: prefs.pathRecents[recentsKey] ?? [],
                                 showHidden: prefs.showHiddenFiles) { [weak self] in
            self?.browserFacts ?? BrowserModel.Facts(canList: false, canFetch: false, paneOpen: false, online: false)
        }
        let sheet = PaneSheet(rootView: PaneBrowser(model: model, prefs: prefs))
        sheet.modalPresentationStyle = .pageSheet
        sheet.sheetPresentationController?.detents = [.large()]
        var insert: String?
        model.onShowHidden = { prefs.showHiddenFiles = $0 }
        model.onCopy = { UIPasteboard.general.string = $0 }
        model.onPreview = { [weak self] path in
            guard let self else { return }
            self.opener.open(path, machine: self.machineName, over: self.view, textHint: true)
        }
        model.onShare = { [weak self] path in
            guard let self else { return }
            self.opener.export(path, machine: self.machineName, to: .share, over: self.view)
        }
        model.onSave = { [weak self] path in
            guard let self else { return }
            self.opener.export(path, machine: self.machineName, to: .files, over: self.view)
        }
        model.onShareFolder = { [weak self] path in
            guard let self else { return }
            self.opener.exportFolder(path, machine: self.machineName, to: .share, over: self.view)
        }
        model.onSaveFolder = { [weak self] path in
            guard let self else { return }
            self.opener.exportFolder(path, machine: self.machineName, to: .files, over: self.view)
        }
        model.onClose = { [weak sheet] in sheet?.dismiss(animated: true) }
        model.onInsert = { [weak sheet] path in
            insert = path
            sheet?.dismiss(animated: true)
        }
        sheet.onGone = { [weak self, weak model] in
            guard let self else { return }
            handBack?()
            // Not at another screen, which came under the browser: the person sees that one first.
            if let path = insert, place.takes(), !self.refusesUnseen(opened) { self.insert(path: path, cwd: model?.cwd, home: model?.current.home ?? "") }
        }
        browser = sheet
        browserModel = model
        top.present(sheet, animated: true)
        return true
    }

    /// Writes a path into the pane: in the form and quoting `PathInsert` gives for the pane's
    /// program as it is now, followed by a space, never by a line end. A program that didn't ask
    /// for text is asked about first.
    func insert(path: String, cwd: String?, home: String) {
        let decision = insertDecision
        guard decision.offered, support.listDir == true else { return }
        switch PathInsert.text(for: path, cwd: cwd, home: home, quoting: decision.quoting) {
        case .failure(let refusal):
            Notice.shared.show(refusal.message)
        case .success(let text):
            let write: @MainActor (((String) -> Void)?) -> Void = { [weak self] insert in
                guard let self else { return }
                insert?(text)
                let prefs = self.server.prefs
                prefs.pathRecents = PathRecents.adding(path, key: self.recentsKey, to: prefs.pathRecents,
                                                       servers: prefs.servers.map(\.id))
            }
            if case .ask(let program) = decision {
                let title = PathInsert.question(program: program)
                let insert = insertAfterQuestion?(decision) ?? insertText
                let answer: @MainActor (Bool) -> Void = { yes in if yes { write(insert) } }
                if let confirmInsert {
                    confirmInsert(title, text, answer)
                } else if let view {
                    TerminalPrompt.ask(over: view, title: title, message: text, confirm: "Insert", answer: answer)
                }
            } else {
                write(insertText)
            }
        }
    }
}

/// A pane's sheet: the browser's, or that of its changes. It says when it has gone, however it
/// went: Done, a swipe down, an insert.
final class PaneSheet<Content: View>: UIHostingController<Content> {
    var onGone: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        let gone = onGone
        onGone = nil
        gone?()
    }
}
