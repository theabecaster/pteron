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
@MainActor
final class PageMarkup: UIViewController, PKCanvasViewDelegate {
    private let picture: UIImage
    /// Next, with the marked picture as a PNG.
    private let onNext: (PageMarkup, Data) -> Void
    let canvas = PKCanvasView()
    let board = UIView()
    private let bar = UIStackView()
    private(set) lazy var cancelButton = button("Cancel") { $0.dismiss(animated: true) }
    private(set) lazy var undoButton = button("Undo") { $0.undoStroke() }
    private(set) lazy var nextButton = button("Next", prominent: true) { $0.makePicture() }
    /// The marked picture is being made.
    private var working = false

    static let ink = UIColor(red: 1, green: 0.18, blue: 0.13, alpha: 1)

    init(picture: UIImage, onNext: @escaping (PageMarkup, Data) -> Void) {
        self.picture = picture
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
        board.bounds = CGRect(origin: .zero, size: picture.size)
        let still = UIImageView(image: picture)
        still.frame = board.bounds
        board.addSubview(still)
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
        canvas.contentSize = picture.size
        canvas.delegate = self
        canvas.isAccessibilityElement = true
        canvas.accessibilityLabel = "Picture of the page"
        canvas.accessibilityTraits = [.image, .allowsDirectInteraction]
        board.addSubview(canvas)
        view.addSubview(board)
        for v in [cancelButton, UIView(), undoButton, nextButton] { bar.addArrangedSubview(v) }
        bar.spacing = 10
        bar.alignment = .center
        view.addSubview(bar)
        refresh()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.bounds.inset(by: view.safeAreaInsets)
        var row = safe
        // Beside the window controls of an iPad window.
        if #available(iOS 26.0, *) { row = view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)).layoutFrame }
        bar.frame = CGRect(x: row.minX + 16, y: safe.minY + 4, width: max(0, row.width - 32), height: 48)
        let room = CGRect(x: safe.minX, y: bar.frame.maxY, width: safe.width, height: safe.maxY - bar.frame.maxY).insetBy(dx: 8, dy: 8)
        let scale = MarkupPicture.fit(picture.size, in: room.size)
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
        undoButton.isEnabled = !working && !canvas.drawing.strokes.isEmpty
        nextButton.isEnabled = !working
        canvas.isUserInteractionEnabled = !working
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) { refresh() }

    func undoStroke() {
        canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes.dropLast())
        refresh()
    }

    func makePicture() {
        guard !working else { return }
        working = true
        refresh()
        let picture = self.picture, ink = MarkupPicture.ink(canvas.drawing, on: picture)
        Task {
            // Tens of megabytes of pixels: not on the main thread.
            let png = await Task.detached(priority: .userInitiated) { MarkupPicture.png(picture, ink) }.value
            working = false
            refresh()
            // Cancelled, or the browser closed, meanwhile.
            guard viewIfLoaded?.window != nil, !isBeingDismissed, presentedViewController == nil else { return }
            onNext(self, png)
        }
    }
}

/// The picture with the marks in it.
enum MarkupPicture {
    /// Marks as a picture of their own, and their place on the page's, in its points.
    struct Ink: Sendable {
        var image: UIImage
        var area: CGRect
    }

    /// The scale at which all of a picture shows in `room`, never larger than it was on screen.
    static func fit(_ size: CGSize, in room: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0, room.width > 0, room.height > 0 else { return 1 }
        return min(room.width / size.width, room.height / size.height, 1)
    }

    /// Only the part of the picture that has marks, so little memory; nil without any.
    @MainActor
    static func ink(_ drawing: PKDrawing, on picture: UIImage) -> Ink? {
        guard !drawing.strokes.isEmpty else { return nil }
        let area = drawing.bounds.insetBy(dx: -2, dy: -2).integral.intersection(CGRect(origin: .zero, size: picture.size))
        guard !area.isEmpty else { return nil }
        var image = UIImage()
        // The colour as drawn: dark mode has another.
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent { image = drawing.image(from: area, scale: picture.scale) }
        return Ink(image: image, area: area)
    }

    /// No side is longer than this, in pixels: one bitmap, of a size an agent can read.
    static let longest: CGFloat = 3000

    static func png(_ picture: UIImage, _ ink: Ink?) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(picture.scale, longest / max(picture.size.width, picture.size.height))
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: picture.size, format: format).pngData { _ in
            picture.draw(in: CGRect(origin: .zero, size: picture.size))
            if let ink { ink.image.draw(in: ink.area) }
        }
    }
}
