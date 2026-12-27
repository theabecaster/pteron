import Foundation

/// Which agent a page from a pane's port is most likely for: only an order, the person picks
/// (docs/terminal.md, Mark Up Page). Pure, so it is tested.
enum AgentGuess {
    struct Place: Equatable {
        var block: String
        var session: String
        var tab: String
        /// The folder its program is in, on the port's own computer; nil when not known.
        var folder: String?
    }

    /// `agents` in the order to offer them: the port's own pane, then those whose folder is the
    /// port's, over it or under it, the closest first, then its tab, its session, and the tabs
    /// shown last (`recent`, newest first). What is left keeps its order.
    static func order(_ agents: [Place], port: Place, recent: [String]) -> [Place] {
        func rank(_ a: Place) -> [Int] {
            [a.block == port.block ? 0 : 1,
             steps(a.folder, port.folder) ?? .max,
             a.tab == port.tab ? 0 : 1,
             a.session == port.session ? 0 : 1,
             recent.firstIndex(of: a.tab) ?? .max]
        }
        return agents.enumerated().map { (rank($0.element) + [$0.offset], $0.element) }
            .sorted { $0.0.lexicographicallyPrecedes($1.0) }.map(\.1)
    }

    /// How many folders apart two are when one holds the other; nil when neither does.
    static func steps(_ a: String?, _ b: String?) -> Int? {
        guard let a, let b, !a.isEmpty, !b.isEmpty else { return nil }
        let x = a.split(separator: "/"), y = b.split(separator: "/")
        guard x.starts(with: y) || y.starts(with: x) else { return nil }
        return abs(x.count - y.count)
    }
}
