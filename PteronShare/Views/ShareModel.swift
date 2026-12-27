import Foundation
import GlanceModel
import Observation

/// What the share sheet's screen shows. `ShareViewController` fills it.
@MainActor
@Observable
final class ShareModel {
    enum Phase: Equatable {
        /// The item is being copied.
        case loading
        case ready
        case failed(String)
        /// It goes to this agent, whatever is tapped meanwhile. Nil: the person picks one in the app.
        case adding(ShareTargets.Row?), added(ShareTargets.Row?)
    }

    /// The item as its row shows it.
    struct What: Equatable {
        var symbol: String
        var title: String
        var detail: String?

        init(text: String?, link: String?, files: [SharedItem.File]) {
            if let first = files.first {
                symbol = files.count > 1 ? "doc.on.doc" : "doc"
                title = files.count > 1 ? "\(files.count) files" : first.name
                let size = ByteCountFormatter.string(fromByteCount: files.map(\.size).reduce(0, +), countStyle: .file)
                detail = [size, link, text.map { String($0.prefix(400)) }].compactMap(\.self).joined(separator: "\n")
            } else if let link {
                symbol = "link"
                title = link
                detail = text.map { String($0.prefix(400)) }
            } else {
                symbol = "text.alignleft"
                // A long text isn't laid out whole for the few lines that show.
                title = String((text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))
            }
        }
    }

    var phase = Phase.loading
    /// Why it wasn't added just now, though it can be: Add works again.
    var trouble: String?
    var what: What?
    var targets: ShareTargets?
    /// The list was looked for: without one, the screen says what to do.
    var listRead = false
    var selected: ShareTargets.Row?
    var message = ""
    var palette = GlanceSnapshot.Palette.standard
    /// When the sheet opened: what the list's age counts to.
    var now = Date()
    @ObservationIgnored var add: () -> Void = {}
    @ObservationIgnored var cancel: () -> Void = {}
    /// The list as it is on disk now.
    @ObservationIgnored var readList: @MainActor () async -> ShareTargets? = { nil }

    private var showsNames: Bool { targets != nil && targets?.picksInApp != true }

    /// Require Face ID may have been turned on while the sheet is up: then the names and what was
    /// picked go, for the list as it is now. True when no name shows any more. Else nothing changes.
    @discardableResult
    func askAgain() async -> Bool {
        guard showsNames else { return true }
        let now = await readList()
        guard now == nil || now?.picksInApp == true else { return false }
        targets = now
        selected = nil
        return true
    }

    var canAdd: Bool { phase == .ready && (selected != nil || picksInApp) && !messageTooLong }
    var picksInApp: Bool { targets?.picksInApp == true && hint == nil }
    var isAdding: Bool { if case .adding = phase { true } else { false } }
    var messageTooLong: Bool { message.utf8.count > ShareBox.messageBytes }
    var hint: String? { listRead ? ShareTargets.hint(targets) : nil }

    /// How old the list is. It is never live: only the app talks to the computers.
    var age: String? {
        guard hint == nil, !picksInApp, let targets else { return nil }
        return "As \(Brand.appName) last saw them, \(ago(targets.asOf))."
    }

    func ago(_ date: Date) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return "a moment ago" }
        return RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
    }

    /// Where an agent runs, and since when that isn't known any more.
    func place(_ row: ShareTargets.Row) -> String {
        var parts = [row.place]
        if targets?.namesComputers == true { parts.append(row.serverName) }
        if targets?.isLeftOver(row) == true { parts.append("last seen \(ago(row.seen))") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Adding it didn't work. False when it never will: the sheet has nothing more to do.
    func tryAgain(after error: any Error) -> Bool {
        guard let problem = error as? ShareProblem, problem.passes else { return false }
        trouble = problem.text
        phase = .ready
        return true
    }

    /// Where it went, once it is there.
    var addedText: String? {
        guard case .added(let row) = phase else { return nil }
        guard let row else { return "Saved. Open \(Brand.appName) to choose where it goes." }
        guard showsNames else { return "Added to a draft. Open \(Brand.appName) to send it." }
        return "Added to \(row.name)'s draft\(row.place.isEmpty ? "" : " (\(row.place))"). Open \(Brand.appName) to send it."
    }
}
