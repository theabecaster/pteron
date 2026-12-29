#!/usr/bin/env python3
"""Writes licences.txt: the notices of everything that is linked into the root program.

    licences.py            write the file, which the program carries and prints (--licences)
    licences.py --check    fail if the file isn't what this would write

The crates and the list of licences that are allowed come from Relay/third-party-licenses.py. A
crate that offers MIT among others is taken under MIT. The standard library's notices come with
the Rust that is installed, so the check runs where the program is built, in root.yml. The musl
that is linked is the one inside Rust, 1.2.5, but Rust doesn't carry its notice: that is
musl-licence.txt, the file COPYRIGHT of that version.
"""

import html
import importlib.util
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
FILE = os.path.join(HERE, "licences.txt")


def said(*words):
    return subprocess.run(words, check=True, capture_output=True, text=True, cwd=HERE).stdout


def relay():
    spec = importlib.util.spec_from_file_location("relay", os.path.join(HERE, "../Relay/third-party-licenses.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.HERE = HERE
    module.TARGETS = ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"]
    return module


def chosen(files):
    """The MIT file if there is one, or else all."""
    mit = {name: text for name, text in files.items() if re.search(r"\bMIT\b", name, re.I)}
    return mit or files


def crates():
    module = relay()
    meta = module.metadata()
    if not module.check(meta):
        sys.exit(1)
    ids = module.linked()
    for p in sorted((p for p in module.third_party(meta) if p["id"] in ids), key=lambda p: (p["name"], p["version"])):
        top = os.path.dirname(p["manifest_path"])
        files = {}
        for folder, _, names in os.walk(top):
            # Parts that a crate took from others have their own file further down.
            for name in filter(module.NOTICE_FILES.match, names):
                path = os.path.join(folder, name)
                with open(path, encoding="utf-8", errors="replace") as f:
                    files[os.path.relpath(path, top)] = f.read()
        if not files:
            sys.exit("%s has no licence file" % p["name"])
        if "AND" not in p["license"]:
            files = chosen(files)
        yield "%s %s" % (p["name"], p["version"]), p["license"], files


def standard_library():
    path = os.path.join(said("rustc", "--print", "sysroot").strip(), "share/doc/rust/COPYRIGHT-library.html")
    with open(path, encoding="utf-8") as f:
        page = f.read()
    version = said("rustc", "--version").split()[1]
    own, others = page.split('<h2 id="out-of-tree-dependencies">')
    text = re.sub(r"\n\s*\n+", "\n", html.unescape(re.sub(r"<[^>]*>", "", own.split('<h2 id="in-tree-files">')[1].split("</h2>", 1)[1])))
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    yield "Rust's standard library %s" % version, "Apache-2.0 OR MIT", {"COPYRIGHT": "\n".join(lines)}
    for part in others.split("<h3>")[1:]:
        name = re.sub(r"[^\w.+-]", "", html.unescape(part.split("</h3>")[0]))
        files = re.findall(r"<summary><code>(.*?)</code></summary>\s*<pre>(.*?)</pre>", part, re.S)
        files = chosen({file: html.unescape(text) for file, text in files})
        if files:
            yield "%s, in Rust's standard library" % name, "see below", files


def musl():
    with open(os.path.join(HERE, "musl-licence.txt"), encoding="utf-8") as f:
        yield "musl", "MIT", {"COPYRIGHT": f.read()}


def text():
    out = [
        "Pteron's root program is licensed under the GNU Affero General Public License, version 3 only.",
        "Its source and that licence: https://github.com/theabecaster/pteron",
        "It is built with what follows. Each part keeps its own licence.",
    ]
    seen = {}
    for part in (crates, standard_library, musl):
        for name, licence, files in part():
            out += ["", "=" * 78, name, "Licence: " + licence, "=" * 78]
            for file, words in sorted(files.items()):
                words = "\n".join(line.rstrip() for line in words.strip().splitlines())
                if words in seen:
                    out += ["", "%s: the same as %s" % (file, seen[words])]
                else:
                    seen[words] = "%s of %s" % (file, name)
                    out += ["", "--- %s ---" % file, "", words]
    return "\n".join(out) + "\n"


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--check"]):
        sys.exit(__doc__)
    new = text()
    if sys.argv[1:]:
        with open(FILE, encoding="utf-8") as f:
            if f.read() != new:
                sys.exit("licences.txt is out of date: run licences.py and commit it")
    else:
        with open(FILE, "w", encoding="utf-8") as f:
            f.write(new)
        print("%s: %d bytes" % (FILE, len(new.encode())))
