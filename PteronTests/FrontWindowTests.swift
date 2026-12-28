import Foundation
import Testing
@testable import Pteron

/// Which of several windows is in use, and which of them shows a tab they all have (pure rules).
struct FrontWindowTests {
    private typealias W = FrontWindow.Window<String>

    @Test func theOneTheSystemDrawsActiveIsInUse() {
        let w = [W(id: "a", onScreen: true, active: false, lastUse: 9), W(id: "b", onScreen: true, active: true, lastUse: 1)]
        #expect(FrontWindow.pick(w, now: "a") == "b")
    }

    @Test func sideBySideItIsTheOneUsedLast() {
        for active in [true, false] {
            let w = [W(id: "a", onScreen: true, active: active, lastUse: 2), W(id: "b", onScreen: true, active: active, lastUse: 1)]
            #expect(FrontWindow.pick(w, now: "b") == "a")
        }
    }

    @Test func theOneThatWasAskedForComesFirstWhileItIsOnScreen() {
        let w = [W(id: "a", onScreen: true, active: true, lastUse: 9), W(id: "b", onScreen: true, active: false, lastUse: 1)]
        #expect(FrontWindow.pick(w, now: "a", asked: "b") == "b")
        #expect(FrontWindow.pick([w[0], W(id: "b", onScreen: false, active: false, lastUse: 1)], now: "a", asked: "b") == "a")
    }

    @Test func aWindowOffTheScreenIsNotInUseWhileAnotherIsOnIt() {
        let w = [W(id: "a", onScreen: false, active: true, lastUse: 9), W(id: "b", onScreen: true, active: false, lastUse: 1)]
        #expect(FrontWindow.pick(w, now: "a") == "b")
    }

    @Test func withNoneOnScreenItStays() {
        let w = [W(id: "a", onScreen: false, active: false, lastUse: 9), W(id: "b", onScreen: false, active: false, lastUse: 1)]
        #expect(FrontWindow.pick(w, now: "b") == "b")
        #expect(FrontWindow.pick(w, now: "gone") == "a")
        #expect(FrontWindow.pick([W](), now: "gone") == nil)
    }

    @Test func neverUsedChangesNothing() {
        let w = [W(id: "a", onScreen: true, active: true, lastUse: 0), W(id: "b", onScreen: true, active: true, lastUse: 0)]
        #expect(FrontWindow.pick(w, now: "b") == "b")
    }
}

struct TabHolderTests {
    private let tab = TabKey(server: UUID(), window: "w1")

    private func w(_ id: String, _ tab: TabKey?, on: Bool = true, took: Int = 0) -> TabHolder.Window<String> {
        .init(id: id, tab: tab, onScreen: on, took: took)
    }

    @Test func theWindowThatPickedItLastShowsIt() {
        #expect(TabHolder.holder(of: tab, in: [w("a", tab, took: 1), w("b", tab, took: 2)]) == "b")
        #expect(TabHolder.holder(of: tab, in: [w("a", tab, took: 3), w("b", tab, took: 2)]) == "a")
        #expect(TabHolder.holder(of: tab, in: [w("a", tab), w("b", tab)]) == "a", "the older one")
    }

    @Test func aWindowOffTheScreenGivesItUp() {
        #expect(TabHolder.holder(of: tab, in: [w("a", tab, on: false, took: 9), w("b", tab, took: 2)]) == "b")
        #expect(TabHolder.holder(of: tab, in: [w("a", tab, on: false, took: 9)]) == "a")
    }

    @Test func otherTabsDoNotCount() {
        let other = TabKey(server: tab.server, window: "w2"), elsewhere = TabKey(server: UUID(), window: "w1")
        #expect(TabHolder.holder(of: tab, in: [w("a", other, took: 9), w("b", elsewhere, took: 9), w("c", nil, took: 9)]) == nil)
    }
}
