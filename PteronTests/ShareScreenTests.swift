import Foundation
import GlanceModel
import SwiftUI
import Testing
import UIKit
@testable import Pteron

/// The share extension's screen in every state, on an iPhone and the folded Duo, light and dark,
/// and what it makes of the types an app offers. The pictures go to the test host's temporary
/// folder, under `share-screens`, to be looked at.
@MainActor
@Suite struct ShareScreenTests {
    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-screens", isDirectory: true)
    private static var symbols: Bundle {
        Bundle.main.builtInPlugInsURL.flatMap { Bundle(url: $0.appendingPathComponent("PteronShare.appex")) } ?? .main
    }

    private func targets(now: Date) -> ShareTargets {
        func row(_ server: String, _ block: String, _ kind: String?, _ name: String, _ place: String, ago: TimeInterval = 300) -> ShareTargets.Row {
            .init(server: server, serverName: server, session: "s", window: block, block: block, kind: kind, symbol: "cpu", name: name,
                  place: place, seen: now.addingTimeInterval(-ago))
        }
        var list = ShareTargets(machines: [
            .init(id: "studio", name: "studio", rows: [row("studio", "1", "claude", "Claude", "web-app › checkout"),
                                                      row("studio", "2", "codex", "Codex", "api › rate limits"),
                                                      row("studio", "3", nil, "reviewer", "api › a tab with quite a long name that has to wrap")]),
            .init(id: "laptop", name: "laptop", rows: [row("laptop", "4", "gemini", "Gemini", "notes › draft", ago: 90_000)]),
        ], recent: [], previous: nil, now: now)
        list.asOf = now.addingTimeInterval(-300)
        return list
    }

    private func model(_ state: String) -> ShareModel {
        let m = ShareModel()
        m.targets = targets(now: m.now)
        m.listRead = true
        m.what = .init(text: nil, link: nil, files: [.init(name: "Screenshot 2026-12-27.png", size: 2_400_000)])
        switch state {
        case "loading": m.what = nil
        case "picked", "link":
            m.phase = .ready
            m.selected = m.targets?.rows[0]
            m.message = "The total is wrong on this screen."
            if state == "link" { m.what = .init(text: "Checkout: pull request 214", link: "https://example.com/pull/214", files: []) }
        case "adding", "long":
            m.selected = m.targets?.rows[0]
            m.phase = state == "long" ? .ready : m.selected.map { .adding($0) } ?? .ready
            if state == "long" { m.message = String(repeating: "Too long. ", count: ShareBox.messageBytes / 10 + 1) }
        case "failed": m.phase = .failed(ShareProblem.tooBig.text)
        case "added":
            if let row = m.targets?.rows[0] { m.phase = .added(row) }
        case "none": m.targets = nil
        default: m.phase = .ready
        }
        return m
    }

