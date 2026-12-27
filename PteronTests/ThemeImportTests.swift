import Foundation
import GlanceModel
import SwiftUI
import Testing
@testable import Pteron

/// Themes the user adds: what is read, what is refused, and that the interface stays readable
/// whatever colors a file has.
@MainActor
@Suite struct ThemeImportTests {
    private static let ansi = ["#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5"]

    static func ghostty(bg: String, fg: String, cursor: String? = nil, extra: String = "") -> Data {
        var lines = ["# A theme", "background = \(bg)", "foreground = \(fg)"]
        if let cursor { lines.append("cursor-color = \(cursor)") }
        lines += ansi.enumerated().map { "palette = \($0.offset)=\($0.element)" }
        return Data((lines.joined(separator: "\r\n") + "\n" + extra).utf8)
    }

    private static func iTerm(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        func color(_ r: Double, _ g: Double, _ b: Double) -> [String: Any] {
            ["Red Component": r, "Green Component": g, "Blue Component": b, "Color Space": "sRGB"]
        }
        var list: [String: Any] = ["Background Color": color(0, 0, 0.2), "Foreground Color": color(1, 1, 1),
                                   "Cursor Color": color(1, 0.8, 0), "Selection Color": color(0.2, 0.2, 0.6)]
        for n in 0..<16 { list["Ansi \(n) Color"] = color(Double(n) / 15, 0.6, 0.6) }
        change(&list)
        return try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
    }

    /// Themes whose own colors are not enough for the interface, for the contrast tests here and in
    /// `GlanceParityTests` and `StatusChipTests`.
    static func fixtures() throws -> [TermTheme] {
        try [
            ("Quiet Dark", ghostty(bg: "#002b36", fg: "#839496")),
            ("Quiet Light", ghostty(bg: "#fdf6e3", fg: "#8a8a80")),
            ("Hidden Cursor", ghostty(bg: "#1d1f21", fg: "#c5c8c6", cursor: "#1d1f21")),
            ("Hidden Cursor Light", ghostty(bg: "#ffffff", fg: "#222222", cursor: "#ffffff")),
            ("From iTerm.itermcolors", iTerm()),
        ].map { try ThemeImport.parse($0.1, fileName: $0.0) }
    }

    private func ratio(_ a: String, _ b: String) -> Double { TextContrast.ratio(GlancePalette.rgb(a), GlancePalette.rgb(b)) }

    private func prefs() throws -> (Prefs, UserDefaults) {
        let suite = "theme-import-\(UUID().uuidString)"
        let d = try #require(UserDefaults(suiteName: suite))
        d.removePersistentDomain(forName: suite)
        return (Prefs(defaults: d), d)
    }

    // MARK: Reading

    @Test func readsAGhosttyTheme() throws {
        let extra = "  selection-background = \"abc\"\npalette = 9 = #ABCDEF\npalette = 200=#010203\nfont-size = 13\nconfig-file = /etc/passwd\n"
        let t = try ThemeImport.parse(Self.ghostty(bg: "002b36", fg: "#fff", cursor: "cell-foreground", extra: extra), fileName: "Night Owl")
        #expect(t.name == "Night Owl" && t.isOwn && t.isDark)
        #expect(t.background == "#002b36" && t.foreground == "#ffffff")
        #expect(t.cursor == "#ffffff", "a cursor that follows the text takes the text's color")
        #expect(t.selectionBackground == "#aabbcc")
        #expect(t.ansi.count == 16 && Array(t.ansi[..<8]) == Self.ansi)
        #expect(t.ansi[8] == Self.ansi[0] && t.ansi[9] == "#abcdef" && t.ansi[15] == Self.ansi[7])
    }

    @Test func readsAnITermTheme() throws {
        let t = try ThemeImport.parse(Self.iTerm(), fileName: "Deep Sea.itermcolors")
        #expect(t.name == "Deep Sea" && t.isDark)
        #expect(t.background == "#000033" && t.foreground == "#ffffff" && t.cursor == "#ffcc00")
        #expect(t.ansi[15] == "#ff9999")
    }

