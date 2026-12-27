import Foundation

/// The agents something can be shared to, as the app last saw them: `share/targets.json` in the
/// App Group. The app writes it and the share extension reads it (docs/architecture.md, Share to
/// Pteron). It holds names and places, no address and nothing an agent said.
public struct ShareTargets: Codable, Equatable, Sendable {
    public static let current = 1
    /// The most agents it lists.
    public static let limit = 24

    /// One agent.
    public struct Row: Codable, Equatable, Sendable, Identifiable {
        public var id: String { server + block }
        /// The computer's id in the app, and its name.
        public var server: String
        public var serverName: String
        public var session: String
        public var window: String
        public var block: String
        /// The agent's kind, nil for a program the app doesn't know, and the symbol for one without a mark.
        public var kind: String?
        public var symbol: String
        public var name: String
        /// "session › tab", and what tells the agent from another one in that tab.
        public var place: String
        /// The program in front there: its process and its name, as the computer gives them. They
        /// tell this run of the agent from the next one. No process: the computer doesn't say.
        public var pid: Int?
        public var program: String?
        /// When the app last knew that it ran there.
        public var seen: Date

        public init(server: String, serverName: String, session: String, window: String, block: String, kind: String?,
                    symbol: String, name: String, place: String, pid: Int? = nil, program: String? = nil, seen: Date) {
            self.server = server
            self.serverName = serverName
            self.session = session
            self.window = window
            self.block = block
            self.kind = kind
            self.symbol = symbol
            self.name = name
            self.place = place
            self.pid = pid
            self.program = program
            self.seen = seen
        }
    }

    /// A computer of the app's. `rows` is nil while its agents aren't known.
    public struct Machine: Sendable {
        public var id: String
        public var name: String
        public var rows: [Row]?

        public init(id: String, name: String, rows: [Row]?) {
            self.id = id
            self.name = name
            self.rows = rows
        }
    }

    public var v = Self.current
    public var asOf: Date
    /// How many computers the app has.
    public var computers: Int
    public var rows: [Row]
    /// Require Face ID is on: the list names nobody, and the person picks in the app. Nil when it's off.
    public var picksInApp: Bool?

    /// The list now: the agents of the tabs in `recent` (window ids, newest first) come first. A
    /// computer whose agents aren't known keeps the rows it had, each with the time it was seen.
    public init(machines: [Machine], recent: [String], previous: ShareTargets?, now: Date) {
        asOf = now
        computers = machines.count
        let all = machines.flatMap { m in
            m.rows ?? (previous?.rows ?? []).filter { $0.server == m.id }.map { row in
                var row = row
                row.serverName = m.name
                return row
            }
        }
        let rank = Dictionary(recent.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        rows = Array(all.enumerated().sorted {
            (rank[$0.element.window] ?? .max, $0.offset) < (rank[$1.element.window] ?? .max, $1.offset)
        }.map(\.element).prefix(Self.limit))
    }

    /// The same list without a name in it.
    public func redacted() -> ShareTargets {
        var list = self
        list.rows = []
        list.picksInApp = true
        return list
    }

    /// Whether it lists the same as `other`, whenever each was seen.
    public func shows(_ other: ShareTargets) -> Bool {
        func still(_ rows: [Row]) -> [Row] {
            rows.map { row in
                var row = row
                row.seen = .distantPast
                return row
            }
        }
        return computers == other.computers && picksInApp == other.picksInApp && still(rows) == still(other.rows)
    }

    /// What stands in the list's place when there is nothing to pick. `targets` is nil when the
    /// app has written no list that this version can read.
    public static func hint(_ targets: ShareTargets?) -> String? {
        guard let targets else { return "Open \(Brand.appName) once, then share again." }
        if targets.computers == 0 { return "Add a computer in \(Brand.appName) first." }
        if targets.rows.isEmpty, targets.picksInApp != true { return "No agents were running when \(Brand.appName) last looked. Open it, then share again." }
        return nil
    }

    /// The computer wasn't connected when the list was written, so the row is older than the list.
    public func isLeftOver(_ row: Row) -> Bool { asOf.timeIntervalSince(row.seen) > 60 }

    /// Several computers have rows, so each row names its own.
    public var namesComputers: Bool { Set(rows.map(\.server)).count > 1 }
}

/// Something shared from another app, on its way to an agent's draft: `item.json` in a folder of
/// its own in the App Group, with its files beside it.
public struct SharedItem: Codable, Equatable, Sendable, Identifiable {
    public static let current = 1

    public struct File: Codable, Equatable, Sendable {
        public var name: String
        public var size: Int64

        public init(name: String, size: Int64) {
            self.name = name
            self.size = size
        }
    }

    public var v = Self.current
    /// The draft takes an item once, by this id.
    public var id: UUID
    public var made: Date
    /// Nil until the person picks one in the app (`ShareTargets.picksInApp`).
    public var target: ShareTargets.Row?
    /// What the person wrote to go with it.
    public var message: String
    public var text: String?
    public var link: String?
    public var files: [File]

    public init(id: UUID, made: Date, target: ShareTargets.Row?, message: String = "", text: String? = nil, link: String? = nil,
                files: [File] = []) {
        self.id = id
        self.made = made
        self.target = target
        self.message = message
        self.text = text
        self.link = link
        self.files = files
    }

    public var bytes: Int64 { files.map(\.size).reduce(0, +) }

    /// What goes into the draft's text, in order: the message, the link, the text. The link is
    /// left out where the text says it already.
    public var texts: [String] {
        func trimmed(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let text = trimmed(text), link = trimmed(link)
        return [trimmed(message), text.contains(link) ? "" : link, text].filter { !$0.isEmpty }
    }

    /// What a notice calls it, at the start of a sentence.
    public var title: String {
        switch files.count {
        case 0: link == nil ? "The text" : "The link"
        case 1: files[0].name
        default: "\(files.count) files"
        }
    }

    public var isPlural: Bool { files.count > 1 }
}

/// Why something can't be shared.
public enum ShareProblem: Error, Equatable {
    case unreadable, tooBig, tooMany, tooLong, full, noRoom, busy

    /// Nothing is wrong with the item: it can be added a moment later.
    public var passes: Bool { self == .full || self == .busy }

    public var text: String {
        switch self {
        case .unreadable: "\(Brand.appName) can't take this item."
        case .tooBig: "That's too big to share to \(Brand.appName)."
        case .tooMany: "\(Brand.appName) takes up to \(ShareBox.fileLimit) files at a time."
        case .tooLong: "That text is too long to share to \(Brand.appName)."
        case .full: "What you shared before is still waiting. Open \(Brand.appName), then try again."
        case .noRoom: "Couldn't save it. Free up some space, then share again."
        case .busy: "Something else is being shared to \(Brand.appName). Try again in a moment."
        }
    }
}
