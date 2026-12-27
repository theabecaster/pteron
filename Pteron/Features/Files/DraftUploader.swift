import Foundation
import RexKit

/// Brings a draft's files to the pane's computer while its Compose is open, so Send has their
/// paths (docs/terminal.md, Compose). One file at a time: first each is prepared as any file sent
/// from here is (`ImagePrep`), then uploaded. It only ever changes what the draft knows of its
/// files. It never sends, and never types into the pane.
@MainActor
final class DraftUploader {
    enum Route: Equatable {
        /// Through an fs block: the files land, and nothing is typed.
        case upload
        /// The computer only takes files that it types the path of (`PaneFiles.sendAsFiles`): each
        /// goes with a tap of its own.
        case insert
    }

    /// The pane's slot now.
    var slot: () -> ComposeSlot? = { nil }
    /// How files go to the pane's computer; nil while it is offline or that isn't known.
    var route: () -> Route? = { nil }
    /// Uploads a file and returns its path there.
    var upload: @MainActor (_ file: URL, _ name: String, _ job: Job, _ progress: @escaping @MainActor (Double) -> Void) async throws -> String = { _, _, _, _ in
        throw RexError.local("no upload")
    }
    var prepare: @Sendable (StagedFile, _ root: URL) -> ImagePrep.Result = { ImagePrep.prepare($0, in: $1) }
    var expensive: @MainActor () async -> Bool = { await FileStaging.networkIsExpensive() }
    var now: () -> Date = { Date() }
    /// What the capsule says may have changed.
    var onChange: (() -> Void)?

    /// One file on its way.
    final class Job {
        fileprivate(set) var file: UUID
        private(set) var cancelled = false
        /// Stops what runs now.
        var stop: (() -> Void)?

        init(file: UUID) { self.file = file }

        func cancel() {
            cancelled = true
            stop?()
        }
    }

    private var job: Job?
    /// Of the file on its way: 0 to 100.
    private var percent: Int?
    private var failed: Set<UUID> = []
    /// Files that wait for a yes to go on a cellular network, and those that have it.
    private var held: Set<UUID> = []
    private var allowed: Set<UUID> = []

    /// Does what is next, if anything is and it can be done now. Called whenever the draft, the
    /// connection or the pane's place on screen changed.
    func poke() {
        guard let slot = slot() else { return }
        let files = slot.draft.files
        // Taken out of the draft, or the draft is gone.
        if let job, !files.contains(where: { $0.id == job.file }) { cancel() }
        guard job == nil, slot.open, let route = route() else { return }
        let next = files.first { !$0.prepared && !failed.contains($0.id) }
            ?? (route == .upload ? files.first { wantsUpload($0) } : nil)
        guard let next else { return }
        let job = Job(file: next.id)
        self.job = job
        percent = nil
        Task {
            if next.prepared { await send(next, files, job, slot) } else { await prepare(next, job, slot) }
            guard self.job === job else { return }
            self.job = nil
            // Shows it, and goes on with the next.
            onChange?()
        }
    }

    /// Stops the file on its way. It goes again from the start at the next `poke`.
    func cancel() {
        job?.cancel()
        job = nil
    }

    private func wantsUpload(_ f: DraftFile) -> Bool {
        !f.isUploaded(at: now()) && !f.locationKept && !failed.contains(f.id) && !held.contains(f.id)
    }

    private func prepare(_ f: DraftFile, _ job: Job, _ slot: ComposeSlot) async {
        // Everything made here is in one folder, which goes with the work however that ends.
        let url = slot.url(of: f), root = slot.folder, prepare = self.prepare
        let work = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { FileStaging.remove(work) }
        // From a copy: the one the saved draft names stays until the draft names another.
        let result = await Task.detached(priority: .userInitiated) { () -> ImagePrep.Result? in
            (try? FileStaging.stage(copying: url, as: f.name, in: work)).map { prepare($0, work) }
        }.value
        guard !job.cancelled, slot.draft.files.contains(where: { $0.id == f.id }) else { return }
        guard let result, var new = DraftFile(result.file) else {
            failed.insert(f.id)
            return
        }
        // Out of that folder in the turn the draft names it.
        do {
            try FileManager.default.moveItem(at: result.file.url.deletingLastPathComponent(),
                                             to: root.appendingPathComponent(new.id.uuidString, isDirectory: true))
        } catch {
            failed.insert(f.id)
            return
        }
        new.prepared = true
        new.original = f.id
        if case .locationKept = result { new.locationKept = true }
        job.file = new.id
        slot.change(file: f.id) { $0 = new }
    }

