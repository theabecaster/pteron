import CoreGraphics
import Foundation
import GlanceModel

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
        let colors = try isPropertyList(data) ? iTerm(data) : ghostty(data)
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

    private static func isPropertyList(_ data: Data) -> Bool {
        if data.starts(with: Data("bplist".utf8)) { return true }
        let start = String(decoding: data.prefix(256), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        return start.hasPrefix("<")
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

    private static func iTerm(_ data: Data) throws -> Colors {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Failure.notATheme
        }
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
    /// The file's text and cursor color where they are readable, else the nearest that are. Text
    /// reaches `TextContrast.minimum` on the hardest ground it has, a status chip; the accent, 3 on
    /// the background. Both stay on the text's side of the background: lighter in a dark theme,
    /// darker in a light one, so the sidebar and the canvas only add contrast.
    static func readable(for theme: TermTheme) -> Self {
        typealias RGB = TextContrast.RGB
        let bg = GlancePalette.rgb(theme.background)
        let near: RGB = theme.isDark ? (0, 0, 0) : (1, 1, 1), far: RGB = theme.isDark ? (1, 1, 1) : (0, 0, 0)
        func reads(_ hex: String, on ground: RGB, _ least: Double) -> Bool {
            let c = GlancePalette.rgb(hex)
            return TextContrast.ratio(c, near) > TextContrast.ratio(bg, near) && TextContrast.ratio(c, ground) >= least
        }
        func onChip(_ hex: String, wash: String, _ least: Double) -> Bool {
            reads(hex, on: TextContrast.over(GlancePalette.rgb(wash), bg, StatusChipStyle.tint), least)
        }
        func steps(from: String, to: String) -> [String] {
            let a = GlancePalette.rgb(from), b = GlancePalette.rgb(to)
            return (1...20).map { ThemeImport.hex(TextContrast.over(b, a, Double($0) / 20)) }
        }

        var text = theme.foreground
        if !onChip(text, wash: text, TextContrast.minimum) {
            // A step past the minimum, so quiet text can still be quieter.
            text = steps(from: text, to: ThemeImport.hex(far)).first { onChip($0, wash: $0, TextContrast.minimum + 1) }
                ?? ThemeImport.hex(far)
        }
        // On a background halfway between black and white even those need all the contrast there
        // is: a selected row and a chip then lean away from the text instead of toward it.
        let wash = onChip(text, wash: text, TextContrast.minimum) ? text : ThemeImport.hex(near)
        // A cursor that can't be seen gives way to the theme's blue, then to a blend with the text.
        let accent = ([theme.cursor, theme.ansi[safe: 4] ?? text] + steps(from: theme.cursor, to: text))
            .first { reads($0, on: bg, 3) } ?? text
        return Self(text: text, accent: accent, wash: wash)
    }
}