    /// The expected values are what ColorSync gives on a Mac for P3 and Generic RGB.
    @Test func convertsITermsColorSpaces() throws {
        func background(_ space: String?) throws -> [Double] {
            let data = try Self.iTerm { list in
                var c: [String: Any] = ["Red Component": 0.1, "Green Component": 0.7, "Blue Component": 0.3]
                c["Color Space"] = space
                list["Ansi 2 Color"] = c
            }
            let c = GlancePalette.rgb(try ThemeImport.parse(data, fileName: nil).ansi[2])
            return [c.r * 255, c.g * 255, c.b * 255]
        }
        func near(_ a: [Double], _ b: [Double]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 2 } }
        #expect(near(try background("sRGB"), [26, 179, 77]))
        #expect(near(try background("P3"), [0, 182, 60]))
        #expect(near(try background("Calibrated"), [8, 188, 95]))
        #expect(near(try background(nil), [8, 188, 95]))
    }

    @Test func garbageThrows() throws {
        let missing = String(decoding: Self.ghostty(bg: "#000", fg: "#fff"), as: UTF8.self).replacingOccurrences(of: "palette = 3=", with: "x = ")
        let bad: [Data] = [
            Data(), Data([0xff, 0xfe, 0, 1, 2]), Data("hello".utf8), Data("<html></html>".utf8), Data("bplist00garbage".utf8),
            Data(missing.utf8), Self.ghostty(bg: "red", fg: "#fff"), Self.ghostty(bg: "#12345", fg: "#fff"),
            Self.ghostty(bg: "#000", fg: "#fff", extra: "palette = one\n"),
            Data(("<plist version=\"1.0\">" + String(repeating: "<array>", count: 30_000)).utf8),
            Self.ghostty(bg: "#000", fg: "#fff", extra: String(repeating: "#", count: ThemeImport.byteLimit)),
            try Self.iTerm { $0["Background Color"] = "black" },
            try Self.iTerm { $0["Ansi 4 Color"] = nil },
        ]
        for (i, data) in bad.enumerated() {
            #expect(throws: ThemeImport.Failure.notATheme, "\(i)") { try ThemeImport.parse(data, fileName: "x") }
        }
    }

    @Test func nanAndHugeComponents() throws {
        for v in [Double.nan, .infinity] {
            let data = try Self.iTerm { $0["Cursor Color"] = ["Red Component": v, "Green Component": 0.0, "Blue Component": 0.0] }
            #expect(throws: ThemeImport.Failure.notATheme) { try ThemeImport.parse(data, fileName: nil) }
        }
        let huge = try Self.iTerm {
            $0["Cursor Color"] = ["Red Component": 1e300, "Green Component": -1e300, "Blue Component": 0.0, "Color Space": "sRGB"]
        }
        #expect(try ThemeImport.parse(huge, fileName: nil).cursor == "#ff0000")
    }

    @Test func unreadableIsRefused() {
        #expect(throws: ThemeImport.Failure.unreadable) { try ThemeImport.parse(Self.ghostty(bg: "#222", fg: "#222"), fileName: nil) }
        #expect(throws: ThemeImport.Failure.unreadable) { try ThemeImport.parse(Self.ghostty(bg: "#ffffff", fg: "#999999"), fileName: nil) }
    }

    @Test func namesAreOneShortLine() throws {
        #expect(ThemeImport.name("  a\n b\t") == "a b")
        #expect(ThemeImport.name(" \n") == nil)
        #expect(ThemeImport.name(String(repeating: "x", count: 90))?.count == 40)
        #expect(try ThemeImport.parse(Self.ghostty(bg: "#000", fg: "#fff"), fileName: nil).name == "My Theme")
    }

    // MARK: Readable

    @Test func theTerminalKeepsTheFilesColors() throws {
        let hidden = try ThemeImport.parse(Self.ghostty(bg: "#1d1f21", fg: "#c5c8c6", cursor: "#1d1f21"), fileName: nil)
        #expect(hidden.cursor == "#1d1f21")
        #expect(ratio(hidden.interfaceAccent, hidden.background) >= 3)
        let quiet = try ThemeImport.parse(Self.ghostty(bg: "#002b36", fg: "#839496"), fileName: nil)
        #expect(quiet.foreground == "#839496" && quiet.interfaceText != quiet.foreground)
        // Colors that read well are the interface's as they are.
        let fine = try ThemeImport.parse(Self.ghostty(bg: "#1d1f21", fg: "#ffffff", cursor: "#ffcc00"), fileName: nil)
        #expect(fine.interfaceText == fine.foreground && fine.interfaceAccent == fine.cursor)
    }

    /// Any background, with the least text a theme may have, on both sides of it: the interface's
    /// text holds 4.5 on the background, a selected row and a chip, and the accent 3.
    @Test func everyBackgroundGetsAReadableInterface() throws {
        for level in 0...51 {
            let bg = GlancePalette.rgb(String(format: "#%02x%02x%02x", level * 5, level * 5, level * 5))
            for pole in [0.0, 1.0] {
                let text = (1...100).lazy.map { TextContrast.over((pole, pole, pole), bg, Double($0) / 100) }
                    .first { TextContrast.ratio($0, bg) >= 3.05 }
                guard let text else { continue }
                let data = Self.ghostty(bg: ThemeImport.hex(bg), fg: ThemeImport.hex(text), cursor: ThemeImport.hex(bg))
                let t = try ThemeImport.parse(data, fileName: nil)
                let fg = GlancePalette.rgb(t.interfaceText), wash = GlancePalette.rgb(try #require(t.interface).wash)
                for tint in [0, GlancePalette.Mix.rowSelected(dark: t.isDark), StatusChipStyle.tint] {
                    let got = TextContrast.ratio(fg, TextContrast.over(wash, bg, tint))
                    #expect(got >= 4.5, "\(t.background) \(t.foreground) at \(tint): \(got)")
                }
                #expect(ratio(t.interfaceAccent, t.background) >= 3, "\(t.background)")
            }
        }
    }

    // MARK: Kept

    @Test func ownThemesAreSavedRenamedAndDeleted() throws {
        let (p, d) = try prefs()
        let all = try Self.fixtures()
        for t in all { try p.addTheme(t) }
        #expect(Prefs(defaults: d).ownThemes == all.reversed(), "newest first")
        p.renameTheme(all[0].id, "  Mine ")
        p.renameTheme(all[1].id, "  ")
        #expect(Prefs(defaults: d).theme(id: all[0].id).name == "Mine")
        #expect(p.theme(id: all[1].id).name == all[1].name)
        p.deleteTheme(all[0].id)
        #expect(!Prefs(defaults: d).ownThemes.contains { $0.id == all[0].id })
        #expect(p.ownThemes.count == all.count - 1)
    }

    @Test func deletingSelectedFallsBack() throws {
        let (p, d) = try prefs()
        let t = try Self.fixtures()[0]
        try p.addTheme(t)
        p.darkThemeID = t.id
        p.lightThemeID = t.id
        #expect(p.theme == t)
        p.deleteTheme(t.id)
        let again = Prefs(defaults: d)
        #expect(again.darkThemeID == Prefs.defaultDarkTheme && again.lightThemeID == Prefs.defaultLightTheme)
        #expect(p.theme(id: t.id) == ThemeStore.theme(t.id), "an id that is gone still gives a theme")
    }

    @Test func thereIsALimit() throws {
        let (p, _) = try prefs()
        for _ in 0..<Prefs.ownThemesLimit { try p.addTheme(Self.fixtures()[0]) }
        #expect(throws: ThemeImport.Failure.full) { try p.addTheme(Self.fixtures()[0]) }
        #expect(p.ownThemes.count == Prefs.ownThemesLimit)
    }

    /// The page, with and without themes of one's own.
    @Test func drawsThePicker() throws {
        let (p, _) = try prefs()
        for t in try Self.fixtures() { try p.addTheme(t) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("theme-import")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for t in p.ownThemes {
            p.darkThemeID = t.id
            let page = NavigationStack { ThemePicker(title: "Dark Theme", selection: .constant(t.id), dark: true, theme: p.theme) }
                .tint(t.accent).environment(p)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 760))
            window.overrideUserInterfaceStyle = t.isDark ? .dark : .light
            window.rootViewController = UIHostingController(rootView: page)
            window.isHidden = false
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            #expect(image.size.width == 390)
            try #require(image.pngData()).write(to: folder.appendingPathComponent(t.name + ".png"))
            window.isHidden = true
        }
    }
}
