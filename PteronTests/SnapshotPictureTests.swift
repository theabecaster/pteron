import Metal
import RexKit
import XCTest
@testable import Pteron

/// A snapshot cut at its READY record by the filter every stream goes through.
func cutAtReady(_ snapshot: [UInt8]) throws -> (ready: [UInt8], rest: [UInt8]) {
    var filter = APCFilter(nonce: 7, passesSnapshot: true)
    var bytes: [UInt8] = [], ready: Int?, complete = false
    filter.process(Data(snapshot), snapshot: { part in
        switch part {
        case .begin: break
        case .bytes(let b): bytes += b
        case .ready: ready = bytes.count
        case .end(let whole): complete = whole
        }
        return true
    }, output: { _ in }, message: { _ in })
    let n = try XCTUnwrap(ready, "a snapshot has a READY record")
    XCTAssertTrue(complete)
    XCTAssertEqual(bytes, snapshot)
    return (Array(bytes.prefix(n)), Array(bytes.dropFirst(n)))
}

/// The image of a snapshot's screen (`SnapshotPicture`), made by the real decoder and renderer.
final class SnapshotPictureTests: XCTestCase {
    private let colors = GhosttyThemeColors(foreground: 0xffffff, background: 0x102030, cursor: 0xffffff,
                                            ansi: [UInt32](repeating: 0xffffff, count: 16))

    private func snapshot(_ text: String, cols: Int, rows: Int) throws -> [UInt8] {
        let core = GhosttyCore(cols: cols, rows: rows)
        core.feed(Array(text.utf8))
        core.sync()
        return try XCTUnwrap(core.encodeSnapshot())
    }

    private func request(_ bytes: [UInt8], width: CGFloat, fontSize: CGFloat = 12) -> SnapshotPicture.Request {
        let m = GhosttyGlyphAtlas(pointSize: fontSize, scale: 2).metrics
        return SnapshotPicture.Request(bytes: bytes, colors: colors, face: nil, fontSize: fontSize, scale: 2,
                                       cell: .init(width: m.cellWidth, height: m.cellHeight), width: width)
    }

    /// The distinct BGRX pixels of a row of cells.
    private func pixels(_ image: UIImage, y: Range<Int>) throws -> Set<UInt32> {
        let cg = try XCTUnwrap(image.cgImage)
        let data = try XCTUnwrap(cg.dataProvider?.data as Data?)
        var out = Set<UInt32>()
        for row in y {
            for x in 0..<cg.width {
                let i = row * cg.bytesPerRow + x * 4
                out.insert(UInt32(data[i + 2]) << 16 | UInt32(data[i + 1]) << 8 | UInt32(data[i]))
            }
        }
        return out
    }

    /// All a pane has when it asks for a picture: the bytes through READY, with none of the history.
    func testItIsMadeFromTheBytesThroughReadyAlone() throws {
        try XCTSkipIf(GhosttyMetal.shared == nil)
        let history = (0..<5000).map { "line \($0) of a long history\r\n" }.joined()
        let whole = try snapshot(history + "\u{1b}[H\u{1b}[2J$ ", cols: 40, rows: 10)
        let cut = try cutAtReady(whole)
        XCTAssertGreaterThan(cut.rest.count, 0)
        XCTAssertLessThan(cut.ready.count, whole.count)
        let r = request(cut.ready, width: 1000)
        let p = try XCTUnwrap(SnapshotPicture.draw(r, SnapshotPicture.Job()))
        XCTAssertEqual(p.cursorRow, 0)
        XCTAssertGreaterThan(try pixels(p.image, y: 0..<r.cell.height).count, 1, "the prompt")
        XCTAssertEqual(try pixels(p.image, y: (2 * r.cell.height)..<(10 * r.cell.height)), [0x102030], "a cleared screen")
        // The same bytes and the rest restore the whole terminal.
        let core = GhosttyCore()
        core.restore(snapshot: cut.ready + cut.rest) { XCTAssertEqual($0, whole.count) }
        core.sync()
        XCTAssertEqual(core.rowText(0), "$")
    }

