import Foundation
import RexKit
import Testing
import UIKit
@testable import Pteron

@MainActor
@Suite(.serialized)
struct DiffTableTests {
    private func shown(_ diff: ParsedDiff, size: CGSize = CGSize(width: 390, height: 800), fontSize: CGFloat = 12) async throws -> (DiffTable, UIWindow) {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.frame = CGRect(origin: .zero, size: size)
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let table = DiffTable(theme: ThemeStore.fallback, fontSize: fontSize)
        table.frame = CGRect(origin: .zero, size: size)
        controller.view.addSubview(table)
        table.show(diff)
        #expect(await Hosted.settle { table.layout != nil })
        table.layoutIfNeeded()
        return (table, window)
    }

    private func tap(_ table: DiffTable, _ row: Int) {
        table.tableView(table.table, didSelectRowAt: IndexPath(row: row, section: 0))
    }

    @Test func aTapSelectsALineAndASecondClearsIt() async throws {
        let diff = try #require(DiffParser.parse("@@ -1,2 +1,2 @@\n a\n-b\n+c\n"))
        let (table, window) = try await shown(diff)
        defer { window.isHidden = true }
        var told: [ClosedRange<Int>?] = []
        table.onSelect = { told.append($0) }
        tap(table, 0)
        #expect(told.isEmpty, "a header takes no comment")
        tap(table, 2)
        tap(table, 3)
        tap(table, 3)
        #expect(told == [2...2, 3...3, nil])
        #expect(table.selection == nil)
    }

