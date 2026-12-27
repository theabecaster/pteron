#!/usr/bin/env python3
"""Photographs the app for the App Store art: scripts/store/captures.json, into build/store/raw.

usage: capture.py <Pteron.app> [capture id or prefix…]

<Pteron.app> is a Debug simulator build. The simulators are its own (pteron-store-…), made one
at a time and deleted at the end; every launch shows the built-in sample computer, which connects
to nothing.
"""
import json, os, plistlib, subprocess, sys, time, uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = HERE.parent.parent / "build/store/raw"
APP = "dev.abrahamgonzalez.rexduo"


def sim(*args, check=True):
    r = subprocess.run(["xcrun", "simctl", *map(str, args)], capture_output=True, text=True)
    if check and r.returncode:
        raise SystemExit(f"simctl {args[0]} failed: {r.stderr.strip()}")
    return r.stdout.strip()


def size(path):
    out = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", path], capture_output=True, text=True).stdout
    return tuple(int(line.split()[-1]) for line in out.splitlines()[1:])


def runtime(kind):
    """The newest iOS runtime: a plain one, or the one that runs a single iPhone model (the Duo)."""
    ids = [r["identifier"] for r in json.loads(sim("list", "runtimes", "-j"))["runtimes"]
           if r["isAvailable"] and ".iOS-" in r["identifier"]]
    ids = [i for i in ids if ("-iPhone" in i) == (kind != "plain")]
    if not ids:
        raise SystemExit(f"no {kind} iOS simulator runtime installed")
    return max(ids, key=lambda i: [int(p) for p in i.split(".iOS-")[1].split("-iPhone")[0].split("-")])


class Device:
    """One simulator of ours, booted with a store-ready status bar."""

    def __init__(self, name, spec, app, clock):
        self.spec, self.clock = spec, clock
        self.id = sim("create", f"pteron-store-{name}-{os.getpid()}", spec["type"], runtime(spec["runtime"]))
        self.boot()
        # Read at boot, so set before the second one: 9:41, not 09:41.
        sim("spawn", self.id, "defaults", "write", "-g", "AppleICUForce24HourTime", "-bool", "false")
        sim("spawn", self.id, "defaults", "write", "-g", "AppleICUForce12HourTime", "-bool", "true")
        # The keyboard's "slide your finger" card would cover the keys.
        sim("spawn", self.id, "defaults", "write", "com.apple.keyboard.preferences",
            "DidShowContinuousPathIntroduction", "-bool", "true")
        sim("install", self.id, app)
        self.reboot()
        # The first launch waits for all that a new simulator sets up; no picture is taken of it.
        self.launch("dark", ["-sample", "web-app/filters"])
        time.sleep(20)

    def boot(self):
        sim("boot", self.id)
        sim("bootstatus", self.id)

    def reboot(self, between=lambda: None):
        sim("shutdown", self.id)
        between()
        self.boot()
        sim("status_bar", self.id, "override", "--time", self.clock, "--dataNetwork", "wifi", "--wifiMode", "active",
            "--wifiBars", 3, "--cellularMode", "active", "--cellularBars", 4,
            "--batteryState", "discharging", "--batteryLevel", 100)
        time.sleep(5)

    def launch(self, look, args, font=None):
        sim("ui", self.id, "appearance", look)
        sim("terminate", self.id, APP, check=False)
        # A number has to arrive as one: the saved text size is read as a Double.
        if font:
            args = [*args, "-fontSize", f"<real>{font}</real>"]
        for attempt in range(20):  # a fresh simulator refuses for a while
            r = subprocess.run(["xcrun", "simctl", "launch", self.id, APP, *args], capture_output=True, text=True)
            if r.returncode == 0:
                return
            time.sleep(6)
        raise SystemExit(f"launch failed: {r.stderr.strip()}")

    def shoot(self, path):
        display = [f"--display={self.spec['display']}"] if "display" in self.spec else []
        sim("io", self.id, "screenshot", "--type=png", *display, path)

    def widgets(self):
        """A Home Screen with Pteron's widgets and icon alone on the first page."""
        board = Path.home() / f"Library/Developer/CoreSimulator/Devices/{self.id}/data/Library/SpringBoard"

        def uid():
            return str(uuid.uuid4()).upper()

        def widget(size):
            return dict(allowsExternalSuggestions=False, allowsSuggestions=False, bundleIdentifier=f"{APP}.widgets",
                        containerBundleIdentifier=APP, displayIdentifier=uid(), uniqueIdentifier=uid(),
                        elementType="widget", iconType="custom", gridSize=size, widgetIdentifier=f"{APP}.widget.agents")

        def write():
            for name in ("IconState.plist", "DesiredIconState.plist"):
                file = board / name
                if not file.exists():
                    continue
                state = plistlib.loads(file.read_bytes())
                rest = [i for page in state["iconLists"] for i in page if isinstance(i, str) and i != APP]
                state["iconLists"] = [[widget("medium"), widget("small"), APP], rest]
                state["listUniqueIdentifiers"] = [uid(), uid()]
                state["buttonBar"] = []
                file.write_bytes(plistlib.dumps(state))

        # SpringBoard drops widgets it doesn't know yet, and says so only in the layout it saves. It
        # knows them once the app has run and the Home Screen has been on after it, which takes
        # longer on a busy Mac.
        for _ in range(6):
            self.launch("dark", ["-sample", "web-app/filters"])
            time.sleep(15)
            sim("launch", self.id, "com.apple.springboard")
            time.sleep(15)
            self.reboot(write)
            time.sleep(40)
            if self.has_widgets():
                return
        raise SystemExit("SpringBoard keeps dropping the widgets")

    def has_widgets(self):
        saved = Path.home() / f"Library/Developer/CoreSimulator/Devices/{self.id}/data/Library/SpringBoard/IconState.plist"
        page = plistlib.loads(saved.read_bytes())["iconLists"][0]
        return sum(isinstance(i, dict) and i.get("bundleIdentifier") == f"{APP}.widgets" for i in page) == 2

    def delete(self):
        sim("shutdown", self.id, check=False)
        sim("delete", self.id, check=False)


