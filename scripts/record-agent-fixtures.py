#!/usr/bin/env python3
"""Records predicted-echo fixtures from Claude Code's and Codex's message field.

The agents run in a throwaway container (docs/development.md, Test) that holds nothing of the person's
and has no network: a stand-in model server there answers them. This script plays the phone, the
link and the Rex server as record-echo-fixtures.py does, and answers the terminal's questions with
the app's own libghostty-vt, because an agent draws in another way for a terminal that is silent.

    record-agent-fixtures.py prepare          installs both programs in a new container
    record-agent-fixtures.py [name...]        records all, or the named ones, to $REC_OUT
    record-agent-fixtures.py remove           removes the container and its image
"""
import ctypes, importlib.util, json, os, pty, select, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("echo", os.path.join(HERE, "record-echo-fixtures.py"))
echo = importlib.util.module_from_spec(spec)
spec.loader.exec_module(echo)

BOX, IMAGE = "zz-agent-echo", "node:22-bookworm-slim"
CLAUDE, CODEX = "2.1.358", "0.180.0"
WORK = "/home/sam/demo"
KEY = "sk-ant-api03-invented-key-for-recordings-only-000000000000"

# What a Rex pane gives a program.
TERM = {"TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "rex", "TERM_PROGRAM_VERSION": "1.0.1", "LANG": "C.UTF-8"}

def docker(*args, **more):
    return subprocess.run(["docker", *args], check=True, **more)

def prepare():
    docker("run", "-d", "--name", BOX, "--hostname", "box", "--cpus", "2", "--memory", "3g", "--init", IMAGE, "sleep", "infinity")
    docker("exec", BOX, "sh", "-c", "apt-get update -qq && apt-get install -y -qq --no-install-recommends git procps ca-certificates")
    docker("exec", BOX, "npm", "install", "-g", "--no-fund", "--no-audit", f"@anthropic-ai/claude-code@{CLAUDE}", f"@openai/codex@{CODEX}")
    docker("exec", BOX, "useradd", "-m", "sam")
    docker("cp", os.path.join(HERE, "agent-fixtures", "model.mjs"), f"{BOX}:/srv/model.mjs")
    docker("network", "disconnect", "bridge", BOX)
    docker("exec", "-d", BOX, "node", "/srv/model.mjs")

def remove():
    docker("rm", "-f", BOX)
    docker("rmi", IMAGE)

def fresh_home():
    """An empty home with only what keeps the first-run questions away."""
    claude = {"hasCompletedOnboarding": True, "theme": "dark", "customApiKeyResponses": {"approved": [KEY[-20:]], "rejected": []},
              "projects": {WORK: {"hasTrustDialogAccepted": True}}}
    codex = "\n".join(['model = "gpt-6-sol"', 'model_provider = "box"', 'approval_policy = "on-request"', 'sandbox_mode = "workspace-write"',
                       'check_for_update_on_startup = false',
                       '[model_providers.box]', 'name = "Box"', 'base_url = "http://127.0.0.1:8099/v1"', 'wire_api = "responses"', 'env_key = "BOX_KEY"',
                       '[features]', 'default_mode_request_user_input = true', f'[projects."{WORK}"]', 'trust_level = "trusted"', ""])
    script = f"""pkill -u sam; find /home/sam -mindepth 1 -delete; mkdir -p {WORK}/src /home/sam/.codex
printf 'A made-up project.\\n' > {WORK}/notes.txt; printf 'one\\n' > {WORK}/src/kite.txt
cat > /home/sam/.claude.json <<'END'
{json.dumps(claude)}
END
cat > /home/sam/.codex/config.toml <<'END'
{codex}
END
chown -R sam /home/sam"""
    docker("exec", BOX, "sh", "-c", script)

class Pane:
    """The server's side of a pane: the pty and the terminal that answers the program."""
    library = None

    def __init__(self, command, env, cols, rows):
        if Pane.library is None: Pane.library = self.build()
        self.cols, self.rows = cols, rows
        self.terminal = Pane.library.pane_new(cols, rows)
        self.answers = ctypes.create_string_buffer(65536)
        self.focus = False
        args = ["docker", "exec", "-it", "--detach-keys", "ctrl-^,ctrl-^", "-u", "sam", "-w", WORK]
        for name, value in {**TERM, **env}.items(): args += ["-e", f"{name}={value}"]
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            echo.winsize(0, cols, rows)
            os.execvpe("docker", args + [BOX] + command, {**os.environ, "DOCKER_CLI_HINTS": "false"})
        echo.winsize(self.fd, cols, rows)

    @staticmethod
    def build():
        kit = os.path.join(HERE, "..", "Vendor", "GhosttyVt.xcframework", "macos-arm64_x86_64")
        with tempfile.TemporaryDirectory() as made:
            out = os.path.join(made, "term.dylib")
            subprocess.run(["clang", "-O1", "-Wall", "-dynamiclib", f"-I{kit}/Headers", os.path.join(HERE, "agent-fixtures", "term.c"),
                            f"{kit}/libghostty-vt.a", "-lc++", "-o", out], check=True)
            lib = ctypes.CDLL(out)
        lib.pane_new.restype = ctypes.c_void_p
        lib.pane_new.argtypes = [ctypes.c_uint16, ctypes.c_uint16]
        lib.pane_free.argtypes = [ctypes.c_void_p]
        lib.pane_feed.restype = ctypes.c_size_t
        lib.pane_feed.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t]
        lib.pane_state.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)]
        lib.pane_row.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint16)]
        return lib

    def saw(self, data):
        n = Pane.library.pane_feed(self.terminal, data, len(data), self.answers, len(self.answers))
        if n: os.write(self.fd, self.answers.raw[:n])
        # The app says once that its pane has the focus, when a program asks to be told.
        asked = bool(self.state()[10])
        if asked and not self.focus: os.write(self.fd, b"\x1b[I")
        self.focus = asked

    def state(self):
        out = (ctypes.c_int * 11)()
        Pane.library.pane_state(self.terminal, out)
        return list(out)

    def screen(self):
        rows, scalars, flags = [], (ctypes.c_uint32 * self.cols)(), (ctypes.c_uint16 * self.cols)()
        for y in range(self.rows):
            Pane.library.pane_row(self.terminal, y, scalars, flags)
            rows.append("".join(chr(c) if c else " " for c in scalars).rstrip())
        return rows

    def until(self, there, limit=40, quiet=1.2):
        """Reads until `there(rows)` holds and nothing came for `quiet` seconds."""
        out, end, last = b"", time.monotonic() + limit, time.monotonic()
        while time.monotonic() < end:
            if select.select([self.fd], [], [], 0.05)[0]:
                data = os.read(self.fd, 65536)
                out, last = out + data, time.monotonic()
                self.saw(data)
            elif time.monotonic() - last > quiet and there(self.screen()): return out
        raise SystemExit("not reached; the screen is:\n" + "\n".join(self.screen()))

    def close(self):
        subprocess.run(["docker", "exec", BOX, "pkill", "-u", "sam"])
        os.close(self.fd)
        os.waitpid(self.pid, 0)
        Pane.library.pane_free(self.terminal)

