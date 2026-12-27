import Foundation
import RexKit
import Testing
import UIKit
@testable import Pteron

@MainActor
@Suite(.serialized)
struct DiffTableTests {
    private func shown(_ diff: ParsedDiff, size: CGSize = CGSize(width: 390, height: 800)) async throws -> (DiffTable, UIWindow) {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.frame = CGRect(origin: .zero, size: size)
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let table = DiffTable(theme: ThemeStore.fallback, fontSize: 12)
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

    /// 5,000 lines with wide characters, tabs and very long lines. Prints what it cost
    /// (`DIFF_COST`); the limits here only catch work that grows with the square of the size.
    @Test(arguments: [false, true])
    func fiveThousandLines(withVeryLongLines: Bool) async throws {
        let long = String(repeating: "let value = compute(a, b); ", count: 200)
        let lines = (0..<5000).map { i -> String in
            switch i % 50 {
            case 7: "\t\t// 漢字とかな交じり文 \(i) " + String(repeating: "長い行", count: 12)
            case 19: "\tlabel(\"👩‍💻 café \(i)\")"
            case 33: withVeryLongLines && i % 250 == 33 ? "\(i) " + long : "\t\t\treturn \(i)"
            default: String(repeating: "\t", count: i % 5) + "let name\(i) = call(argument: \(i), other: \"text\") // note"
            }
        }
        let patch = "@@ -0,0 +1,5000 @@\n" + lines.map { "+\($0)\n" }.joined()
        let clock = ContinuousClock()
        let started = PerfSystem.footprint()
        var diff: ParsedDiff?
        let parse = clock.measure { diff = DiffParser.parse(patch) }
        let parsed = try #require(diff)
        var layout: DiffLayout?
        let wrap = clock.measure { layout = DiffLayout(parsed, width: 390, fontSize: 12) }
        #expect(layout?.lines.count == 5001)
        let made = PerfSystem.footprint()

        let (table, window) = try await shown(parsed)
        defer { window.isHidden = true }
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(300))
        let open = PerfSystem.footprint()
        var steps: [Duration] = []
        let height = try #require(table.layout).height
        // A fast flick: a third of a screen a frame, through the whole diff.
        var y: CGFloat = 0
        while y < height - 800 {
            y += 267
            steps.append(clock.measure {
                autoreleasepool {
                    table.table.contentOffset.y = y
                    table.layoutIfNeeded()
                    CATransaction.flush()
                }
            })
            await Task.yield()
        }
        steps.sort()
        try await Task.sleep(for: .milliseconds(500))
        let scrolled = PerfSystem.footprint()
        print("DIFF_COST long=\(withVeryLongLines) bytes=\(patch.utf8.count) height=\(Int(height)) parse=\(parse) layout=\(wrap)"
            + " steps=\(steps.count) median=\(steps[steps.count / 2]) p99=\(steps[steps.count * 99 / 100]) worst=\(steps.last!)"
            + " memoryKB: parsed+layout=\((Int(made) - Int(started)) / 1024) onScreen=\((Int(open) - Int(started)) / 1024) afterScroll=\((Int(scrolled) - Int(started)) / 1024)")
        #expect(parse + wrap < .seconds(2))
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
            let strips = cell.contentView.subviews.map(\.frame).sorted { $0.minY < $1.minY }
            let seen = table.table.convert(table.table.bounds, to: cell).intersection(cell.bounds)
            #expect(strips.reduce(0) { $0 + $1.height } < 300 + 3 * 16 * layout.rowHeight)
            #expect(try #require(strips.first).minY <= seen.minY && #require(strips.last).maxY >= seen.maxY)
            #expect(zip(strips, strips.dropFirst()).allSatisfy { $0.maxY == $1.minY }, "no gap")
        }
    }

    @Test func itDraws() async throws {
        let diff = try #require(DiffParser.parse("""
        @@ -10,5 +10,6 @@ func load() async throws -> Page {
         \tlet url = base.appending(path: "items")
        -\treturn try await get(url)
        +\tlet page = try await get(url, retries: 3, timeout: .seconds(20), cache: .reload)
        +\treturn page // 漢字 👩‍💻
         }
         
         // end
        \\ No newline at end of file

        """))
        let (table, window) = try await shown(diff, size: CGSize(width: 390, height: 260))
        defer { window.isHidden = true }
        table.select(3...4)
        table.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: table.bounds).image { _ in table.drawHierarchy(in: table.bounds, afterScreenUpdates: true) }
        let png = try #require(image.pngData())
        #expect(png.count > 5000)
        try png.write(to: FileManager.default.temporaryDirectory.appending(path: "diff-table.png"))
        print("DIFF_SHOT \(FileManager.default.temporaryDirectory.path)/diff-table.png")
    }
}
