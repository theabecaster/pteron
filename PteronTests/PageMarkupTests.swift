import PencilKit
import RexKit
import UIKit
import XCTest
@testable import Pteron

@MainActor
final class PageMarkupTests: XCTestCase {
    private func picture(_ size: CGSize, scale: CGFloat = 2) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(size: size, format: format).image {
            UIColor.white.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func line(_ from: CGPoint, _ to: CGPoint) -> PKStroke {
        let points = (0...20).map { i -> PKStrokePoint in
            let t = CGFloat(i) / 20
            return PKStrokePoint(location: CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), timeOffset: Double(i) / 100,
                                 size: CGSize(width: 8, height: 8), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: PKInk(.monoline, color: PageMarkup.ink), path: PKStrokePath(controlPoints: points, creationDate: Date()))
    }

    /// Red, green and blue of a PNG's pixel, 0 to 255.
    private func pixel(_ png: Data, _ x: Int, _ y: Int) throws -> [UInt8] {
        let image = try XCTUnwrap(UIImage(data: png)?.cgImage)
        var out = [UInt8](repeating: 0, count: 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: &out, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return Array(out.prefix(3))
    }

    func testAMarkIsInThePictureWhereItWasDrawnInRed() throws {
        let page = picture(CGSize(width: 200, height: 300))
        let ink = MarkupPicture.ink(PKDrawing(strokes: [line(CGPoint(x: 40, y: 60), CGPoint(x: 120, y: 60))]), on: page)
        let png = MarkupPicture.png(page, ink)
        XCTAssertEqual(UIImage(data: png)?.cgImage?.width, 400)
        let mark = try pixel(png, 160, 120)
        XCTAssertTrue(mark[0] > 180 && mark[1] < 120 && mark[2] < 120, "\(mark)")
        XCTAssertEqual(try pixel(png, 160, 180), [255, 255, 255])
        XCTAssertEqual(try pixel(png, 160, 480), [255, 255, 255], "not upside down")
    }

    func testNoMarkAndAMarkOutsideAreNoInk() {
        let page = picture(CGSize(width: 200, height: 300))
        XCTAssertNil(MarkupPicture.ink(PKDrawing(), on: page))
        XCTAssertNil(MarkupPicture.ink(PKDrawing(strokes: [line(CGPoint(x: 400, y: 10), CGPoint(x: 500, y: 10))]), on: page))
    }

    func testAPictureIsNeverLargerThanAnAgentReads() {
        let png = MarkupPicture.png(picture(CGSize(width: 1300, height: 700), scale: 3), nil)
        XCTAssertEqual(UIImage(data: png)?.cgImage?.width, 3000)
    }

    func testARotationOnlyScalesTheBoard() {
        let screen = PageMarkup(picture: picture(CGSize(width: 390, height: 700))) { _, _ in }
        let stroke = line(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100))
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390), CGSize(width: 320, height: 480), CGSize(width: 1000, height: 800)] {
            screen.view.frame = CGRect(origin: .zero, size: size)
            screen.view.layoutIfNeeded()
            if screen.canvas.drawing.strokes.isEmpty { screen.canvas.drawing = PKDrawing(strokes: [stroke]) }
            XCTAssertEqual(screen.canvas.bounds, CGRect(x: 0, y: 0, width: 390, height: 700), "the canvas keeps the picture's points")
            XCTAssertEqual(screen.canvas.frame, screen.board.bounds)
            XCTAssertEqual(screen.canvas.zoomScale, 1)
            XCTAssertTrue(screen.view.bounds.contains(screen.board.frame), "all of the picture shows at \(size)")
            XCTAssertLessThanOrEqual(screen.board.transform.a, 1)
            XCTAssertEqual(screen.board.transform.a, screen.board.transform.d)
        }
        XCTAssertEqual(screen.canvas.drawing.bounds.midX, 150, accuracy: 2)
    }

    func testUndoTakesTheLastStroke() {
        let screen = PageMarkup(picture: picture(CGSize(width: 300, height: 300))) { _, _ in }
        screen.loadViewIfNeeded()
        XCTAssertFalse(screen.undoButton.isEnabled)
        screen.canvas.drawing = PKDrawing(strokes: [line(CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 10)), line(CGPoint(x: 10, y: 90), CGPoint(x: 50, y: 90))])
        screen.canvasViewDrawingDidChange(screen.canvas)
        XCTAssertTrue(screen.undoButton.isEnabled)
        screen.undoStroke()
        XCTAssertEqual(screen.canvas.drawing.strokes.count, 1)
        XCTAssertLessThan(screen.canvas.drawing.bounds.maxY, 50)
        screen.undoStroke()
        screen.undoStroke()
        XCTAssertFalse(screen.undoButton.isEnabled)
    }

    // MARK: Into the draft

    private func model() throws -> (AppModel, ServerConnection) {
        let suite = "page-markup-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let model = AppModel(prefs: Prefs(defaults: defaults), connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers.append(server)
        func tab(_ id: String, _ blocks: [String]) -> JSONObject {
            ["window_id": id, "layers": [["kind": "tiled", "blocks": blocks.map {
                ["block_id": $0, "creator_name": "com.superlogical.terminal"] as JSONObject
            }] as JSONObject]]
        }
        server.sessions = [SessionEntry(id: "s1", label: "s1")]
        server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "active_window_id": "w1",
                                           "windows": [tab("w1", ["dev", "near"]), tab("w2", ["far"])]])]
        for (block, folder) in [("dev", "/w/app"), ("near", "/w/app"), ("far", "/x")] {
            var meta = BlockMeta()
            if block != "dev" { meta.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": "idle"])] }
            meta.pwd = folder
            server.meta[block] = meta
        }
        server.phase = .online
        server.synced = true
        server.agentsWereRead()
        return (model, server)
    }

    private func outgoing() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: FileStaging.outgoing.path).count) ?? 0 }

    func testThePageLandsInThePickedAgentsDraftAndNowhereElse() throws {
        let (model, server) = try model()
        let agents = model.ports.draftTargets(server, port: "dev")
        XCTAssertEqual(agents.map(\.blockID), ["near", "far"])
        let near = try XCTUnwrap(agents.first)
        let png = MarkupPicture.png(picture(CGSize(width: 20, height: 20)), nil)
        XCTAssertNotNil(model.ports.addToDraft(MarkedPage(address: "http://localhost:3000/a", png: png), of: near, on: server))
        let slot = model.compose.slots.slot(for: .init(server: server.id, session: "s1", block: "near"))
        XCTAssertEqual(slot.text, "http://localhost:3000/a\n\n")
        XCTAssertEqual(slot.draft.files.count, 1)
        XCTAssertTrue(model.compose.slots.slot(for: .init(server: server.id, session: "s1", block: "far")).draft.isEmpty)
        slot.draft = ComposeDraft()
    }

    /// The app offers an agent it doesn't know by name wherever it lists agents: here too.
    func testAnAgentOfAnUnknownKindIsOffered() throws {
        let (model, server) = try model()
        var meta = BlockMeta()
        meta.statuses = ["agent": ProgramStatus(["id": "agent", "app": "Agent", "state": "working"])]
        server.meta["far"] = meta
        XCTAssertTrue(model.ports.draftTargets(server, port: "dev").contains { $0.blockID == "far" && $0.kind == nil })
    }

    func testAnAgentThatEndedGetsNothingAndNoCopyIsLeft() throws {
        let (model, server) = try model()
        let near = try XCTUnwrap(model.ports.draftTargets(server, port: "dev").first)
        let before = outgoing()
        server.meta["near"] = BlockMeta()
        XCTAssertNil(model.ports.addToDraft(MarkedPage(address: "http://localhost:3000/", png: Data([1])), of: near, on: server))
        XCTAssertEqual(outgoing(), before)
        XCTAssertTrue(model.compose.slots.slot(for: .init(server: server.id, session: "s1", block: "near")).draft.isEmpty)
        XCTAssertFalse(model.ports.draftTargets(server, port: "dev").contains { $0.blockID == "near" })
    }
}
