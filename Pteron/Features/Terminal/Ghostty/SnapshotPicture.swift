import Metal
import Synchronization
import UIKit

/// Draws the screen a snapshot holds at its READY record as one image, off the main thread: what a
/// pane shows on a slow connection while the history behind that screen still arrives
/// (`TerminalHost+EarlyPicture.swift`).
///
/// It decodes the bytes into a terminal of its own and draws one frame with a renderer and a glyph
/// atlas of its own (a pane's atlas belongs to the render thread). All of it is freed when the
/// image is made. One queue serves every pane, so only one is in memory at a time.
enum SnapshotPicture {
    struct Request: Sendable {
        /// The snapshot's bytes through READY.
        var bytes: [UInt8]
        var colors: GhosttyThemeColors
        var face: TerminalFace?
        var fontSize: CGFloat
        /// Pixels per point.
        var scale: CGFloat
        /// The pane's cell at that font, in pixels.
        var cell: PixelSize
        /// The pane's width in points.
        var width: CGFloat
    }

    struct PixelSize: Equatable, Sendable {
        var width: Int
        var height: Int
    }

    struct Picture: Sendable {
        var image: UIImage
        /// The snapshot's grid in points at the pane's font, made narrower to fit the pane's width
        /// where it has to be, never larger.
        var size: CGSize
        /// The cursor's row, counted from the top.
        var cursorRow: Int
        /// A row's height in points.
        var rowHeight: CGFloat
    }

    /// A picture asked for. Cancelling ends it at its next step, and from the moment `cancel()`
    /// has returned nothing of it goes to the GPU: iOS ends an app that submits work from the
    /// background, so the pane cancels as the app goes there.
    final class Job: Sendable {
        private let live = Mutex(true)
        var isCancelled: Bool { live.withLock { !$0 } }
        func cancel() { live.withLock { $0 = false } }
        /// Hands `commands` to the GPU, or not: under the lock, so not after a cancel.
        func submit(_ commands: any MTLCommandBuffer) -> Bool {
            live.withLock {
                if $0 { commands.commit() }
                return $0
            }
        }
    }

    /// The most pixels drawn: 48 MB, for a moment twice.
    static let maxPixels = 12_000_000
    /// The longest side of a texture on every GPU that runs the app.
    private static let maxSide = 16_384
    private static let queue = DispatchQueue(label: "rex.ghostty.picture", qos: .userInitiated)

    /// Makes the picture and hands it to `done` on the main thread: nil if the bytes don't decode,
    /// the grid is too large, or it was cancelled.
    static func make(_ request: Request, _ job: Job, done: @escaping @MainActor (Picture?) -> Void) {
        queue.async {
            let picture = autoreleasepool { draw(request, job) }
            DispatchQueue.main.async { done(picture) }
        }
    }

    /// How much smaller than at the pane's font `cols` columns are drawn to fit its width.
    static func fit(cols: Int, _ r: Request) -> CGFloat {
        min(1, r.width * r.scale / CGFloat(max(1, cols * r.cell.width)))
    }

    /// Whether a frame of this many pixels may be drawn. Asked before its texture is made.
    static func mayDraw(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && max(width, height) <= maxSide && width * height <= maxPixels
    }

    /// The whole work, on the calling thread. (Internal for tests.)
    static func draw(_ r: Request, _ job: Job) -> Picture? {
        guard !job.isCancelled, let metal = GhosttyMetal.shared else { return nil }
        let core = GhosttyCore()
        core.setColors(r.colors)
        let decoded = GhosttyFlag()
        core.restore(snapshot: r.bytes, ready: true) { decoded.value.store($0 != nil, ordering: .relaxed) }
        core.sync()
        guard decoded.value.load(ordering: .relaxed), !job.isCancelled else { return nil }

        // Drawn at the size it is shown at: a wide grid never costs its full pixels.
        let grid = core.gridSize, shrunk = fit(cols: grid.cols, r)
        let atlas = GhosttyGlyphAtlas(face: r.face, pointSize: r.fontSize * shrunk, scale: r.scale)
        let width = grid.cols * atlas.metrics.cellWidth, height = grid.rows * atlas.metrics.cellHeight
        guard mayDraw(width: width, height: height) else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GhosttyMetal.pixelFormat, width: width, height: height, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .shared
        guard let texture = metal.device.makeTexture(descriptor: d) else { return nil }
        let renderer = GhosttyRenderer(core: core, atlas: atlas)
        // A hollow cursor: nothing can be typed at a picture.
        renderer.setFenced(true)
        guard let commands = renderer.encodeOffscreen(into: texture), job.submit(commands) else { return nil }
        commands.waitUntilCompleted()
        guard commands.status == .completed, !job.isCancelled, let image = Self.image(of: texture) else { return nil }

        // A cell is whole pixels, so a grid drawn smaller misses the pane's width by up to half a
        // pixel a column. It is shown at the size the grid has at the pane's font, scaled.
        let row = CGFloat(r.cell.height) / r.scale * shrunk
        return Picture(image: image,
                       size: CGSize(width: CGFloat(grid.cols * r.cell.width) / r.scale * shrunk, height: CGFloat(grid.rows) * row),
                       cursorRow: core.cursorPosition.y, rowHeight: row)
    }

    private static func image(of texture: any MTLTexture) -> UIImage? {
        let width = texture.width, height = texture.height, bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        data.withUnsafeMutableBytes { p in
            guard let base = p.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        // BGRA, opaque.
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image)
    }
}
