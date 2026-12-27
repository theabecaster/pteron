import CoreText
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
            let shown = table.table.visibleCells.flatMap(strips).filter { $0.convert($0.bounds, to: table).intersects(table.bounds) }
            #expect(shown.count >= Int(800 / layout.rowHeight) && shown.allSatisfy { $0.layer.contents != nil }, "and that is drawn")
        }
    }

    /// The pixels of a view.
    private struct Ink {
        private static let scale: CGFloat = 2
        private let width: Int, height: Int
        private let pixels: [UInt32]

        @MainActor init(_ view: UIView) throws {
            let format = UIGraphicsImageRendererFormat()
            (format.scale, format.preferredRange) = (Self.scale, .standard)
            let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { view.layer.render(in: $0.cgContext) }
            let source = try #require(image.cgImage)
            (width, height) = (source.width, source.height)
            let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            let count = source.width * source.height
            pixels = withExtendedLifetime(ctx) {
                Array(UnsafeBufferPointer(start: ctx.data?.assumingMemoryBound(to: UInt32.self), count: count))
            }
        }

        /// Around everything in `rect` that isn't its most common color. Nil when it has only that.
        func box(in rect: CGRect) -> CGRect? {
            let xs = max(0, Int(ceil(rect.minX * Self.scale)))..<min(width, Int(rect.maxX * Self.scale))
            let ys = max(0, Int(ceil(rect.minY * Self.scale)))..<min(height, Int(rect.maxY * Self.scale))
            var counts: [UInt32: Int] = [:]
            for y in ys { for x in xs { counts[pixels[y * width + x], default: 0] += 1 } }
            guard let ground = counts.max(by: { $0.value < $1.value })?.key else { return nil }
            func isInk(_ p: UInt32) -> Bool {
                stride(from: UInt32(0), to: 24, by: 8).contains { abs(Int(p >> $0 & 0xff) - Int(ground >> $0 & 0xff)) > 24 }
            }
            var box = CGRect.null
            for y in ys {
                for x in xs where isInk(pixels[y * width + x]) { box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) }
            }
            return box.isNull ? nil : box.applying(CGAffineTransform(scaleX: 1 / Self.scale, y: 1 / Self.scale))
        }
    }

    private func strips(in view: UIView) -> [UIView] {
        view.subviews.flatMap { "\(type(of: $0))".contains("DiffCanvas") ? [$0] : strips(in: $0) }
    }

    /// Every row's text is really drawn, where the layout says and uncut, and nothing outside its
    /// line: at a large size, in a narrow window and in Arabic.
    @Test(arguments: [(CGFloat(320), CGFloat(24)), (390, 12), (951, 14)])
    func everyLineIsInsideItsRow(width: CGFloat, fontSize: CGFloat) async throws {
        let (table, window) = try await shown(DiffLayoutTests.added(["مرحبا بالعالم", "jgpqyA", String(repeating: "word ", count: 30), "漢字", "", "\tx"]),
                                              size: CGSize(width: width, height: 800), fontSize: fontSize)
        defer { window.isHidden = true }
        let layout = try #require(table.layout), font = RexFont.ui(fontSize), advance = DiffLayout.advance(font)
        func wide(_ text: some StringProtocol) -> CGFloat {
            let string = CFAttributedStringCreate(nil, String(text) as CFString, DiffLayout.attributes(font))!
            return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil))
        }
        for row in 0..<7 {
            let cell = try #require(table.table.cellForRow(at: IndexPath(row: row, section: 0)))
            #expect(abs(cell.frame.minY - layout.tops[row]) < 0.5 && abs(cell.frame.height - layout.height(of: row)) < 0.5)
            #expect(strips(in: cell).allSatisfy { cell.bounds.insetBy(dx: -0.5, dy: -0.5).contains($0.frame) })
            let ink = try Ink(cell), top = DiffLayout.padding(layout.lines[row])
            for (r, text) in layout.rows(of: row).enumerated() {
                let y = top + CGFloat(r) * layout.rowHeight
                let drawn = ink.box(in: CGRect(x: layout.textX, y: y, width: width - layout.textX, height: layout.rowHeight))
                var code = text
                while code.last == " " { code.removeLast() }
                guard !code.isEmpty else {
                    #expect(drawn == nil, "nothing to draw in line \(row)")
                    continue
                }
                let box = try #require(drawn, "line \(row), row \(r) is not drawn")
                let start = layout.textX + wide(code.prefix { $0 == " " }), end = layout.textX + wide(code)
                #expect(box.minX > start - advance / 2 && box.minX < start + advance, "line \(row), row \(r)")
                #expect(box.maxX > end - advance && box.maxX < min(end + advance / 2, width - 0.5), "line \(row), row \(r)")
                if row == 2 { #expect(box.minY > y + 0.4 && box.maxY < y + layout.rowHeight - 0.4, "neither head nor tail is cut") }
            }
            let left = CGRect(x: 0, y: top, width: layout.gutter, height: layout.rowHeight)
            let mark = CGRect(x: layout.markX, y: top, width: layout.textX - layout.markX, height: layout.rowHeight)
            #expect((ink.box(in: left) != nil) == (row > 0) && (ink.box(in: mark) != nil) == (row > 0), "a number and a mark, but for a header")
        }
    }

    /// Too narrow for the fewest columns: the rows keep them, and the cell's edge cuts what is over.
    @Test func aWindowTooNarrowCutsItsRowsAtTheEdge() async throws {
        let (table, window) = try await shown(DiffLayoutTests.added([String(repeating: "x", count: 20)]), size: CGSize(width: 60, height: 300))
        defer { window.isHidden = true }
        let layout = try #require(table.layout), cell = try #require(table.table.cellForRow(at: IndexPath(row: 1, section: 0)))
        #expect(layout.rows(of: 1).map(\.count) == [8, 8, 4])
        #expect(strips(in: cell).allSatisfy { $0.frame.maxX <= 60 })
        let ink = try Ink(cell)
        let boxes = try (0..<3).map { r in
            try #require(ink.box(in: CGRect(x: layout.textX, y: CGFloat(r) * layout.rowHeight, width: 60 - layout.textX, height: layout.rowHeight)))
        }
        #expect(boxes[0].maxX > 60 - DiffLayout.advance(RexFont.ui(12)) && boxes[0].maxX == boxes[1].maxX)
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
