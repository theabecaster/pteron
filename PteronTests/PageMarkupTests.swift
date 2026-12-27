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

    static func line(_ from: CGPoint, _ to: CGPoint) -> PKStroke {
        let points = (0...20).map { i -> PKStrokePoint in
            let t = CGFloat(i) / 20
            return PKStrokePoint(location: CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), timeOffset: Double(i) / 100,
                                 size: CGSize(width: 8, height: 8), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: PKInk(.monoline, color: PageMarkup.ink), path: PKStrokePath(controlPoints: points, creationDate: Date()))
    }

    /// Red, green and blue of a PNG's pixel, 0 to 255.
    static func pixel(_ png: Data, _ x: Int, _ y: Int) throws -> [UInt8] {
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
        // The second one is in another band of the drawing, across its edge.
        let png = MarkupPicture.png(page, PKDrawing(strokes: [Self.line(CGPoint(x: 40, y: 60), CGPoint(x: 120, y: 60)),
                                                              Self.line(CGPoint(x: 180, y: 150), CGPoint(x: 180, y: 280))]))
        XCTAssertEqual(UIImage(data: png)?.cgImage?.width, 400)
        let mark = try Self.pixel(png, 160, 120)
        XCTAssertTrue(mark[0] > 180 && mark[1] < 120 && mark[2] < 120, "\(mark)")
        XCTAssertEqual(try Self.pixel(png, 160, 180), [255, 255, 255])
        XCTAssertEqual(try Self.pixel(png, 160, 480), [255, 255, 255], "not upside down")
        for y in stride(from: 320, to: 540, by: 4) {
            let mark = try Self.pixel(png, 360, y)
            XCTAssertTrue(mark[0] > 180 && mark[1] < 120, "no gap at \(y): \(mark)")
        }
    }

    func testNoMarkAndAMarkOutsideLeaveThePageAsItIs() {
        let page = picture(CGSize(width: 200, height: 300)), plain = MarkupPicture.png(page, PKDrawing())
        XCTAssertEqual(MarkupPicture.png(page, PKDrawing(strokes: [Self.line(CGPoint(x: 400, y: 10), CGPoint(x: 500, y: 10))])), plain)
    }

    func testAPictureIsNeverLargerThanAnAgentReads() {
        let png = MarkupPicture.png(picture(CGSize(width: 1300, height: 700), scale: 3), PKDrawing())
        XCTAssertEqual(UIImage(data: png)?.cgImage?.width, 3000)
        // Nor is the one it is made from.
        XCTAssertEqual(MarkupPicture.width(of: CGSize(width: 390, height: 700), scale: 3), 390)
        XCTAssertEqual(MarkupPicture.width(of: CGSize(width: 1300, height: 700), scale: 3), 1000)
        XCTAssertEqual(MarkupPicture.width(of: CGSize(width: 1000, height: 2000), scale: 2), 750)
    }

    /// One drawing, put there once: every size keeps it, at the same place on the picture.
    func testARotationOnlyScalesTheBoard() throws {
        let screen = PageMarkup(picture: picture(CGSize(width: 390, height: 700))) { _, _ in }
        screen.loadViewIfNeeded()
        screen.canvas.drawing = PKDrawing(strokes: [Self.line(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100))])
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390), CGSize(width: 320, height: 480), CGSize(width: 1000, height: 800)] {
            screen.view.frame = CGRect(origin: .zero, size: size)
            screen.view.layoutIfNeeded()
            let canvas = screen.canvas
            XCTAssertEqual(canvas.bounds, CGRect(x: 0, y: 0, width: 390, height: 700), "the canvas keeps the picture's points")
            XCTAssertEqual(canvas.frame, screen.board.bounds)
            XCTAssertEqual(canvas.zoomScale, 1)
            XCTAssertTrue(screen.view.bounds.contains(screen.board.frame), "all of the picture shows at \(size)")
            XCTAssertLessThanOrEqual(screen.board.transform.a, 1)
            XCTAssertEqual(screen.board.transform.a, screen.board.transform.d)
            XCTAssertEqual(canvas.drawing.strokes.count, 1, "at \(size)")
            let stroke = try XCTUnwrap(canvas.drawing.strokes.first)
            XCTAssertEqual(stroke.transform, .identity)
            XCTAssertEqual(stroke.path.first?.location, CGPoint(x: 100, y: 100))
            XCTAssertEqual(stroke.path.last?.location, CGPoint(x: 200, y: 100))
            for button in [screen.cancelButton, screen.undoButton, screen.nextButton] {
                XCTAssertGreaterThanOrEqual(button.frame.height, 44)
                XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            }
        }
    }

    // MARK: On screen

    private func window() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        addTeardownBlock { @MainActor in
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
        }
        return window
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<600 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// Next lets the page's bitmap go; back from Send To both are as they were.
    func testThePageIsSetAsideWhileSendToIsUp() async throws {
        final class Seen { var made: [Data] = [] }
        let seen = Seen(), window = try window()
        weak var bitmap: UIImage?
        let screen: PageMarkup = {
            let page = picture(CGSize(width: 200, height: 300))
            bitmap = page
            return PageMarkup(picture: page) { _, png in seen.made.append(png) }
        }()
        screen.loadViewIfNeeded()
        window.rootViewController?.present(screen, animated: false)
        screen.canvas.drawing = PKDrawing(strokes: [Self.line(CGPoint(x: 40, y: 60), CGPoint(x: 120, y: 60))])
        for round in 1...2 {
            screen.makePicture()
            let made = await eventually { seen.made.count == round }
            XCTAssertTrue(made)
            XCTAssertTrue(screen.isSetAside)
            XCTAssertFalse(screen.nextButton.isEnabled || screen.undoButton.isEnabled)
            let gone = await eventually { bitmap == nil }
            XCTAssertTrue(gone, "the page's bitmap")
            screen.resume()
            XCTAssertFalse(screen.isSetAside)
            XCTAssertEqual(screen.canvas.drawing.strokes.count, 1)
            XCTAssertTrue(screen.nextButton.isEnabled && screen.undoButton.isEnabled)
        }
        for png in seen.made {
            XCTAssertEqual(UIImage(data: png)?.cgImage?.height, 600)
            let mark = try Self.pixel(png, 160, 120)
            XCTAssertTrue(mark[0] > 180 && mark[1] < 120, "\(mark)")
        }
    }

    /// The agent's pane closes while the page slides away: nothing of the page is in its draft,
    /// and the list is back with the picture for another. Cancelled, nothing holds the list.
    func testAPickWhosePaneClosesMeanwhileIsAskedAgain() async throws {
        let (model, server) = try model(), window = try window(), root = try XCTUnwrap(window.rootViewController)
        defer { Notice.shared.dismiss() }
        let markup = model.ports.markup(server, block: "dev"), png = MarkupPicture.png(picture(CGSize(width: 20, height: 20)), PKDrawing())
        let page = PreviewPage(load: try XCTUnwrap(URL(string: "http://127.0.0.1:9/")), shown: "localhost:3000")
        XCTAssertTrue(PreviewBrowser.present(page, over: root.view, markup: markup, onClose: {}))
        let browser = try XCTUnwrap(root.presentedViewController as? PreviewBrowser)
        let up = await eventually { !browser.isBeingPresented }
        XCTAssertTrue(up)
        markup.send(MarkedPage(address: "http://localhost:3000/a", png: png), browser, browser)
        func list(over screen: UIViewController) -> DraftTargetScreen? {
            (screen.presentedViewController as? DraftTargetScreen).flatMap { $0.isBeingPresented || $0.isBeingDismissed ? nil : $0 }
        }
        let first = await eventually { list(over: browser) != nil }
        XCTAssertTrue(first)
        list(over: browser)?.pickFirst?()
        server.views["s1"] = Self.view(["dev"], ["far"])
        let again = await eventually { list(over: root) != nil }
        XCTAssertTrue(again, "the list is back")
        XCTAssertEqual(Notice.shared.message, Messages.agentPaneClosed)
        XCTAssertTrue(model.compose.slots.slot(for: .init(server: server.id, session: "s1", block: "near")).draft.isEmpty)
        weak let shown = list(over: root)
        shown?.pickFirst?()
        let slot = model.compose.slots.slot(for: .init(server: server.id, session: "s1", block: "far"))
        let landed = await eventually { slot.draft.files.count == 1 }
        XCTAssertTrue(landed)
        XCTAssertEqual(slot.text, "http://localhost:3000/a\n\n")
        let released = await eventually { shown == nil && root.presentedViewController == nil }
        XCTAssertTrue(released, "the list, and the page in it")
        slot.draft = ComposeDraft()
    }

    /// Send To turned down: the page it held is gone with it, also where a script could have picked.
    func testNothingHoldsThePageAfterACancel() async throws {
        let (model, server) = try model(), window = try window(), root = try XCTUnwrap(window.rootViewController)
        let browser = PreviewBrowser(page: PreviewPage(load: try XCTUnwrap(URL(string: "http://127.0.0.1:9/")), shown: "localhost:3000"), onClose: {})
        model.ports.markup(server, block: "dev").send(MarkedPage(address: "http://localhost:3000/", png: Data([1])), root, browser)
        weak let shown = root.presentedViewController as? DraftTargetScreen
        XCTAssertNotNil(shown)
        let up = await eventually { shown?.isBeingPresented == false }
        XCTAssertTrue(up)
        root.dismiss(animated: false)
        let released = await eventually { shown == nil }
        XCTAssertTrue(released)
    }

    func testUndoTakesTheLastStroke() {
        let screen = PageMarkup(picture: picture(CGSize(width: 300, height: 300))) { _, _ in }
        screen.loadViewIfNeeded()
        XCTAssertFalse(screen.undoButton.isEnabled)
        let canvas = screen.canvas
        canvas.drawing = PKDrawing(strokes: [Self.line(CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 10)), Self.line(CGPoint(x: 10, y: 90), CGPoint(x: 50, y: 90))])
        screen.canvasViewDrawingDidChange(canvas)
        XCTAssertTrue(screen.undoButton.isEnabled)
        screen.undoStroke()
        XCTAssertEqual(canvas.drawing.strokes.count, 1)
        XCTAssertLessThan(canvas.drawing.bounds.maxY, 50)
        screen.undoStroke()
        screen.undoStroke()
        XCTAssertFalse(screen.undoButton.isEnabled)
    }

    // MARK: Into the draft

    /// Session s1 with two tabs of these panes.
    private static func view(_ first: [String], _ second: [String]) -> SessionView {
        func tab(_ id: String, _ blocks: [String]) -> JSONObject {
            ["window_id": id, "layers": [["kind": "tiled", "blocks": blocks.map {
                ["block_id": $0, "creator_name": "com.superlogical.terminal"] as JSONObject
            }] as JSONObject]]
        }
        return SessionView(["revision": 1, "session_id": "s1", "active_window_id": "w1", "windows": [tab("w1", first), tab("w2", second)]])
    }

    private func model() throws -> (AppModel, ServerConnection) {
        let suite = "page-markup-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let model = AppModel(prefs: Prefs(defaults: defaults), connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers.append(server)
        server.sessions = [SessionEntry(id: "s1", label: "s1")]
        server.views = ["s1": Self.view(["dev", "near"], ["far"])]
        for (block, folder) in [("dev", "/w/app"), ("near", "/w/app"), ("far", "/x")] {
            var meta = BlockMeta()
            if block != "dev" { meta.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": "idle"])] }
            meta.pwd = folder
            meta.foreground = block == "dev" ? "node" : "claude"
            meta.foregroundPID = 7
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
        XCTAssertEqual(agents.map(\.key.blockID), ["near", "far"])
        let near = try XCTUnwrap(agents.first)
        let png = MarkupPicture.png(picture(CGSize(width: 20, height: 20)), PKDrawing())
        XCTAssertTrue(model.ports.addToDraft(MarkedPage(address: "http://localhost:3000/a", png: png), of: near, on: server))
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
        XCTAssertTrue(model.ports.draftTargets(server, port: "dev").contains { $0.key.blockID == "far" && $0.key.kind == nil })
    }

    func testAnAgentThatEndedGetsNothingAndNoCopyIsLeft() throws {
        let (model, server) = try model()
        let near = try XCTUnwrap(model.ports.draftTargets(server, port: "dev").first)
        let before = outgoing()
        server.meta["near"] = BlockMeta()
        XCTAssertFalse(model.ports.addToDraft(MarkedPage(address: "http://localhost:3000/", png: Data([1])), of: near, on: server))
        XCTAssertEqual(outgoing(), before)
        XCTAssertTrue(model.compose.slots.slot(for: .init(server: server.id, session: "s1", block: "near")).draft.isEmpty)
        XCTAssertFalse(model.ports.draftTargets(server, port: "dev").contains { $0.key.blockID == "near" })
    }

    /// Another run of the same agent, or an exit the list doesn't show yet: not the one listed.
    func testAnotherRunOfTheAgentGetsNothing() throws {
        let (model, server) = try model()
        defer { Notice.shared.dismiss() }
        let near = try XCTUnwrap(model.ports.draftTargets(server, port: "dev").first)
        let before = outgoing(), seen = try XCTUnwrap(server.meta["near"])
        var another = seen, ended = seen
        another.foregroundPID = 8
        ended.exited = true
        for now in [another, ended] {
            server.pendingMeta["near"] = now
            XCTAssertFalse(model.ports.addToDraft(MarkedPage(address: "http://localhost:3000/", png: Data([1])), of: near, on: server))
            XCTAssertEqual(Notice.shared.message, Messages.agentNotRunning)
        }
        server.pendingMeta = [:]
        server.phase = .idle
        XCTAssertFalse(model.ports.addToDraft(MarkedPage(address: "http://localhost:3000/", png: Data([1])), of: near, on: server))
        XCTAssertEqual(outgoing(), before)
        XCTAssertTrue(model.compose.slots.slot(for: .init(server: server.id, session: "s1", block: "near")).draft.isEmpty)
    }
}
