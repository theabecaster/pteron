import RexKit
import Testing
@testable import Pteron

@Suite struct CloseUndoTests {
    @Test func onlyTheNewestCloseOfThisConnectionCounts() {
        var undo = CloseUndo()
        let a = undo.begin(blocks: ["a"], connection: 1)
        #expect(undo.isNewest(a, connection: 1))
        #expect(!undo.isNewest(a, connection: 2))
        // A close that starts while the first one's answer is out: the late answer offers nothing.
        let b = undo.begin(blocks: ["b"], connection: 1)
        #expect(!undo.isNewest(a, connection: 1) && undo.isNewest(b, connection: 1))
        #expect(!undo.freed("a") && undo.isNewest(b, connection: 1))
        #expect(undo.freed("b") && !undo.isNewest(b, connection: 1))
        let c = undo.begin(blocks: ["c"], connection: 1)
        undo.retire()
        #expect(!undo.isNewest(c, connection: 1) && !undo.freed("c"))
    }

    @Test func theServerKeepsOnlyWhatIsAttachedAndRuns() {
        var running = BlockMeta(), exited = BlockMeta()
        running.foregroundPID = 7
        exited.foregroundPID = 7
        exited.exited = true
        #expect(CloseUndo.keeps(attached: true, panes: [running]))
        #expect(CloseUndo.keeps(attached: true, panes: [nil, running]))
        #expect(!CloseUndo.keeps(attached: false, panes: [running]))
        for panes in [[], [nil], [BlockMeta()], [exited]] as [[BlockMeta?]] { #expect(!CloseUndo.keeps(attached: true, panes: panes)) }
    }
}