    @Test(arguments: ["ready", "loading", "picked", "link", "failed", "adding", "long", "added", "none"])
    func everyStateIsDrawn(_ state: String) async throws {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        for (device, size) in [("iphone", CGSize(width: 402, height: 800)), ("duo", CGSize(width: 382, height: 700))] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let window = Hosted.window(ShareScreen(model: model(state), symbols: Self.symbols), size: size)
                window.overrideUserInterfaceStyle = style
                defer { window.isHidden = true }
                try await Task.sleep(for: .milliseconds(400))
                let png = UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                #expect(png.count > 10_000, "\(state) drew nothing")
                try png.write(to: Self.folder.appendingPathComponent("\(device)-\(state)-\(style == .light ? "light" : "dark").png"))
            }
        }
    }

    @Test func addNeedsAnItemAndAnAgentThePersonPicked() {
        let m = model("ready")
        #expect(!m.canAdd && m.selected == nil, "none is picked beforehand")
        m.selected = m.targets?.rows[1]
        #expect(m.canAdd)
        m.message = String(repeating: "a", count: ShareBox.messageBytes + 1)
        #expect(!m.canAdd && m.messageTooLong)
        #expect(!model("loading").canAdd && !model("failed").canAdd)
    }

    /// A row tapped after Add changes neither where the item goes nor what the sheet says.
    @Test func theSheetNamesTheAgentTheItemWentTo() throws {
        let m = model("ready"), rows = try #require(m.targets?.rows)
        m.phase = .adding(rows[0])
        #expect(!m.canAdd && m.isAdding && m.addedText == nil, "a second tap")
        m.selected = rows[1]
        m.phase = .added(rows[0])
        #expect(m.addedText == "Added to Claude's draft (web-app › checkout). Open Pteron to send it.")
    }

    // MARK: Reading what is shared

    /// Runs `body` with a loader into a folder of its own.
    private func loading<T>(_ body: (ShareLoader, ShareBox) async throws -> T) async throws -> T {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("share-load-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let box = ShareBox(directory: root)
        return try await body(ShareLoader(box: box, folder: try box.begin(UUID())), box)
    }

    private func link(_ address: String) throws -> NSItemProvider { NSItemProvider(object: try #require(NSURL(string: address))) }
    private func text(_ text: String) -> NSItemProvider { NSItemProvider(object: text as NSString) }

    @Test func everythingSharedIsKeptInItsOrder() async throws {
        let one = try await loading { loader, _ in
            try await loader.load([.init(providers: [try self.link("https://a.b/1")], note: "A page")])
        }
        #expect(one.link == "https://a.b/1" && one.text == "A page")
        let many = try await loading { loader, _ in
            try await loader.load([.init(providers: [try self.link("https://a.b/1"), self.text("between")], note: "between"),
                                   .init(providers: [try self.link("https://a.b/2")]), .init(providers: [], note: "alone")])
        }
        #expect(many.link == nil && many.text == "https://a.b/1\n\nbetween\n\nhttps://a.b/2\n\nalone")
    }

    @Test func textThatIsTooLongIsRefusedAsAWhole() async throws {
        let long = String(repeating: "a", count: ShareBox.textBytes + 1), third = String(repeating: "b", count: ShareBox.textBytes / 3 + 1)
        await #expect(throws: ShareProblem.tooLong) { try await self.loading { loader, _ in try await loader.load([.init(providers: [self.text(long)])]) } }
        await #expect(throws: ShareProblem.tooLong) {
            try await self.loading { loader, _ in try await loader.load((0..<3).map { _ in .init(providers: [self.text(third)]) }) }
        }
    }

    /// A picture with no file behind it, as the screenshot editor gives it: a small one only.
    @Test func aPictureInMemoryIsTakenOnlyWhenItIsSmall() async throws {
        func picture(_ side: CGFloat) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { $0.fill(CGRect(x: 0, y: 0, width: 9, height: 9)) }
        }
        try await loading { loader, box in
            func take(_ item: any NSSecureCoding) throws -> SharedItem.File {
                try ShareLoader.picture(item, "public.png", nil, index: 0, before: 0, box: box, into: loader.folder)
            }
            #expect(throws: ShareProblem.tooBig) { _ = try take(picture(3000)) }
            #expect(throws: ShareProblem.tooBig) { _ = try take(Data(count: ShareBox.looseBytes + 1) as NSData) }
            #expect(throws: ShareProblem.unreadable) { _ = try take("text" as NSString) }
            let small = try take(picture(40))
            #expect(small.name == "Image.png" && small.size > 0)
        }
    }

    @Test func theListSaysHowOldItIs() throws {
        let m = model("ready"), rows = try #require(m.targets?.rows)
        #expect(m.age == "As Pteron last saw them, 5 minutes ago.")
        #expect(m.place(rows[0]) == "web-app › checkout · studio")
        #expect(m.place(rows[3]).contains("last seen"))
        #expect(model("none").age == nil && model("none").hint != nil)
    }

    @Test func theMarksAreInTheExtension() {
        #expect(UIImage(named: "agent.claude", in: Self.symbols, with: nil)?.isSymbolImage == true)
        #expect(Self.symbols.bundleIdentifier?.hasSuffix(".share") == true)
    }

    @Test func whatAnAppOffersIsReadAsWhatItIs() {
        let kinds: [([String], ShareKind?)] = [
            // Photos: a still, a live photo, a film.
            (["public.heic", "public.jpeg"], .file("public.heic")),
            (["com.apple.live-photo", "public.jpeg", "com.apple.quicktime-movie"], .file("public.jpeg")),
            (["com.apple.quicktime-movie"], .file("com.apple.quicktime-movie")),
            // Files: a document with its address, an address alone, a text file.
            (["com.adobe.pdf", "public.file-url"], .file("com.adobe.pdf")),
            (["public.file-url"], .fileAddress),
            (["public.plain-text", "public.file-url"], .file("public.plain-text")),
            (["public.url"], .link),
            (["public.image", "public.url"], .file("public.image")),
            (["public.rtf", "public.utf8-plain-text"], .text("public.utf8-plain-text")),
            (["public.vcard"], .file("public.vcard")),
            (["public.folder"], nil), ([], nil),
        ]
        for (types, kind) in kinds { #expect(ShareKind(types: types) == kind, "\(types)") }
    }
}