    @Test func voiceOverReadsLinesAndSelectsARange() async throws {
        let diff = try #require(DiffParser.parse("@@ -1,2 +1,2 @@\n a\n-b\n+c\n"))
        let (table, window) = try await shown(diff)
        defer { window.isHidden = true }
        func cell(_ row: Int) throws -> UITableViewCell { try #require(table.table.cellForRow(at: IndexPath(row: row, section: 0))) }
        #expect(try (0...3).map { try cell($0).accessibilityLabel } == ["@@ -1,2 +1,2 @@", "Line 1, a", "Removed, line 2, b", "Added, line 2, c"])
        #expect(try cell(0).accessibilityCustomActions == nil)
        tap(table, 3)
        let action = try #require(cell(1).accessibilityCustomActions?.first)
        #expect(action.actionHandler?(action) == true)
        #expect(table.selection == 1...3)
        #expect(try cell(2).accessibilityTraits.contains(.selected))
    }

    @Test func aNewWidthKeepsTheLineAtTheTop() async throws {
        let (table, window) = try await shown(DiffLayoutTests.added((0..<400).map { "\($0) " + String(repeating: "word ", count: $0 % 40) }))
        defer { window.isHidden = true }
        let before = try #require(table.layout)
        table.table.contentOffset.y = before.tops[200] - table.table.adjustedContentInset.top
        table.frame.size.width = 700
        #expect(await Hosted.settle { table.layout?.width == 700 })
        let after = try #require(table.layout)
        #expect(after.line(at: table.table.contentOffset.y + table.table.adjustedContentInset.top + 1) == 200)
        #expect(abs(table.table.contentSize.height - after.height) < 1, "the table has the heights that were computed")
    }

    @Test func theDiffScrollsFasterNearerTheEdge() {
        let visible: ClosedRange<CGFloat> = 100...700
        #expect(DiffScroll.speed(finger: 400, in: visible) == 0)
        #expect(DiffScroll.speed(finger: 100, in: visible) == -DiffScroll.fastest)
        #expect(DiffScroll.speed(finger: 900, in: visible) == DiffScroll.fastest)
        #expect(DiffScroll.speed(finger: 672, in: visible) == DiffScroll.fastest / 2)
        #expect(DiffScroll.speed(finger: 100, in: 100...100) == 0)
    }

    /// 5,000 lines: only what is on screen has views and bitmaps, wherever the diff is.
    @Test func aLongDiffHoldsOnlyWhatShows() async throws {
        let (table, window) = try await shown(DiffLayoutTests.added((0..<5000).map { "let name\($0) = 1" }))
        defer { window.isHidden = true }
        let layout = try #require(table.layout)
        #expect(layout.lines.count == 5001)
        for y in stride(from: 0, through: layout.height - 800, by: layout.height / 20) {
            table.table.contentOffset.y = y
            table.layoutIfNeeded()
            CATransaction.flush()
            #expect(table.table.visibleCells.count <= Int(800 / layout.rowHeight) + 2)
            #expect(strips(in: table.table).filter { $0.layer.contents != nil && $0.window != nil && !$0.convert($0.bounds, to: table).intersects(table.bounds) }.isEmpty)
        }
    }

    private func strips(in view: UIView) -> [UIView] {
        view.subviews.flatMap { "\(type(of: $0))".contains("DiffCanvas") ? [$0] : strips(in: $0) }
    }

    /// Nothing is drawn outside its line, at a large size, in a narrow window and in Arabic.
    @Test(arguments: [(CGFloat(320), CGFloat(24)), (390, 12), (951, 14)])
    func everyLineIsInsideItsRow(width: CGFloat, fontSize: CGFloat) async throws {
        let (table, window) = try await shown(DiffLayoutTests.added(["مرحبا بالعالم", "a", String(repeating: "word ", count: 30), "漢字"]),
                                              size: CGSize(width: width, height: 800), fontSize: fontSize)
        defer { window.isHidden = true }
        let layout = try #require(table.layout)
        for row in 0..<5 {
            let cell = try #require(table.table.cellForRow(at: IndexPath(row: row, section: 0)))
            #expect(abs(cell.frame.minY - layout.tops[row]) < 0.5 && abs(cell.frame.height - layout.height(of: row)) < 0.5)
            #expect(strips(in: cell).allSatisfy { cell.bounds.insetBy(dx: -0.5, dy: -0.5).contains($0.frame) })
        }
    }

    @Test func aCommentShowsUnderItsLineAndTheCodeStays() async throws {
        let (table, window) = try await shown(DiffLayoutTests.added((0..<400).map { "line \($0)" }))
        defer { window.isHidden = true }
        let row = try #require(table.layout).rowHeight
        table.table.contentOffset.y = try #require(table.layout).tops[100]
        let id = UUID()
        table.show(notes: [DiffNote(id: id, row: 50, text: "Above."), DiffNote(id: UUID(), row: 103, text: "Use the shared one.")])
        let layout = try #require(table.layout)
        #expect(abs(table.table.contentOffset.y - layout.tops[100]) < 1)
        #expect(layout.height(of: 103) > layout.textHeight(of: 103) && layout.textHeight(of: 103) == row)
        table.layoutIfNeeded()
        let cell = try #require(table.table.cellForRow(at: IndexPath(row: 103, section: 0)))
        #expect(cell.accessibilityLabel == "Added, line 103, line 102. Comment: Use the shared one.")
        #expect(cell.accessibilityCustomActions?.map(\.name) == ["Select to This Line", "Edit Comment"])
        table.show(notes: [])
        #expect(table.layout?.height(of: 103) == row)
    }

    @Test func aNewVersionStaysAtTheSameCode() async throws {
        let old = (0..<400).map { "line \($0)" }
        let (table, window) = try await shown(DiffLayoutTests.added(old))
        defer { window.isHidden = true }
        table.table.contentOffset.y = try #require(table.layout).tops[200]
        let place = try #require(table.place)
        table.show(try DiffLayoutTests.added(["new", "new too"] + old), at: place)
        #expect(await Hosted.settle { table.layout != nil })
        #expect(abs(table.table.contentOffset.y - (try #require(table.layout)).tops[202]) < 1)
    }

    /// A line taller than the screen has bitmaps only for what shows of it.
    @Test func aLineTallerThanTheScreenIsDrawnInStrips() async throws {
        let (table, window) = try await shown(DiffLayoutTests.added([String(repeating: "word ", count: 400), "end"]),
                                              size: CGSize(width: 200, height: 300))
        defer { window.isHidden = true }
        let layout = try #require(table.layout)
        #expect(layout.height(of: 1) > 900)
        for y in stride(from: 0, through: layout.height - 300, by: 50) {
            table.table.contentOffset.y = y
            table.layoutIfNeeded()
            let cell = try #require(table.table.cellForRow(at: IndexPath(row: 1, section: 0)))
            let strips = self.strips(in: cell).map(\.frame).sorted { $0.minY < $1.minY }
            let seen = table.table.convert(table.table.bounds, to: cell).intersection(cell.bounds)
            #expect(strips.reduce(0) { $0 + $1.height } < 300 + 3 * 16 * layout.rowHeight)
            #expect(try #require(strips.first).minY <= seen.minY && #require(strips.last).maxY >= seen.maxY)
            #expect(zip(strips, strips.dropFirst()).allSatisfy { $0.maxY == $1.minY }, "no gap")
        }
    }
}
