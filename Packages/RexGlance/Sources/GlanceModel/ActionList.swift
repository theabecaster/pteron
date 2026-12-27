import Foundation

/// The computers' Rex actions that a control, a widget or a shortcut can be given, as the app last
/// read them: `glance/actions.json` in the App Group (docs/glance.md, Run Rex Action). Only the app
/// writes it. It holds names and titles: no address, no arguments and nothing of what an action does.
public struct ActionList: Codable, Equatable, Sendable {
    public static let current = 1
    /// The most actions it lists.
    public static let limit = 100
    /// The longest title kept.
    public static let titleLimit = 80

    public struct Row: Codable, Equatable, Sendable {
        /// The computer's id in the app, and its name.
        public var server: String
        public var computer: String
        /// The action, as Rex names it, and as the person reads it.
        public var name: String
        public var title: String

        public init(server: String, computer: String, name: String, title: String) {
            self.server = server
            self.computer = computer
            self.name = name
            self.title = title
        }

        public var link: ActionLink { ActionLink(server: server, name: name, title: title) }
    }

    /// A computer of the app's. `actions` is nil while its list isn't known.
    public struct Computer: Sendable {
        public var id: String
        public var name: String
        public var actions: [(name: String, title: String)]?

        public init(id: String, name: String, actions: [(name: String, title: String)]?) {
            self.id = id
            self.name = name
            self.actions = actions
        }
    }

    /// What was chosen for a control or a widget, looked up again: `computer` is nil once the
    /// action, or its computer, is no longer listed. It keeps its place all the same, so an action
    /// that comes back (a configuration file that was broken for a while) needs no new choice.
    public struct Pin: Equatable, Sendable {
        public var link: ActionLink
        public var computer: String?
        /// Its name may not be shown (`ActionList.redacted`), or there is no list to say that it may.
        public var hidden: Bool

        public init(link: ActionLink, computer: String?, hidden: Bool = false) {
            self.link = link
            self.computer = computer
            self.hidden = hidden
        }

        public var id: String { link.id }
        /// What it is called on the control, the widget and in Shortcuts.
        public var title: String { hidden ? ActionList.anyAction : link.title }
        /// "Deploy · Studio".
        public var label: String { "\(title) · \(computer ?? Self.gone)" }
        public static let gone = "Not Available"
    }

    public var v = Self.current
    /// The app's colors, for the widget.
    public var palette: GlanceSnapshot.Palette
    public var rows: [Row]
    /// Require Face ID is on: no row, and what was chosen is shown without its name. Nil is false.
    public var hidden: Bool?

    /// The list now. A computer whose actions aren't known keeps the rows it had, under its name
    /// now; one that is gone from the app loses them.
    public init(computers: [Computer], palette: GlanceSnapshot.Palette, previous: ActionList?) {
        self.palette = palette
        let all = computers.flatMap { c -> [Row] in
            guard let actions = c.actions else {
                return (previous?.rows ?? []).filter { $0.server == c.id }.map {
                    Row(server: c.id, computer: c.name, name: $0.name, title: $0.title)
                }
            }
            return actions.map { Row(server: c.id, computer: c.name, name: $0.name, title: String($0.title.prefix(Self.titleLimit))) }
        }
        rows = Array(all.filter { ActionLink($0.link.url) != nil }.prefix(Self.limit))
    }

    /// The name of every action in a list that names none.
    public static let anyAction = "Rex Action"

    /// The same list without a name. The rows go, since each is one: a control that was given an
    /// action has its id, and still opens it.
    public func redacted() -> ActionList {
        var l = self
        l.rows = []
        l.hidden = true
        return l
    }

    /// What an id stands for now. Nil for a text that is no id.
    public static func pin(_ id: String, in list: ActionList?) -> Pin? {
        if let row = list?.rows.first(where: { $0.link.id == id }) { return Pin(link: row.link, computer: row.computer) }
        let parts = id.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        let link = ActionLink(server: parts[0], name: parts[1], title: nil), hidden = list?.hidden == true
        return Pin(link: link, computer: hidden ? GlanceSnapshot.anyComputer : nil, hidden: hidden || list == nil)
    }
}
