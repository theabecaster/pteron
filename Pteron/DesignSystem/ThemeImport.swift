import CoreGraphics
import Foundation
import GlanceModel
import GlanceUI
import SwiftUI

/// Reads a theme the user adds: a Ghostty theme file or an iTerm `.itermcolors` file. Only colors
/// are read; every other line and key is skipped, and no file it names is followed.
enum ThemeImport {
    enum Failure: Error, Equatable {
        /// Not one of the two formats, or without the colors every theme needs.
        case notATheme
        /// The text and the background are too alike.
        case unreadable
        /// `Prefs.ownThemesLimit` is reached.
        case full
        /// The file couldn't be opened.
        case notRead
    }

    static let byteLimit = 256 * 1024
    /// The least contrast of a theme's text on its background. Under it a theme is refused.
    static let leastContrast = 3.0
    private static let nameLimit = 40

    static func parse(_ data: Data, fileName: String?) throws -> TermTheme {
        guard data.count <= byteLimit else { throw Failure.notATheme }
        let colors = try propertyList(data).map(iTerm) ?? ghostty(data)
        guard let background = colors.background, let foreground = colors.foreground else { throw Failure.notATheme }
        let first = (0..<8).compactMap { colors.ansi[$0] }
        guard first.count == 8 else { throw Failure.notATheme }

        let bg = GlancePalette.rgb(background), fg = GlancePalette.rgb(foreground)
        guard TextContrast.ratio(fg, bg) >= leastContrast else { throw Failure.unreadable }
        // Dark where white reads better on the background than black does.
        let dark = TextContrast.ratio((1, 1, 1), bg) >= TextContrast.ratio((0, 0, 0), bg)
        var theme = TermTheme(
            id: TermTheme.ownPrefix + UUID().uuidString.lowercased(),
            name: name(((fileName ?? "") as NSString).deletingPathExtension) ?? "My Theme",
            appearance: dark ? "dark" : "light", background: background, foreground: foreground,
            cursor: colors.cursor ?? foreground,
            selectionBackground: colors.selection ?? hex(TextContrast.over(fg, bg, 0.25)),
            ansi: first + (0..<8).map { colors.ansi[$0 + 8] ?? first[$0] })
        theme.interface = .readable(for: theme)
        return theme
    }

    /// Text that was pasted. Only as much of it is copied as `parse` takes.
    static func parse(pasted text: String) throws -> TermTheme {
        try parse(Data(text.utf8.prefix(byteLimit + 1)), fileName: nil)
    }