    private func send(_ f: DraftFile, _ files: [DraftFile], _ job: Job, _ slot: ComposeSlot) async {
        let left = files.filter { !$0.isUploaded(at: now()) }.reduce(Int64(0)) { $0 + $1.size }
        if left > SendTarget.expensiveLimit, !allowed.contains(f.id), await expensive() {
            if !job.cancelled { held.formUnion(files.map(\.id)) }
            return
        }
        guard !job.cancelled else { return }
        let background = BackgroundTask(name: "Upload files") { [weak self] in
            // Out of background time: it stops, and says so when the person is back.
            guard let self, self.job === job else { return }
            self.failed.insert(f.id)
            self.cancel()
            self.onChange?()
        }
        defer { background.end() }
        do {
            let path = try await upload(slot.url(of: f), f.name, job) { [weak self] fraction in
                guard let self, self.job === job else { return }
                let p = Int(min(max(fraction, 0), 1) * 100)
                guard p != self.percent else { return }
                self.percent = p
                self.onChange?()
            }
            guard !job.cancelled else { return }
            let at = now()
            slot.change(file: f.id) {
                $0.remotePath = path
                $0.uploadedAt = at
            }
        } catch {
            // Offline: it goes when the computer is back. Else the person decides.
            if !job.cancelled, route() != nil { failed.insert(f.id) }
        }
    }

    // MARK: What the person taps

    func tryAgain() {
        failed = []
        onChange?()
    }

    func allowCellular() {
        allowed.formUnion(held)
        held = []
        onChange?()
    }

    /// Every file is on the computer, or there is none.
    func isReady(_ files: [DraftFile]) -> Bool { files.allSatisfy { $0.isUploaded(at: now()) } }

    // MARK: What the card shows

    func capsule(for files: [DraftFile]) -> DraftCapsule? {
        guard !files.isEmpty else { return nil }
        let what = SendTarget.what(files.map(\.name))
        func capsule(_ title: String, _ tap: DraftCapsule.Tap? = nil, ready: Bool = false) -> DraftCapsule {
            DraftCapsule(title: title, tap: tap, ready: ready, files: files.map { .init(id: $0.id, name: $0.name) })
        }
        let left = files.filter { !$0.isUploaded(at: now()) }
        if left.isEmpty { return capsule(what, ready: true) }
        if let f = left.first(where: \.locationKept) { return capsule("Send with Location…", .location(f.id)) }
        if left.contains(where: { failed.contains($0.id) }) { return capsule("Try Again", .tryAgain) }
        if left.contains(where: { held.contains($0.id) }) {
            return capsule("Upload \(SendTarget.size(left.reduce(0) { $0 + $1.size })) on Cellular", .cellular)
        }
        if route() == .insert, let f = left.first(where: \.prepared) { return capsule("Insert \(f.name)", .insert(f.id)) }
        guard job != nil, let percent else { return capsule("\(what) · Waiting") }
        return capsule("\(what) · \(((files.count - left.count) * 100 + percent) / files.count)%")
    }
}

/// A draft's files as the card shows them: one capsule.
struct DraftCapsule: Equatable {
    /// What a tap on it does, where it does something.
    enum Tap: Equatable {
        case location(UUID), tryAgain, cellular, insert(UUID)
    }

    struct File: Equatable {
        var id: UUID
        var name: String
    }

    var title: String
    var tap: Tap?
    /// Send may go.
    var ready: Bool
    var files: [File]
}
