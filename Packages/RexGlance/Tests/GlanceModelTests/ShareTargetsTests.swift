import Foundation
import Testing
@testable import GlanceModel

@Suite struct ShareTargetsTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func row(_ server: String, _ block: String, seen: Date? = nil) -> ShareTargets.Row {
        .init(server: server, serverName: server, session: "s", window: "w-\(block)", block: block, kind: "claude", symbol: "asterisk",
              name: "Claude", place: "api › \(block)", pid: 7, program: "claude", seen: seen ?? now)
    }

    @Test func theTabsShownLastComeFirstAndTheRestKeepTheirOrder() {
        let list = ShareTargets(machines: [.init(id: "a", name: "a", rows: [row("a", "1"), row("a", "2"), row("a", "3")])],
                                recent: ["w-3", "w-gone", "w-2", "w-3"], previous: nil, now: now)
        #expect(list.rows.map(\.block) == ["3", "2", "1"])
        let many = ShareTargets(machines: [.init(id: "a", name: "a", rows: (0..<40).map { row("a", "\($0)") })], recent: [], previous: nil, now: now)
        #expect(many.rows.count == ShareTargets.limit)
    }

    /// A computer that isn't connected keeps what it had, marked with its age; one that was
    /// removed keeps nothing, and one that has no agents now has none.
    @Test func aComputerThatIsNotKnownKeepsItsOldRows() throws {
        let before = ShareTargets(machines: ["a", "b", "c"].map { .init(id: $0, name: $0, rows: [row($0, "of-\($0)")]) }, recent: [], previous: nil, now: now)
        let later = now.addingTimeInterval(7200)
        let list = ShareTargets(machines: [.init(id: "a", name: "renamed", rows: nil), .init(id: "b", name: "b", rows: [])],
                                recent: [], previous: before, now: later)
        #expect(list.rows.map(\.block) == ["of-a"])
        let old = try #require(list.rows.first)
        #expect(old.serverName == "renamed" && old.seen == now && list.isLeftOver(old))
        #expect(!before.isLeftOver(before.rows[0]) && before.namesComputers && !list.namesComputers)
    }

    @Test func aListShowsTheSameWhenOnlyItsTimeIsAnother() {
        func list(_ rows: [ShareTargets.Row], _ now: Date) -> ShareTargets {
            .init(machines: [.init(id: "a", name: "a", rows: rows)], recent: [], previous: nil, now: now)
        }
        let later = now.addingTimeInterval(30), one = list([row("a", "1")], now)
        #expect(list([row("a", "1", seen: later)], later).shows(one))
        var again = row("a", "1")
        again.pid = 8
        #expect(!list([again], later).shows(one) && !list([], later).shows(one))
    }

    @Test func anEmptyListSaysWhatToDo() {
        func list(_ machines: [ShareTargets.Machine]) -> ShareTargets { .init(machines: machines, recent: [], previous: nil, now: now) }
        #expect(ShareTargets.hint(nil) == "Open \(Brand.appName) once, then share again.")
        #expect(ShareTargets.hint(list([])) == "Add a computer in \(Brand.appName) first.")
        #expect(ShareTargets.hint(list([.init(id: "a", name: "a", rows: [])]))?.contains("No agents") == true)
        #expect(ShareTargets.hint(list([.init(id: "a", name: "a", rows: [row("a", "1")])])) == nil)
    }

    /// Every key the file may have: no address, no message, no state.
    @Test func theFileHoldsNamesAndPlacesOnly() throws {
        let list = ShareTargets(machines: [.init(id: "a", name: "a", rows: [row("a", "1")])], recent: [], previous: nil, now: now)
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(list)) as? [String: Any])
        #expect(Set(json.keys) == ["v", "asOf", "computers", "rows"])
        let first = try #require((json["rows"] as? [[String: Any]])?.first)
        #expect(Set(first.keys) == ["server", "serverName", "session", "window", "block", "kind", "symbol", "name", "place", "pid", "program", "seen"])
    }

    /// Require Face ID: no name in the file, and something can still be shared.
    @Test func aRedactedListNamesNobodyAndStillTakesAnItem() throws {
        let list = ShareTargets(machines: [.init(id: "a", name: "desk", rows: [row("a", "1")])], recent: [], previous: nil, now: now)
        let hidden = list.redacted()
        #expect(hidden.rows.isEmpty && hidden.computers == 1 && ShareTargets.hint(hidden) == nil && !hidden.shows(list))
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(hidden)) as? [String: Any])
        #expect(Set(json.keys) == ["v", "asOf", "computers", "rows", "picksInApp"])
        #expect(ShareTargets.hint(ShareTargets(machines: [], recent: [], previous: nil, now: now).redacted()) != nil, "no computer to pick")
        let item = SharedItem(id: UUID(), made: now, target: nil, text: "x")
        #expect(try JSONDecoder().decode(SharedItem.self, from: JSONEncoder().encode(item)) == item)
    }

    @Test func aDraftGetsTheMessageThenTheLinkThenTheText() {
        func texts(_ message: String, _ link: String?, _ text: String?) -> [String] {
            SharedItem(id: UUID(), made: now, target: row("a", "1"), message: message, text: text, link: link).texts
        }
        #expect(texts(" Fix this \n", "https://a.b/c", "Title") == ["Fix this", "https://a.b/c", "Title"])
        #expect(texts("", "https://a.b/c", "See https://a.b/c") == ["See https://a.b/c"])
        #expect(texts("", "https://a.b/c", nil) == ["https://a.b/c"])
        #expect(texts("", nil, " \n") == [])
    }
}