    /// A theme's name as it is kept: one line of at most 40 characters. Nil when nothing is left.
    static func name(_ typed: String) -> String? {
        let line = typed.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }.joined(separator: " ")
        let cut = line.prefix(nameLimit).trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? nil : cut
    }

    /// The file's bytes, at most one more than `parse` takes. It waits for a file that is still in
    /// iCloud, so it runs off the main thread.
    static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var result: Result<Data, Error> = .failure(Failure.notRead)
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: nil) { url in
            result = Result {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                return try file.read(upToCount: byteLimit + 1) ?? Data()
            }
        }
        do { return try result.get() } catch { throw Failure.notRead }
    }

    /// `#rrggbb` of a color in sRGB.
    static func hex(_ c: TextContrast.RGB) -> String {
        "#" + [c.r, c.g, c.b].map { String(format: "%02x", Int((min(max($0, 0), 1) * 255).rounded())) }.joined()
    }

    // MARK: The formats

    private struct Colors {
        var background, foreground, cursor, selection: String?
        var ansi: [Int: String] = [:]
    }

    /// The property list in the data, in any encoding the system reads. Nil for other text: that is
    /// a Ghostty file, which the old text format of property lists must not take for its own.
    private static func propertyList(_ data: Data) -> Any? {
        var format = PropertyListSerialization.PropertyListFormat.openStep
        let list = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format)
        return format == .openStep ? nil : list
    }

    /// `key = value` lines, with `palette = N=color`.
    private static func ghostty(_ data: Data) throws -> Colors {
        guard var text = String(data: data, encoding: .utf8) else { throw Failure.notATheme }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        var colors = Colors()
        for line in text.split(whereSeparator: \.isNewline) {
            guard let (key, value) = pair(line) else { continue }
            switch key {
            case "background": colors.background = try ghosttyColor(value)
            case "foreground": colors.foreground = try ghosttyColor(value)
            case "cursor-color": colors.cursor = try ghosttyColor(value)
            case "selection-background": colors.selection = try ghosttyColor(value)
            case "palette":
                guard let (index, color) = pair(Substring(value)), let n = Int(index) else { throw Failure.notATheme }
                if (0..<16).contains(n) { colors.ansi[n] = try ghosttyColor(color) }
            default: continue
            }
        }
        return colors
    }

    private static func pair(_ line: Substring) -> (String, String)? {
        guard line.first(where: { !$0.isWhitespace }) != "#" else { return nil }
        let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        var value = parts[1].trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
        return (parts[0].trimmingCharacters(in: .whitespaces), value)
    }

    /// Nil for a value that leaves the color to Ghostty: an empty one, or `cell-foreground` and
    /// `cell-background`, which follow the text under the cursor or the selection.
    private static func ghosttyColor(_ value: String) throws -> String? {
        if value.isEmpty || value == "cell-foreground" || value == "cell-background" { return nil }
        let digits = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard digits.count == 3 || digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw Failure.notATheme
        }
        return hex(GlancePalette.rgb(digits))
    }

    private static func iTerm(_ list: Any) throws -> Colors {
        guard let list = list as? [String: Any] else { throw Failure.notATheme }
        func color(_ key: String) throws -> String? { try list[key].map(iTermColor) }
        var colors = Colors(background: try color("Background Color"), foreground: try color("Foreground Color"),
                            cursor: try color("Cursor Color"), selection: try color("Selection Color"))
        for n in 0..<16 { colors.ansi[n] = try color("Ansi \(n) Color") }
        return colors
    }

    private static func iTermColor(_ entry: Any) throws -> String {
        guard let entry = entry as? [String: Any] else { throw Failure.notATheme }
        let parts = try ["Red", "Green", "Blue"].map { part -> CGFloat in
            guard let v = (entry["\(part) Component"] as? NSNumber)?.doubleValue, v.isFinite else { throw Failure.notATheme }
            return min(max(v, 0), 1)
        }
        let space: CGColorSpace? = switch entry["Color Space"] as? String {
        case "sRGB": nil
        case "P3": CGColorSpace(name: CGColorSpace.displayP3)
        // iTerm's older files name no space and mean this one.
        default: calibrated
        }
        guard let space else { return hex((parts[0], parts[1], parts[2])) }
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGColor(colorSpace: space, components: parts + [1])?
                .converted(to: sRGB, intent: .defaultIntent, options: nil)?.components, c.count >= 3 else {
            throw Failure.notATheme
        }
        return hex((c[0], c[1], c[2]))
    }

    /// macOS's calibrated RGB ("Generic RGB"), which iOS has no name for.
    private static var calibrated: CGColorSpace? {
        CGColorSpace(calibratedRGBWhitePoint: [0.9642, 1, 0.8249], blackPoint: [0, 0, 0], gamma: [1.8, 1.8, 1.8],
                     matrix: [0.4543, 0.2419, 0.0149, 0.3533, 0.6736, 0.0905, 0.1566, 0.0845, 0.7195])
    }
}

