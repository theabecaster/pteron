import Metal
import XCTest
@testable import Pteron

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

    func testItIsTheScreenInThePanesColorsAtThePanesFont() throws {
        try XCTSkipIf(GhosttyMetal.shared == nil)
        let r = request(try snapshot("hello\r\n\r\n$ ", cols: 40, rows: 10), width: 1000)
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
        let r = request(try snapshot("wide", cols: 400, rows: 50), width: 400)
        let p = try XCTUnwrap(SnapshotPicture.draw(r, SnapshotPicture.Job()))
        XCTAssertEqual(p.size.width, 400, accuracy: 0.01)
        XCTAssertLessThan(try XCTUnwrap(p.image.cgImage).width, 400 * r.cell.width, "not at its full pixels")
        XCTAssertEqual(p.rowHeight * 50, p.size.height, accuracy: 0.01)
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
