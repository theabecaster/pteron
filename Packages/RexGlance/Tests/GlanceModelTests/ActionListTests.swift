import Foundation
import Testing
@testable import GlanceModel

@Suite struct ActionLinkTests {
    private func action(_ s: String) -> ActionLink? { URL(string: s).flatMap(ActionLink.init) }

    @Test func itBuildsAndParsesBothWays() {
        for title in ["Deploy", "Ship it & tell + 50% #1 / ?", "Ünï 🚀\nline"] {
            let a = ActionLink(server: "0A0B-1", name: "dev_layout", title: title)
            #expect(ActionLink(a.url) == a)
            // To every other parser it is nothing.
            #expect(DeepLink(a.url) == .open && PaneLink(a.url) == nil)
        }
        #expect(ActionLink(server: "a", name: "b", title: "c").url.absoluteString == "rexduo://action?server=a&name=b&title=c")
    }

    @Test func itNeedsItsThreeValuesOnceAndNothingElse() {
        #expect(action("rexduo://action?title=c&name=b&server=a") == ActionLink(server: "a", name: "b", title: "c"))
        // One that wasn't listed: what it was called isn't known, which is not the name made up for it.
        let unlisted = ActionLink(server: "a", name: "dev_layout", title: nil)
        #expect(unlisted.url.absoluteString == "rexduo://action?server=a&name=dev_layout" && action(unlisted.url.absoluteString) == unlisted)
        #expect(unlisted.title == "Dev Layout" && unlisted != ActionLink(server: "a", name: "dev_layout", title: "Dev Layout"))
        for s in ["rexduo://action", "rexduo://action?server=a&title=c", "rexduo://action?server=a&name=b&title=",
                  "rexduo://action?server=a&name=b&title=c&args=d", "rexduo://action?server=a&name=b&name=c",
                  "rexduo://action/run?server=a&name=b&title=c", "rexduo://action?server=a&name=b&title=c#run",
                  "rexduo://user@action?server=a&name=b&title=c", "rexduo://%61ction?server=a&name=b&title=c",
                  "rexduo://pane?server=a&name=b&title=c", "https://action?server=a&name=b&title=c",
                  "rexduo://action?server=a&title=c&name=" + String(repeating: "x", count: 201)] {
            #expect(action(s) == nil, "\(s)")
        }
    }
}

@Suite struct ActionListTests {
    private func list(_ computers: [ActionList.Computer], _ previous: ActionList? = nil) -> ActionList {
        ActionList(computers: computers, palette: .standard, previous: previous)
    }

    @Test func aComputerNotReadKeepsItsRowsAndOneThatIsGoneLosesThem() {
        let first = list([.init(id: "A", name: "Studio", actions: [("deploy", "Deploy"), ("wipe", "Wipe")]),
                          .init(id: "B", name: "Attic", actions: [("deploy", "Deploy")])])
        #expect(first.rows.map(\.link.id) == ["A/deploy", "A/wipe", "B/deploy"])
        // Studio is offline and has a new name; Attic was removed.
        let second = list([.init(id: "A", name: "Desk", actions: nil)], first)
        #expect(second.rows.map(\.name) == ["deploy", "wipe"] && second.rows.allSatisfy { $0.computer == "Desk" })
        // An action that was taken out of the configuration goes.
        #expect(list([.init(id: "A", name: "Desk", actions: [("wipe", "Wipe")])], second).rows.map(\.name) == ["wipe"])
    }

    @Test func aPinNamesTheSameActionOfTheSameComputerOrSaysItIsNotAvailable() throws {
        let l = list([.init(id: "A", name: "Studio", actions: [("deploy", "Deploy All")]),
                      .init(id: "B", name: "Attic", actions: [("deploy", "Deploy"), ("up/down", "Up")])])
        #expect(ActionList.pin("A/deploy", in: l)?.label == "Deploy All · Studio")
        #expect(ActionList.pin("B/deploy", in: l)?.label == "Deploy · Attic")
        #expect(ActionList.pin("B/up/down", in: l)?.link.name == "up/down")
        // Gone, or no list: never another one in its place, and its link still names it.
        for list in [l, nil] {
            let gone = try #require(ActionList.pin("C/dev_layout", in: list))
            // Without a list nothing says that names may show.
            #expect(gone.computer == nil && gone.label == (list == nil ? "Rex Action · Not Available" : "Dev Layout · Not Available"))
            #expect(gone.link.called == nil && gone.link.server == "C" && gone.link.name == "dev_layout" && gone.id == "C/dev_layout")
        }
        for bad in ["", "A", "/deploy", "A/"] { #expect(ActionList.pin(bad, in: l) == nil, "\(bad)") }
    }

    /// Require Face ID: no name in what is written or shown, and the same action behind it.
    @Test func withoutNamesAnActionKeepsItsIdAndItsLink() throws {
        let l = list([.init(id: "A", name: "Studio", actions: [("deploy", "Ship It")])]), hidden = l.redacted()
        let text = String(decoding: try JSONEncoder().encode(hidden), as: UTF8.self)
        for name in ["Studio", "deploy", "Ship It"] { #expect(!text.contains(name), "\(name)") }
        let shown = try #require(ActionList.pin("A/deploy", in: l)), pin = try #require(ActionList.pin("A/deploy", in: hidden))
        #expect(shown.label == "Ship It · Studio" && pin.label == "Rex Action · Computer")
        #expect(pin.id == shown.id && pin.link.id == shown.link.id && pin.link.called == nil)
        #expect(ActionLink(pin.link.url) == pin.link)
        #expect(hidden.palette == l.palette)
    }

    @Test func itHasALimitAndLeavesOutWhatNoLinkCanCarry() {
        let many = (0..<150).map { (name: "a\($0)", title: "A") }
        #expect(list([.init(id: "A", name: "Studio", actions: many)]).rows.count == ActionList.limit)
        let odd = list([.init(id: "A", name: "Studio", actions: [(String(repeating: "x", count: 300), "X"),
                                                                 ("long", String(repeating: "t", count: 300))])])
        #expect(odd.rows.map(\.name) == ["long"] && odd.rows[0].title.count == 80)
    }

    @Test func theFileHoldsNamesOnlyAndANewerOneIsNoList() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("actions-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GlanceStore(directory: dir)
        #expect(store.actions() == nil)
        var l = list([.init(id: "A", name: "Studio", actions: [("deploy", "Deploy")])])
        try store.write(l)
        #expect(store.actions() == l && store.read() == .missing)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.actionsFile)) as? [String: Any])
        #expect(Set(object.keys) == ["v", "palette", "rows"])
        let row = try #require((object["rows"] as? [[String: Any]])?.first)
        #expect(Set(row.keys) == ["server", "computer", "name", "title"])
        l.v = 2
        try store.write(l)
        #expect(store.actions() == nil)
        // It is left as it is, and so is one that can't be read. A damaged one is written over.
        let newer = try Data(contentsOf: store.actionsFile)
        l.v = 1
        #expect(throws: (any Error).self) { try store.write(l) }
        #expect(try Data(contentsOf: store.actionsFile) == newer)
        try Data("{".utf8).write(to: store.actionsFile)
        try store.write(l)
        #expect(store.actions() == l)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: store.actionsFile.path)
        #expect(throws: (any Error).self) { try store.write(l) }
    }
}
