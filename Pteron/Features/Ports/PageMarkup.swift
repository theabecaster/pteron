import ImageIO
import PencilKit
import UIKit

/// A marked-up page on its way to an agent's draft.
struct MarkedPage {
    /// The page's address as its computer knows it.
    var address: String
    var png: Data
}

/// Mark Up Page: a still picture of the page as it was on screen, to draw on with a finger in red
/// (docs/terminal.md, Mark Up Page). Cancel, Undo and Next, and nothing else.
///
/// The picture and the canvas over it share one board, always as large as the picture's own
/// points; a rotation, a fold or a resized window only scales and moves the board. So a mark has
/// one place on the picture for good. Nothing of the page is written to disk here.
///
/// A bitmap of the page is tens of megabytes, so there is one at a time: once Next has its PNG
/// the picture and the canvas go (`Aside`), and `resume` makes them again for a person who comes
/// back from Send To.
@MainActor
final class PageMarkup: UIViewController, PKCanvasViewDelegate {
    /// Nil while the marked picture is handed over (`aside`).
    private var picture: UIImage?
    private let size: CGSize
    /// Next, with the marked picture as a PNG.
    private let onNext: (PageMarkup, Data) -> Void
    private(set) var canvas: PKCanvasView?
    private let still = UIImageView()
    let board = UIView()
    private let bar = UIStackView()
    private(set) lazy var cancelButton = button("Cancel") { $0.dismiss(animated: true) }
    private(set) lazy var undoButton = button("Undo") { $0.undoStroke() }
    private(set) lazy var nextButton = button("Next", prominent: true) { $0.makePicture() }
    /// The marked picture is being made.
    private var working = false

    /// What is kept of the page and the marks while Send To is up: compressed, and strokes.
    private struct Aside {
        var page: Data
        var scale: CGFloat
        var drawing: PKDrawing
    }
    private var aside: Aside?

    static let ink = UIColor(red: 1, green: 0.18, blue: 0.13, alpha: 1)

