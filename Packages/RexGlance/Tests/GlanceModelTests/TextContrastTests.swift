import GlanceModel
import Testing

/// Quiet text worked out from a theme's own colors.
@Suite struct TextContrastTests {
    private struct Theme { var bg, fg: String; var dark: Bool }
    private let themes = [
        Theme(bg: "#22272e", fg: "#adbac7", dark: true), Theme(bg: "#ffffff", fg: "#1f2328", dark: false),
        Theme(bg: "#000000", fg: "#ffffff", dark: true), Theme(bg: "#fdf6e3", fg: "#586e75", dark: false),
    ]

    /// Contrast on a selected row, the hardest ground, at an opacity of the foreground.
    private func contrast(_ t: Theme, _ opacity: Double) -> Double {
        let fg = GlancePalette.rgb(t.fg)
        let ground = TextContrast.over(fg, GlancePalette.rgb(t.bg), GlancePalette.Mix.rowSelected(dark: t.dark))
        return TextContrast.ratio(TextContrast.over(fg, ground, opacity), ground)
    }

    @Test func theRatioIsTheStandards() {
        #expect(abs(TextContrast.ratio((0, 0, 0), (1, 1, 1)) - 21) < 1e-9)
        #expect(TextContrast.ratio((0.5, 0.5, 0.5), (0.5, 0.5, 0.5)) == 1)
        // #767676 on white is the known edge of 4.5.
        #expect(abs(TextContrast.ratio(GlancePalette.rgb("#767676"), (1, 1, 1)) - 4.54) < 0.01)
    }

    @Test func quietTextReachesTheMinimumAndKeepsItsOrder() {
        for t in themes where contrast(t, 1) > TextContrast.minimum {
            let c = TextContrast(bg: t.bg, fg: t.fg, dark: t.dark)
            #expect(contrast(t, c.tertiary) >= 4.499, "\(t)")
            #expect(c.tertiary < c.secondary && c.secondary < 1, "\(t)")
            let more = TextContrast(bg: t.bg, fg: t.fg, dark: t.dark, increased: true)
            #expect(more.tertiary > c.tertiary && more.secondary > c.secondary, "\(t)")
            #expect(more.tertiary < more.secondary && more.secondary < 1, "\(t)")
        }
    }

    /// Strong colors can make a selected row darker than a dark background: quiet text reads on both.
    @Test func strongColorsAreCheckedOnThePlainBackgroundToo() {
        let t = Theme(bg: "#c00000", fg: "#00ff00", dark: true)
        let bg = GlancePalette.rgb(t.bg), fg = GlancePalette.rgb(t.fg)
        #expect(TextContrast.ratio(fg, bg) < contrast(t, 1), "the background is the harder ground")
        let c = TextContrast(bg: t.bg, fg: t.fg, dark: t.dark)
        #expect(contrast(t, c.tertiary) >= 4.499)
        #expect(TextContrast.ratio(TextContrast.over(fg, bg, c.tertiary), bg) >= 4.499)
    }

    /// A theme too faint for the minimum gets all it has.
    @Test func aFaintThemeUsesItsWholeForeground() {
        let c = TextContrast(bg: "#808080", fg: "#909090", dark: true)
        #expect(c == TextContrast(bg: "#808080", fg: "#909090", dark: true, increased: true))
        #expect(c.secondary == 1 && c.tertiary == 1)
    }
}