def record(name, agent, script, cols, rows, rtt):
    fresh_home()
    mark, command, env = AGENTS[agent]
    pane = Pane(command, env, cols, rows)
    field = lambda rows: any(row.startswith(mark) for row in rows)
    opening = pane.until(field, quiet=3)
    # One finished turn, so that the pane looks as in use.
    os.write(pane.fd, b"hello")
    opening += pane.until(field, quiet=2)
    os.write(pane.fd, b"\r")
    opening += pane.until(lambda rows: field(rows) and any("Ready." in row for row in rows), quiet=2.5)
    if os.environ.get("REC_SHOW"): print("\n".join(pane.screen()), pane.state(), sep="\n")
    steps, actions, end = echo.timeline(script, rtt=rtt)
    steps.append({"t": 0.0, "out": opening.hex()})
    echo.play(pane.fd, steps, actions, end, lambda: (False, False, agent.split("-")[0]), rtt=rtt, saw=pane.saw)
    if os.environ.get("REC_SHOW"): print("\n".join(pane.screen()), pane.state(), sep="\n")
    pane.close()
    version = CODEX if agent == "codex" else CLAUDE
    source = f"recorded: {agent} {version} in a Linux container with a stand-in model, answered by libghostty-vt, {round(rtt * 1000)} ms simulated round trip"
    echo.save(name, source, cols, rows, rtt, 0.0, steps)

