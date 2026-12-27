#!/usr/bin/env python3
"""Films the app for the App Store previews: scripts/store/recordings.json, into build/store/clips.

usage: record.py <Pteron.app> [clip id…]

One movie per clip and device, with the second of the launch in it beside it (<clip>.json),
for preview.py.
"""
import json, signal, subprocess, sys, time
from pathlib import Path

from capture import APP, HERE, Device, sim

OUT = HERE.parent.parent / "build/store/clips"
FONT = {"iphone": 17, "ipad": 20}


def film(d, clip, path, font):
    # The camera runs before the app does. Its first frame's time is what "Recording started" marks.
    sim("ui", d.id, "appearance", clip["look"])
    sim("terminate", d.id, APP, check=False)
    time.sleep(1)
    cam = subprocess.Popen(["xcrun", "simctl", "io", d.id, "recordVideo", "--codec=h264", "--mask=ignored", "--force", str(path)],
                           stderr=subprocess.PIPE, text=True)
    for line in cam.stderr:
        if "Recording started" in line:
            break
    rolling = time.time()
    args = [*clip["args"], "-fontSize", f"<real>{font}</real>"]
    sim("launch", d.id, APP, *args)
    launched = time.time()
    time.sleep(max(0, launched + 14 - time.time()))
    cam.send_signal(signal.SIGINT)
    cam.wait(60)
    path.with_suffix(".json").write_text(json.dumps({"launch": launched - rolling}))
    print(path.name, f"launch at {launched - rolling:.2f} s", flush=True)


def main():
    if len(sys.argv) < 2 or not Path(sys.argv[1], "Info.plist").exists():
        raise SystemExit(__doc__)
    app, only = sys.argv[1], sys.argv[2:]
    clips = [c for c in json.loads((HERE / "recordings.json").read_text())["clips"] if not only or c["id"] in only]
    spec = json.loads((HERE / "captures.json").read_text())
    OUT.mkdir(parents=True, exist_ok=True)
    for name in ("iphone", "ipad"):
        d = Device(name, spec["devices"][name], app, spec["time"])
        try:
            for c in clips:
                film(d, c, OUT / f"{name}-{c['id']}.mov", FONT[name])
        finally:
            d.delete()


if __name__ == "__main__":
    main()