extension TermTheme.Interface {
    /// The file's own colors where they are readable on everything the interface draws them on, else
    /// the nearest that are: text and the states' colors at `TextContrast.minimum`, the accent at 3.
    /// The grounds are the app's, the widgets' and the watch's together, so one set of colors serves
    /// all three. Where nothing else reads they end at white in a dark theme and black in a light one.
    static func readable(for theme: TermTheme) -> Self {
        typealias RGB = TextContrast.RGB
        let dark = theme.isDark, bg = GlancePalette.rgb(theme.background)
        let near: RGB = dark ? (0, 0, 0) : (1, 1, 1), far: RGB = dark ? (1, 1, 1) : (0, 0, 0)
        let base = GlanceColors(GlancePalette(appearance: theme.appearance, bg: theme.background, fg: theme.foreground,
                                              accent: theme.cursor, ansi: []))
        let sidebar = rgb(base.sidebar), canvas = rgb(base.canvas), plain = [bg, sidebar, canvas]
        // The watch draws dark themes only: on black, a row's platter and the top of its ground.
        let watch: [RGB] = dark ? [near, TextContrast.over(sidebar, near, 0.9), GlancePalette.rgb(GlanceGlide.deepHex)] : []

        func reads(_ c: RGB, _ least: Double, on grounds: [RGB]) -> Bool {
            grounds.allSatisfy { TextContrast.ratio(c, $0) >= least }
        }
        /// `hex`, or the first step from it toward `end` that `works`, or `end`.
        func nearest(_ hex: String, toward end: RGB, _ works: (RGB) -> Bool) -> String {
            let from = GlancePalette.rgb(hex)
            return (0...20).lazy.map { ThemeImport.hex(TextContrast.over(end, from, Double($0) / 20)) }
                .first { works(GlancePalette.rgb($0)) } ?? ThemeImport.hex(end)
        }

        // A selected row and a chip lean toward the text. On a background near halfway between black
        // and white the text needs all the contrast there is, and they lean away from it instead.
        let leans = reads(far, TextContrast.minimum, on: [TextContrast.over(far, bg, StatusChipStyle.tint)])
        func rows(_ text: RGB) -> [RGB] {
            plain.map { TextContrast.over(leans ? text : near, $0, GlancePalette.Mix.rowSelected(dark: dark)) }
        }
        /// The quieter text made of it reads too: at the strength `TextContrast` gives it, and an
        /// agent's message in a widget.
        func quietReads(_ c: RGB, glows: [RGB]) -> Bool {
            let quiet = TextContrast(bg: theme.background, fg: ThemeImport.hex(c), dark: dark)
            func reads(_ opacity: Double, on grounds: [RGB]) -> Bool {
                grounds.allSatisfy { TextContrast.ratio(TextContrast.over(c, $0, opacity), $0) >= TextContrast.minimum - 0.01 }
            }
            return reads(quiet.tertiary, on: plain + rows(c)) && reads(quiet.secondary, on: glows)
                && reads(quiet.secondary == 1 ? 1 : GlancePalette.Mix.message, on: [sidebar, canvas])
        }
        func text(_ least: Double, glows: [RGB]) -> String {
            nearest(theme.foreground, toward: far) {
                let chip = TextContrast.over(leans ? $0 : near, bg, StatusChipStyle.tint)
                return reads($0, least, on: plain + watch + rows($0) + [chip] + glows) && quietReads($0, glows: glows)
            }
        }

        var glows: [RGB] = [], words = theme.foreground, accent = theme.cursor, states: [String] = []
        // The widgets' and the board's glow is itself in a state's color or the accent, so the colors
        // are worked out again over the glows they make, until they stay as they are.
        for _ in 0..<4 {
            words = text(TextContrast.minimum, glows: glows)
            // A step past the minimum, so quiet text can still be quieter.
            if words != theme.foreground { words = text(TextContrast.minimum + 1, glows: glows) }
            let grounds = plain + watch + rows(GlancePalette.rgb(words)) + glows
            states = (0..<GlancePalette.ansiCount).map { i in
                let own = theme.ansi[safe: i] ?? theme.foreground
                return i == 0 ? own : nearest(own, toward: far) { reads($0, TextContrast.minimum, on: grounds) }
            }
            // A cursor that can't be seen gives way to the theme's blue, then to a blend with the text.
            let seen = [theme.cursor, theme.ansi[safe: 4] ?? words].first { reads(GlancePalette.rgb($0), 3, on: grounds) }
            accent = seen ?? nearest(theme.cursor, toward: GlancePalette.rgb(words)) { reads($0, 3, on: grounds) }
            let made = (states[1...4] + [accent]).map { TextContrast.over(GlancePalette.rgb($0), canvas, GlancePalette.Mix.glow(dark: dark)) }
            if zip(made, glows).allSatisfy({ $0 == $1 }), !glows.isEmpty { break }
            glows = made
        }

        return Self(text: words, accent: accent, wash: leans ? words : ThemeImport.hex(near), ansi: states)
    }

    private static func rgb(_ color: Color) -> TextContrast.RGB {
        let c = color.resolve(in: EnvironmentValues())
        return (Double(c.red), Double(c.green), Double(c.blue))
    }
}