    init(picture: UIImage, onNext: @escaping (PageMarkup, Data) -> Void) {
        self.picture = picture
        size = picture.size
        self.onNext = onNext
        super.init(nibName: nil, bundle: nil)
        // Not a sheet: a stroke down would pull a sheet away.
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Strokes are undone by the button alone, so nothing of theirs goes to the window's undo.
    override var undoManager: UndoManager? { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground
        board.bounds = CGRect(origin: .zero, size: size)
        still.image = picture
        still.frame = board.bounds
        board.addSubview(still)
        addCanvas(PKDrawing())
        view.addSubview(board)
        for v in [cancelButton, UIView(), undoButton, nextButton] { bar.addArrangedSubview(v) }
        bar.spacing = 10
        bar.alignment = .center
        view.addSubview(bar)
        refresh()
    }

    private func addCanvas(_ drawing: PKDrawing) {
        let canvas = PKCanvasView()
        canvas.frame = board.bounds
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        // In dark mode the canvas would show another red than the one in the picture.
        canvas.overrideUserInterfaceStyle = .light
        canvas.drawingPolicy = .anyInput
        canvas.tool = PKInkingTool(.monoline, color: Self.ink, width: 5)
        // It is a scroll view, and must never move under the picture.
        canvas.isScrollEnabled = false
        canvas.minimumZoomScale = 1
        canvas.maximumZoomScale = 1
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.contentSize = size
        canvas.drawing = drawing
        canvas.delegate = self
        canvas.isAccessibilityElement = true
        canvas.accessibilityLabel = "Picture of the page"
        canvas.accessibilityTraits = [.image, .allowsDirectInteraction]
        board.addSubview(canvas)
        self.canvas = canvas
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.bounds.inset(by: view.safeAreaInsets)
        var row = safe
        // Beside the window controls of an iPad window.
        if #available(iOS 26.0, *) { row = view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)).layoutFrame }
        bar.frame = CGRect(x: row.minX + 16, y: safe.minY + 4, width: max(0, row.width - 32), height: 48)
        let room = CGRect(x: safe.minX, y: bar.frame.maxY, width: safe.width, height: safe.maxY - bar.frame.maxY).insetBy(dx: 8, dy: 8)
        let scale = MarkupPicture.fit(size, in: room.size)
        board.transform = CGAffineTransform(scaleX: scale, y: scale)
        board.center = CGPoint(x: room.midX, y: room.midY)
    }

    private func button(_ title: String, prominent: Bool = false, _ action: @escaping @MainActor (PageMarkup) -> Void) -> UIButton {
        var style: UIButton.Configuration
        if #available(iOS 26.0, *) { style = prominent ? .prominentGlass() : .glass() } else { style = prominent ? .filled() : .plain() }
        style.title = title
        style.cornerStyle = .capsule
        let button = UIButton(configuration: style, primaryAction: UIAction { [weak self] _ in if let self { action(self) } })
        button.maximumContentSizeCategory = .extraExtraLarge
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    private func refresh() {
        undoButton.isEnabled = !working && canvas?.drawing.strokes.isEmpty == false
        nextButton.isEnabled = !working && canvas != nil
        canvas?.isUserInteractionEnabled = !working
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) { refresh() }

    func undoStroke() {
        guard let canvas else { return }
        canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes.dropLast())
        refresh()
    }

    func makePicture() {
        guard !working, let picture, let drawing = canvas?.drawing else { return }
        working = true
        refresh()
        let shown = min(1200, max(board.frame.width, board.frame.height) * 2)
        Task {
            // Tens of megabytes of pixels: not on the main thread.
            let (png, page, small) = await Task.detached(priority: .userInitiated) {
                let png = MarkupPicture.png(picture, drawing)
                return (png, drawing.strokes.isEmpty ? png : picture.pngData(), MarkupPicture.small(png, longest: shown))
            }.value
            working = false
            // Cancelled, or the browser closed, meanwhile.
            guard viewIfLoaded?.window != nil, !isBeingDismissed, presentedViewController == nil else { return refresh() }
            if let page {
                aside = Aside(page: page, scale: picture.scale, drawing: drawing)
                self.picture = nil
                still.image = small
                canvas?.removeFromSuperview()
                canvas = nil
            }
            refresh()
            onNext(self, png)
        }
    }

    /// Send To went away without a pick: the page and its marks are there to go on with.
    func resume() {
        guard let aside, let page = UIImage(data: aside.page, scale: aside.scale) else { return }
        self.aside = nil
        picture = page
        still.image = page
        addCanvas(aside.drawing)
        refresh()
    }

    /// No full-size bitmap of the page is held (tests read it).
    var isSetAside: Bool { picture == nil && canvas == nil }
}

/// The picture with the marks in it.
enum MarkupPicture {
    /// The scale at which all of a picture shows in `room`, never larger than it was on screen.
    static func fit(_ size: CGSize, in room: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0, room.width > 0, room.height > 0 else { return 1 }
        return min(room.width / size.width, room.height / size.height, 1)
    }

    /// No side is longer than this, in pixels: one bitmap, of a size an agent can read.
    static let longest: CGFloat = 3000

    /// How wide, in points, a page of `size` points is pictured so that no side is longer than that.
    static func width(of size: CGSize, scale: CGFloat) -> CGFloat {
        let side = max(size.width, size.height) * scale
        return side > longest ? (size.width * longest / side).rounded(.down) : size.width
    }

    /// Marks are drawn this many pixels of height at a time.
    static let band: CGFloat = 256

    static func png(_ picture: UIImage, _ drawing: PKDrawing) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(picture.scale, longest / max(picture.size.width, picture.size.height))
        format.opaque = true
        format.preferredRange = .standard
        let whole = CGRect(origin: .zero, size: picture.size), scale = format.scale
        let marks = drawing.strokes.isEmpty ? CGRect.null : drawing.bounds.insetBy(dx: -2, dy: -2).intersection(whole)
        return UIGraphicsImageRenderer(size: picture.size, format: format).pngData { _ in
            picture.draw(in: whole)
            guard !marks.isEmpty else { return }
            // In bands on whole pixels, one at a time: marks in two corners are no second bitmap.
            var y = (marks.minY * scale).rounded(.down)
            while y < marks.maxY * scale {
                autoreleasepool {
                    let part = CGRect(x: 0, y: y / scale, width: whole.width, height: band / scale)
                    // The colour as drawn: dark mode has another.
                    UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                        drawing.image(from: part, scale: scale).draw(in: part)
                    }
                }
                y += band
            }
        }
    }

    /// A small copy to look at, read from the file without a full-size bitmap of its own.
    static func small(_ png: Data, longest: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(1, longest)]
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
