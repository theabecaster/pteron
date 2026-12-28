import Foundation

/// The order of the computers, which is the order of `Prefs.servers`. Pure, so it is tested.
enum ComputerOrder {
    /// One place down (+1) or up (-1); the same at the end.
    static func stepped(_ ids: [UUID], _ id: UUID, by d: Int) -> [UUID] {
        guard let i = ids.firstIndex(of: id), ids.indices.contains(i + d) else { return ids }
        var out = ids
        out.swapAt(i, i + d)
        return out
    }

    /// `items` in the order `ids` gives. One it doesn't name (added meanwhile) keeps its place
    /// after the rest; an id without an item (removed meanwhile) is nothing.
    static func applied<T>(_ ids: [UUID], to items: [T], id: (T) -> UUID) -> [T] {
        let rank = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return items.enumerated().sorted { a, b in
            let ra = rank[id(a.element)] ?? Int.max, rb = rank[id(b.element)] ?? Int.max
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }
}

extension AppModel {
    /// The computers a person can move: all but the sample, which stays last.
    var movableComputers: [ServerConnection] { servers.filter { !$0.isSample } }

    /// Puts the computers in this order and saves it. Only the lists change: every connection
    /// stays the object it is, so nothing is started, stopped or fitted again, and one whose turn
    /// to start hasn't come still waits for it (`rebuildServers` is for a computer that comes or goes).
    func orderComputers(_ ids: [UUID]) {
        let now = ComputerOrder.applied(ids, to: movableComputers, id: \.id)
        guard now.map(\.id) != movableComputers.map(\.id) else { return }
        prefs.servers = ComputerOrder.applied(ids, to: prefs.servers, id: \.id)
        servers = now + servers.filter(\.isSample)
        guard mayConnect else { return }
        // What the widgets, the watch, the controls and the share sheet list is written by the app.
        glance.changed(newWaiting: false)
        shareListMayHaveChanged()
        actionList.changed()
    }
}