LOCAL = {"ANTHROPIC_BASE_URL": "http://127.0.0.1:8099", "ANTHROPIC_API_KEY": KEY, "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}
AGENTS = {
    "claude": ("❯", ["claude", "--permission-mode", "manual"], {**LOCAL, "CLAUDE_CODE_NO_FLICKER": "0"}),
    "claude-full": ("❯", ["claude", "--permission-mode", "manual"], {**LOCAL, "CLAUDE_CODE_NO_FLICKER": "1"}),
    "codex": ("›", ["codex"], {"BOX_KEY": "invented"}),
}

# As people type on a phone: about 7 keys a second.
K = 0.14
def typed(text): return [("type", text[0], K), ("pause", 1.3), ("type", text[1:], K)]
NEW_LINE = ("send", "\x1b[13;2u")   # Shift-Return under the Kitty protocol, which both ask for
SCRIPTS = {
    # A message that wraps, at both widths.
    "message": [("pause", .4)] + typed("please look at the notes and tell me which of the three plans is the shortest one to build before the end of the week") + [("pause", 1.5)],
    # Typos, then the lines that open menus, then a message of two lines.
    "edits": [("pause", .4)] + typed("read teh\x7f\x7fhe notse\x7f\x7fes") + [("pause", 1.5), ("type", "\x7f\x7f\x7f", .3), ("pause", 1.5), ("type", "\x15", K), ("pause", 1.5)]
             + typed("/mod") + [("pause", 1.5), ("type", "\x7f" * 4, K), ("pause", 1.5)]
             + typed("see @not") + [("pause", 1.5), ("type", "\x7f" * 8, K), ("pause", 1.5)]
             + typed("!ls") + [("pause", 1.5), ("type", "\x7f" * 4, .3), ("pause", 1.5)]
             + typed("first line") + [("pause", 1.5), NEW_LINE, ("pause", 1.5)] + typed("second line") + [("pause", 1.5)],
    # Swiped words, words the keyboard corrects, a double space made a period: each one write.
    "words": [("pause", .4), ("edit", "please", .9), ("edit", " read", .5), ("type", " teh", K), ("edit", "\x7f\x7fhe", .03), ("type", " ", K), ("edit", "notes", .5),
              ("type", " ", .2), ("edit", "\x7f. ", .4), ("pause", 1.5)]
             + typed("then tell me waht") + [("edit", "\x7f\x7f\x7fhat", .03), ("type", " ", K), ("edit", "you", .4), ("edit", " think", .4), ("edit", " of", .4),
              ("edit", " the", .4), ("edit", " plan", .4), ("pause", 1.5)],
    # Typing while the agent works and its text pushes the field about.
    "busy": [("pause", .4), ("type", "write the report", .03), ("pause", 1.5), ("type", "\r", K), ("mark", "busy"), ("pause", 2.5)]
            + typed("and then compare it with the old one and list what is new") + [("pause", 1.0)],
    # A permission question opens while the next message is typed.
    "question": [("pause", .4), ("type", "run the check", .03), ("pause", 1.5), ("type", "\r", K), ("mark", "asked"), ("pause", 1.5)]
                + typed("also look at the lake and the hill") + [("pause", 1.0)],
    # A question whose answer the program hides.
    "secret": [("pause", .4), ("type", "ask me", .03), ("pause", 1.5), ("type", "\r", K), ("pause", 3.5), ("type", "\t", K), ("mark", "secret"), ("pause", 1.5)]
              + typed("bluebird") + [("pause", 1.5)],
}
SMALL, WIDE, NEAR, FAR = (48, 36), (100, 40), 0.150, 1.0
ALL = {}
for agent in AGENTS:
    for title, places in {"message": [(SMALL, NEAR), (SMALL, FAR), (WIDE, FAR)], "edits": [(SMALL, NEAR), (WIDE, FAR)],
                          "words": [(WIDE, FAR)], "busy": [(WIDE, FAR)], "question": [(WIDE, FAR)]}.items():
        for (cols, rows), rtt in places:
            ALL[f"{agent}-{title}-{cols}-{round(rtt * 1000)}"] = (agent, SCRIPTS[title], cols, rows, rtt)
ALL["codex-secret-48-150"] = ("codex", SCRIPTS["secret"], *SMALL, NEAR)

if __name__ == "__main__":
    if sys.argv[1:] == ["prepare"]: prepare()
    elif sys.argv[1:] == ["remove"]: remove()
    else:
        for n in (sys.argv[1:] or list(ALL)): record(n, *ALL[n])
