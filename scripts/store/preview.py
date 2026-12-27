#!/usr/bin/env python3
"""Cuts the App Store previews from the clips record.py filmed: build/store/out/preview-<device>.mp4.

usage: preview.py [iphone] [ipad]

The app's own footage, full frame, with a caption over the start of each clip. Encoded as App Store
Connect asks: H.264 High 4.0, 30 frames a second, 11 Mbps, with a silent AAC track.
"""
import json, subprocess, sys, tempfile
from pathlib import Path

from compose import CHROME, HERE, OUT, ROOT

CLIPS = ROOT / "build/store/clips"
SIZES = {"iphone": (886, 1920), "ipad": (1200, 1600)}
FADE = 0.3


def caption(text, w, h, work):
    """The caption on a navy fade, as a clear picture the size of the frame."""
    page, png = work / "caption.html", work / f"{abs(hash(text))}-{w}.png"
    page.write_text(f"""<!DOCTYPE html><meta charset="utf-8"><style>
@font-face {{ font-family: Caption; src: url("file:///System/Library/Fonts/SFNSRounded.ttf"); font-weight: 100 900; }}
* {{ margin: 0; box-sizing: border-box; }}
body {{ width: {w}px; height: {h}px; position: relative; overflow: hidden; font-family: Caption; }}
div {{ position: absolute; left: 0; bottom: 0; width: 100%; height: {h * .36}px; padding: 0 {w * .07}px {h * .055}px;
  display: flex; align-items: flex-end; color: #fff; font-size: {w * .112}px; font-weight: 800; line-height: 1.05; letter-spacing: -.018em;
  background: linear-gradient(to top, #121c4a 0%, rgba(18,28,74,.96) 45%, rgba(18,28,74,0) 100%); }}
</style>{f'<div>{text}</div>' if text else ''}""")
    subprocess.run([CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars", "--force-device-scale-factor=1",
                    "--default-background-color=00000000", "--allow-file-access-from-files", "--no-first-run",
                    f"--user-data-dir={work / 'profile'}", f"--window-size={w},{h + 300}", "--virtual-time-budget=2000",
                    f"--screenshot={png}", page.as_uri()], check=True, capture_output=True, timeout=120)
    return png


def shown(movie, launch):
    """The second the app's first screen shows: the launch art has nothing where the tab has text."""
    w, h, rate = 48, 64, 10
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(movie), "-vf", f"fps={rate},scale={w}:{h},format=gray", "-f", "rawvideo", "-"],
                         capture_output=True, check=True).stdout
    flat = False
    for n in range(int(launch * rate) + 3, len(raw) // (w * h)):
        frame = raw[n * w * h:(n + 1) * w * h]
        # Under the title bar, beside the bird, right of an iPad's sidebar.
        band = [v for y in range(8, 20) for v in frame[y * w + 20:y * w + 46]]
        spread = max(band) - min(band)
        if spread < 8:
            flat = True
        elif flat and spread > 20:
            return n / rate
    raise SystemExit(f"{movie.name}: the app's first screen never shows")


def ffmpeg(*args):
    # A stuck ffmpeg fails the build instead of holding it.
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-y", *map(str, args)], check=True, timeout=400)


def cut(device, clips, work):
    w, h = SIZES[device]
    # Each clip is cut and captioned by itself, without loss, and then they are joined: one graph with
    # every movie and picture in it can leave ffmpeg waiting for ever at the end.
    parts, frames = [], []
    for n, c in enumerate(clips):
        movie = CLIPS / f"{device}-{c['id']}.mov"
        if not movie.exists():
            raise SystemExit(f"no clip {movie.name}: run scripts/store/make.sh --capture")
        marks = json.loads(movie.with_suffix(".json").read_text())
        start, count = shown(movie, marks["launch"]) + c["from"], round((c["to"] - c["from"]) * 30)
        text, hold = c.get("caption", ""), c.get("hold", 0)
        part = work / f"{device}-{n}.mkv"
        # `simctl` writes a frame only when the screen changes, so the rate is made even first.
        ffmpeg("-i", movie, "-loop", "1", "-framerate", "30", "-t", f"{count / 30:.3f}", "-i", caption(text, w, h, work),
               "-filter_complex",
               f"[0:v]fps=30,tpad=stop_mode=clone:stop_duration=5,trim=start={start:.3f},setpts=PTS-STARTPTS,"
               f"scale={w}:-2:flags=lanczos,crop={w}:{h}:0:0[v];"
               f"[1:v]format=rgba,fade=in:st=0.1:d=0.25:alpha=1,fade=out:st={hold}:d=0.35:alpha=1[t];"
               f"[v][t]overlay=eof_action=pass,format=yuv420p[o]",
               "-map", "[o]", "-frames:v", count, "-c:v", "libx264", "-preset", "ultrafast", "-qp", "0", part)
        parts.append(part)
        frames.append(count)
    graph, last, at = [f"[{n}:v]settb=1/30,setpts=N[c{n}]" for n in range(len(parts))], "c0", frames[0] / 30
    for n in range(1, len(parts)):
        graph.append(f"[{last}][c{n}]xfade=transition=fade:duration={FADE}:offset={at - FADE:.3f}[x{n}]")
        last, at = f"x{n}", at + frames[n] / 30 - FADE
    target = OUT / f"preview-{device}.mp4"
    target.parent.mkdir(parents=True, exist_ok=True)
    ffmpeg(*[a for part in parts for a in ("-i", part)], "-f", "lavfi", "-t", f"{at:.3f}", "-i", "anullsrc=r=48000:cl=stereo",
           "-filter_complex", ";".join(graph), "-map", f"[{last}]", "-map", f"{len(parts)}:a",
           "-c:v", "libx264", "-profile:v", "high", "-level:v", "4.0", "-pix_fmt", "yuv420p", "-r", "30", "-g", "30",
           "-b:v", "11M", "-minrate", "11M", "-maxrate", "11M", "-bufsize", "11M", "-x264-params", "nal-hrd=cbr",
           "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
           "-c:a", "aac_at", "-aac_at_mode", "cbr", "-b:a", "256k", "-ar", "48000", "-ac", "2",
           "-movflags", "+faststart", "-t", f"{at:.3f}", target)
    print(f"{target.name}: {w}x{h}, {at:.1f} s", flush=True)


def main():
    clips = json.loads((HERE / "recordings.json").read_text())["clips"]
    with tempfile.TemporaryDirectory(prefix="pteron-store-") as tmp:
        for device in sys.argv[1:] or SIZES:
            cut(device, clips, Path(tmp))


if __name__ == "__main__":
    main()