    func testItIsTheScreenInThePanesColorsAtThePanesFont() throws {
        try XCTSkipIf(GhosttyMetal.shared == nil)
        let r = request(try cutAtReady(snapshot("hello\r\n\r\n$ ", cols: 40, rows: 10)).ready, width: 1000)
        let p = try XCTUnwrap(SnapshotPicture.draw(r, SnapshotPicture.Job()))
        XCTAssertEqual(p.size.width, CGFloat(40 * r.cell.width) / 2, accuracy: 0.01, "never enlarged to the pane's width")
        XCTAssertEqual(p.size.height, CGFloat(10 * r.cell.height) / 2, accuracy: 0.01)
        XCTAssertEqual(p.cursorRow, 2)
        XCTAssertEqual(p.image.cgImage?.width, 40 * r.cell.width)
        XCTAssertGreaterThan(try pixels(p.image, y: 0..<r.cell.height).count, 1, "text on the first row")
        XCTAssertEqual(try pixels(p.image, y: (5 * r.cell.height)..<(6 * r.cell.height)), [0x102030], "the background on a blank one")
    }

    func testAWideGridIsDrawnAtTheSizeItIsShownAt() throws {
        try XCTSkipIf(GhosttyMetal.shared == nil)
        let r = request(try cutAtReady(snapshot("wide", cols: 400, rows: 50)).ready, width: 400)
        let p = try XCTUnwrap(SnapshotPicture.draw(r, SnapshotPicture.Job()))
        XCTAssertEqual(p.size.width, 400, accuracy: 0.01)
        XCTAssertLessThan(try XCTUnwrap(p.image.cgImage).width, 400 * r.cell.width, "not at its full pixels")
        XCTAssertEqual(p.rowHeight * 50, p.size.height, accuracy: 0.01)
    }

    /// The wait for a picture is `EarlyPicture.delay` and this.
    func testWhatOneCosts() throws {
        try XCTSkipIf(GhosttyMetal.shared == nil)
        let words = ["let", "terminal", "+ added", "- gone", "→ 界面", "│ box ─", "done.", "0x1f"]
        for (cols, rows) in [(60, 50), (200, 55)] {
            var lines: [String] = []
            for row in 0..<(2000 + rows) {
                var line = ""
                for i in 0..<(cols / 10) {
                    let color = 31 + (i + row) % 7, word = words[(i * 3 + row) % words.count]
                    line += "\u{1b}[\(color)m\(word)\u{1b}[0m "
                }
                lines.append(line)
            }
            let cut = try cutAtReady(snapshot(lines.joined(separator: "\r\n"), cols: cols, rows: rows))
            let m = GhosttyGlyphAtlas(pointSize: 12, scale: 3).metrics
            let r = SnapshotPicture.Request(bytes: cut.ready, colors: colors, face: nil, fontSize: 12, scale: 3,
                                            cell: .init(width: m.cellWidth, height: m.cellHeight), width: 402)
            var ms: [Double] = []
            for _ in 0..<9 {
                let start = CACurrentMediaTime()
                XCTAssertNotNil(SnapshotPicture.draw(r, SnapshotPicture.Job()))
                ms.append((CACurrentMediaTime() - start) * 1e3)
            }
            print(String(format: "PERF picture %dx%d, %d KB to READY: first %.0f ms, median %.0f ms, slowest %.0f ms",
                         cols, rows, cut.ready.count >> 10, ms[0], ms.sorted()[4], ms.max() ?? 0))
        }
    }

    func testNoPictureOfBytesThatDontDecodeOrOfAGridTooLarge() throws {
        let bytes = try snapshot("x", cols: 40, rows: 10)
        XCTAssertNil(SnapshotPicture.draw(request(Array(bytes.prefix(60)), width: 400), SnapshotPicture.Job()))
        XCTAssertTrue(SnapshotPicture.mayDraw(width: 4000, height: 3000))
        XCTAssertFalse(SnapshotPicture.mayDraw(width: 4000, height: 3001))
        XCTAssertFalse(SnapshotPicture.mayDraw(width: 20_000, height: 10))
        XCTAssertFalse(SnapshotPicture.mayDraw(width: 0, height: 10))
    }

    /// iOS ends an app that hands the GPU work from the background.
    func testACancelledJobSubmitsNothing() throws {
        let metal = try XCTUnwrap(GhosttyMetal.shared)
        let job = SnapshotPicture.Job()
        let first = try XCTUnwrap(metal.queue.makeCommandBuffer())
        XCTAssertTrue(job.submit(first))
        first.waitUntilCompleted()
        job.cancel()
        let late = try XCTUnwrap(metal.queue.makeCommandBuffer())
        XCTAssertFalse(job.submit(late))
        XCTAssertEqual(late.status, .notEnqueued)
        XCTAssertNil(SnapshotPicture.draw(request(try snapshot("x", cols: 40, rows: 10), width: 400), job))
    }
}
