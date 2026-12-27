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
        case "failed": m.phase = .failed(ShareProblem.tooBig.text)
        case "added":
            m.selected = m.targets?.rows[0]
            m.phase = .added
        case "none": m.targets = nil
        default: m.phase = .ready
        }
        return m
    }

    @Test(arguments: ["ready", "loading", "picked", "link", "failed", "added", "none"])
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
        m.phase = .adding
        #expect(!m.canAdd, "a second tap")
        #expect(!model("loading").canAdd && !model("failed").canAdd)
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
