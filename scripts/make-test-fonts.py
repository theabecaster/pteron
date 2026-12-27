# Writes the fonts TerminalFaceTests registers: every printable ASCII character is a plain box, and
# there is nothing else in them. Needs fonttools: python3 scripts/make-test-fonts.py PteronTests/Fixtures/fonts
import sys
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen


def font(path, family, style, box, weight=400):
    chars = range(0x20, 0x7F)
    names = [".notdef"] + [f"c{c:02x}" for c in chars]
    fb = FontBuilder(1000, isTTF=True)
    fb.setupGlyphOrder(names)
    fb.setupCharacterMap({c: f"c{c:02x}" for c in chars})
    x0, y0, x1, y1 = box
    pen = TTGlyphPen(None)
    pen.moveTo((x0, y0)); pen.lineTo((x0, y1)); pen.lineTo((x1, y1)); pen.lineTo((x1, y0)); pen.closePath()
    full, empty = pen.glyph(), TTGlyphPen(None).glyph()
    fb.setupGlyf({n: empty if n in (".notdef", "c20") else full for n in names})
    fb.setupHorizontalMetrics({n: (600, 0 if n in (".notdef", "c20") else x0) for n in names})
    fb.setupHorizontalHeader(ascent=950, descent=-250)
    bold = weight > 400
    fb.setupOS2(sTypoAscender=950, sTypoDescender=-250, usWinAscent=950, usWinDescent=250, usWeightClass=weight,
                fsSelection=0x20 if bold else 0x40, sxHeight=500)
    fb.setupPost(isFixedPitch=1, underlinePosition=-100, underlineThickness=50)
    fb.setupHead(unitsPerEm=1000, macStyle=1 if bold else 0, created=0, modified=0)
    fb.setupNameTable(dict(familyName=family, styleName=style, uniqueFontIdentifier=f"{family} {style}", fullName=f"{family} {style}",
                           psName=f"{family.replace(' ', '')}-{style}", version="Version 1.0"))
    fb.font.recalcTimestamp = False
    fb.save(f"{sys.argv[1]}/{family.replace(' ', '')}-{style}.ttf")


font("", "Pteron Box", "Regular", (100, 0, 500, 700))
font("", "Pteron Box", "Bold", (50, 0, 550, 700), weight=700)
# Letters as wide as any, with ink 25 times the text size.
font("", "Pteron Huge", "Regular", (-12000, -12000, 13000, 13000))