def main():
    if len(sys.argv) < 2 or not Path(sys.argv[1], "Info.plist").exists():
        raise SystemExit(__doc__)
    app, only = sys.argv[1], sys.argv[2:]
    spec = json.loads((HERE / "captures.json").read_text())
    todo = [c for c in spec["captures"] if not only or any(c["id"].startswith(o) for o in only)]
    OUT.mkdir(parents=True, exist_ok=True)
    for name, dev in spec["devices"].items():
        mine = [c for c in todo if c["device"] == name]
        if not mine:
            continue
        d = Device(name, dev, app, spec["time"])
        try:
            for c in sorted(mine, key=lambda c: c.get("home", False)):
                path = OUT / f"{c['id']}.png"
                if c.get("home"):
                    d.widgets()
                d.launch(c["look"], c["args"], c.get("font"))
                time.sleep(c["wait"])
                if c.get("home"):
                    sim("launch", d.id, "com.apple.springboard")
                    time.sleep(8)
                    if not d.has_widgets():
                        raise SystemExit("SpringBoard dropped the widgets")
                d.shoot(path)
                # sips, not PIL: a build Mac has only what macOS and Xcode bring.
                w, h = size(path)
                if c.get("turn") and h > w:
                    subprocess.run(["sips", "-r", str(-c["turn"]), path], check=True, capture_output=True)
                if "window" in c:  # `-simulateDuo`: that window, at the bottom left corner
                    s = dev["size"][0] / 1032
                    cw, ch = (round(v * s) for v in c["window"])
                    # An offset of 0 would mean "centered" to sips.
                    subprocess.run(["sips", "-c", str(ch), str(cw), "--cropOffset", str(h - ch), "1", path],
                                   check=True, capture_output=True)
                print(c["id"] + ": %dx%d" % size(path), flush=True)
        finally:
            d.delete()


if __name__ == "__main__":
    main()
