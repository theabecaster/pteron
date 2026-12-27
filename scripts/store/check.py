#!/usr/bin/env python3
"""Checks build/store/out against what App Store Connect takes. Exits 1 when anything is off."""
import json, re, subprocess, sys

from PIL import Image

from compose import HERE, OUT, ROOT

ONE = {"header.png": (3840, 1646), "universal.png": (5244, 2950), "search.png": (3840, 2560)}
# Folder: the sizes it may hold, and how many pictures (App Store Connect takes 1 to 10).
SETS = {
    "iphone": {(1320, 2868)},
    "ipad": {(2064, 2752), (2752, 2064)},
    "duo": {(1398, 2034), (2007, 2853), (2853, 2007)},
    "watch": {(422, 514)},
}
VIDEOS = {"preview-iphone.mp4": (886, 1920), "preview-ipad.mp4": (1200, 1600)}
# What a caption may not say: claims, prices, addresses, other companies' names, dashes.
BANNED = re.compile(r"—|–|#1|\bbest\b|\$|€|https?:|www\.|\.com|\bofficial\b|\bfree\b|\baward|\bapple\b|superlogical|claude|codex|gemini|openai|anthropic|cursor|aider", re.I)
Image.MAX_IMAGE_PIXELS = None
bad = []


def say(name, ok, what):
    print(f"{'ok  ' if ok else 'FAIL'} {name}: {what}")
    if not ok:
        bad.append(name)


def picture(path, sizes):
    name = str(path.relative_to(OUT))
    if not path.exists():
        return say(name, False, "missing")
    with Image.open(path) as im:
        profile = "icc" if "icc_profile" in im.info else "untagged sRGB"
        fine = im.size in sizes and im.mode == "RGB" and im.format == "PNG" and "transparency" not in im.info and profile != "icc"
        say(name, fine, f"{im.width}x{im.height} {im.format} {im.mode} {profile}, {path.stat().st_size / 1e6:.1f} MB")


def video(path, size):
    if not path.exists():
        return say(path.name, False, "missing")
    p = json.loads(subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", path],
                                  capture_output=True, text=True, check=True).stdout)
    v = next(s for s in p["streams"] if s["codec_type"] == "video")
    a = next((s for s in p["streams"] if s["codec_type"] == "audio"), {})
    seconds, mega = float(p["format"]["duration"]), path.stat().st_size / 1e6
    rate, sound = int(v["bit_rate"]) / 1e6, int(a.get("bit_rate", 0)) / 1000
    fine = ((v["width"], v["height"]) == size and v["codec_name"] == "h264" and v["profile"] == "High" and v["level"] <= 40
            and v["pix_fmt"] == "yuv420p" and v["avg_frame_rate"] == "30/1" and 10 <= rate <= 12 and 15 <= seconds <= 30 and mega < 500
            and a.get("codec_name") == "aac" and a.get("sample_rate") == "48000" and a.get("channels") == 2 and 230 <= sound <= 270)
    say(path.name, fine, f"{v['width']}x{v['height']} {v['codec_name']} {v['profile']} {v['level'] / 10} {v['avg_frame_rate']} fps "
        f"{rate:.1f} Mbps, {seconds:.1f} s, {mega:.0f} MB, {a.get('codec_name')} {sound:.0f} kbps {a.get('sample_rate')} Hz {a.get('channels')} ch")


def texts(items):
    for i in items:
        if i.get("kind") == "text":
            yield i["text"].replace("\n", " ")
        yield from texts(i.get("items", []))


def main():
    for name, size in ONE.items():
        picture(OUT / name, {size})
    for folder, sizes in SETS.items():
        files = sorted((OUT / folder).glob("*"))
        say(folder, 1 <= len(files) <= 10, f"{len(files)} pictures")
        for f in files:
            picture(f, sizes)
    for name, size in VIDEOS.items():
        video(OUT / name, size)
    spec = json.loads((HERE / "shots.json").read_text())["shots"]
    clips = json.loads((HERE / "recordings.json").read_text())["clips"]
    words = [t for s in spec.values() for t in texts(s.get("items", []))] + [c["caption"] for c in clips if "caption" in c]
    wrong = [t for t in words if BANNED.search(t)]
    say("captions", not wrong, f"{len(words)} checked" if not wrong else f"not allowed: {wrong}")
    if bad:
        sys.exit(f"store art check failed: {', '.join(bad)}")
    print("store art check passed")


if __name__ == "__main__":
    main()
