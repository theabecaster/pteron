import Foundation
import GlanceModel
import GlanceUI
import SwiftUI
import Testing
import WidgetKit
@testable import Pteron

/// Themes the user adds: what is read, what is refused, and that the interface stays readable
/// whatever colors a file has.
@MainActor
@Suite struct ThemeImportTests {
    private static let ansi = ["#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5"]

    static func ghostty(bg: String, fg: String, cursor: String? = nil, ansi: [String] = Self.ansi, extra: String = "") -> Data {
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
            // Strong colors: a selected row and a chip are darker than the background.
            ("Strong", ghostty(bg: "#dc0000", fg: "#00ff00")),
            // States in the background's color.
            ("Hidden States", ghostty(bg: "#000000", fg: "#ffffff", ansi: Array(repeating: "#000000", count: 8))),
            ("Hidden States Light", ghostty(bg: "#ffffff", fg: "#000000", ansi: Array(repeating: "#ffffff", count: 8))),
            // Enough on black, too faint at the watch's strength.
            ("Gray on Black", ghostty(bg: "#000000", fg: "#888888")),
            // Halfway between black and white.
            ("Halfway Dark", ghostty(bg: "#757575", fg: "#ffffff")),
            ("Halfway Light", ghostty(bg: "#7a7a7a", fg: "#000000")),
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

    /// A property list in any encoding, with a byte-order mark or a long blank start.
    @Test func readsAnITermThemeInAnyEncoding() throws {
        let plain = try Self.iTerm(), text = String(decoding: plain, as: UTF8.self)
        let wide = text.replacingOccurrences(of: "UTF-8", with: "UTF-16")
        let expected = try ThemeImport.parse(plain, fileName: nil)
        let binary = try PropertyListSerialization.data(fromPropertyList: PropertyListSerialization.propertyList(from: plain, format: nil),
                                                        format: .binary, options: 0)
        let files: [Data] = [
            Data([0xff, 0xfe]) + (try #require(wide.data(using: .utf16LittleEndian))),
            Data([0xfe, 0xff]) + (try #require(wide.data(using: .utf16BigEndian))),
            Data([0xef, 0xbb, 0xbf]) + plain, Data((String(repeating: " \n", count: 300) + text).utf8), binary,
        ]
        for (i, file) in files.enumerated() {
            let t = try ThemeImport.parse(file, fileName: nil)
            #expect(t.background == expected.background && t.foreground == expected.foreground && t.ansi == expected.ansi, "\(i)")
        }
    }

    @Test func pastedTextIsReadUpToTheLimit() throws {
        let theme = String(decoding: Self.ghostty(bg: "#000", fg: "#fff"), as: UTF8.self)
        #expect(try ThemeImport.parse(pasted: theme).background == "#000000")
        #expect(throws: ThemeImport.Failure.notATheme) {
            try ThemeImport.parse(pasted: theme + String(repeating: "#", count: ThemeImport.byteLimit))
        }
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
            try Self.iTerm { $0["Ansi 4 Color"] = nil }, Data("background = \"#000\";\n".utf8),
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
        let states = try ThemeImport.parse(Self.ghostty(bg: "#000000", fg: "#ffffff", ansi: Array(repeating: "#000000", count: 8)), fileName: nil)
        #expect(states.ansi.allSatisfy { $0 == "#000000" } && states.ansiColor(3) == Color(hex: "#000000"))
    }

    /// The colors as they are drawn, on everything they are drawn on: the app's text, quiet text and
    /// states on its three grounds, a selected row and a pill, and the widgets' under their glow.
    @Test func everyColorReadsWhereItIsDrawn() throws {
        func rgb(_ c: Color) -> (color: TextContrast.RGB, alpha: Double) {
            let r = c.resolve(in: EnvironmentValues())
            return ((Double(r.red), Double(r.green), Double(r.blue)), Double(r.opacity))
        }
        func on(_ top: Color, _ under: TextContrast.RGB) -> TextContrast.RGB { TextContrast.over(rgb(top).color, under, rgb(top).alpha) }
        for t in try Self.fixtures() {
            let chrome = t.chrome
            let states = [chrome.error, chrome.done, chrome.blocked, chrome.working, t.agentColor(5)]
            func check(_ c: Color, _ least: Double, _ ground: TextContrast.RGB, _ what: String) {
                let got = TextContrast.ratio(on(c, ground), ground)
                #expect(got >= least - 0.02, "\(t.name), \(what): \(got)")
            }
            for (name, base) in [("terminal", t.bg), ("sidebar", chrome.sidebar), ("canvas", chrome.canvas)] {
                let plain = rgb(base).color
                for c in [t.text(0.8), t.text(0.85)] { check(c, 4.5, plain, "message on \(name)") }
                check(t.onTint, 3, rgb(t.accent).color, "words on the accent")
                for c in states { check(t.onTint, 4.5, rgb(c).color, "words on a state") }
                for (place, ground) in [(name, plain), ("row on \(name)", on(chrome.rowSelected, plain))] {
                    for c in [t.fg, chrome.secondary, chrome.tertiary] { check(c, 4.5, ground, "text, \(place)") }
                    for (i, c) in states.enumerated() {
                        check(c, 4.5, ground, "state \(i), \(place)")
                        check(c, 4.5, on(chrome.pill(c, 0.2), ground), "state \(i) in its pill, \(place)")
                    }
                    check(t.accent, 3, ground, "accent, \(place)")
                    check(t.accent, 3, on(chrome.pill(t.accent, 0.16), ground), "accent in its pill, \(place)")
                    check(chrome.tertiary, 4.5, on(chrome.pill(chrome.tertiary, 0.2), ground), "idle in its pill, \(place)")
                }
            }
            let glance = GlanceColors(GlancePalette(appearance: t.appearance, bg: t.background, fg: t.interfaceText,
                                                    accent: t.interfaceAccent, ansi: t.interfaceANSI))
            let named = [glance.error, glance.done, glance.blocked, glance.working]
            for glow in named + [glance.accent] {
                let ground = on(glow.opacity(GlanceStyle(colors: glance, mode: .fullColor).washStrength), rgb(glance.canvas).color)
                for c in named + [glance.fg, glance.secondary] { check(c, 4.5, ground, "a widget's glow") }
            }
        }
    }

    /// Rex's own themes are drawn as they always were: their terminal colors as they are, and the
    /// quiet text of the rule they shipped with, written out here.
    @Test func rexsThemesLookAsTheyDid() throws {
        func opacity(_ t: TermTheme, _ step: Double, _ least: Double) -> Double {
            let text = GlancePalette.rgb(t.foreground)
            let ground = TextContrast.over(text, GlancePalette.rgb(t.background), t.isDark ? 0.12 : 0.10)
            let full = TextContrast.ratio(text, ground)
            guard full > 4.5 else { return 1 }
            let target = 4.5 * pow(full / 4.5, step)
            func reads(_ a: Double) -> Bool { TextContrast.ratio(TextContrast.over(text, ground, a), ground) >= target }
            var lo = least, hi = 1.0
            if reads(lo) { return lo }
            for _ in 0..<12 {
                let mid = (lo + hi) / 2
                if reads(mid) { hi = mid } else { lo = mid }
            }
            return hi
        }
        #expect(ThemeStore.all.count == 43)
        for t in ThemeStore.all {
            let c = t.chrome, fg = Color(hex: t.foreground), cursor = Color(hex: t.cursor)
            #expect(t.interface == nil && !t.isOwn, "\(t.id)")
            #expect(t.fg == fg && t.accent == cursor && t.uiFG == UIColor(hex: t.foreground) && t.uiCursor == UIColor(hex: t.cursor), "\(t.id)")
            #expect(c.error == Color(hex: t.ansi[1]) && c.done == Color(hex: t.ansi[2]) && c.blocked == Color(hex: t.ansi[3])
                && c.working == Color(hex: t.ansi[4]) && t.agentColor(5) == Color(hex: t.ansi[5]), "\(t.id)")
            let row = c.rowSelected.resolve(in: EnvironmentValues()), old = fg.opacity(t.isDark ? 0.12 : 0.10).resolve(in: EnvironmentValues())
            #expect(abs(row.red - old.red) < 1e-4 && abs(row.green - old.green) < 1e-4 && abs(row.blue - old.blue) < 1e-4
                && abs(row.opacity - old.opacity) < 1e-4, "\(t.id)")
            #expect(c.pill(c.blocked, 0.18) == c.blocked.opacity(0.18) && t.text(0.8) == fg.opacity(0.8), "\(t.id)")
            #expect(t.onTint == .white && t.systemTint(c.error) == c.error, "\(t.id)")
            for high in [false, true] {
                let quiet = TextContrast(bg: t.background, fg: t.foreground, dark: t.isDark, increased: high)
                #expect(quiet.secondary == opacity(t, high ? 0.8 : 0.25, 0.55) && quiet.tertiary == opacity(t, high ? 0.6 : 0, 0.35), "\(t.id)")
                #expect(quiet.secondary < 1, "a widget's message keeps its strength: \(t.id)")
            }
            let (p, _) = try prefs()
            p.darkThemeID = t.id
            #expect(GlanceSource.palette(p).dark == GlancePalette(appearance: t.appearance, bg: t.background, fg: t.foreground,
                                                                  accent: t.cursor, ansi: t.ansi), "\(t.id)")
        }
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

    /// What was saved before a theme had the interface's colors, or had fewer of them, still loads,
    /// and so do settings with no themes of one's own.
    @Test func olderSavedThemesLoad() throws {
        let (none, _) = try prefs()
        #expect(none.ownThemes.isEmpty && none.theme(id: none.darkThemeID).id == Prefs.defaultDarkTheme)

        let new = try Self.fixtures()[0]
        let entry = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(new)) as? [String: Any])
        var bare = entry, partial = entry
        bare["interface"] = nil
        partial["interface"] = ["text": "#ffffff", "accent": "#ffffff", "wash": "#ffffff"]
        for old in [bare, partial, entry] {
            let (_, d) = try prefs()
            d.set(try JSONSerialization.data(withJSONObject: [old]), forKey: "ownThemes")
            d.set(new.id, forKey: "themeID")
            let p = Prefs(defaults: d)
            #expect(p.ownThemes == [new])
            #expect(p.theme(id: p.darkThemeID) == new)
        }
    }

    // MARK: The page

    /// The page with no theme of one's own and with some: what it lists, and that a tap selects.
    @Test func thePickerListsAndSelects() async throws {
        try #require(Hosted.setAccessibility(on: true), "the simulator's accessibility runtime")
        defer { _ = Hosted.setAccessibility(on: false) }
        let (p, _) = try prefs()
        let page = PickerPage().environment(p)

        func check(shows: [String], hides: [String], tap: TermTheme) async throws {
            let window = Hosted.window(page)
            defer { window.isHidden = true }
            func element(_ label: String) -> NSObject? {
                Hosted.accessibilityElements(in: window).first { $0.accessibilityLabel == label && !$0.accessibilityFrame.isEmpty }
            }
            for label in shows { _ = try await Hosted.eventually { element(label) } }
            for label in hides { #expect(element(label) == nil, "\(label)") }
            let swatch = try #require(element(tap.name))
            #expect(!swatch.accessibilityTraits.contains(.selected))
            #expect(swatch.accessibilityActivate(), "\(tap.name): \(type(of: swatch)), traits \(swatch.accessibilityTraits.rawValue)")
            let selected = await Hosted.settle { element(tap.name)?.accessibilityTraits.contains(.selected) == true }
            #expect(selected && p.darkThemeID == tap.id, "\(tap.name)")
        }

        let dark = ThemeStore.all.filter(\.isDark)
        let first = try #require(dark.first { $0.id != p.darkThemeID })
        let own = try Self.fixtures()
        try await check(shows: ["Dark", dark[0].name, dark[1].name], hides: ["Yours"] + own.map(\.name), tap: first)
        for t in own { try p.addTheme(t) }
        try await check(shows: ["Yours", "Dark"] + own.map(\.name), hides: [], tap: own[0])
        try await check(shows: ["Yours"], hides: [], tap: own[1])
    }

    private struct PickerPage: View {
        @Environment(Prefs.self) private var prefs
        var body: some View {
            @Bindable var p = prefs
            NavigationStack { ThemePicker(title: "Dark Theme", selection: $p.darkThemeID, dark: true, theme: p.theme(id: p.darkThemeID)) }
        }
    }
}
