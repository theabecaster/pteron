#!/usr/bin/env python3
"""Draws the App Store art described in shots.json from the captures, into build/store/out.

usage: compose.py [output path or prefix…]      e.g. compose.py iphone/01 header.png

Every picture is a page of absolutely placed items, drawn by Google Chrome with no window, so the
art in Brand/ stays sharp at any size. Saved as sRGB PNG with no alpha.
"""
import html, json, os, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from PIL import Image

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
RAW = ROOT / "build/store/raw"
OUT = ROOT / "build/store/out"
ART = ROOT / "Brand/AppIcon.icon/Assets"
CHROME = os.environ.get("CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
Image.MAX_IMAGE_PIXELS = None

# The icon's own colors: its navy, and the stops of the bird's gradient.
NAVY, DEEP = "#121c4a", "#070b1e"
BACKDROPS = {
    "night": f"radial-gradient(120% 80% at 82% 6%, #26409c 0%, #18276a 34%, {NAVY} 58%, {DEEP} 100%)",
    "flight": "radial-gradient(130% 92% at 88% 2%, #b9ffe9 0%, #6eefe0 12%, #3dd6f8 26%, #3f93ff 46%, #5a6af8 64%, #8a5cf8 84%, #a57cff 100%)",
    "dusk": "radial-gradient(130% 95% at 8% 0%, #a57cff 0%, #7a55f0 26%, #4b3fc4 52%, #231f74 78%, #12123f 100%)",
    "dawn": "radial-gradient(130% 95% at 92% 0%, #e0fff2 0%, #c4f7f0 26%, #bfe4ff 58%, #cfcaff 100%)",
}
_uses = 0


def bird(tone=None):
    """The icon's bird, its layers as they are in Brand/. `tone` draws the silhouette in one color."""
    global _uses
    _uses += 1
    parts = []
    for layer in ("body",) if tone else ("body", "eye", "mouth"):
        svg = (ART / f"{layer}.svg").read_text()
        inner = re.search(r"<svg[^>]*>(.*)</svg>", svg, re.S).group(1)
        inner = re.sub(r'id="(\w+)"', rf'id="\g<1>-{_uses}"', inner)
        inner = re.sub(r"url\(#(\w+)\)", rf"url(#\g<1>-{_uses})", inner)
        if tone:
            inner = re.sub(r'fill="url[^"]*"', f'fill="{tone}"', inner)
        parts.append(inner)
    # The bird's own bounds in the 1024 point icon.
    return f'<svg viewBox="88 132 845 759" width="100%" style="display:block;overflow:visible">{"".join(parts)}</svg>'


def picture(name):
    path = RAW / f"{name}.png"
    if not path.exists():
        path = ROOT / name
    if not path.exists():
        raise SystemExit(f"no capture named {name}: run scripts/store/make.sh --capture")
    with Image.open(path) as im:
        return path.as_uri(), im.width, im.height


def place(i, extra=""):
    s = f"position:absolute;left:{i.get('x', 0)}px;top:{i.get('y', 0)}px;"
    if "w" in i:
        s += f"width:{i['w']}px;"
    if "move" in i:
        s += f"transform:{i['move']};"
    if "origin" in i:
        s += f"transform-origin:{i['origin']};"
    if "opacity" in i:
        s += f"opacity:{i['opacity']};"
    return s + extra + i.get("css", "")


def item(i):
    kind = i["kind"]
    if kind == "text":
        lines = "<br>".join(html.escape(t) for t in i["text"].split("\n"))
        return (f'<div style="{place(i)}font-size:{i["size"]}px;font-weight:{i.get("weight", 800)};color:{i.get("color", "#fff")};'
                f'text-align:{i.get("align", "left")};line-height:{i.get("leading", 1.04)};letter-spacing:{i.get("tracking", -0.018)}em">{lines}</div>')
    if kind == "bird":
        glow = i.get("glow")
        shadow = f"filter:drop-shadow(0 {i['w'] * .03}px {i['w'] * .05}px {glow});" if glow else ""
        return f'<div style="{place(i, shadow)}">{bird(i.get("tone"))}</div>'
    if kind == "glow":
        return (f'<div style="{place(i)}height:{i["w"]}px;border-radius:50%;'
                f'background:radial-gradient(closest-side,{i["color"]},transparent)"></div>')
    if kind == "shape":
        return f'<div style="{place(i)}"></div>'
    if kind == "screen":
        # A capture, whole or its `crop` (x, y, w, h in capture pixels), as a slab with a thin edge.
        uri, w, h = picture(i["capture"])
        cx, cy, cw, ch = i.get("crop", [0, 0, w, h])
        s = i["w"] / cw
        r, edge = i.get("radius", 60), i.get("edge", 0)
        soft = i["w"]
        shadow = i.get("shadow", f"0 {soft * .03}px {soft * .09}px rgba(4,6,30,.5), 0 {soft * .008}px {soft * .02}px rgba(4,6,30,.35)")
        rim = i.get("rim", "rgba(255,255,255,.22)")
        frame = f"box-sizing:content-box;border:{edge}px solid #05070f;margin:-{edge}px 0 0 -{edge}px;" if edge else ""
        return (f'<div style="{place(i)}{frame}height:{ch * s}px;border-radius:{r + edge}px;box-shadow:0 0 0 {i.get("line", 3)}px {rim},{shadow};background:#05070f">'
                f'<div style="width:100%;height:100%;border-radius:{r}px;overflow:hidden;position:relative">'
                f'<img src="{uri}" style="position:absolute;left:{-cx * s}px;top:{-cy * s}px;width:{w * s}px;height:{h * s}px"></div></div>')
    if kind == "group":
        return f'<div style="{place(i)}">{"".join(map(item, i["items"]))}</div>'
    raise SystemExit(f"unknown item kind {kind}")


def page(shot, w, h):
    back = shot.get("backdrop", "night")
    return f"""<!DOCTYPE html><meta charset="utf-8"><style>
@font-face {{ font-family: Caption; src: url("file:///System/Library/Fonts/SFNSRounded.ttf"); font-weight: 100 900; }}
* {{ margin: 0; box-sizing: border-box; }}
html, body {{ background: #000; }}
body {{ width: {w}px; height: {h}px; position: relative; overflow: hidden; font-family: Caption, sans-serif; background: {BACKDROPS.get(back, back)}; }}
</style><body>{"".join(map(item, shot["items"]))}</body>"""


def draw(name, shot, work):
    w, h = shot["size"]
    slug = name.replace("/", "-")
    src, png = work / f"{slug}.html", work / f"{slug}.png"
    src.write_text(page(shot, w, h))
    # Chrome's window has a height of its own on top of the page's: ask for more and cut it off.
    subprocess.run([CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars", "--force-device-scale-factor=1",
                    "--force-color-profile=srgb", "--allow-file-access-from-files", "--no-first-run",
                    f"--user-data-dir={work / ('profile-' + slug)}", f"--window-size={w},{h + 300}",
                    "--virtual-time-budget=4000", f"--screenshot={png}", src.as_uri()],
                   check=True, capture_output=True, timeout=180)
    target = OUT / name
    target.parent.mkdir(parents=True, exist_ok=True)
    with Image.open(png) as im:
        im.convert("RGB").crop((0, 0, w, h)).save(target, optimize=True)
    print(f"{name}: {w}x{h}", flush=True)


def main():
    spec = json.loads((HERE / "shots.json").read_text())
    names = [n for n in spec["shots"] if not sys.argv[1:] or any(n.startswith(p) for p in sys.argv[1:])]
    with tempfile.TemporaryDirectory(prefix="pteron-store-") as tmp:
        with ThreadPoolExecutor(3) as pool:
            list(pool.map(lambda n: draw(n, spec["shots"][n], Path(tmp)), names))


if __name__ == "__main__":
    main()
