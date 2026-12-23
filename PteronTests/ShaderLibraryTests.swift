import Metal
import XCTest
@testable import Pteron

/// The shaders are compiled with the app: a compile at run time once held every pane's first
/// frame behind the launch animation's.
final class ShaderLibraryTests: XCTestCase {
    func testTheAppsLibraryHoldsBothShaderSets() throws {
        let device = try XCTUnwrap(GhosttyMetal.systemDevice)
        let library = try device.makeDefaultLibrary(bundle: .main)
        for name in ["ghosttyRectVertex", "ghosttyRectFragment", "ghosttyGlyphVertex", "ghosttyGlyphFragment",
                     "sticker_vertex", "sticker_fragment", "shadow_vertex", "shadow_fragment"] {
            XCTAssertNotNil(library.makeFunction(name: name), name)
        }
    }

    func testBothPipelineSetsAreMade() throws {
        XCTAssertNotNil(GhosttyMetal.shared)
        XCTAssertNoThrow(try StickerPeelKit())
    }

    /// No code compiles a shader from source, in the app, its extensions or the packages.
    func testNothingIsCompiledFromSource() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var swift = 0
        for folder in ["Pteron/", "PteronWidgets", "PteronWatch", "PteronWatchWidgets", "Packages/RexKit/Sources", "Packages/RexGlance/Sources"] {
            let files = FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: nil)
            for case let url as URL in try XCTUnwrap(files) where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                swift += 1
                for call in ["makeLibrary(source", "MTLCompileOptions", "#include <metal_stdlib>"] {
                    XCTAssertFalse(text.contains(call), "\(url.lastPathComponent) has \(call)")
                }
            }
        }
        if swift == 0 { throw XCTSkip("the sources are not on this machine") }
        // The mesh's size is said twice: a shader can't read Swift's.
        let peel = try String(contentsOf: root.appending(path: "Pteron/App/StickerPeel.metal"), encoding: .utf8)
        XCTAssertTrue(peel.contains("constant uint N = \(StickerPeelKit.grid);"))
    }
}
