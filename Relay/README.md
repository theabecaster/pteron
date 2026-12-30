# Pteron Beacon

Sends Pteron push notifications for the Rex server on the same machine. Rex has no push
support of its own, so Beacon connects to Rex as an ordinary client (named `rex-push-relay`,
which is what the iOS app looks for), watches every session, and sends a push when:

| Event | Category | Interruption level |
| --- | --- | --- |
| An agent becomes `blocked` (OSC 7501: question, permission, sign-in) | `AGENT_BLOCKED_ACT`, or `AGENT_BLOCKED` when the push can't name the wait (step 7) or shows less than Enter would allow (step 13, Hooks) | `time-sensitive`, sound |
| An agent reports `done` or `error` | `AGENT_DONE`, or `AGENT_DONE_ACT` when the push names the report for an app that can answer it (step 7) | `passive`, no sound |
| A terminal raises a desktop notification (OSC 9 / OSC 777) | `NOTICE` | `active`, sound |

It skips a phone while Pteron is open on it, since the app shows its own toasts then.
Phones register through Rex itself (client actions), so Beacon listens on nothing for that. Every
machine that runs a Rex server needs its own helper.

Since 0.7.0 Beacon also does two things for the app's Ports list, both only when a registered
phone asks: it lets that phone's browsers open a dev server of this computer over Tailscale
(`port_share`, the one case in which it listens on a port, step 8), and it says which processes
are behind a listening port (`port_owner`, step 9).

It also reads the git changes of a pane's folder for a registered phone (`git_changes`,
`git_diff`, step 10). That runs git, and nothing the repository names.

And it reads the last answer of a finished agent out of the agent's own session file, for a
phone that someone at the computer allowed to ask (`last_answer`, step 12). The answer goes into
the reply and nowhere else.

For a phone that was allowed that too, it passes on what an agent asks and the answer the phone gives
(`choices`, `choice_answer`, step 13).

On Linux it carries what the root program (`Root/`) and the phone paired with it say to each other when a
command waits for approval to run as root (step 14). It can't read, change or approve any of it.

Beacon holds no Apple key and never sees a phone's APNs token. Each phone registers with
the push gateway (`Gateway/`), mints one secret per Beacon there, and hands that secret to the
helper. For every event Beacon sends one `POST <gateway>/v1/push` with that phone's secret;
the gateway, which holds the APNs key and the token, passes the payload to Apple. A Beacon can
push only to the phones that gave it a secret.

Any client of the Rex server can call Beacon's actions, so two things guard them:

- **Identity.** On first run Beacon makes an ed25519 key (`identity.key` in the state
  folder, PKCS#8, mode 0600) that never leaves the computer. A phone asks `helper_identity`
  before it hands over anything, pins the public key the first time, and refuses a Beacon whose
  key changed until its user says to trust it. Another client that calls itself
  `rex-push-relay` can't answer for the helper.
- **Authorization.** Every action reads who the Rex server says the caller is (the `principal`
  of the server-filled `requester`: kind plus `uid`, `sid` or Tailscale `user_id`). A caller the
  server did not identify (`anonymous`) is refused everything. A registration belongs to the
  identity that made it; "What the app must do" lists what each action allows.

One Rust program, `rex-duo-helper`, runs on macOS, Linux and Windows (from 0.8.0). On a Mac it
ships inside **Pteron Beacon.app**, whose only executable is that same binary. On Windows it is
two programs from the one crate, `rex-duo-helper.exe` and `rex-duo-helperw.exe` (Running in the
background).

## Install

**From Pteron.** After a computer is added, the app offers to install Beacon on it. The app
checks the signed release list on the phone, then runs `Relay/setup.sh`, which it carries, in a
tab on the computer, with 12 arguments: `2`, the version, the oldest version it accepts, the
SHA-256 and size of the Mac file and of each of the two Linux files, the keys it trusts (1 to 6,
with commas between them), `ask` or `skip` for lingering, and `-`. Its one-time setup code is
not an argument. The script turns the terminal's echo off, reports a record with the title
`code`, and reads one line from the terminal for up to 60 s: the app types the code (64 hex
digits and Return) when it sees that record. The script never prints the code. It writes it to
a file of mode 0600 in its own staging folder (mode 0700) and passes Beacon that file's
path (step 4).

**With one command**, on a Mac or on Linux. This is the same `setup.sh`, published as
`install.sh`; run without arguments, it reads the release list itself:

```sh
curl -fsSL https://github.com/theabecaster/pteron/releases/download/helper-latest/install.sh | sh
```

On Linux it checks the release list's signature with openssl 3. macOS's own `openssl` does not
check such a signature, so on a Mac Apple's checks of the app decide (code signature, team and
bundle id, notarization), and the script says so. It goes by two values that `release.sh`
writes into the published copy: it installs no version older than the release it was published
with, and nothing after the release list's expiry date. `Relay/setup.sh` as committed has both
values empty and, run by hand on a Mac, installs nothing and names the Releases page.

Either way `setup.sh` does the same steps, and nothing runs as an administrator:

1. It takes its tools (`curl` or `wget`, `openssl` or `sha256sum`, `codesign`, `spctl`, …) only
   from the system's folders, and only when they belong to root.
2. It downloads the one file for this computer and checks its size and SHA-256. On Linux it
   also checks the file's signature when openssl 3 is there; run by hand it needs openssl 3 for
   the release list's signature. On a Mac it checks the app's code signature (bundle id, team,
   Developer ID), its notarization and its version, with the same arguments as the updater.
3. It copies the file beside its place (`~/.local/bin/rex-duo-helper`; `/Applications`, or
   `~/Applications` when that can't be written), checks the copy again and renames it. The same
   version already there is not downloaded again, and a newer one stays. An older Mac app is
   asked to update itself. One that can't is renamed to `Pteron Beacon.previous.app` beside
   the new one, and removed once the new Beacon runs (step 4). If anything after that rename
   fails, or the terminal closes, the new app is removed, the previous one gets its name back
   and is started again, and the exit code is the failure's.
   **The Mac app's folder names.** The app is `Pteron Beacon.app`. It was
   `Rex DUO Beacon.app` in version 0.3.1 and `Rex DUO Helper.app` in version 0.3.0, and those
   three are the one list of folder names the script accepts, in a download and where the app
   is installed (`APP_NAMES` in `setup.sh`; the updater has the same list). A release has the
   Mac app in three zips, one for each name ([Releases](#releases)). The script asks for them
   newest first (`Beacon-macOS.zip`, `Rex-DUO-Beacon.zip`, `Rex-DUO-Helper.zip`) until one has
   the size and SHA-256 it was given. The unzipped download must hold one entry and no more,
   a real folder (not a link) whose name is on the list; then come the checks of step 2. The
   app is placed under the folder name it came in: a version from before a name looks for
   itself under the name it knows, and a version that knows a newer name renames its own
   folder when it is started (`src/rename.rs`), after which the script finds the app again
   under the allowed names. An app under any of the names is the installed app in all of
   this: it is the one asked to update itself, set aside and put back (under the name it
   had), and with several names there the newest is the installed one. Once Beacon runs from
   `Pteron Beacon.app`, what the earlier names left in the two Applications folders is
   deleted: the app, its `….previous.app` and `.….app.new-*`.
4. It runs `rex-duo-helper install --server <the tab's Rex server>`, from the app with
   `--setup-nonce-file <path>` too, and waits up to 20 s for `status.json` to name a running
   Beacon of that version or newer.
5. On a Mac it opens the app with `phone-setup`, which asks for the notification permission. On
   Linux, when lingering is off, it runs `loginctl enable-linger`, which may ask for the
   account's password in the terminal.

It prints plain sentences and an OSC 7501 record (`id` and `app` `rexduo-setup`; `title` is
`code`, `download`, `verify`, `install`, `start`, `notify`, `linger`, `done` or
`fail:E_<CODE>`). Exit codes: 0 done, 10 `E_ARGS` (arguments, or no setup code), 11 `E_ARCH`, 12 `E_NO_DOWNLOADER`, 13 `E_NET`, 14 `E_VERIFY`,
15 `E_WRITE`, 16 `E_BUSY`, 17 `E_SERVICE`, 18 `E_NO_GUI`, 19 `E_NO_SYSTEMD`, 20 `E_APP_MGMT`,
21 `E_OLD_MACOS`. One install runs at a time per account (`setup.lock` in the state folder).

**Removing it.** The same script with exactly the two arguments `3` and `-` removes the helper.
Pteron runs it so in a tab for "Remove Helper"; by hand it is
`curl -fsSL …/helper-latest/install.sh | sh -s -- 3 -`. It reads no setup code and downloads
nothing. Any other arguments after `3` end with 10. The steps:

1. It takes the lock an install takes (16 when another run holds it). While Beacon updates
   itself (`update.lock` in the state folder names a live process) it waits up to 30 s, then
   ends with 16.
2. On a Mac it looks for the app only where an install puts it: `Pteron Beacon.app`, then
   its earlier names (`Rex DUO Beacon.app`, `Rex DUO Helper.app`), in `/Applications`, then
   `~/Applications`: a real folder that passes the code signature check an install makes of
   an app that is already there (bundle id and team). On Linux nothing that is installed is run.
3. `stop`: on a Mac it runs that app's `uninstall`, with no other argument, which stops the
   service and removes its launchd entry, under the label `dev.abrahamgonzalez.rexduo.agent`
   and the earlier ones, `….rexduo.beacon` and `….rexduo.helper`. With no app that passes
   step 2, when `uninstall` fails, or when a LaunchAgent file of any of the labels is left
   afterwards (an app from before a label knows the earlier ones alone), the script does it
   with `launchctl bootout gui/<uid>/<label>` for all three labels and deletes the plists. On Linux it runs
   `systemctl --user disable --now rex-duo-helper`, deletes
   `~/.config/systemd/user/rex-duo-helper.service` and runs `systemctl --user daemon-reload`.
   It then waits up to 20 s for launchd or
   systemd to have no such service; one that still runs ends with 15 and no file is deleted.
4. `remove`: it deletes, each by its full name and one at a time: on a Mac the app,
   `Pteron Beacon.previous.app`, `.Pteron Beacon.app.new-*` and `.beacon-failed-*` (a version
   an update could not start) in both Applications folders, the same under the two earlier
   names, `~/Library/Logs/Rex DUO Helper.log` and `Rex DUO Helper.old.log` (the log and the
   state folder keep the name the program first had); on Linux the binary,
   `rex-duo-helper.previous` and `.rex-duo-helper.new*` in `~/.local/bin`; then the state folder
   (registered phones, the identity key, the lock and status files). A link is deleted as a
   link and what it points to stays. A state folder that is itself a link is left: the script
   ends with 15 before it stops anything.
5. `done`, exit 0, also when no Beacon was there. When something could not be deleted the exit
   code is 15 and the sentence names what stayed. Lingering on Linux is not changed.

**By hand, Mac**

1. Unzip `Beacon-macOS.zip` (`Rex-DUO-Beacon.zip` in a release before 0.4.0) and drag **Pteron Beacon** to Applications.
2. Open it once. A small dialog says it's on. It keeps running and starts at every login.
3. Open Pteron on the iPhone and turn on notifications.

Open the app again to see whether it's connected, or click **Turn Off** to stop it. Then drag the
app to the Trash to remove it. macOS lists it under System Settings > General > Login Items.

**By hand, Linux**

```sh
chmod +x rex-duo-helper-linux-x86_64     # or -aarch64
./rex-duo-helper-linux-x86_64 install
```

`install` copies itself to `~/.local/bin/rex-duo-helper`, adds a systemd user service, starts
it, turns on lingering so it survives logout (or says how, if it can't), and prints one line such
as `Pteron Beacon 0.3.0 is running and connected to Rex at https://….` Without systemd it
says how to start it by hand. Then `rex-duo-helper status` and `rex-duo-helper uninstall`.
Logs: `journalctl --user -u rex-duo-helper`.

The same three commands work on a Mac (from
`/Applications/Pteron Beacon.app/Contents/MacOS/rex-duo-helper`).

**By hand, Windows**

In PowerShell or a Rex tab, `install.ps1` (this folder; published beside each release and on
`helper-latest`) does what `install.sh` does on Linux:

```powershell
irm https://github.com/theabecaster/pteron/releases/download/helper-latest/install.ps1 | iex
```

It checks the release list's Ed25519 signature against the keys of `update-key.pub` in
PowerShell alone (Windows PowerShell 5.1 has no Ed25519: the script carries RFC 8032's check on
`BigInteger`, with SHA-512 and SHA-256 from Windows's FIPS-validated providers), refuses an
expired list (and suggests checking the clock), downloads `windows-x86_64` and
`windows-x86_64-run`, checks each one's size, SHA-256 and `.sig`, copies them to
`%LOCALAPPDATA%\Programs\Pteron Beacon` as `rex-duo-helper.exe` and `rex-duo-helperw.exe`, and
runs `rex-duo-helper.exe install` there (stopping an installed Beacon first with its own
`uninstall`). Both copies are made and checked in that folder under names of their own while
an installed Beacon still runs; only then is it stopped, its programs moved aside
(`.<name>.kept-<pid>`) and the copies given their names. When a step after that fails (a move,
a virus scanner taking a file, the new Beacon not starting), the programs moved aside go back
and the old Beacon's own `install` sets it up to start as it did (with its `--dry-run` and
`--session`s, read from its task or Run value), which starts it again. It never puts in a
version older than the installed one (`rex-duo-helper.exe version --json`) or than the newest
release list Beacon has taken (`update_high_water.json`, which Beacon's updater keeps against a
replayed list), by hand or from the app; the same version again is fine. To go back to an older
version, `-Uninstall` first. Before it stops Beacon it takes Beacon's own update lock (`update.lock` in the
state folder, by Beacon's rules: a lock whose process is gone or that is older than 30 minutes
is taken over), waiting up to 3 minutes while an update runs or its finisher has yet to take
the lock over, and it holds the lock until the new Beacon runs, so no update and no recovery of
one acts on the programs meanwhile. `-Uninstall` removes everything again; `-DryRun [-Session ID]` installs a
Beacon that sends nothing, for trying it. From the phone the app runs the same script through
`install-bootstrap.ps1`, with what it verified (docs/helper.md, Windows). Without the script,
keep the two programs, `rex-duo-helper.exe` and `rex-duo-helperw.exe`, in one folder of your
own, then:

```powershell
.\rex-duo-helper.exe install
```

`install` registers a scheduled task for this user and starts Beacon now (Running in the
background); nothing runs as an administrator, and the programs stay where they are.
`rex-duo-helper.exe status` says whether it runs and how it starts at logon,
`rex-duo-helper.exe doctor` checks what it needs on this PC, and `rex-duo-helper.exe uninstall`
removes the task and stops Beacon. Log: `%LOCALAPPDATA%\Pteron Beacon\helper.log`.

## How it finds Rex

Before each connection attempt, in order:

1. `REX_SERVER`, which Rex sets in its terminals (when run from a Rex shell).
2. The default socket: macOS `~/Library/Application Support/rex/server.sock`, Linux
   `$XDG_RUNTIME_DIR/rex/server.sock` (`/run/user/<uid>/rex/server.sock`). The control WebSocket
   (`rex.control.v1`) runs over it.
3. `rex --autostart=false server status --json` (never starts a server): its `endpoint`, else
   its Tailscale HTTPS URL (over TLS).

Windows has no socket file to look for. After
`REX_SERVER` it asks `rex.com --autostart=false --timeout 3s server status --json` (`rex.com`
is the console CLI, `rex.exe` the app; looked for on `PATH`, in
`%LOCALAPPDATA%\Superlogical\Rex`, in WinGet's Links and in `%ProgramFiles%\Rex Server`), then
falls back to the default pipe `\\.\pipe\rex-<SID>` of this user's SID. Rex writes the pipe as
`npipe:////./pipe/rex-<SID>`; Beacon reads that and the bare `\\.\pipe\…` form. It opens the
pipe for overlapped I/O at the identification level only, and connects only when the server's
process runs as this user's SID (in the user's session, or in session 0 as the per-user service
`RexServer-<SID>`); anything else is refused with an error that says so. The state folder is
`%LOCALAPPDATA%\Pteron Beacon`, made for this user alone.

Pushes name the server by its Tailscale HTTPS URL, read from `session.bootstrap`, because that's
how Pteron knows it. When it changes, or Tailscale comes up after Beacon connected
(`tailscale_status_changed`), Beacon reads it again from `server.status`, and what it holds takes
the new name. Without one the server keeps the last name it had (`questions.json`).

## Running in the background

- **Mac:** opening the app writes `~/Library/LaunchAgents/dev.abrahamgonzalez.rexduo.agent.plist`
  (runs the binary in the app with `run --log-file`, `KeepAlive` on crash, tied to the app in
  Login Items) and loads it with `launchctl`. If the app was updated, opening it restarts the
  helper. A LaunchAgent under an earlier label, `….rexduo.beacon` or `….rexduo.helper`, is moved
  to this one (`src/label.rs`; docs/helper.md, Mac). Log: `~/Library/Logs/Rex DUO Helper.log` (rotated at 1 MB).
- **Linux:** `~/.config/systemd/user/rex-duo-helper.service`, `Restart=on-failure`, `Nice=5`.
- **Windows:** two programs from one crate. `rex-duo-helper.exe` is the console
  program: the commands, `install`, `status`, `uninstall`, `doctor`. `rex-duo-helperw.exe`
  (`src/bin/rex-duo-helperw.rs`) is the same `run` built as a windows-subsystem program, so
  Windows never gives it a console window; it always logs to
  `%LOCALAPPDATA%\Pteron Beacon\helper.log` (rotated at 1 MB), and starts the console tools it
  runs (`rex.com`) with no window either. On macOS and Linux it is a stub that says what it is
  for; no script packages it.
  - `install` registers, with `schtasks /create /xml`, the task `Pteron Beacon-<SID>` in Task
    Scheduler's root folder (a task's name is the computer's, so it carries the user's SID). It
    runs `rex-duo-helperw.exe run --log-file` from the folder `install` ran from, with the
    program and its arguments in separate elements, so a path with spaces or other letters
    needs no quoting. It starts at this user's logon and every five minutes (the repetition is
    what brings Beacon back after it ended), only while the user is logged on, with the
    user's own rights (least privilege), on battery too, with no time limit, one run at a time
    (`IgnoreNew`) and a new start a minute after a failed one. Registering needs no
    administrator. Then `schtasks /run` starts it now.
  - If Task Scheduler refuses the task, `install` writes the value `Pteron Beacon` under
    `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` instead (the program in quotes,
    then its arguments), as Rex's own `install --user` does, and starts the program itself,
    out of the terminal's job, so closing the tab leaves it running. Rex's job lets a child
    break away; a job that does not is left through WMI (`Win32_Process.Create`, which any
    user may call), and if that fails too `install` says Beacon stops when the window closes.
    Nothing brings it back if it ends before the next logon. Only one of the two is set up:
    a task that is there and can't be removed stops `install` before it changes anything,
    and a Run value that can't be removed beside a new task is said. `status` and `doctor`
    say which is in use.
  - `install` removes the earlier task and Run value before it stops the running Beacon, so
    the earlier task can't start the earlier run, with its earlier arguments, between the stop
    and the new task (that copy would hold the lock, and the new one would not run). When it
    fails after that, it says that nothing starts Beacon now.
  - Either way Beacon runs while its user is logged on: after a restart, pushes start again
    once the user logs in, as with Rex's `install --user`.
  - **Stopping:** the running Beacon waits, on a thread that costs nothing until then, on the
    event `Local\PteronBeacon-<SID>-stop` (this user alone may open it). `install` and
    `uninstall` set it, which ends the run as Ctrl-C does, wait up to 10 s, then end what
    still runs. The event is in the logon session's namespace: from another session (an SSH
    login) Beacon is ended at once. Each process is checked (its program and its user) and
    then held by one handle until it is known to have ended, so the wait and the end reach
    that process even if its id is given to another. Besides every `rex-duo-helperw.exe`, the
    process `status.json` names counts (a console `run`) only when it was created when the
    file's `process_created` says (a FILETIME, written on Windows only): after a Beacon that
    ended without removing the file, its id may name another `rex-duo-helper.exe`. A process
    is held even when this terminal may not end it. One it can't look into at all (a Beacon
    run as administrator, stopped from a terminal that is not, or one in another session)
    still holds the lock in the state folder: while the lock is held, the event is set and
    the lock waited for, and if it stays held `install` and `uninstall` say so and exit 1,
    never that Beacon stopped. `uninstall` removes the task and the
    Run value first, so nothing starts Beacon again meanwhile; Task Scheduler's COM interface
    tells a task that is not there from one that could not be removed, and `uninstall` exits
    1, naming what is left, when either could not be. The programs and the state folder stay.
  - A start while Beacon runs ends at once and says nothing: Task Scheduler starts no second
    copy of its own run, and any other copy finds the lock in the state folder.
  - `doctor` prints one line each, `ok` or `problem`: Rex's pipe and that its server runs as
    this user, the task or the Run value, that the state folder is this user's alone (it only
    reads it), that `rex-duo-helperw.exe` is beside it, and whether Beacon runs. It exits 1
    when any is a problem.
  - The task, the Run value and the event are names installed computers keep: they don't
    change with the brand.
- **From Pteron's setup** the Mac app is opened with `open -g -a "Pteron Beacon" --args
  phone-setup`. That starts Beacon as above and asks for the notification permission, and
  shows no dialog of its own: the person is at their phone.
- Beacon starts every other program by its full path. System tools (`systemctl`,
  `loginctl`, `systemd-run`, `notify-send`, `id`) are looked up in `/usr/bin`, `/bin`,
  `/usr/sbin`, `/sbin` and `/run/current-system/sw/bin`, never on `PATH` (`src/tools.rs`;
  the folders are `TOOL_DIRS` in `src/platform/unix.rs`).
- Either way only one Beacon runs per user (a lock in the state folder), and it writes
  `status.json` there for `status` and the Mac dialog.
- **Upgrading from the old name** (`src/legacy.rs` lists it): on first run Beacon stops the
  old service, removes its LaunchAgent or unit and its `~/.local/bin` copy, and moves its state
  folder (the registered phones in `devices.json`) to the new one. Then drag the old app to the
  Trash.

## Proxies and certificates

Beacon asks the internet for two things: pushes and desk leases at the gateway, and the release
list and release files. Both work on a network that requires a proxy or that inspects TLS with its
own certificate authority. There is no setting for it (`src/outbound.rs`, `src/trust.rs`;
`src/proxy.rs` is the port share and has nothing to do with this).

**Which proxy.** The first of these that holds an `http://` proxy address:

1. `https_proxy` or `HTTPS_PROXY`, then `all_proxy` or `ALL_PROXY`, in Beacon's own environment
   (`http://user:password@host:port`; the scheme may be left out, the port is 80 without one, and
   `@`, `/`, `?`, `#` and `%` in a password are best written as `%40`, `%2F` and so on);
2. the system's setting: on a Mac the secure web proxy (HTTPS) of the network in use, on Windows
   the proxy of this user's internet settings. Linux has no one place for it.

A background service does not see a shell's variables. On Linux put them in
`~/.config/environment.d/proxy.conf` (`HTTPS_PROXY=http://…`), on Windows in the user's
environment variables, and log in again; on a Mac use the network settings. The settings are read
for every connection, so a change to the system's counts at once (one that takes over 1 s to read
counts for the next); variables are the ones Beacon started with.

Not supported: PAC scripts and automatic discovery, SOCKS proxies, a proxy that is itself spoken
to over TLS (`https://`), and any login but Basic from the address (no NTLM or Kerberos, and not
the login macOS keeps in the keychain). A setting with an address Beacon can't use is passed over,
with one line in the log.

**What never uses it.** This computer by its name `localhost` or a loopback address, names without
a dot, tailnet addresses, `*.ts.net`, any name that resolves to a loopback or tailnet address, and
every Rex server. The lookup is made only when a proxy is set and the host is someone's own
gateway, not this project's or GitHub's. A name nothing knows goes to the proxy; one that takes
over 1 s to look up is tried directly. `no_proxy`/`NO_PROXY` adds to that: entries separated by
commas or spaces, each `*`, a name (which stands for the names below it too, with or without `.`
or `*.` before it), an address, or a network such as `10.0.0.0/8` or `fd00::/8`; a name or an
address may have a `:port`. The system's own list of exceptions counts for the system's proxy; a
name there stands for itself alone, and `*` for anything.

**When the proxy doesn't work.** Beacons up to 0.9.0 ignored proxies, so a computer with a stale
setting got its pushes. It still does: when a connection through the proxy fails before the
request began (the proxy can't be reached, refuses, asks for another login, answers nonsense, or
nobody vouches for the server behind it), the same request tries once directly. After 5 s without
a finished TLS handshake, half of a push's 10 s, the direct way starts too, and the proxy goes on
beside it: the first connection made counts, so a proxy that is only slow is not cut off. A proxy
that lost to the direct way, or that a caller with less time gave up on after 2 s, is left alone
for the next 15 minutes: the direct way goes first then, and the proxy starts when that has
failed or taken 5 s. The proxy is back in front as soon as the direct way fails or takes that
long, when the setting changes, or when the time is up. So a request goes at most two ways, with
one connection more when the certificates are read (below), and what follows a failure (a held
question's wait, the update check's schedule) is what it always was. Going directly gives nothing
away that Beacon did not send that way before, and a network that forbids it refuses it. A proxy
that accepts the connection and then answers in the server's place, with a certificate this
computer trusts (a "blocked" page), is taken for the server: Beacon can't tell.

**Certificates.** Beacon believes the authorities built into it, and only those as long as they
do. When none of them vouches for a server, it reads this computer's own store and connects once
more with both: on a Mac the keychains' trusted roots, with what the user or an administrator (or
a management profile) decided (one trusted for something other than servers alone does not count);
on Linux the system's bundle; on Windows the user's Trusted Root store, which includes the
computer's and those set by policy. `SSL_CERT_FILE` and `SSL_CERT_DIR` name another source on a
Mac and on Linux. The store is read at most every 5 minutes, on a thread of its own, with 3 s to
answer, and used for an hour. One that is empty, damaged or slow leaves the built-in authorities.
This is no part of what makes an update safe: the release list's and the programs' signatures
(Updates) are checked the same whoever vouched for the connection.

The choice of `rustls-native-certs`: rustls's own advice is `rustls-platform-verifier`, which has
the system judge each certificate. That call may go to the network for revocation and, on Windows,
wait up to 10 s for it, inside the handshake and so on Beacon's only thread. A list that is read
beside it can't hold Beacon up, and can only add to the built-in authorities. The crate reads
Linux's bundle and the two variables. Not the Mac's keychains, where it takes a certificate
trusted for mail alone for one that vouches for servers (`platform/unix.rs` reads them), and not
Windows's store, where it ends the program (`unwrap`, and Beacon aborts on a panic) over a root
whose uses can't be read (`platform/windows.rs` skips such a root).

**In the log:** `connecting through the proxy from HTTPS_PROXY`, `the proxy from the system's
settings does not work (…): trying without it`, once per change. A proxy's address, name and login
are in no log line, error or state file.

## Performance

Event driven, on one thread (tokio's current-thread runtime). While connected, nothing runs until
Rex sends something: Rex pings every 120 s and Beacon answers; a local server that quits
closes the socket. The only timers are the reconnect backoff (1 s to 60 s, while Rex is down), the
30 s debounce for a block that flaps, per-request timeouts, and a 330 s silence check on remote
(HTTPS) servers, and the update check (once after start, then about every 12 hours, sooner
after a check that could not reach the release list). A push
opens one HTTPS connection to the gateway, sends one request and closes it (behind a proxy or on
an inspecting network it may take more than one connection, above); nothing is kept open in
between. Idle: about 3.5 MB of memory and no CPU.

Keeping the computer awake (step 11) has one timer a minute, and only while it is switched on and
an agent works or stopped less than 10 minutes ago. Each time it reads the power and renews the
hold. On Linux that starts the inhibitor programs anew. While it is off the agents' reports are
only noted in memory, and Rex is asked nothing for it; when it is switched on, the agents of every
session on this computer are read once. How busy the computer is (step 6) is read when a phone
asks. Windows may need one second reading 250 ms later, which waits on a timer. All these readings
are made away from the one thread.

A port share (step 8) adds one listener and at most one timer, set to the earlier of its two
ends (30 minutes after its last connection closed, 10 minutes after its port stopped
listening). While a connection is open and the port listens it has no timer at all, and
nothing about a share is polled: it learns that its port went from Rex's `ports_changed` and
`block_closed` events and from a connection that finds nothing there. Each connection holds
two buffers of at most 64 KB (one head of up to 32 KB plus one 16 KB read, per direction), and
all shares together have at most 64 connections, so they hold at most about 8 MB however much
passes through them, and at most 136 sockets (two per connection and eight listeners). At
start Beacon raises its limit of open files to 1024, or as near as the system allows; it
starts all the same when it can't. A connection has one timer of its own while it waits for
a request (30 s). A `port_share` that makes a new share runs `tailscale status`, `tailscale
whois` and `lsof` or `ss` once each; a `port_owner` that names no `pid` runs `lsof` or `ss`
once. Each has 5 s and a cap on what it may print (256 KB, 64 KB for `lsof` and `ss`); none
runs otherwise.

A `git_changes` or `git_diff` (step 10) runs about fifteen to thirty short git commands one after
another, on a thread of its own, 0.1 to 0.3 s in all for a repository of a thousand files on a
Mac. It has 6 s, then the git that runs is stopped. One request runs at a time: the next one is
`busy` until that thread has ended, and nothing is kept between two.

## Updates

Beacon updates itself from the releases of this repository
(`github.com/theabecaster/pteron`). It looks once between 0 and 10 minutes after it starts, then
about every 12 hours, and installs a newer version when it finds one. `"auto_update": false`
in `config.json` turns that timer off; `rex-duo-helper update` and the app's update button
still work.

A check that could not download the release list (no connection, a timeout, a 404, a 5xx) is
tried again after about 15 minutes, then 1 hour, then 3 hours, each plus a few minutes picked
at random; after that the 12-hour schedule carries on. A check that passes goes back to the
12-hour schedule and clears the error. A list that arrived and did not pass its checks
(signature, expiry, rollback) keeps the 12-hour schedule: only a newly published list changes
that. The wait counts from the last check, whoever ran it.

`rex-duo-helper update` and `update --check` run in a process of their own. When their check
has ended they write its result to `update_check.json` in the state folder (mode 0600, written
to a temporary file and renamed into place):

```json
{"checked_at": "2026-11-17T12:00:00Z", "latest_version": "0.3.1", "min_version": "0.3.0",
 "manifest_expires_at": "2027-05-16T12:00:00Z", "error": null}
```

`error` is null or the `last_error` sentence of a failed check; the versions and the expiry
are null when no list was accepted. The running service reads the file when it answers
`helper_status` and before each scheduled check, and takes the result when it is newer than
its own last check and not from the future, so the app shows what the command found without
a restart, and the next scheduled check is a normal wait after it. A file that is not a
regular file, is larger than 1024 bytes or has a field off is ignored. It holds nothing that
`helper_status` doesn't show.

```sh
rex-duo-helper update --check     # say whether a newer version exists
rex-duo-helper update             # download it, check it, install it, restart into it
```

What happens, in order. Any step that fails stops the update and leaves the installed Beacon
as it was:

1. Get `helper-latest/manifest.json` and `manifest.json.sig` over HTTPS. Only addresses under
   `https://github.com/theabecaster/rexduo/releases/download/` are asked for (the repository's
   earlier name, which GitHub redirects to `theabecaster/pteron`), and a redirect is
   followed only to `github.com`, `objects.githubusercontent.com` or
   `release-assets.githubusercontent.com`, over HTTPS.
2. Verify the manifest's signature. The signature file holds one or more base64 ed25519
   signatures, one per line; one that verifies under a trusted key is enough. Trusted are the
   two keys compiled in from `Relay/update-key.pub` (`primary`, which signs releases, and
   `recovery`, kept apart from it) and keys received by handover (below). Only then read it.
3. Refuse a manifest that has expired (`expires_at`; "the release list is out of date"), and
   one whose `version` is lower than the highest this Beacon has accepted before
   (`update_high_water.json` in the state folder): an old, validly signed list played back.
4. Go on only if the manifest's version is strictly newer than the running one
   (`major.minor.patch`; anything else is refused), and every address in it is under the
   releases prefix.
5. Download this platform's file (`linux-x86_64`, `linux-aarch64`; on a Mac
   `macos-app`, else `macos-universal-beacon`, else `macos-universal`: the newest entry the list has) into
   the folder of the installed helper. Windows takes two files, `windows-x86_64` (the console
   program `rex-duo-helper.exe`) and `windows-x86_64-run` (the background program
   `rex-duo-helperw.exe`), and updates only when the list has both; a Windows on Arm computer
   runs the x64 programs and takes the same two. The transfer stops at the size the manifest gives (and
   at 64 MB whatever it says); the file is kept only if its size and SHA-256 match.
6. The platform's own check:
   - **Linux and Windows:** the detached signature `<file>.sig`, from a trusted key, over the text
     `rex-duo-helper|<version>|<platform>|<sha256>`. It names the version and the platform, so a
     signed file can't be served as another version or for another architecture. Each
     Windows program is checked against its own entry's name, so the console program can't
     be served as the background one. Both pass every check before either is moved.
   - **Mac:** unzip with `ditto` into a scratch folder only this account can open. That folder
     must then hold one entry and no more, a real folder (not a link) whose name is on the
     list of allowed names (`Pteron Beacon.app`, `Rex DUO Beacon.app`, `Rex DUO Helper.app`:
     the one list, `allowed_app_name` in `src/update.rs`), with this program inside as a real
     file; anything else is refused before another check looks at it. Then
     `codesign --verify --deep --strict`; a designated
     requirement that pins the bundle id `dev.abrahamgonzalez.rexduo.helper` and the team
     `R2PVQ496X7` on a Developer ID certificate; `spctl --assess --type execute`, which must
     accept the app as a notarized Developer ID; and the bundle's version must be the
     manifest's. Each tool is called by its absolute path with an argument list.
7. Swap. Linux: the current binary stays as `rex-duo-helper.previous` and the new one is
   renamed into place. Mac: the current app, under any of its names, moves to
   `Pteron Beacon.previous.app` beside it and the new one becomes `Pteron Beacon.app`,
   whatever folder name the zip gave it. Windows: neither program's name may be left without
   a program, nor the two be of different versions, whatever ends the update (a logoff, a
   killed process). First a record, `update_pair.json` in the state folder (written whole,
   this user's alone), names the folder, the version, each program's SHA-256 before and
   after (hashed by Beacon itself: the installed programs, and the downloads after they passed
   their checks) and where the update is (its phase). Then each installed program is copied to `<name>.previous` and the copy checked by
   its hash, and the new console program takes its name in one step (`MoveFileExW`, replace
   and write-through; another program holding a file is waited out up to 5 s). The new
   background program waits as `rex-duo-helperw.exe.new` for step 8, which replaces it the same
   way once the old one has stopped. Windows replaces no program that runs: when the program
   still runs (the console program of `rex-duo-helper update`, or a background run the task
   started again meanwhile), it is renamed to `.previous` and the new one takes the name at
   once, the one moment a name holds no program, which the record covers (Recovering an
   update on Windows). The
   previous version stays there until step 8 has
   confirmed the new one. Nothing downloaded has run up to here.
8. Restart the background service (`systemctl --user restart`, `launchctl kickstart -k`; when
   the app's path changed, the LaunchAgent is written for the new path and loaded again), wait
   up to 15 s for the old Beacon to exit, then up to 20 s for the new version to report itself
   in `status.json`. When it does, remove the previous version (`rex-duo-helper.previous`,
   `Pteron Beacon.previous.app`, and a `….previous.app` of an earlier name if one is there), so one
   copy is installed. If it doesn't, put the previous
   version back, under the name it had, and restart again (the version that did not start
   waits as `.beacon-failed-<pid>.app` for the moment that takes, then is deleted). The old
   program does this step from outside the service, so the restart doesn't stop it: as a
   transient systemd unit (`systemd-run --user`), or on a Mac as a launchd job of its own
   (`dev.abrahamgonzalez.rexduo.helper.update`, loaded from a one-shot plist in the state
   folder). A version that was rolled back is not tried again by the timer.
   **Windows:** the new console program does this step, started outside Beacon's job (as
   `start_detached`) with only plain words for arguments: `finish-update --version V --old-pid
   P --old-created C`. It holds the old background program by its process id and creation
   time, asks it to stop (its stop event), ends it if it has not after 15 s, puts the new
   background program in place, then starts the background run the way logon does (the task,
   or the `Run` entry as written) and waits up to 20 s for the new version in `status.json`.
   Only this confirms an update: the record says so, then goes, and the copies with it. If
   the version doesn't come, `update_result.json` marks it failed and the record says so
   before anything moves back (a put back that is ended half-way still counts, so the timer
   does not try that version again), the background run is stopped, and both previous programs come back from copies
   of `.previous` (checked by hash), the background run's first; a new program that still
   runs, such as the finisher itself, is renamed to `<name>.failed-<pid>` first, and takes its
   name back if the previous one then can't. The copies
   stay until both are back, and the old version is started again. `rex-duo-helper update`
   does the same in its own process. What the finisher can't delete (a file a program runs
   from) the background run removes once it is up (at once, then after 1, 5 and 30 minutes),
   holding `update.lock` while it looks and removes, and never while a record is there.
   Windows names a renamed running program by its new file name, so `stop` and `uninstall`
   look for the background program under those names too (`logon::runner_file`).

   **Recovering an update on Windows.** Every start of either program, any command but the
   finisher's, first looks for the record, and the background run looks again while it runs
   (at once, then after 1, 5 and 30 minutes). When one is there and no live process holds
   `update.lock`, the update was ended half-way. The state folder is checked first, as `run`
   checks it, and the record is read only as a secret file is (a link, another reparse point
   or another user's file is refused and left as it is). The record has to name the folder
   the program that reads it runs from: one that names any other folder is not acted on, so a
   record can only move this installation's own files. The two names are then made a pair
   from what they hold now, by hash:
   - Both new and confirmed: they stay, and the record goes.
   - Both new and not confirmed (the finisher was ended before the new version reported in):
     the background run starts a new finisher (`finish-update`, as above), leaves
     `update.lock` to it, and ends once the finisher has taken the lock over; the finisher
     starts the background run again and confirms the update or puts it back. A finisher that
     ends before it takes the lock over, or never runs, would leave no Beacon running until
     the next logon: a background run whose lock is not taken over within 90 s (whether it was
     starting or ran already) takes the lock back and tries again. After 3 such finishers, or
     when one can't be started, the version counts as failed and is put back.
     A command only says so and changes nothing.
   - Anything else, or a version that did not start: the previous programs come back from
     `.previous`, the background run's first. A command does this only while no background
     run runs, or when the background program stays as it is; otherwise it leaves it to the
     background run.
   A name that holds neither version means the programs were installed again, and the record
   is dropped. Each step can be done again, so a recovery that is ended is finished by the next
   start. A background run whose own program was put back, even when the rest could not be
   yet, does not go on: it starts the installed one with its arguments and ends (with an
   error, for Task Scheduler to try again, when that can't be started), and that one puts back
   what is left. The one it starts is told its id and creation time (`--after-pid P
   --after-created C`) and waits for it to end, and for its `helper.lock` to be free, before
   it takes the lock (60 s, then 5 s, at most): otherwise it could find the lock still held
   and end at once, leaving none running until the next logon. When the program that runs is
   renamed aside and neither the previous program nor it can then take the name (a virus
   scanner holds both), the name holds no program: the background run ends with an error
   rather than run on under a name no recovery acts from, and the next start or command puts
   the previous program back. The log says what was done. The logon task
   keeps starting `rex-duo-helperw.exe` directly: a task that ran the console program to
   recover first would open a console window at every logon and every five minutes. The
   background program's name is left empty only in the one rename above, and then any
   command of the console program, which the user or the app's setup can run, puts it back.

One update runs at a time (`update.lock` in the state folder holds the pid; a lock whose
process is gone is taken over). An update that failed or timed out leaves no lock behind, so
the next attempt is not held up.

**The Mac app's name.** The app is `Pteron Beacon.app`. It was `Rex DUO Helper.app` in
version 0.3.0 and `Rex DUO Beacon.app` in version 0.3.1 (`EARLIER_APP_NAMES` in
`src/update.rs`). The name people read is in one place, `src/brand.rs`. The bundle id, the
state folder, the log and the binary's name are the same as before, so macOS keeps what the
user allowed and nothing is set up again. The LaunchAgent's label moves with the app, to
`dev.abrahamgonzalez.rexduo.agent` from `….rexduo.beacon` (0.3.1) or `….rexduo.helper`
(0.3.0), because Login Items names and draws a job after the app it found when the job's file
first appeared (`src/label.rs`). An updater that shipped looks for the folder name it knows:
version 0.3.0 reads the manifest's `macos-universal` entry and wants `Rex DUO Helper.app` in
the zip, version 0.3.1 prefers `macos-universal-beacon` and wants `Rex DUO Beacon.app`. So a
release has a zip for each, and a Mac that updates with one ends with the new version in a
folder of the earlier name, restarted by the old program under the earlier label. From there
the program moves itself (`src/rename.rs`): about 30 s after the background service started,
and once no update or installer run holds a lock, it starts the updater's launchd job as
`finish-move`. That job renames the bundle to `Pteron Beacon.app` where it sits, tells Launch
Services, writes the new label's LaunchAgent for the new path, boots the earlier jobs out,
loads the new one, and waits up to 20 s for `status.json` to name a Beacon whose `exe` is in
the new bundle and whose `label` is the new one; then it deletes the earlier labels' files,
every one that is there, and removes a `….previous.app` of an earlier name if one is there.
It is one restart, from either earlier version. If the Beacon does not come up there, the
bundle gets its earlier name back, the new job is booted out and its file removed, and the
earlier job is loaded again from its file, which was not changed. `install` and opening the
app do the same steps themselves before they set up the LaunchAgent. The bundle is moved only
when it is a real folder directly in `/Applications` or `~/Applications`. When
`Pteron Beacon.app` is already there, whole, ours and of the same version or a newer one,
nothing is renamed: Beacon is started from that app and the folder of the earlier name is
removed. Anything else at that name leaves everything as it is. A move that did not happen
writes one line to the log. The start that the way back causes leaves it at that
(`move.failed` in the state folder), and the start after it tries again.

**The manifest** also carries `min_version` and `next_key`:

```json
{"version": "0.3.1", "min_version": "0.3.0", "released_at": "2026-11-17T12:00:00Z",
 "expires_at": "2027-11-17T12:00:00Z", "next_key": null, "assets": {"linux-x86_64": {"url": "…", "sha256": "…", "size": 1}}}
```

`assets` has five entries (seven with Windows's two, `windows-x86_64` and
`windows-x86_64-run`): `linux-x86_64`, `linux-aarch64`, and the Mac app three times, the
same bundle under each folder name it has had: `macos-universal` (`Rex-DUO-Helper.zip`, as
`Rex DUO Helper.app`, for the updater of version 0.3.0), `macos-universal-beacon`
(`Rex-DUO-Beacon.zip`, as `Rex DUO Beacon.app`, for the updater of version 0.3.1) and
`macos-app` (`Beacon-macOS.zip`, as `Pteron Beacon.app`, which everything newer takes). The
three entry names and the three file names are fixed for good: installed copies and the phone
app ask for them by name, and the phone app checks each listed address to the letter. Neither
`macos-app` nor `Beacon-macOS.zip` says what the app is called, so they stay when that
changes; a new folder name is then added to the list of allowed names. Every
reader takes each entry of `assets` that has a `url` under the releases prefix, a `sha256` and
a `size`, whatever its name, and picks its own by name.

- `windows_install_url`, `windows_install_sha256` (from 0.8.0, the first release with Windows):
  that release's `install.ps1` under `helper-v<version>` and its SHA-256, which the phone app's
  bootstrap checks before it runs the script. Top-level fields, not entries of `assets`, since
  every Beacon takes each entry there as a file of its own.
- `min_version`: a Beacon older than this reports `"update_required": true`.
- `expires_at`: 180 days after signing (`EXPIRES_DAYS`). `Relay/release.sh --resign` signs the
  current list again with a new date, without building; do it before the date passes.
- Every reader ignores a field it doesn't know, so older Beacons, the app and `setup.sh` read
  a list with a new field as before. (`desk` was a switch that never shipped;
  `release.sh --resign` drops it from a list.)
- `disabled` and `signed_at` (read from 0.7.0 on): the features the publisher has turned
  off in every Beacon, by name, and when that list was signed. `port_share` is the one name
  there is; a name a Beacon doesn't know means nothing to it. They are part of the signed
  file, so nothing but a list Beacon accepted (steps 2 to 4) can set them. Beacon keeps what
  the newest such list said in `switches.json` (mode 0600) in the state folder, and takes
  `disabled` only from a list whose `signed_at` is later than the one it kept: an older
  signed list played back, with it on, can't undo a newer one. A list without `disabled`, or
  with something there that is not a list of names, or without a valid `signed_at`, is
  taken as a list and changes nothing about this. When the list can't be had or is not
  accepted, what was kept stays, across restarts too. A Beacon that never accepted a list
  with the field has everything on. What a Beacon remembers (the highest version it
  accepted, the time of the list it took `disabled` from) is in its state folder, so a
  Beacon on a fresh install remembers nothing: it accepts any list that the publisher
  signed and that has not expired, the previous list of the same version included, and
  follows that list's `disabled` until it accepts one signed later.
  A list is good for 180 days from its signing. Each list is taken whole before the next
  is looked at, in the order they come, whichever part of Beacon fetched it and also when
  `rex-duo-helper update` runs beside the service: whoever takes one holds a lock on
  `update_list.lock` in the state folder meanwhile, and the other waits; each file in
  the state folder is written to a temporary file, renamed into place, and the folder
  synced. `Relay/release.sh --resign --disable <name>` and
  `--enable <name>` write the two fields (step 8, Turning it off).
- `next_key` (handover): a manifest that passed steps 2 and 3 and names a base64 32-byte key
  adds that key to Beacon's trusted set, kept in `trusted_keys.json` (mode 0600) in the
  state folder. At most 4 are kept; a fifth pushes out the oldest. A `next_key` in a manifest
  Beacon did not accept is never read. To replace a signing key, publish a list that names
  the new key, signed with a key Beacons already trust, then sign with the new one.

Beacon doesn't update itself when it can't do so safely, and says why (`rex-duo-helper
status`, Beacon's log): a `--dry-run`, a debug build or one run from a cargo `target`
folder, a Mac Beacon that isn't running from `Pteron Beacon.app` (or a folder of one of its earlier names) or that macOS runs from a
translocated copy, a Linux binary that isn't the installed `~/.local/bin/rex-duo-helper`, a
Windows program not named `rex-duo-helper.exe` or `rex-duo-helperw.exe`, no
background service, a folder it can't write to, or a build whose `update-key.pub` holds only
placeholders (32 zero bytes). With placeholders Beacon never asks GitHub for anything.

`status.json` carries what the last check found: `latest_version`, `min_version`,
`update_available`, `update_required`, `checked_at`, `updating`, `can_update`, `last_error`,
`failing_since`, beside `version` / `helper_version`. `last_error` is one of a few fixed sentences ("The release
list is out of date.", "The downloaded update did not pass its checks."); paths, addresses and
what a tool or server said go to Beacon's log only, because any Rex client can ask for the
status.

## Build and ship

```sh
cd Relay
cargo test                         # policy, payload, gateway, devices, identity, authorization, updates; ~2 s
cargo run -- run --dry-run         # foreground relay, logs pushes instead of sending them
./package.sh                       # Mac app (sign, notarize, staple) + Linux binaries + Windows programs
./package.sh --no-notarize         # sign only, for a quick local test
./package.sh --mac-only | --linux-only | --windows-only
```

Building needs no key and no secret: `cargo build` is all there is. The one thing compiled in
is `update-key.pub`: two lines, `primary <base64>` and `recovery <base64>`, each the 32 raw
bytes of an ed25519 public key (`#` lines are comments). The private halves never enter the
repository.

```sh
./release.sh                       # package, sign, write dist/release. Publishes nothing.
./release.sh --resign              # sign the current release list again, with a new expiry date
bash test-install.sh               # release.sh and setup.sh, on this Mac alone, with its own keys; ~2 min
tests-setup/make-fixtures.sh       # write Relay/fixtures again (test data for the app and Beacon)
```

`release.sh` signs with `UPDATE_KEY`, which must be the primary or the recovery key of
`update-key.pub`; `MIN_VERSION`, `NEXT_KEY` and `EXPIRES_DAYS` (default 180) set the manifest's
`min_version` (default: the release; docs/release.md says when to set it), `next_key` and
`expires_at`. Only `--publish` uploads. It makes the three Mac zips from the one in `dist`,
and refuses an app that is not alone in that zip, that is not in a folder of the name its own
binary gives (`brand`), or whose Info.plist or `setup.sh`'s `BEACON=` line say another name. It
refuses when the keys in `setup.sh` differ from `update-key.pub`, and publishes `setup.sh` as the
`install.sh` of `helper-latest` with two lines filled in: `MANUAL_MAC_FLOOR` (the release's
version) and `MANUAL_MAC_EXPIRES` (the manifest's `expires_at`). It only reads `setup.sh`, so
the committed file and the copy in the app stay the same bytes. It prints the SHA-256 of that
`install.sh` and writes it into `docs/helper.md` between `<!-- install-sha -->` and
`<!-- /install-sha -->`, on every run; commit that change with the release you publish. It
signs Windows's two programs like the Linux binaries and publishes `install.ps1` unchanged,
under the release's tag (named in the list by `windows_install_url` and its SHA-256) and on
`helper-latest`; it refuses one whose keys or download address differ from `update-key.pub`
and the release address. Before it signs any list it runs `released-readers.py` and
`cargo test released_beacons_take_the_release_list`, so a list a released Beacon would refuse
is never signed (docs/release.md, The readers in the field).
`--resign` writes `install.sh` again with the new date, and `--resign --publish` uploads it
with the list. Run by hand on Linux, `setup.sh` prints the SHA-256 fingerprints of the two
release keys, then checks the manifest's signature and expiry, the download's size and SHA-256
against the signed manifest, and the binary's signature text.

Test data: `release.sh` also writes `dist/release/fixtures/` (the release list, its signature
and the x86_64 Linux signature, signed by a key made for that run, whose public half is
`test-key.pub`). `Relay/fixtures/` is a small committed set of the same shape with a list that
expires in 2099, an expired one, an older one and a signature by another key; its keys were made
by `tests-setup/make-fixtures.sh` and their private halves deleted.

`test-install.sh` runs copies of `setup.sh` in which `sed` replaced the download address, the
keys and a few other constant lines, against a download site on 127.0.0.1
(`tests-setup/mirror.py`) and a stand-in Beacon (`tests-setup/fake-helper.sh`), under
`bash --posix`, `/bin/sh` and `/bin/dash`. A run as the app starts it happens in a
pseudo-terminal (`tests-setup/pty-run.py`), which types the setup code when the script asks.
A removal runs only in the copies whose `launchctl`, `systemctl` and `codesign` are stand-ins,
in a home folder made for that test.
The copies for a run by hand on a Mac come from the `install.sh` its copy of `release.sh`
wrote. `setup.sh` itself has no setting that moves a
download, skips a check or changes a key, and the tests check that.

**Windows.** `./package.sh --windows-only` (or a full `./package.sh`) builds both
programs as `dist/rex-duo-helper-windows-x86_64.exe` and `dist/rex-duo-helper-windows-x86_64-run.exe`,
with `dist/windows-build.txt`, their version and hashes, and `release.sh` signs them like the Linux binaries once that note matches them and `Cargo.toml` (docs/release.md). By hand: built from a Mac with `cargo-xwin`, for `x86_64-pc-windows-msvc`,
the target Rust and Windows treat as the main one (and the one a native `cargo test` on a
Windows runner uses). It needs `cargo install --locked cargo-xwin` and `brew install llvm lld`
(`clang-cl`, `lld-link`, `llvm-lib`); the first run downloads Microsoft's CRT and SDK files
into `~/Library/Caches/cargo-xwin` (cargo-xwin accepts Microsoft's licence for them). `ring` builds with
`clang-cl`. `.cargo/config.toml` links the C runtime in (`+crt-static`), so the program needs
no Visual C++ Redistributable; it imports system DLLs only.

```sh
export PATH="/opt/homebrew/opt/llvm/bin:/opt/homebrew/opt/lld/bin:$PATH"
cargo xwin build --release --locked --target x86_64-pc-windows-msvc   # target/x86_64-pc-windows-msvc/release/rex-duo-helper.exe
cargo xwin test --no-run --target x86_64-pc-windows-msvc              # the test program, to copy to a Windows computer
```

`cargo xwin build` makes both programs, `rex-duo-helper.exe` and `rex-duo-helperw.exe`. On
Windows `run` works in the foreground (`--dry-run` as everywhere) and `install`, `status`,
`uninstall` and `doctor` run Beacon in the background (Running in the background), and
updates work as on the other systems (Updates); `setup.sh` says it is not supported
there (Windows has `install.ps1`), and the port share is off
(`platform::SHARES`). A test program built on a Mac and run elsewhere can't read the source
tree (tests that read `env!("CARGO_MANIFEST_DIR")`); run them with `--skip` there, or natively
(CI's `helper-windows` job runs them all on `windows-latest`).

`install.ps1` is tested by `tests-setup/install-ps1-test.ps1` (`powershell -NoProfile
-ExecutionPolicy Bypass -File Relay/tests-setup/install-ps1-test.ps1`, no Pester, nothing
installed): both scripts are pure ASCII and parse, the Ed25519 check takes RFC 8032's vectors
and the committed fixtures and refuses every altered one, also with FIPS mode on in that
process, and the bootstrap's command stays far under 32,767 characters. An end-to-end run on a
PC: a copy of `install.ps1` whose key and address lines `sed` points at a release signed with a
key made for the run and served from 127.0.0.1, run in a Rex tab of a throwaway `zz-` session,
by hand (`& ([scriptblock]::Create((irm <server>/helper-latest/install.ps1))) -DryRun -Session
<that session>`), through the bootstrap (typing a setup code when `rex-duo-helper.exe` is the
tab's foreground program), then `-Uninstall`; and the same against a list that is tampered
with, expired, or names another SHA-256, each of which it refuses.

Output in `Relay/dist/` (gitignored): `Beacon-macOS.zip` (universal, the app as `Pteron Beacon.app`; `release.sh` makes the two other release zips from it) and
`rex-duo-helper-linux-x86_64` / `-aarch64` (static musl, cross-compiled with `cargo zigbuild`;
set `ZIG=/path/to/zig` if zig isn't on PATH). The script:

- asks the binary it built what the app is called (`rex-duo-helper brand`, which prints
  `brand::BEACON` from `src/brand.rs`) and names the bundle, `CFBundleName` and
  `CFBundleDisplayName` so;
- wraps the universal Mac binary in a bundle (`LSUIElement`, bundle id
  `dev.abrahamgonzalez.rexduo.helper`), with the icon compiled by `xcrun actool` from
  `Brand/BeaconIcon.icon`, an Icon Composer document: `Assets.car` (the layered icon and its
  flattened sizes) and `AppIcon.icns` in `Contents/Resources`, `CFBundleIconName` in the
  Info.plist;
- signs with the Developer ID Application identity (`IDENTITY`), hardened runtime, no
  entitlements, and notarizes with `xcrun notarytool` and an App Store Connect API key
  (`ASC_KEY`, `ASC_KEY_ID`, `ASC_ISS`), staples, then checks `spctl`.

## Commands and options

| Command | Meaning |
| --- | --- |
| `install` / `status` / `uninstall` | Run in the background, report, or stop and remove it. |
| `install --server <addr>` | Also adds that Rex server to `config.json`'s `servers` (Config). It takes the `unix:///path` address of a socket that is there and belongs to this user (or its short form `unix:/path`, stored as the long one so that an older Beacon reads it too), or an `https://` address; anything else is refused before anything changes, with exit status 2. |
| `install --setup-nonce-file <path>` | For Pteron's setup: reads the setup code from that file, removes the file, and keeps the code for 30 minutes to answer `setup_challenge` ("What the app must do", 2). The file is a regular file of this user that no one else can open (no group or other permissions), at most 128 bytes: 64 lowercase hex digits, with or without one newline after them. Any other file is removed too, and the command is refused with exit status 2 before anything else changes. The code is never an argument. |
| `install --setup-nonce-console` | Windows, for Pteron's setup, in place of `--setup-nonce-file`: prints `Setup code: ` to the error stream and reads the code typed into the console (`CONIN$`, even when the input is redirected) with the console's echo, line editing and Ctrl-C handling off, so nothing typed is shown. Enter ends it; Backspace takes a character back; Ctrl-C or Ctrl-Z cancels. Anything but 64 lowercase hex digits is refused with exit status 2 before anything changes, and the console's mode is put back however it ends (Ctrl-Break and closing the console too). Rex for Windows can't report a console's echo (`input_mode` is unsupported there), so the app types the code only while Rex reports `rex-duo-helper.exe` as the pane's foreground program. The code is kept as from a file. |
| `install --dry-run [--session ID]…` | Windows: the background run is a dry run (`run --dry-run`), watching only those Rex sessions when `--session` is given. For trying the task on a computer: it sends nothing. |
| `doctor` | Windows: checks Rex's pipe, how Beacon starts at logon, the state folder and the background program (Running in the background), and updates: whether this copy can update itself, a version that did not start, an update that was ended and is not settled yet, what an earlier update left, and the last `update --check`. |
| `agent-event <agent>` | What an agent runs as its hook (step 13). It always ends with 0. |
| `version` | Print the version. `version --json` prints `{"version":"x.y.z"}` and nothing else. Every installer that shipped reads that by its exact shape, so it never gains a field. |
| `brand` | Print what the program is called, on one line (`brand::BEACON` in `src/brand.rs`). `package.sh` and `release.sh` name the Mac app and the release from it. |
| `run` | Run in the foreground (what the service runs). |
| `update` | Look for a newer version and install it. `update --check` only looks. See Updates. |
| `forget <device id>` | Remove a phone's registration, whoever registered it. Alone, `forget` lists the phones. The running Beacon notices. |
| `allow-agents --setup-nonce-file <path>` | For Pteron: keeps the code with which the phone that made it may be allowed to read agents' answers (step 12) and to answer what they ask (step 13). The file is read and removed as `install` does it. On Windows also `--setup-nonce-console`, as for `install`. |

`run` takes `--dry-run` (log each push, priority, collapse id and payload, instead of sending
it: no request goes to the gateway, and a dry run never updates; `REX_DUO_DRY_RUN=1` works too), `--verbose` (also log working/idle reports and every "no push"
decision), `--server ADDR` (repeatable, `unix:///…`, `unix:/…` or `https://…`), `--state-dir`, `--config`,
and `--log-file`. Only with `--dry-run`, to try desk presence (Desk presence) without the real
helper noticing:

- `--idle-away SECS`: the desk is away after SECS without input instead of 300.
- `--client-name NAME`: connect as NAME instead of `rex-push-relay`, so the phone app never
  takes the run for the helper.
- `--session ID` (repeatable): attach to this Rex session only, with `session.attach`, instead
  of watching every session: the run gets no other session's events.
- `--desk-file FILE`: at the desk or away as FILE says (`present` or `away`), read at every
  look; anything else is the computer's own reading.
- `--hold-cap SECS`: hold a question SECS at most instead of 600.
- `--send-local`: send pushes and leases for real to a gateway on this machine
  (`http://127.0.0.1:…`, as a test runs one). Any other gateway still gets nothing.

## Config (optional)

`config.json` in the state folder: macOS `~/Library/Application Support/Rex DUO Helper/`,
Linux `~/.local/state/rex-duo-helper/` (`$XDG_STATE_HOME`). The normal install has none.
Every field is optional.

```json
{
  "servers": ["unix:///Users/me/Library/Application%20Support/rex/server.sock"],
  "label": "rex-push-relay",
  "gateways": ["https://push.example.com"],
  "auto_update": true,
  "port_share": true,
  "debounce_seconds": 30,
  "rate_limit_burst": 10,
  "rate_limit_per_minute": 10
}
```

An address in `servers`, in `REX_SERVER` and for `--server` is `unix:///path` (percent-encoded) or
its short form `unix:/path`, `https://host`, or on Windows `npipe:////./pipe/<name>`.
`servers` replaces discovery, unless the list has the word `"discover"`: then Beacon
watches the server it finds and the ones the list names, each once. `install --server` adds an
address to the list and never a second time. Where there was no list it writes `["discover",
"<addr>"]`, so discovery stays on, and it writes nothing when the address is Rex's default
socket, which discovery finds anyway. `auto_update: false` turns the update timer off
(Updates). `port_share: false` turns the port share off on this computer (step 8, Turning it
off).

`gateways` adds push gateways to the allowlist. A phone names its gateway when it registers,
and Beacon sends that phone's secret there, so it only takes a gateway it already knows:
the built-in `https://rexduo-push.keptday.workers.dev`, or an entry of `gateways`. An entry is
an origin (`https://host[:port]`, no path). Plain `http://` is taken only for `127.0.0.1` or
`localhost`, and only from this list (tests run a gateway there). A registration whose gateway
is no longer on the list is dropped when Beacon starts.

`devices.json` in the same folder holds the registered phones, one per `device_id`: the
gateway's origin, the phone's push secret, its environment and name, `owner`, the identity
that registered it, and `paused` (true while the phone's user has notifications from this
computer switched off; an entry without the field is not paused). It is written through a temporary file and readable by its owner only
(mode 0600), because the secrets in it are what lets this Beacon push. An entry Beacon
can't use (written by an older helper: an APNs token and no secret, or no owner) is dropped
when the file is read; that phone registers again the next time its app connects.
Beacon and `forget` each read the file again, change it and write it under one lock, on
`devices.lock` beside it. The system ends the lock with the process that has it, so a `devices.lock`
that stays behind means nothing. A change waits 2 seconds for it at most, then answers `not_saved`.

On Windows Beacon reads `identity.key`, `devices.json`, `config.json`, `setup_nonce.json` and
its other files about phones, held questions and update keys (`platform::read_secret`) only
when each is a regular file of its own user, not a link or another reparse point (a file the
administrators own is taken, as for the folder). A file that others could read, copied in with
wider permissions, is made private through the open file before what it holds is used: an
access list of this user alone that takes nothing from the folder. A link or a file of another
user's is refused with a message and left as it is, and a `config.json` refused this way stops
Beacon rather than run it without the file's settings. On macOS and Linux these files are read
as they always were: a link is followed, a readable file another user owns is read, a
`config.json` that can't be read gives the defaults, and `identity.key` is set to mode 0600
once it is read.

What the gateway's answer to a push does:

- `410`: Apple dropped the phone's token and the gateway deleted the phone. The registration
  is removed and the secret's SHA-256 is remembered in `dropped_secrets.json` (hashes only, at
  most 256).
- `401` with the gateway's own body (`"error": "unauthorized"`): that push is dropped and the
  registration stays. A second such answer at least 60 s after the first removes it, as for
  `410`. A `200` in between starts the count over. Any other `401` (a proxy, a sign-in page)
  counts for nothing.
- `429`, `5xx` or a network error: a question is kept and goes later ("Questions that go
  later"); any other push is lost, with a line in the log. A request has 10 seconds.
- Any other refusal (`400`, `413`, Apple's verdict on the push itself): the push is lost.

`private_phones.json` in the same folder holds what each phone said of names and words in its
notifications (`private`, step 5), with who had registered it, for at most 256 phones. It is apart
from `devices.json`, so it outlives a registration however that goes. A phone that is not listed
gets them, unless the file could not be read once (`lost`): then it gets none until it asks for
them. `awake.json` holds who switched on step 11 (`{"by": null}`: it is off). A phone that may
read agents' answers (step 12) has a `grant` in its entry of `devices.json`: its public key and what
it was allowed. A Beacon from before that ignores it.

A phone whose registration was removed is not left without pushes in silence: its next
`push_presence` or `helper_status` answers `"registered": false`, and registering the refused
secret again fails with `secret_dropped`, so the app mints a new secret and registers again.
Neither a secret nor the text of a push, a question or a desktop notification is written to the
log (a dry run shows its pushes), and no action's result or error carries any part of a secret.
On macOS and Linux the log file has mode 0600, and one from before that is changed when Beacon
opens it; on Windows its folder is this user's alone.

The first time a phone registers, the computer shows one desktop notification: "Pteron
connected", "<device name> can now open your sessions on this computer." It shows once per
`device_id`: `seen_devices.json` in the same folder keeps the ids that have registered, so
a new secret, a reconnect, a Beacon restart or an unregister followed by a register shows nothing.
The file holds at most 512 ids, oldest first; a new id past that pushes out the oldest one that
is not registered now, and a phone pushed out gets a notice again if it comes back.
At most 3 notices show in any 60 seconds; a new phone past that is still registered and
remembered, and the log says its notice was held back.
Phones already in `devices.json` when Beacon is upgraded count as seen, old entries
included. On a Mac it comes from Pteron Beacon itself: `rex-duo-notify`
(`Packaging/notify.swift`), a small program beside Beacon in the app, posts it, and macOS
asks once, when the app is first opened, whether Beacon may show notifications. Answer no,
or run Beacon outside its app, and no notice is shown. On Linux it goes through `notify-send`, and only if it is installed and a desktop session is there
(otherwise Beacon logs a line and carries on), with `&`, `<` and `>` in the name escaped,
because Linux notification servers read the text as markup. `--dry-run` logs `DRY-RUN notice`
instead, once per new phone per run, and never writes `seen_devices.json`, so the real Beacon
still shows that phone's notice.

## What the app must do

### 1. Put a device id in the Rex client label

Pick a stable per-install id of 8 lowercase hex characters, e.g. the first 8 hex digits of
`identifierForVendor`. End the `label` in the hello with ` #<device_id>`:

```json
{"type": "hello", "api_revision": 13,
 "client": {"kind": "app", "platform": "ios", "name": "Pteron", "version": "1.0",
            "label": "Alex's iPhone #a1b2c3d4"}}
```

Rex caps labels at 64 bytes, so shorten the device name, never the suffix.

### 2. Find the relay and check it is the real one

Call `client.list` with no arguments. The relay is the client whose `info.name` is
`rex-push-relay`, whose `connection_state` isn't `lost`, and whose server-asserted
`principal.kind` is `peer` or `windows_peer` (it runs on the server's own machine). If there
are several, use the last one (clients are listed in connection order).

Don't rely on `target.resolve` with the label: a relay that just restarted can linger for 60 s as
`lost` under the same label, which makes the lookup ambiguous. If no relay is connected, skip
registration quietly and try again on the next connect.

Then ask it who it is: `action: "helper_identity"`, `args: {"challenge": "<base64url of 32
random bytes>", "device_id": "a1b2c3d4"}`. Result:

```json
{"public_key": "<base64, 32 bytes>", "signature": "<base64, 64 bytes>", "client_id": "client:<relay id>"}
```

The signature is ed25519 over the UTF-8 bytes of these five lines joined by `\n`, with no
newline at the end:

```
rexduo-helper-identity-v1
<challenge exactly as sent>
<Beacon's own Rex client id>
<the caller's Rex client id, as the server reports it>
<device_id>
```

Verify it, check that `client_id` is the client you called and that line 4 is your own client
id, and compare `public_key` with the one pinned for this server (pin it the first time). Both
client ids are signed so that a client in between can't pass your challenge on to the real
helper. A challenge that isn't 32 bytes of base64url, or a `device_id` that isn't 8 lowercase
hex digits, fails with `bad_request`. `not_supported` means a Beacon too old for this.

A phone that installed this Beacon through Pteron's setup adds `"setup_challenge":
"<base64url of 32 random bytes>"` to the args. While Beacon holds the setup code that
setup gave `install --setup-nonce-file`, the result also has

```json
{"setup_proof": "<base64, 32 bytes>"}
```

which is HMAC-SHA256, keyed by the 32 bytes the code's hex stands for, over these four lines
joined by `\n`, with no newline at the end:

```
rexduo-setup-v1
<setup_challenge exactly as sent>
<Beacon's own Rex client id>
<the caller's Rex client id, as the server reports it>
```

A code makes up to three proofs for one requester identity and ten in all. Beacon keeps it
in `setup_nonce.json` in the state folder (mode 0600) as `{"nonce", "expires_at", "proofs"}`,
where `proofs` lists the identity of the requester each proof went to, and reads that file on
every call, so a Beacon that was already running answers for a code `install` stored a moment
ago. The code is removed when `register_push` succeeds with a `setup_seal` (step 3) for a
requester that was given a proof, and 30 minutes after `install` stored it, whichever is
first. Without a code, or past either count, the field is absent and the rest of the answer is
as usual. A `setup_challenge` that isn't 32 bytes of
base64url fails with `bad_request` and uses nothing up. The code, the proofs and the seal are
never logged and never in `status.json`.

### 3. Register

First the app registers its APNs token with the push gateway (`POST /v1/devices`) and mints a
secret for this Beacon (`POST /v1/devices/{id}/secrets`). Then it gives that secret to the helper:

```json
{"type": "request", "id": "7", "method": "client.perform", "payload": {
  "client_id": "client:<relay id>",
  "action": "register_push",
  "args": {"gateway": "https://rexduo-push.keptday.workers.dev", "push_secret": "<43 characters>",
           "environment": "sandbox", "device_name": "Alex's iPhone", "device_id": "a1b2c3d4",
           "presence_key": "<43 characters>", "push_version": 2},
  "timeout_ms": 5000}}
```

- `gateway`: the gateway's origin. It must be on Beacon's allowlist (Config, `gateways`).
- `push_secret`: what the gateway returned. Beacon sends it as the bearer token of every
  push to this phone and to nothing else.
- `environment`: `sandbox` or `production`. Informational; the gateway knows the real one.
- `device_name`: shown in Beacon's log and in the desktop notice.
- `presence_key`: optional, 32 bytes as base64url (43 characters). The phone's key for desk
  presence across computers (Desk presence), sent only to computers the phone confirmed as its
  owner's own. Without it, or with something that is not such a key, this phone gets no desk
  presence across computers and is pushed to as before. Kept in devices.json, never logged;
  each registration sets it anew, so leaving it out takes it away.
- `known_as` (from 0.13.0): optional, 1 to 128 visible ASCII characters. What this phone's pushes call this Rex
  server: it stands as `server`, and as `thread-id` where that is the server's name (step 7), in every push
  to this phone, a test's too. The app sends one for a computer it reaches over SSH
  (`pteron-computer:<its own id for the computer>`), since such a server may have no address that the app
  knows. It counts for the Rex server the registration came through: a Beacon that watches several keeps one for each. Each
  registration sets it anew for that server. Anything else is left out, and logged without its text.
  Beacon's own files and the holds go on by its own name for the server, and by where the server is: its name can
  become another one's. The phone's name is read right before each request, as step 5's wishes are.
- `push_version`: optional, a number (from 0.11.0). What the phone's app can take in a push. 2: a
  question whose record has no id (step 7). 3: also a finish that names its report, category
  `AGENT_DONE_ACT` (step 7). 4: also requests that can be answered (step 13). 5: also
  `ROOT_REQUEST` (step 14). 6: also `AGENT_CHOICE`; an app from before it offers Allow Once on phones that may cut
  the request. Left out, or not a number, it is 0. Each registration sets it anew.
- `device_id`: the id from step 1, 8 lowercase hex digits. The caller's label must end with
  ` #<device_id>`. Registrations are kept by it: a new secret for the same id replaces the old
  one, if the same identity asks.
- `setup_seal`: optional, and sent only by a phone that holds the setup code of the setup that
  installed this Beacon, with the registration that completes it. It is the base64 of
  HMAC-SHA256, keyed by the 32 bytes the code's hex stands for, over these three lines (UTF-8)
  joined by `\n`, with no newline at the end:

  ```
  rexduo-setup-register-v1
  <push_secret>
  <device_id>
  ```

  When Beacon holds that code, gave this requester's identity a `setup_proof`, and the seal
  is the one the code makes for this registration, the setup is complete and the code is
  removed. The registration and its result are the same with a seal, without one, or with one
  that does not match; only a matching seal removes the code.
- `paused`: optional boolean. `true` registers the phone paused and `false` resumed (step 5).
  Left out, a registration with the secret Beacon already holds for this phone keeps the
  value it has, and any other (a first one, or a new secret) is resumed.
- `private` (from 0.12.0): optional boolean. `true` keeps names and words out of the phone's
  notifications and `false` puts them in (step 5). Left out, it stays as it is, also with a new
  secret and after the registration was gone (`410`, `unregister_push`, `forget`), for the
  identity that had registered the phone. A phone Beacon never knew as private gets the words.

Result: `{"result": {"registered": true, "devices": 1, "push_enabled": true, "helper_version": "0.3.0"}, "performed_by": "client:<relay id>"}`.
`push_enabled` is false while Beacon runs with `--dry-run`.

Errors arrive as normal `client.perform` errors:

| Code | Meaning |
| --- | --- |
| `refused` | The Rex server did not identify the caller (`anonymous`). |
| `bad_request` | A gateway that is not on the allowlist, a malformed secret, environment or device id, or a device id that is not the one at the end of the caller's label. |
| `not_your_device` | That device id is registered to another identity. On the computer: `rex-duo-helper forget <device id>`. From 0.13.0 the user Beacon runs as (`peer:<uid>`), on a Rex server on this computer, isn't refused: it could run `forget` there. So a phone that came through Tailscale can come through SSH. What it was allowed (`allow_agents`) doesn't go over, and the way back stays refused. `unregister_push` goes by the same rule. A `peer` of a Rex server elsewhere is another person's number: Beacon keeps it as `peer:<uid>@<that server's address>`. A phone that an earlier version kept without the address is pushed to as before, and becomes that peer's with its next registration, if it has the secret Beacon holds for it. |
| `secret_dropped` | The gateway already refused that secret. Mint a new one. |
| `not_saved` | The registration could not be written to `devices.json`: `Pteron Beacon couldn't save that. Try again.` Nothing changed, in the file or in memory. `set_push_paused`, `set_push_private`, `set_keep_awake` and `unregister_push` answer the same way. What a phone said of `private` is the exception: when that can't be saved, its notifications go without words, whatever it asked for. |
| `not_supported` | An app that predates the gateway (a `token`, no `push_secret`): `This Pteron Beacon needs a newer Pteron app.` |

`not_found` or `client_unavailable` mean the relay left; `timeout` that it didn't answer.

Registering is idempotent. Send it after every successful connect once the app has a secret,
and again whenever the app has a new one.

### 4. Report background and foreground

When iOS suspends the app, its WebSocket isn't closed. Rex keeps the client `connected` for
several minutes until its keepalive pings fail, and the relay would keep skipping pushes. So:

- On `scenePhase == .background`, inside `beginBackgroundTask`, call
  `client.perform` with `action: "push_presence"` and `args: {"active": false}`.
- On `scenePhase == .active`, send `{"active": true}`.

The relay keys this on the calling client's id, which Rex fills in and can't be faked. A
reconnect with a new client id counts as foreground. Closing the control socket on background
works too: the client then leaves at once. Only a claim counts: send `{"active": true}` again
at least every 3 minutes while in front (the app does every 60 s). A connection alone, or a
claim older than 3 minutes, is not in front.

Result: `{"registered": true|false}`, whether the caller's phone (the device id in its label)
has a registration here that the caller's identity made. `false` means register again; if the
secret the app holds is then refused with `secret_dropped`, mint a new one first.

### 5. Pause, resume, unregister

A switch in the app that turns this computer's notifications off and on is a pause:
`action: "set_push_paused"`, `args: {"paused": true}`, and `{"paused": false}` to resume.
Result `{"paused": true|false, "registered": true}`. It applies to the caller's own phone, and
only the identity that registered the phone may ask, as in `push_presence`; anyone else, and a
phone with no registration here, gets the error `not_registered`. `paused` must be a boolean
(`bad_request` otherwise).

A paused phone is sent nothing: Beacon composes no notification for it and makes no
request to the gateway for it, for an agent's event or for `send_test`. Its registration stays
whole, secret included, so resuming needs nothing from the gateway. The value is kept in
`devices.json` and survives a restart. `push_presence` is taken as usual while paused, and
`helper_status` reports the value as `paused`.

A phone that keeps what its notifications say to itself asks for that with
`action: "set_push_private"` (from 0.12.0), `args: {"private": true}`, and `{"private": false}` to
get the words back. Result `{"private": true|false, "registered": true}`, for the same callers and
with the same errors as `set_push_paused`. It is kept per phone in `private_phones.json`. After
`not_saved` the phone gets no words until it could be saved. From then on
every push to that phone goes in other words (step 7), a test, a notice and a question that is
held or under way too: it is read for each single request, once the gateway is reached and right
before the push is written (`Relay::hand_over`), so the words don't leave this computer. A push
whose phone is not registered with the same secret any more is not sent. `helper_status` reports the value as
`private`.

To remove the phone from this helper: `action: "unregister_push"`, `args: {"device_id": "a1b2c3d4"}`.
Result `{"removed": true|false}`. Only the identity that registered the phone can remove it;
anyone else gets `false`. A `token` argument is ignored; alone it removes nothing.

### 6. Show and update Beacon

`action: "helper_status"`, no args. Result:

```json
{"version": "0.3.0", "latest_version": "0.3.1", "min_version": "0.3.0", "update_available": true,
 "update_required": false, "checked_at": "2026-11-17T12:00:00Z", "updating": false,
 "can_update": true, "last_error": null, "failing_since": null, "registered": true,
 "manifest_expires_at": "2027-05-16T12:00:00Z", "notices": "allowed", "linger": null,
 "os": "macOS 15.5", "devices": 2, "other_phones": 1, "last_push_at": 1794950000, "paused": false,
 "share_possible": true, "changes_possible": true, "private": false,
 "keep_awake": {"can": true, "on": true, "holding": true, "why": "working"}, "load": {"busy": false},
 "agents": {"allowed": ["answers"], "answers": ["claude-code", "claude", "codex", "pi"]}}
```

`latest_version`, `min_version` and `checked_at` are null until Beacon has checked.
`update_required` is true when Beacon is older than the newest release's `min_version`.
`can_update` is false when Beacon can't replace itself (Updates lists when). `last_error`
is one of a few fixed sentences, never a path, an address or raw error text. `failing_since`
is when the first of the current run of failed checks ended, in seconds since 1970: a check
fails when the release list could not be downloaded or was not accepted. It is null when the
last check passed or none ran. `registered` is as in `push_presence`. `paused` is whether the
caller's phone is paused here (step 5); false when it has no registration.

`manifest_expires_at` is when the release list Beacon last accepted stops being valid
(null until it has checked since it started). Within 30 days of that time Beacon also logs
one line at every check. `notices` is whether macOS lets Beacon show its "Pteron
connected" notice: `"allowed"`, `"denied"` or `"undetermined"`, read from `rex-duo-notify
status`, which never asks; null on Linux, and when Beacon can't tell. `linger` is whether
the Linux service keeps running after logout (`loginctl show-user <user> -p Linger --value`):
true or false; null on a Mac, and when `loginctl` doesn't say. Both are read when a phone asks
and reused for 5 seconds. Neither is in `status.json`.

`os` is this computer's system in one line of at most 64 printable ASCII characters, read once
when Beacon starts: `"macOS "` and the product version (`sw_vers -productVersion`), or on
Linux the `PRETTY_NAME` of `/etc/os-release` without its quotes, `"Linux"` when there is none.
`devices` is how many phones are registered on this Beacon, whoever registered them.
`other_phones` is how many of them the caller's identity did not register.
`last_push_at` is the unix time in seconds of the last notification the gateway accepted from
this Beacon for the caller's phone (a test counts), for the identity that registered it; null
when there was none since Beacon started. It is kept in memory only.

`share_possible` (from 0.7.0) is whether `port_share` could work on this computer now: the
Tailscale command line is found (step 8, the same fixed paths and the same check of whose
program it is) and says it is running with an address. Why not is not said. A Beacon before
0.7.0 does not send the field; a reader treats that as false. The answer is looked up at
most once in 60 seconds, however often `helper_status` is asked, and waits at most 2 seconds
for the command (no answer in that time is `false`, also kept 60 seconds). Without the
command line nothing is started at all. It says nothing about the caller's phone: whether
that phone is a device of this computer's Tailscale user is checked by `port_share` itself.
It is not in `status.json`.

`changes_possible` is whether this computer has a git that Beacon knows the place of (step 10).
A Beacon that does not send the field can't read changes. Nothing is run to find out, and it says
nothing about a pane. It is false on Windows, where the tests of step 10 have not run yet.

`agents` is what the caller's phone was allowed (step 12), and the agents whose answers this
Beacon can read through this Rex server, by every name that the `app` of their status records may
have: a phone looks the record's own name up in it, whole. An agent that is not listed is not
supported. The list follows the server: one below API revision 24 can't say which
session an agent has open, so only an agent that names it itself (Qwen Code, on Linux) is left, or
none. After Rex is updated the next status has the others. The field is there only for a registered
phone, through a Rex server of this computer.

`root` (from 0.14.0) is there on a computer that can have the root program (step 14): the processor it has to be built
for, `x86_64` or `aarch64`. It says nothing of whether the program is installed. Only a phone registered
here sees it, only through a Rex server of this computer, and only while that one has a Tailscale
address or a name from this phone (`known_as`): the push names the computer by it.

`private` (from 0.12.0) is whether the caller's phone gets notifications without names and words
(step 5); false when it has no registration. A Beacon that does not send the field can't leave
them out.

`keep_awake` and `load` (from 0.12.0) are only for a caller whose identity has a phone registered
on this Beacon, paused or not, and only through a Rex server Beacon reaches on this computer
(a socket or a pipe, not an address). Everyone else gets the answer without them. `keep_awake` is step 11.
`load.busy` is whether the computer is short of processor or memory, read at that moment:

| System | Busy when |
|---|---|
| macOS | the 1-minute load average is 1.0 or more for each processor, or macOS's own memory pressure is at warning or critical |
| Linux | the same load, or less than 10 % of the memory is available |
| Windows | the processors were busy for more than 90 % of the time since the last reading (250 ms to 5 minutes ago), or more than 90 % of the memory is used |

`load` is left out when it can't be told, on Windows also when a second reading 250 ms after the
first says nothing. No figure is sent, and neither is in `status.json`.

`action: "update_helper"`, no args. Only an identity that has a phone registered on this
Beacon may call it; anyone else gets `refused`. Beacon checks now. Result `{"started":
true, "version": "0.3.1"}` when an update began (Beacon answers first, then downloads,
checks, swaps and restarts, so expect it to drop off Rex for a few seconds), or `{"started":
false, "version": "0.3.0"}` when it is up to date. A Beacon that can't update, or a check that
failed, answers with the error `update_failed` and one of the fixed sentences. At most one
such check runs per 10 minutes, whoever asks: a second answers `update_cooldown`, and its
message says how many seconds are left. Beacon's own timer is separate.

`action: "send_test"`, no args. Beacon sends one notification to the caller's own phone
through the gateway, whether or not Pteron is open on it. Only the identity that registered
the phone may ask, as in `push_presence`. Result `{"sent": true}`. Errors, each with a plain
sentence as `message`:

| `code` | When |
|---|---|
| `not_registered` | The caller's phone has no registration here that the caller's identity made. |
| `paused` | The caller's phone is paused here (step 5). Nothing is sent and the test allowance is not used. |
| `test_too_soon` | A test went to this phone less than 10 seconds ago. An attempt counts whatever came of it. |
| `phone_gone` | The gateway no longer has the phone (`410`), or does not know the secret Beacon holds for it (its own `401`). The registration fares as after any push with that answer: dropped at once on `410`, and on the second `401` a minute or more after the first. Register again with a new secret. |
| `limit_reached` | The gateway answered `429`. |
| `no_connection` | The gateway could not be reached, or gave any other answer. |

The notification: title `Pteron`, body `Test notification from <first part of the host in server>`, sound
`default`, category `NOTICE`, thread id `rexduo-test`, level `active`, and `server` as in
every push. It has no `session_id`, `window_id` or `block_id`, and no collapse id.

### 7. Handle the push

```json
{
  "aps": {
    "alert": {"title": "Claude · api", "subtitle": "work", "body": "Which database should I use?"},
    "interruption-level": "time-sensitive",
    "sound": "default",
    "thread-id": "block:<uuid>",
    "category": "AGENT_BLOCKED_ACT"
  },
  "server": "https://my-mac-rex.example.ts.net",
  "session_id": "session:<uuid>",
  "window_id": "window:<uuid>",
  "block_id": "block:<uuid>",
  "record": "claude",
  "fp": "d110a7daf17e741b",
  "at": "2026-12-26T10:00:00.123456Z"
}
```

- `server` is the server's Tailscale HTTPS URL, as entered in the app's server list.
- `window_id` is left out when the block isn't in a window.
- Title is `<agent> · <tab>`, subtitle is the session when it differs from the tab.
- A collapse id is set for agent pushes (`collapse_id` in the gateway request, which becomes
  `apns-collapse-id`), so a later state of the same block replaces the earlier notification.
- The time-sensitive level needs the Time Sensitive Notifications capability in the app.
- `record` and `fp` name the wait a question is about, so the app can answer it from the
  notification with Enter or Interrupt (docs/notifications.md, Answering from a notification).
  `record` is the id of the status record that reports it. `fp` is the wait's fingerprint
  (`policy::fingerprint`): FNV-1a, 64 bits, as 16 hex characters, over the record's `state`,
  `kind` and `msg` as Rex gave them, not trimmed as the push's words are, with a missing
  value apart from an empty one. The app makes the same from the record it reads before it
  types (`ActionGuard.fingerprint`), and types only when the two are equal;
  `fixtures/fingerprints.json` holds the cases both are tested against.
- `at` (from 0.10.0) names the newest report of that wait: the record's `updated_at`, the time
  Rex took the report, as Rex wrote it. The fingerprint is the same when an agent asks the same
  words again; `at` is not, so an old notification can't answer the newer question. It is text
  to compare, never read as a time.
  - An older Rex gives no `updated_at`: the question goes without `at` and keeps its actions,
    checked by its words alone. One that is there but not in the form the gateway takes
    (`policy::is_report_time`, the rule of `Gateway/src/validate.ts`) can't be sent as it is, so
    that question goes as `AGENT_BLOCKED`, without actions.
  - An agent may report the same wait again. A question that has not left yet (its names are
    being looked up, the debounce window, a desk, a retry) takes over the time of each such
    report (`PushPolicy::retell`, `Holds::retold`). It never takes the time of a new wait with
    the same words: `PushPolicy` counts the waits. A question of `parked.json` is counted anew
    at a restart, before anything asked since. If the first report of its record then has its
    words and its fingerprint, that is taken for the same wait.
  - A report that comes after the push left sends nothing, since a second push would be noise.
    The notification then names an earlier report than the pane shows, and the app refuses a
    tap on it as changed, though it is the same wait: open the pane to answer.
  - It is never logged, in a dry run either.
- A question carries the three with the category `AGENT_BLOCKED_ACT`, and only when it
  can name its wait: the record's state is exactly `blocked`, and its id is at
  most 128 bytes and written as an identifier (ASCII letters, digits and `. _ : -`). The id
  is the reporting program's own and goes into the push as it is, so one that could be text
  is not sent; `fp` is a hash. Beside its title and body a push carries none of the
  record's words. Any other question is `AGENT_BLOCKED` with
  no `record`, `fp` or `at`, as every question was before 0.6.0, and the app shows no action
  on it. A question held at a desk, or sent at the end of the debounce window, goes with its
  own wait; one that 0.5.0 parked has none.
- A pane's root record has an empty id, which alone tells no two questions apart. Its question
  goes with `fp` and `at` and without `record`, and only to a phone that registered with
  `push_version` 2 or more (step 3). Without an `at`, or to an older app, it is `AGENT_BLOCKED`.
- A finish (`done` or `error`) carries them with the category `AGENT_DONE_ACT` (from 0.11.0), so the
  app can offer Reply: `fp` and `at` always, `record` unless the record has no id. The same rules
  hold for the id, and `at` is a must: agents finish with the same words again and again. Only a
  phone that registered with `push_version` 3 or more gets it. Any other phone gets `AGENT_DONE`
  with none of the three, at the same moments as before 0.11.0.
  - Right before it leaves, Rex is asked for the pane's status, as for a question (Desk presence,
    "Rex has the last word"), for 3 s at most. The phones below 3
    are sent to first, so none of them waits for that. An agent that went on, or a question the
    same pane asked since: nothing is sent. The same finish told again with other words or another
    time: `AGENT_DONE`, since the push would name what it does not show. No answer, or the record is gone: `AGENT_DONE` too. A finish is never held or tried again.
- A gateway refuses a push with a field it doesn't know (`400`). A finish then goes once more as
  `AGENT_DONE`, without the three, unless Rex, asked again, says that the agent went on. A question
  goes once more without `at`, which keeps the actions but leaves it checked by its words alone (a
  record without an id loses its actions then, and this is its last request). If
  that is refused too, or there was no `at`, it goes once more as `AGENT_BLOCKED` without
  `record` and `fp`, so the phone still gets the question, with no actions. Each of the two is
  said in the log once per run. A question that names an open request (step 13) goes once more without
  it before all that. So one send is at most four requests, one after the other,
  and this is the only case in which a push is sent again at once; any other answer stands, and
  so does the last request's.
- A phone that asked for it (`private`, step 5) gets every push in these words, whatever its
  `push_version`: title `Pteron`, no subtitle, and the body `An agent needs you.`, `An agent finished.`
  (an error too), `A program sent a notification.` or, for a test, `Test notification.`, which
  names no computer. The category is `AGENT_BLOCKED`, `AGENT_DONE` or `NOTICE`, without `record`,
  `fp` and `at`, so there is no action on a question nobody could read. Level, sound, thread,
  collapse id and the ids that open the pane are as ever (`PushMessage::private`).
- The payload is at most 4096 bytes, Apple's limit. The title is cut to 120 characters and
  the body to 1000; a body that would still take the payload over the limit (wide
  characters, or ones JSON escapes) is cut further, and no other field is.
- The app registers the categories `AGENT_BLOCKED`, `AGENT_BLOCKED_ACT`, `AGENT_DONE` and
  `NOTICE`; only `AGENT_BLOCKED_ACT` has actions. One that sends `push_version` 3 registers
  `AGENT_DONE_ACT` too, one that sends 4 `AGENT_CHOICE` and `AGENT_PICK` (step 13), and one that
  sends 5 `ROOT_REQUEST` (step 14). `AGENT_CHOICE` goes only to one that sends 6.

### 8. Open a port in the phone's browsers (`port_share`, from 0.7.0)

The app shows a dev server's page inside itself through a Rex tunnel, which ends when the app
leaves the screen. For a page any browser on the phone can open, it asks Beacon for a share.

`action: "port_share"`, args:

```json
{"block": "block:12", "port": 3000, "phone_ip": "100.64.0.2"}
```

- `port`: the port the dev server listens on, on this computer: 80, or 1024 to 65535.
- `phone_ip`: the phone's own Tailscale address, IPv4 or IPv6, as the phone reads it from its
  Tailscale interface. It is the only address that may connect. An IPv4 address written as
  an IPv6 one (`::ffff:100.64.0.2`) is the IPv4 address.
- `block`: the pane the server runs in (optional). Beacon uses it only to follow Rex's events
  about that pane.

Result:

```json
{"url": "http://desk.example.ts.net:3000", "ip_url": "http://100.64.0.1:3000",
 "port": 3000, "same_port": true, "idle_seconds": 1800, "waiting_seconds": 600}
```

- `url` is what to open: the computer's MagicDNS name when its tailnet gives names, else its
  Tailscale address (then `url` equals `ip_url`). `ip_url` always names the address, for a
  phone that can't look the name up. An IPv6 address is in brackets.
- `port` is the port the share listens on. On a Mac it is the dev server's own number when
  nothing else has it on the Tailscale address (`same_port: true`), else one the system
  picked. A server that listens on every address of the computer (`0.0.0.0`, `[::]`) holds
  its number there too, so its share gets another one. On Linux it is always one the system
  picked: there a share on the server's number would keep a server that later asks for that
  number on every address from starting. (On a Mac such a server still starts, and each
  keeps its own address.)
- Asking again for a port that is shared returns the same addresses and starts its idle time
  over. The same phone asking from another address gets a new share in the old one's place.
  Requests are settled one at a time, so two at once for the same port make one share.

Errors, each with a plain sentence as `message`:

| `code` | When |
|---|---|
| `not_supported` | A Beacon before 0.7.0: it has no such action. Hide "Open in Browser". |
| `refused` | The Rex server did not identify the caller; or the port is below 1024 and not 80; or it is a usual port of something that is no page for a phone (2181, 2375, 3306, 5432, 5672, 6379, 8001, 8384, 9092, 9222 to 9239, 11211, 11434, 27017); or what listens on it is not a process of the user Beacon runs as. |
| `not_your_phone` | Tailscale does not say that `phone_ip` is a device of the same tailnet user as this computer: it is another user's, a tagged device, an address it does not know, or it did not answer. A computer that is itself a tagged device answers this for every phone. |
| `not_registered` | The caller's phone has no registration here that the caller's identity made. |
| `bad_request` | `port` is no port number, `phone_ip` is no Tailscale address (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), or `block` is longer than 200 characters. |
| `not_available` | The computer doesn't run the regular Tailscale client, the client is not running, or it has no address of the kind `phone_ip` is. Hide "Open in Browser" for this computer. |
| `not_listening` | Nothing listens on `localhost:<port>` now. |
| `busy` | Eight shares are open. |
| `failed` | The system gave no port to listen on. |

Whose port it is: Beacon asks the system which sockets listen on the port (`lsof -Fptn` on a
Mac, `ss -ltnp` on Linux), reads each process named, and keeps the loopback addresses where
it runs as the user Beacon runs as: `127.0.0.1` for an IPv4 socket, `::1` for an IPv6 one.
Both tools name only that user's processes, so a port of another user or of the system has
no listener as far as a share goes. A share connects only to the addresses kept. It asks
again whose the port is when a connection there finds nothing, when Rex says the port left
its pane, and once a minute while it is in use (at most every 2 s); a port that another
user's process holds by then gets no connection, and the phone the waiting page. Between two
of those looks a share relies on the last one.

Whose phone it is: before a new share is made, Beacon runs `tailscale whois --json
<phone_ip>` and reads `Node.User`, `Node.Tags` and `UserProfile.ID`. The two ids have to
agree with each other and with `Self.UserID` of this computer's own status, and neither
device may be tagged (`Tags` absent, `null` or empty means untagged). The ids are read as
whole numbers, exactly. A client that gives no answer to this in time makes the answer
`not_available`, not `not_your_phone`.

How Beacon reads Tailscale: it runs the client's own command line, `tailscale status --json
--peers=false`, as the user it runs as, with a 5 s limit, once per `port_share`. It looks for
the command line at fixed full paths, in this order, and runs the first that passes. No
`PATH` is searched. A path passes when the file can be run and only root, Beacon's own user
or the computer's administrators can change it or put another in its place: the file and
every folder on the way to it belong to root or to that user, none can be written to by
everyone, and none by its group unless the group is macOS's `admin` (whose members can act
as root; the system itself makes `/Applications` writable by it). On Linux no group may.
The path is followed name by name, links too (at most 32), and every folder a name is
looked up in on the way is held to this: the folder a link is in, the folders its target
leads through, the folders the file is really in. What Beacon then runs is the file itself
by the path it checked, with no link left in it, not the name it started from. A path that
does not pass is skipped for the next. On a Mac every command is run with
`TAILSCALE_BE_CLI=1` added to Beacon's own environment: the Tailscale app's program is the
app and the command line in one, and without a terminal, which a background service does not
have, that variable is what makes it answer as the command line.

| System | Paths, in order |
|---|---|
| macOS | `/Applications/Tailscale.app/Contents/MacOS/Tailscale` (the app's own program, which is the command line too), `/opt/homebrew/bin/tailscale`, `/usr/local/bin/tailscale` |
| Linux | `/usr/bin/tailscale`, `/usr/sbin/tailscale`, `/usr/local/bin/tailscale` |

When none passes, or the one that does gives no answer to either question in time, the
answer is `not_available`. A default Homebrew has its folders owned by the user with group
`admin` (`/opt/homebrew/bin` on Apple silicon, `/usr/local/bin` on Intel), so its link passes
on a Mac; a folder there that everyone or another group can write to does not. NixOS has
no path in the list: its `tailscale` leads into `/nix/store`, which the build group can
write to, so the rule would refuse it, and `port_share` answers `not_available` there.

From the status it reads `BackendState` (must be `Running`),
`Self.TailscaleIPs` (only addresses in Tailscale's two ranges count), `Self.DNSName`,
`Self.HostName`, `Self.UserID`, `Self.Tags` and `CurrentTailnet.MagicDNSEnabled`. Nothing is changed and no other device
is listed. Without that answer there is no share: no address is taken from the network
interfaces, because an address in `100.64.0.0/10` on another network is not a tailnet.

What a share is:

- **One listener, on the computer's Tailscale address only**, never on a LAN or public
  address or on every address. It is made without address reuse, so it never takes a port
  from a program that has it.
- **For one phone.** A connection from any address but `phone_ip` is closed before a byte is
  read, and reaches nothing.
- **HTTP only, to one loopback port.** Each connection is piped to `127.0.0.1:<port>` or
  `[::1]:<port>` (the one that answered last is tried first; the share never connects to
  itself). What is not an HTTP/1.x request is answered `400` by the share and reaches
  nothing; a head over 32 KB or 100 header lines gets `431`. Also `400`: `CONNECT`, a first
  line that names anything but a path (`GET http://…`, `OPTIONS *`), and `Transfer-Encoding`
  in HTTP/1.0.
- **The dev server sees a local visitor.** Dev servers turn away a request for a name they
  don't know (Vite's `server.allowedHosts`, Next.js's `allowedDevOrigins`,
  webpack-dev-server), so the share rewrites the head of each request and answer, and only
  the head:

  | Direction | Header | Becomes |
  |---|---|---|
  | request | `Host` | `localhost:<port>` |
  | request | `Origin`, `Referer` | `http://localhost:<port>…` when they name the shared address (by name or by address) |
  | answer | `Location`, `Access-Control-Allow-Origin` | the shared address, as the browser asked for it, when they name `localhost`, `127.0.0.1` or `[::1]` with the port |
  | answer | `Set-Cookie` | loses a `Domain` of `localhost`, `127.0.0.1` or `::1`, so the cookie belongs to the host the browser is on |
  | answer | `X-Pteron-Waiting` | taken out (see the waiting page) |

  A dev server's host check is also what keeps a page of another site from reading it
  through a name that site points at the computer. The share keeps that check in the
  server's place: a request whose `Host` is not the share's own (the computer's MagicDNS
  name, that name's first part, or the Tailscale address, each with the share's port) is
  answered `421` and passed nowhere. An `Origin` from elsewhere stays as it is, so a server
  that checks origins still sees it.

  Every other header and every body passes as it came. Bodies are streamed, never held
  whole: by `Content-Length`, in chunks (sizes, extensions and trailers untouched), or until
  the server closes (an event stream). A request whose body has two ends (`Content-Length`
  with `Transfer-Encoding`, two different lengths) is answered `400`. Chunk sizes are read
  strictly (hex digits, then an extension or the line's end; no spaces): a body that is not
  written so ends the connection, with a `400` when nothing has been answered on it yet.
- **WebSockets pass.** After a `101` answer to a request that asked to change protocols,
  both directions carry every byte untouched, so live reload works. A `101` nobody asked for
  ends the connection and is not passed on.
- **Limits.** Eight shares at once, whoever asked; 32 connections per share and 64 for all
  shares together (one more is closed at once); 64 requests waiting for their answer on one
  connection.
- **Quiet connections.** A connection has 30 s to send its first request, and is closed
  after 30 s between two requests with nothing asked and nothing being answered. One that
  waits for an answer, receives one (an event stream) or carries a WebSocket is in use and
  stays. Every connection is probed by the system after 60 s of silence, every 10 s, and
  ends after three probes without an answer, so a phone that vanished holds nothing for
  longer than about a minute and a half.

When a share ends. Its listener and all its connections close:

- 30 minutes after its last connection closed (`idle_seconds`). A connection in use keeps
  it; the probes above end one whose phone vanished.
- 10 minutes after its port stopped listening (`waiting_seconds`), unless it listens again.
- When the phone is no longer registered: it unregistered, the gateway no longer knows it
  (`410`, the second `401`), or `rex-duo-helper forget` removed it. Beacon sees a `forget`
  the next time it reads its registrations, and a share asks again before it takes a
  connection, before it passes on each request and every 30 s on a quiet connection or a
  WebSocket, so a removed phone gets nothing more and its open connections end.
- When Beacon stops. A restarted Beacon has no shares.

**The waiting page.** A share whose dev server stopped does not go at once. Beacon learns
that the port went from Rex (`ports_changed` without the port on a whole list, the pane
closed) or from a connection that finds nothing there; it learns that it is back the
same two ways. Meanwhile every request is answered by the share itself, and the connection
closed:

- status `503`, `Retry-After: 5`, `Cache-Control: no-store`, `X-Pteron-Waiting: 1`;
- for a `GET` that is no WebSocket handshake, a page of about 4 KB with nothing loaded from
  anywhere: the glyph (inline SVG), "Nothing is running on localhost:<port> on <machine>
  right now." and a button "Open Pteron" (`rexduo://open`). It follows the browser's light or
  dark appearance. `<machine>` is the computer's host name as Tailscale has it, shown as text
  (HTML-escaped, cut at 64 characters);
- for every other request the status alone, with no body.

The page's script asks for its own address again every 5 s (`cache: "no-store"`) and reloads
only when the answer no longer carries `X-Pteron-Waiting`. A dev server can't keep the page
there or fake it: the share takes that header out of everything it passes on. The next
request after the port listens again is piped as before.

**Turning it off.** `"port_share": false` in `config.json` turns the port share off on one
computer. Like every field there it is read when Beacon starts, so it takes effect at
Beacon's next start (restart the service, or log out and in); stopping Beacon closes every
share, its connections and its listener. While it is off `port_share` answers
`not_available`, `share_possible` is false without the Tailscale command being run, and
nothing listens. `port_owner` stays on: it opens nothing and only answers a registered
phone. Take the line out, or set it to `true`, and start Beacon again to turn it back on.
The publisher can turn the port share off in every Beacon at once, without a release: the
signed release list names it in `disabled` (Updates has the rules of that field). A Beacon
reads the list at every update check, which is at its start plus up to 10 minutes and then
about every 12 hours (sooner after a check that could not reach the list), and when
`rex-duo-helper update --check` or the app's update button runs one. The check that brings
such a list closes every share with its connections and its listener before it ends; from
then on `port_share` answers `not_available` and `share_possible` is false, at once and
whatever was remembered of Tailscale. A later list with the name taken out turns it back
on at the next check, without a restart. The port share is on only while neither the list
nor this computer's `config.json` turns it off. Beacon also reads the list again when a share is asked for and it has not accepted a
list in the last 10 minutes, before it answers: `port_share` from a registered phone gets
the list and its signature first, puts them through the same checks as any update check
(signature, expiry, version, `signed_at`), obeys what they turn off, and then answers. It
tries that at most once in 10 minutes, whether it got the list or not, so a network that is
down slows one request and not every one; it waits 3 seconds at most, and requests that
come meanwhile wait for the same try. Without an accepted list in that time it goes by
what it kept. This look reads the switch and nothing else: it plans and installs no update,
downloads no program, and leaves the update timer's schedule and its waits after a failed
check as they are. It happens whatever `auto_update` says and in a dry run, since it is a
safety control and no update; a build without an update key can't check a list and does
not ask for one.

How long after the list is published a Beacon obeys it:

| Beacon | At most |
|---|---|
| a share is asked for | 10 minutes (one look in 10 minutes), when the list can be had in 3 seconds |
| shares are open and nothing new is asked | 12.5 hours (one wait between update checks) |
| nothing is open | 12.5 hours; it has nothing to close |
| asleep, or without a way to the list | at its next check or ask after it is back; it keeps what it last knew |
| `"auto_update": false`, a dry run, a development build | at the next ask for a share, or a check that is asked for (`rex-duo-helper update --check`, the app's update button): they have no timer |

`share_possible` goes by what Beacon last knew and starts no look, so it can still say
true for up to those 12.5 hours where the request then answers `not_available`.

```sh
Relay/release.sh --resign --disable port_share             # writes and signs the list; publishes nothing
Relay/release.sh --resign --disable port_share --publish   # the same, and uploads it
Relay/release.sh --resign --enable port_share --publish    # on again
```

Every list `release.sh` writes starts from what the published list turns off. It
downloads that list first (with `gh`; its signature has to verify) and writes `disabled`
with `Relay/release-list.py`:

- `--resign` signs the published list, with `disabled`, `signed_at` and the expiry date
  changed; versions and files stay as they are, so no Beacon updates because of it. Each
  run puts the published list in place of whatever `Relay/dist/release/manifest.json` held,
  so a run without `--publish` to read what would be signed, and then the same command with
  `--publish`, sign the same thing.
- A release carries over what the published list turns off. Only `--enable <name>` takes a
  name out; `--disable <name>` adds one.
- `signed_at` is the time of signing, and at least one second after the published list's.
- The names are checked as Beacon checks them: at most 32, each 1 to 64 small letters,
  digits and `_`. Anything else stops the script before a list is written.

`PUBLISHED_LIST=<file>` names a copy to use in place of the download, for a run that
publishes nothing (`test-install.sh`): its signature has to be in `<file>.sig` and to
verify like the downloaded one's, and a file that is not there is an error.
`PUBLISHED_LIST=none` says nothing is published yet. With `--publish` the list is always the
downloaded one: `PUBLISHED_LIST` is refused there.

### 9. Who holds a port, and how it was started (`port_owner`, from 0.7.0)

Rex's `terminal.ports` names the process that holds a port, but not its parent, its process
group or its arguments. A server started through a wrapper (`npm run dev` starts a shell that
starts `node`) is not the process the pane started, so the app can't tell that Ctrl-C in the
pane would reach it, nor what to type to start it again. `port_owner` says what it needs for
both. It only reports: Beacon signals no process and starts none. It asks Rex nothing, so it
works with every Rex server.

`action: "port_owner"`, args `{"pid": 4242}`, the `pid` of the port's entry in
`terminal.ports`. Without a `pid`, `{"port": 3000}` makes Beacon ask the system which process
listens there (`lsof -nP -iTCP:<port> -sTCP:LISTEN -Fp` on a Mac, `ss -H -ltnp sport = :<port>`
on Linux, the first process listed). `pid` wins when both are there.

Result:

```json
{"pid": 4242, "pgid": 4200, "tty_foreground_pgid": 4200, "foreground": true, "job_members": 1,
 "ancestry": [
   {"pid": 4242, "ppid": 4201, "pgid": 4200, "sid": 900, "group_leader": false, "session_leader": false,
    "name": "node", "path": "/usr/local/bin/node",
    "argv": ["node", "/app/node_modules/.bin/next", "dev"], "argv_lossy": false, "truncated": false, "cwd": "/app"},
   {"pid": 4200, "ppid": 900, "pgid": 4200, "sid": 900, "group_leader": true, "session_leader": false,
    "name": "npm", "path": "/usr/local/bin/node",
    "argv": ["npm", "run", "dev"], "argv_lossy": false, "truncated": false, "cwd": "/app"},
   {"pid": 900, "ppid": 850, "pgid": 900, "sid": 900, "group_leader": true, "session_leader": true,
    "name": "zsh", "path": "/bin/zsh",
    "argv": ["-zsh"], "argv_lossy": false, "truncated": false, "cwd": "/home/alex"}
 ]}
```

- `pid`, `pgid`: the holder and its process group.
- `tty_foreground_pgid`: the process group in the foreground of the holder's terminal, or
  `null` when it has none. `foreground` is true when that is the holder's own group, which is
  the group a Ctrl-C typed into that terminal reaches.
- `job_members`: how many processes of the holder's process group were started by the
  job's shell, which is the process that started the group's leader. A shell with job
  control starts the stages of a pipeline side by side in one group, so this is 1 for a
  plain command (`npm run dev`: what npm started itself is not counted) and 2 or more for a
  pipeline (`npm run dev | tee log`), which typing the leader's arguments again would not
  bring back. `null` when it can't be said: the leader has ended or is not this user's, its
  parent is pid 1, the group can't be listed, it has more than 1024 processes, or any
  process in it is another user's or ended while it was counted. On Linux the group is found
  by reading `/proc/<pid>/stat` of every process, and with more than 32768 processes it is
  `null`. Only the count is given: nothing else about the other stages. A Beacon that
  does not send the field is to be read as `null`.
- `ancestry`: the holder first, then the process that started it, and so on up. The list
  ends before pid 1, before the first process of another user or one that can't be read, at a
  process already listed, and after 32 entries. Per entry:
  - `pid`, `ppid`, `pgid`, `sid` (the session; 0 when the system does not say);
  - `group_leader` (`pid == pgid`): the job a shell started leads its group. `session_leader`
    (`pid == sid`): the shell a terminal started leads its session;
  - `name` (the last part of `path`) and `path` (the program's file; empty on Linux when it
    can't be read);
  - `argv`: the arguments as an array, the program's own name first, each exactly as it is
    (spaces, quotes and empty arguments included), never joined. `null` when they could not
    be read, when the process ended or was replaced while it was read, and on a Mac when
    they can't be told from the environment (below);
  - `argv_lossy`: true when an argument was not UTF-8. JSON holds text, so such bytes come
    as U+FFFD, and the array is not what was typed;
  - `truncated`: true when the arguments did not fit 8192 bytes or 256 arguments, or ended
    early. `argv` then holds only the whole arguments before the cut;
  - `cwd`: the process's working directory now, or `null`.

Errors: `not_supported` (a Beacon before 0.7.0), `refused` (the server did not identify the
caller), `not_registered` (the caller has no phone registered here), `bad_request` (no `pid`
and no `port`, or one that is no process id above 1 or no port number), `not_available` (no
such process, it belongs to another user, or nothing of this user listens on the port; the
answer is the same for all three).

**Stop.** Offer it when the pane's foreground process (from Rex's `terminal.process`) is in
`ancestry` and has the holder's `pgid`, or is the holder; look again right before sending the
Ctrl-C.

**Restart.** What to type again is the `argv` of the job the pane's shell started: the entry
that is a `group_leader` with the holder's `pgid` and whose parent is the pane's shell. It is
not the holder's own (`node …/next dev`). Refuse when that entry has `argv: null`,
`argv_lossy` or `truncated`, and quote each argument for the shell yourself. What the
arguments can't tell, so a restart may differ from what was typed:

- Variables set in front of the command (`PORT=4000 npm run dev`) are in the environment,
  not in the arguments, and the environment is never read out.
- An alias or a shell function shows as what it ran, a pipeline, `&&` list or subshell as
  its separate processes, and redirections not at all.
- A program started through an interpreter shows the interpreter's arguments: `npm` is
  `node` running a script, so `argv[0]` is what the script called itself and `path` is the
  interpreter.
- A program can write over its own arguments. Node's `process.title = "x"` leaves `["x"]`
  on a Mac; nothing marks that. An `argv[0]` whose last part is not `name`, or a single
  argument with spaces, is a hint and no proof.
- `cwd` is where the process is now, which is not where it was started if it changed
  directory. The shell's own entry has the shell's.
- A process may end, and its id go to another, at any moment after the answer.

**What is kept private.** Arguments can hold secrets (a token in a flag). They are returned
only in this action's result, to the caller, over the Rex connection that carries every
action. Beacon never logs them, writes them to a file, puts them in an error, or sends them
to the push gateway. The environment is never returned: on a Mac the kernel hands it over
in the same block as the arguments (`KERN_PROCARGS2`); Beacon reads only the counted
arguments out of it and wipes the block. The block gives the count of arguments and where
they begin, not where they end. A program that wrote over its arguments and their NULs (a
title set in place) has fewer strings there than the count, and the count then runs on into
the environment and, when that is short, into the NULs behind it. The rule: `argv` is
`null` for the process when either holds.

- A counted string, wherever it stands (the first too), has the form of a variable: it
  begins `NAME=` with the name of capital letters, digits and `_`, not beginning with a
  digit; or it begins `BASH_FUNC_`; or it holds `%%` or, in any case, `:_authtoken` (names
  of variables that are not written in capitals: the functions bash hands on, npm's
  settings).
- The last counted string that is not empty holds an `=`, and it is the first string or has
  empty strings behind it.

`--port=3000` and `cc=clang` are returned. `make CC=clang` and `env A=1 server` are not: a
real argument of that form costs the process its arguments, and with them Restart.

On Linux the kernel keeps the arguments apart from the environment, and `/proc/<pid>/cmdline`
is the arguments. But when a program wrote over the NUL that ends its last argument, the
kernel reads on from there into the environment, which lies right behind: to the next NUL,
and an older kernel to the environment's end. So the first rule is applied to every string
of the file as well (the second has nothing to go by there).

The limit, on both systems: a program that wrote over its own arguments and left no NUL at
their end has the text that follows them glued to its last argument, in one string. When
that string does not match either rule, it is returned, and the text behind the argument
with it. Nothing the kernel gives says where the argument ended.

On a Mac the processes are read from the kernel (`proc_pidinfo`, `proc_pidpath`, `getsid`,
`proc_listpgrppids`, `sysctl kern.procargs2`); on Linux from `/proc/<pid>/stat`, `status`, `cmdline` and the `exe`
and `cwd` links.

### 10. What changed in a pane's git repository (`git_changes`, `git_diff`)

For the app's Changes screen. Both only for a phone registered here, asked by the identity that
registered it, through a Rex server on this computer's own socket: one behind an address says
itself which pane is where, so it gets `no_folder`, and `changes_possible: false`. Beacon reads; it never stages, commits or changes a file.

`git_changes` takes `{"session": …, "block": …, "scope": "uncommitted"}` and lists the files:

```json
{"root": "/Users/a/app", "branch": "fix", "base": {"name": "main"}, "scope": "uncommitted",
 "comparison": "2670ee19e418…", "list": "1e1893b1d193d5b82d95d544e7ba6a10",
 "files": [
   {"path": "logo.png", "kind": "modified", "binary": true, "added": null, "removed": null},
   {"path": "notes.txt", "kind": "new", "added": 2, "removed": 0},
   {"path": "run.sh", "kind": "modified", "added": 0, "removed": 0, "old_mode": "100644", "new_mode": "100755"},
   {"path": "src/b.ts", "old_path": "src/a.ts", "kind": "renamed", "added": 1, "removed": 1},
   {"path": "todo.txt", "kind": "staged_only", "added": 1, "removed": 1}],
 "total": 5, "added": 4, "removed": 2, "next": null, "truncated": false,
 "untracked": true, "submodules": []}
```

`git_diff` takes `root`, `comparison` and `scope` as the list gave them and the `path` (and
`old_path`) of a row:

```json
{"path": "src/b.ts", "old_path": "src/a.ts", "kind": "renamed",
 "old_mode": "100644", "new_mode": "100644", "added": 1, "removed": 1,
 "binary": false, "large": false, "filter": null,
 "patch": "@@ -1,5 +1,5 @@\n const a = 1\n-const b = 2\n+const b = load()\n const c = 3\n const d = 4\n export { a, b, c, d }\n",
 "truncated": false, "inexact": false, "stamp": "50d70d80c87f9c5f12df7f98b5270e62"}
```

The folder is the `cwd` of the pane's foreground process, from Rex's `terminal.process`. Beacon
checks with the system that this process is there, is this user's and is in that folder, since
the Rex server may run on another computer. No other folder is tried: `no_folder`.

The scope `uncommitted` compares the last commit with the files on disk; `branch` compares the
commit where the branch left its base with them. The base is, of `origin/HEAD`, `main`,
`master`, `dev` and `develop` (at `origin` and here, without the current branch), the one with
the fewest commits since. Without commits of its own the branch has no base.

- `comparison` stands for the folder, the last commit, the base and the scope, and for the
  person, the phone and the server that asked. It is signed with a key that each start of Beacon
  makes anew. When one of them is another by the time a file is asked for, the answer is `stale`;
  whose it is and the folder are checked before anything in that folder is touched.
- A list is cut into pages so that a reply fits the server's `limits.max_message_bytes`: `next`
  is the `offset` of the next page, asked for with the same `list`. At most 1,000 files are
  given (`truncated`); `total`, `added` and `removed` count all.
- `kind` is `modified`, `new`, `deleted`, `renamed`, `conflict`, `submodule`, `link`, `type`,
  `staged_only` (staged, while the file on disk is as in the last commit) or `repository`
  (another repository inside this one that git doesn't track, or that is where it tracks a file).
- `added` and `removed` are null when nothing was counted: `binary`, `large` (over 2 MB before or after), a
  `filter` (`lfs` for Git LFS), or more than 2,000 new files. A file with a filter may turn out
  to be unchanged, since the filter is not run. `path_exact: false` marks a name that is not
  UTF-8 or has a control character; it can't be opened.
- `untracked: false`: the rules of what to ignore could not all be read, so new files are left
  out rather than show one the user hides. `submodules` names up to 20 submodules: changes
  inside them are not looked at, nor which commit is checked out there. A submodule has a row
  when another commit of it is staged, or committed on the branch.
- `patch` holds the hunks alone, at most 5,000 lines and 256 KB (`truncated`). Bytes that are
  not UTF-8 become U+FFFD (`inexact`). `stamp` covers the whole diff as git gave it.

Errors: `not_registered`, `bad_request`, `no_folder`, `not_repository`, `not_yours` (another
user's, by git's `safe.directory` rule), `denied` (the system doesn't let Beacon read the
folder), `no_base`, `stale`, `gone` (the file has no such change now), `too_large` (an index over
64 MB, or a list over 16 MB), `busy` (one request at a time), `timed_out` (6 s), `failed`
(its `message` says when files outside the repository or a partial clone are the reason).

**What can run.** A repository can name programs for git to run. None does. In the real
repository Beacon runs only `git config --no-includes` and then `git rev-parse`, which don't read
the index and start no program. `rev-parse` does follow the includes of the config, so Beacon
checks first that those of the repository's own config lead to files inside it. A name that the
repository chose, such as where `origin/HEAD` leads, is given to git only in a fixed form and
where it can't be an option. All else runs on a private git folder in Beacon's state folder
(`changes/`, mode 0700, removed with the request and at every start): a copy of the index, the
ignore rules and attributes, the real objects by reference, and a config that Beacon wrote.

| Could run a program | Stopped by |
| --- | --- |
| `filter.*`, `diff.external`, `diff.*.command`, `diff.*.textconv` | No config of the repository, the user or the system is read; `--no-ext-diff --no-textconv` |
| `core.fsmonitor`, `core.hooksPath`, `.git/hooks` | The private folder has none, and the real index is never read in place |
| `core.pager`, `alias.*` | `--no-pager`; git's own commands can't be aliased |
| Fetching a missing object, `core.sshCommand`, `ext::` addresses, credential helpers | No remote in the config, no lazy fetch, no protocol allowed |
| A submodule's own config | No diff gets to see it. Before the first one, every entry of the copied index that has a folder with a `.git` in its place, be it a submodule's or a file's and whoever owns it, is marked as unchanged on disk, so git doesn't look there |

git itself is one of a few fixed paths (`GIT` in `src/platform`), never found through `PATH`, and
starts with an environment of its own. The test
`a_hostile_repository_runs_nothing_and_is_left_as_it_was` sets all of these traps, checks with
git's own trace that it started no program at all, compares every file of the repository before
and after, and then shows that the user's own git does fall into them.

What this does not protect against: it is not a sandbox. git parses the repository's files with
this user's rights, so a fault in git itself is not contained. And files outside the repository
can be read as rules: the user's own ignore and attributes files, and what `.git/info` links to.
Of borrowed objects Beacon checks the folders, not what a single file in them links to.

A repository that a copy can't stand in for is refused with `failed`: an extension or index
version Beacon doesn't know, replaced objects or grafts, a config value it doesn't know, a
working tree that is not the folder's own (`core.worktree`), objects borrowed from outside both
the repository and the home folder or through a link in a folder of objects, an index that names
a file outside the working tree or is out of order, an attributes file the repository names outside of it, a missing
object, a partial clone when git is too old to be told not to fetch (before 2.45 and the fixes of
May 2024), and an `includeIf` whose file sets a value that matters to a diff. An ignore file that
the repository names outside of it is not read: new files are left out then. The user's unconditional includes count; one the repository's own config
names counts only when its file is inside the repository.

What is kept: nothing. The log says which action was asked and how it ended, never a path, a
branch or a line. The answer goes to the phone over the Rex connection, not through the gateway.

### 11. Keep the computer awake while agents work (`set_keep_awake`, from 0.12.0)

`action: "set_keep_awake"`, `args: {"on": true}`, and `{"on": false}` to stop. Result
`{"on": true|false}`. It is one switch for the computer, off at first. Anyone whose identity has a
phone registered on this Beacon may turn it, and sees it in `helper_status.keep_awake`. It belongs
to whoever switched it on, and goes off when that identity has no phone left here.

| Code | Meaning |
|---|---|
| `bad_request` | `on` is not a boolean. |
| `not_registered` | The caller's identity has no phone registered on this Beacon. |
| `not_available` | This system can't be kept awake (`can` is false), or the Rex server is reached by an address and may be on another computer. Switching off works wherever the server is on this computer. |
| `not_saved` | `awake.json` could not be written. Nothing changed. |

`helper_status.keep_awake`:

- `can`: this system has a way to stay awake (looked up once, when it is first asked for), and has
  not refused the last hold.
- `on`: the switch.
- `holding`: Beacon keeps the computer awake now.
- `why`: `working` (an agent works, or stopped less than 10 minutes ago), `battery` (one does, but
  the computer is not known to run on mains power) or `idle` (none does, or the switch is off).

The rules are in `awake.rs`:

- An agent works while a status record of a pane on this computer says `working`. When it stops,
  the hold goes on for 10 minutes, so the phone can still answer it. A record that is removed, a pane or a
  session that is closed counts no more at once, and neither do its 10 minutes. After a lost connection to Rex the hold goes on
  for a minute, and the agents are read anew when it is back.
- A record without news for 2 hours is asked about in Rex. It counts for 2 hours more when it
  still says `working` and the pane runs something else than its shell; without an answer it does
  not, until it is read again. After 12 hours without news it never counts. Its age is that of its
  report (`updated_at`). One without a time counts from when this Beacon first saw it, and a new
  connection to Rex makes none younger.
- Only on mains power. A battery, a UPS, and a supply that can't be read all count as battery. A
  computer without a battery is on mains. On Linux every supply is looked at, and a battery that
  drains or a UPS counts whatever else is online. The power is read once a minute.
- The hold is a lease of 120 s, renewed every 60 s: the new one is taken before the old one goes,
  so there is no moment without. On a Mac it ends when the computer goes to sleep, and the power is
  read anew when it wakes. It is let go at once when the switch is turned
  off, the last phone goes, or Beacon stops. If Beacon is killed, the system ends it.

| System | Hold |
|---|---|
| macOS | the power assertion `PreventUserIdleSystemSleep`, with a timeout (`pmset -g assertions` lists it) |
| Windows | a power request, `PowerRequestSystemRequired` (`powercfg /requests` lists it) |
| Linux | `systemd-inhibit --what=idle` and `gnome-session-inhibit --inhibit suspend`, whichever of them there is, around a program that ends when Beacon's end of its pipe closes |

Only the sleep of a computer nobody uses is held off. The display still turns off, and a closed
lid, a low battery and a person who chooses Sleep still put the computer to sleep. Not tried yet:
whether GNOME and KDE honor the two programs, and Windows on computers with Modern Standby.
The log says when the switch is turned and when the hold begins and ends, and names no agent.

### 12. The last answer of an agent (`allow_agents`, `revoke_agents`, `last_answer`)

When an agent's turn ends, a phone may ask for the answer it ended with, as text. Beacon reads it
from the end of the file in which the agent keeps its session. It reads the file only then, takes
only the final answer (no thoughts, no tool calls, none of their output), and keeps and logs nothing
of it. While a phone is allowed to ask, Beacon also looks up which file that is, and how long, when a
turn begins and ends. While none is, it looks at nothing.

**Who may ask.** Any program that reaches Rex can call Beacon, and an iPhone's name and device id
are its own word. So someone at the computer allows a phone once, and the phone then proves with a
key of its own that it is the one (`agents/grants.rs`):

1. The app makes 32 random bytes, the code, and runs `rex-duo-helper allow-agents` in a pane, with
   the code in a private file as for `install` (step 2). The code lasts 10 minutes and is used once
   (`agents_code.json`, mode 0600), by a clock that nobody can set. It ends early when Beacon starts
   again.
2. The app makes an Ed25519 key pair, whose private half never leaves the phone, and calls
   `allow_agents` with `{"allow": ["answers"], "key", "seal"}`. `key` is the public half (base64 of
   32 bytes). `seal` is the base64 of HMAC-SHA256, keyed with the code's 32 bytes, over these
   lines joined by `\n`, none at the end: `rexduo-agents-allow-v1`, the names of `allow` joined by
   `,`, `key` as sent, the device id, Beacon's client id, the phone's client id. Result
   `{"allowed": ["answers"]}`.
3. `last_answer` takes `{"session", "block", "record", "at", "signature"}`. `record` is the id of the
   status record that says `done` and `at` its `updated_at`, as Rex wrote it. `signature` is the
   base64 Ed25519 signature over these lines: `rexduo-agents-answer-v1`, Beacon's client id, the
   phone's client id, `session`, `block`, `id:` and `record` (`root` alone when `record` is empty),
   `at`. Result `{"text": "…", "cut": false}`. `cut` is true when the end was left out: the text has
   at most 64 KiB, and fits in one message of the Rex server.

Both client ids are the Rex server's (`client.list`), so a request that another client saw is of no
use to it. `revoke_agents` (no arguments) takes back everything the calling phone was allowed. What
it was allowed is a part of its registration: it ends with that, however it ends, and when the
phone registers with a new push secret. The same registration sent again keeps it. A registration,
its end, `revoke_agents` or another phone's `forget` that comes while Beacon looks at the code of an
`allow_agents` ends that with `not_allowed`. A tagged device of the tailnet can't be allowed.

| Code | Meaning |
|---|---|
| `bad_request` | An argument is missing or wrong. |
| `not_registered` | The caller is no iPhone registered with this Beacon by this identity. |
| `not_allowed` | `allow_agents`: the seal was not made with a code from this computer that is still good, or the registration changed meanwhile. `last_answer`: this phone was not allowed, or the signature is not its key's. Both: a tagged device. |
| `not_supported` | Beacon can't read this agent's answers, or not through this Rex server (API revision 24 or later, except for Qwen Code). |
| `not_available` | There is no answer that is certain to be this turn's: open the pane. Also for a Rex server behind an address. |
| `busy` | Another answer is being read. |
| `not_saved` | `devices.json` could not be written: what the phone was allowed is as it was. |

**When there is an answer.** Never on a guess (`agents/mod.rs`). All of this has to hold:

- Beacon itself heard Rex tell of the turn's start (`working`) and of its end (`done` at `at`),
  each within 2 seconds, without a lost connection in between, and the record still says the same.
  Before the start it had heard, on this connection, that the agent was at rest: any state but
  `working` and `blocked`. Otherwise the turn may have begun long before.
- The process that Rex names for the record is this user's and runs in that pane on this computer.
- That process says which session it has open: in its resume record (OSC 7577,
  `program_resume_records`, API revision 24; one that Rex only worked out does not count), or in a
  note of its own that names the process by its id and its start: Qwen Code's
  `<session>.runtime.json`, and on Linux Claude Code's `~/.claude/sessions/<pid>.json` where Rex has
  no record of that process.
- The process (its id and its start as the system keeps it), its session and the session's file are
  taken down when the turn begins. They are the same when it ends, and before and after the file is
  read. So is what names the session: Rex's record or the note. The file may be missing when the turn
  begins: an agent makes it with the first message.
- The process started before the turn began, by more than the system's resolution of such times.
- The turn began after this phone was allowed. That time is kept in memory only: after Beacon starts,
  or reads `devices.json` again because `forget` changed it or a write failed, it is that moment.
- No other agent that Beacon saw at work had the same session open at any time since the turn
  began, also when it is gone. One of the same kind in another pane whose session can't be told (it
  could not be looked up, or began before any phone was allowed) counts as one that had.
- The session has exactly one file, in the agent's usual folder (Qwen Code: beside its note). It is
  a regular file of this user, and neither it nor a folder on the way is a link. (The agent's own
  folder may be one.) A folder that can't be read, or a search that takes too long, ends it. The
  time is looked at before each folder, name and file.
- The newest turn in the file ended well. Its answer was written after the file was measured at the
  turn's start, in the turn, and at most 5 seconds before its end. A row Beacon doesn't know,
  damaged, half written, of a helper agent or of another session ends the search. Only the last
  2 MiB are read.
- The computer's clock was not set by more than 2 seconds since the turn began. Beacon compares it
  with the clock that counts from the system's start. After it was set back by any time, no turn
  counts until it is where it was.
- After the file is read, the record, the registration and what the phone was allowed are as before.

So there is no answer for a turn that began before the phone was allowed, before Beacon started or
before its connection to Rex did: the next whole turn has one, once Beacon has heard an agent end.

| Agent | `app` | Its files | Systems |
|---|---|---|---|
| Claude Code | `claude-code`, `claude` | `~/.claude/projects/*/<session>.jsonl` | all; macOS and Windows only with Rex's hook |
| Codex | `codex` | `~/.codex/sessions/*/*/*/rollout-*-<session>.jsonl` | macOS, Linux (it tells Rex of no session on Windows) |
| Pi | `pi` | `~/.pi/agent/sessions/*/*_<session>.jsonl` | all |
| Qwen Code | `qwen-code` | `~/.qwen/projects/*/chats/<session>.jsonl` | Linux (elsewhere its note leaves out when the process started, so an earlier one with the same id can't be ruled out) |

Claude Code tells Rex nothing of its session. A hook does, which `rex skill setup` writes into its
settings. Without it there is only Claude Code's own note, and only Linux's is known to say when the
process started, so on macOS and Windows there is no answer then.

Codex tells Rex of a new session at the end of its first turn, and Pi once the model's first reply is
there. So the first turn of a new session has no answer, also after `/new`; that of a resumed one
has. With full access (`sandbox_mode = "danger-full-access"`, or `--yolo`) Codex 0.180.0 tells Rex
of no session at all, so it has no answers.

`fixtures/records.json` has what one real release of each agent told Rex and wrote in a turn with a
tool call, on Linux: all names, fields and rows, no texts. The tests read it. Record it again when an
agent changes its form.

An agent with its folder elsewhere (`CLAUDE_CONFIG_DIR`, `CODEX_HOME` and the like) gets
`not_available`. The formats of Codex, Pi and Qwen Code are in their source. Claude Code's is not
documented, so an update of it may end its answers until Beacon follows. OpenCode tells of a
finished turn only with an experiment switched on, Crush keeps its sessions in a database, and the
others keep no session that can be tied to a pane without a hook.

### 13. What an agent asks (`choices`, `choice_answer`)

A phone that was allowed to may see the request an agent waits with, a permission or questions, and
give one of the agent's own answers to that one request. Nothing is typed into the pane. Beacon
offers only what it got from the agent itself together with a way to answer that request alone;
anything else is answered in the pane.

**Who may.** `allow_agents` (step 12) takes two more names in `allow`: `choices`, and with it
`hooks`. The list replaces what the phone was allowed before, so it names all that is wanted; the seal
covers it as it is sent. `hooks` without `choices` is `bad_request`. Each name counts for the phone it was
given to: a request that came by a hook is shown to, told to and answered by a phone with `hooks` only.
What a phone may do is read again when it answers, and right before each request to the gateway.

| Agent | `app` | How Beacon gets the request | Systems |
|---|---|---|---|
| Codex | `codex` | from Codex's own background service (`agents/codex.rs`), with `choices` alone | macOS, Linux |
| Claude Code | `claude-code`, `claude` | a hook, with `hooks` | all |
| Qwen Code | `qwen-code` | a hook, with `hooks`; only a command, and only from a notification that shows it whole | Linux |

`helper_status` carries `agents` for the caller's phone: `allowed` (the names it was allowed),
`answers` (step 12), `choices` (the `app` names whose requests the app on this phone can answer now) and `hooks`,
an object with the agents here that need a hook for that (`claude-code`) and whether it is there. Qwen Code is in
neither, since the app can't answer it, only a notification can.
`allow_agents`, `revoke_agents` and `unregister_push` may answer with `hooks_left`, an object with a
sentence for each agent whose settings could not be changed; everything else was done.

`choices` takes `{"session", "block", "signature"}` or `{"ask", "signature"}` and answers
`{"choices": [Choice]}`, the oldest first, empty when nothing is open. The signature is made as for
`last_answer`, over `rexduo-agents-choices-v1`, Beacon's client id, the phone's client id, and then
`pane:` and the session, and the block; or `ask:` and the id.

```
{"id": "<16 hex>", "agent": "codex", "session", "block", "kind": "permission" | "question",
 "title", "summary": {"text", "findings": [{"name", "text"}]}, "notice",
 "details": [{"name", "text"}], "whole": true,
 "decisions": [{"id": "d0", "label", "role": "allow" | "allow_always" | "deny"}],
 "questions": [{"id": "q0", "header", "text", "multiple", "other", "options": [{"id": "o0", "label", "description"}]}],
 "asked_at"}
```

A detail's `name` is `command`, `folder`, `file`, `host`, `change` (lines that go and come, marked `-` and
`+`), `input` (any other part of what the agent wants to do, as text) or `reason` (what the agent says of
its request). A `command` is there exactly as the agent gave it, also with the shell that Codex starts it
with; only the line above the request looks through that. The text of a new or deleted file ends with an
empty marked line when the file ends with a line break. `whole` is false when something of the request
is not in it, as with a field Beacon doesn't know: then there is no allowing decision and no
question can be answered. Characters that hide or turn text are written out (`‹U+202E›`). A permission has
`decisions` and no `questions`, a question the other way round.

`choice_answer` takes `{"id", "action_id", "answer", "signature"}`. `answer` is a string of JSON:
`{"decision": "d0"}`, or `{"answers": [{"question": "q0", "options": ["o1"], "text": null}]}` with
every question once, and `text` only where `other` is true. `action_id` is 32 hex digits the phone
makes for this tap. The signature is over `rexduo-agents-choice-answer-v1`, both client ids as above,
`id`, `action_id` and the SHA-256 of `answer` in lowercase hex. The answer is `{"result"}`:

| `result` | Meaning |
|---|---|
| `sent` | The agent was given it. Where someone answered at the computer in the same moment, theirs may have counted. |
| `ended` | The request was over, or the id isn't known. Nothing was sent. |
| `unsure` | It left, and Beacon could not tell what came of it. Look in the pane; it is never sent again. |

A request's id is used up before the answer leaves, and ends with Beacon. The same `action_id` again
gets the first result and sends nothing. The error codes are those of step 12; `bad_request` means
that the answer doesn't fit the request, which stays open.

**The line above a request** (`agents/explain.rs`). `summary`, of a permission only, is Beacon's own: `text`
says in plain words what is asked for, and `findings` what Beacon recognized, those that need the app first.
Fixed rules (`agents/explain/rules.rs`) read the command itself. A rule knows a program and each flag it may
have; anything else has no rule, and the line is "Run a command". A line never says what will come of a
command, that it does no harm, or that something wasn't found. What the agent says has no part in it. The
reader takes a strict part of the shell's language, runs nothing, reads no file, and stops at 8 KB.
`fixtures/explain.json` has requests with their lines, and commands that must have none.

The findings are looked for in every command, also one without a rule: past variables, `env`, `sudo` and the
like with their flags, and past the flags that a program such as `git` has before its command. Where that
can't be followed, as with a flag Beacon doesn't know or a command in quotes, a word that a finding looks for
is enough. So a command that only names such a word can have the finding too.

| Finding | When | Allowed from a notification |
|---|---|---|
| `admin` | `sudo`, `sudoedit`, `doas`, `su`, `runas`, `pkexec`, wherever a program can stand | no |
| `internet_code` | a download or a cloned project goes into a shell or an interpreter, also by way of a file | no |
| `deletes_outside` | a delete that leaves the folder, or takes all of it or `.git`, or whose place isn't known | no |
| `rewrites` | a push that forces or deletes | no |
| `unlimited` | the agent asks to run without its sandbox or with more permissions | no |
| `unclear` | substitutions, a shell in a shell, several lines, hidden characters, long gaps, over 8 KB, PowerShell | no |
| `deletes`, `installs`, `sends` | only where the line doesn't say so itself | yes |
| `outside` | a file outside the folder is written or changed | yes |

Paths are compared as text, and links are not followed.

**The push.** A question's push names the request in `ask` when the phone was allowed `choices` and
registered with `push_version` 4. `AGENT_CHOICE`, from `push_version` 6 on, shows a permission whole, and the app
offers Allow Once and Deny on it. A phone with 4 or 5 gets `AGENT_PICK` in its place. Its text is `notice`: the line,
each file, command, host and change, `In` and the folder,
and every other input as `name: value`. `reason` is not in it. There is a `notice` only for a request that is
`whole`, with exactly one decision that allows it once and one that denies it, no finding that needs the
app, a line that names the tool, no line break but between the lines of a change, no gap of 8 blanks, and
room for all of it in 6 lines of 26 columns and also in 4 lines of 46. A column is the width of a digit: capitals, m, w,
`@`, `%`, `&` and everything that isn't ASCII count 2, and a text with a character whose size isn't
known (an emoji, a mark over a letter) has no `notice`. Nor has one with more than 20 columns between two places
where a line can break (a blank, `/`, `-`): iOS would put a hyphen into that word. The title of such a push is cut
to 22 columns and its subtitle to 20, and `…` stands where one was cut and where a character of unknown
size was. A phone that is upright and one on its side were measured to show all of that whole
([docs/agent-choices.md](../docs/agent-choices.md), What a notification shows whole). The blanks between the mark of a changed line and its text are the code's
indentation and may be up to 31, the mark's own with them: with spaces the text still begins on the first
line that is shown of it, and nested code could else never be allowed from a notification. A gap further on in the line
counts from 8. It is pushed only while no other request is open in the pane, which is looked at again right
before each request to the gateway, and it is never cut. **The command is then in the push**, which passes through the gateway
and Apple. Any other permission is `AGENT_PICK` with fixed words for its kind ("Wants to run a command. Open to
read it."), and a question `AGENT_PICK` with the text it has without this. A phone that wants no names and words
gets `AGENT_PICK` with the usual neutral ones. Before the app answers from a notification it asks for the
request by its id and compares `notice` with the text it shows. Neither carries `record`, `fp` or `at`. A gateway that doesn't
know them answers 400, and the push goes once more as today's.

`opens` is `pane` in the push of a request that only the notification's buttons can answer (Qwen Code, below): a
tap opens its pane, where the dialog is by then. Such a push goes out as `AGENT_CHOICE` or not at all, also when a
phone wants no names and words, registered with a `push_version` below 6, or the gateway doesn't know it.

**Codex.** Codex keeps its threads in one service of the user's
(`~/.codex/app-server-control/app-server-control.sock`). When the pane's status says `blocked`, Beacon
joins the thread that Rex's resume record names for the pane's process, if it is loaded, and is sent what
is open in it. It stays only while something is, and leaves with `thread/unsubscribe`. The request to change
files names no changes; Beacon takes them from the item it belongs to, which the service sends before it, also
to one that joins later. Without the item the request is not whole, and once the item is changed it is over. The prompt in the
pane stays usable. The service says when a request is settled, whoever did it. So there is nothing in a new
session's first turn, with full access or with `--no-daemon`: Rex knows no session then, or the service
has no such thread. Codex's only no ends its turn, so that decision is called Deny and Stop. A question
marked secret is never offered.

**Hooks.** Claude Code and Qwen Code run the entry that Beacon adds to `PermissionRequest` in
`~/.claude/settings.json` or `~/.qwen/settings.json` when they are about to ask (`agents/hooks.rs`). It
runs `rex-duo-helper agent-event <agent>`, which passes on what the agent gave it to the running Beacon
(`agents.sock` in the state folder, mode 0600; a named pipe of this user's on Windows) and prints the
answer. With no Beacon, a slow one or any fault it prints nothing and ends with 0, and the agent asks as
it does without a hook.

- Only that entry is written. The rest of the file keeps its bytes, and its rights stay. A file that
  isn't plain JSON, that would be over 4 MiB with the entry, or a link out of the home folder, is left alone, and the reply says so. No copy
  of the file is made.
- `hooks.json` in the state folder notes the entry before the file is changed, so an edit that was cut
  short is finished at the next start. An entry the person took out stays out until a phone is allowed
  again, also after an uninstall and a new install.
- It is taken out when no phone is allowed `hooks` any more, however that ends, and by `uninstall`. The
  removal script asks the running Beacon for it (`hooks_off`), since on Linux it runs nothing that is
  installed. What was made for the entry goes with it: the file is then what it was, byte for byte.
- A removal that can't take it out, for example on Linux when Beacon doesn't run, ends with 15 and
  names the settings file. It deletes the rest of the state folder and leaves `hooks.json`, by which the
  next install takes the entry out. Once the entry is gone, the same removal goes through. Where the entry is, the
  scripts read in `hooks.json` alone, which has the file that was changed also when a link led to it. A note they
  can't read whole counts as one whose entry is still there, and is named in the file's place.
- A hook is heard only from a process that the pane's agent started, and only when Rex or the agent's own
  note names its session and neither names another. One without a session is not heard.
- Any program that the agent runs is such a process too, so it can ask in the agent's name. All it gets is
  the answer to what it asked itself.
- 16 hooks are held at once; one more gets no answer, and the agent asks as without a hook. No hook runs
  longer than the time in its entry, whatever Beacon does. An answer that comes after a hook's time is not passed on.
- When the last phone with `hooks` loses it, what came by a hook is over at once.
- A permission is answered with yes or no and nothing more: no rule, no mode, no changed input.

Claude Code shows its dialog while the hook runs, and whichever answers first counts. The hook waits for up
to an hour, and ends when the pane's status moves on. Of several requests at once Claude Code asks one after
the other. Of its hooks the one that came last counts, and an older one ends without a word. Plans (`ExitPlanMode`) are answered in the pane.

Qwen Code shows nothing until its hook ended. So Beacon holds it only when nobody can be looking and a
phone was told: no Rex app is connected but a phone's that isn't in front or, on this computer, one at a
desk that is known to be empty, no other client is attached to the session, and nobody at another desk
holds the push. It looks again every 2 seconds, and lets go after 50 at most; then the dialog comes, and with it
the usual push in the place of the first. The app in front lets go of it too, so the app can never answer, only
Deny and Allow Once on the notification can. What has no `notice` (a risky or long command) and every tool but
`run_shell_command` is therefore not held at all, and neither is a command when no phone can get the notification with its
buttons (it wants no names and words, for one): the dialog comes at once, with the usual push. For a request that Beacon
let go for what it is, that push is `AGENT_BLOCKED`, without `record`, `fp` and `at`: Enter would allow it, and the push
doesn't show what. Beacon ties that to the pane's first `blocked` report within 10 seconds and forgets it with the
next report that says something else (`Choices::leave`). In its `auto` mode, where a hook's yes doesn't count, and
for its questions, it is never held.

Tried with Codex 0.180.0, Claude Code 2.1.358 and Qwen Code 0.33.1 on Linux with Rex 1.0.1. In those
Claude Code's note named the hook's session in a new session, after `/clear` and after `--resume`. Not tried with real
agents on macOS and Windows.

### 14. Root commands (`root_ask`, `root_answer`, `root_pair`)

A program of the user's asks for a command to run as root with `pteron-sudo`, and the phone that the
computer's root program is paired with approves it (`Root/`). Beacon carries their messages
(`src/relay/root.rs`). What the computer says is sealed for the phone, and what the phone approves is signed;
the root program checks all of it itself. So Beacon only looks after who comes, how much and how often.

**Where.** On Linux with systemd, on x86_64 and aarch64. Elsewhere there is no socket, the actions are not
offered and answer `not_supported`, and `helper_status` has no `root`. A dry run on the usual state folder
has none of it either.

**The socket** is `root.sock` in the state folder, for this user alone (mode 0600, and the caller's user is
checked). The root program looks for it in `~/.local/state/rex-duo-helper` alone. A Beacon that was started
with another `XDG_STATE_HOME` has it elsewhere and carries nothing: `pteron-root pair` then says to start
Beacon without it. A message is a length (`u32`, big end first, 1 to 8274, of what follows), a type (1 byte) and a
body:

| Type | From the program | From Beacon |
|---|---|---|
| 1 | a command waits; the body is the number `pteron-sudo` shows (4 bytes) | the phone was told |
| 2 | a pairing begins; no body | no phone can be asked, or another program waits already |
| 3 | the answer to the phone's message | a message of the phone, 2 to 200 bytes |

One program waits at a time, a command for 2 minutes and a pairing for 17 at most; the root program has
shorter limits of its own. It has 5 seconds to say what it wants. Four are heard at once. Anything else
than the above ends its connection.

**The actions** take `{"message"}` and answer `{"message"}`, both base64url without padding. The answer is
at most 8273 bytes and may be empty. Beacon reads one byte of the phone's message, the second, which is its
number, and refuses one that doesn't belong to the action:

| Action | Numbers | Who may |
|---|---|---|
| `root_ask` | 1 | the paired phone, or either of two (below) |
| `root_answer` | 2, 3 | the same |
| `root_pair` | 4 to 7 | any phone registered here, until one has sent 5; then that one alone |

All of them need a registration of the caller's own, the account that made it, and a Rex server of this
computer, as step 12 does. Errors: `not_registered`, `not_allowed` (another phone, or a tagged device),
`not_available` (not a server of this computer), `bad_request`, `nothing_waits`, `busy` (one message is under
way at a time), `timed_out` (no answer within 8 seconds) and `not_saved` (message 6 only, below). After `timed_out` Beacon still waits
for that answer before it passes on another message, because answers have no number. The root program answers
an approval at once: what takes it long, reading APT's list of packages, it does before it asks.

**The paired phone.** `root_phone.json` (mode 0600) in the state folder is a list with the id and account of the
paired phone, and the address of the Rex server of this computer that it was paired through (`at`). It is there to tell the right phone. It gives no right to anything: that is the keys which the
root program keeps. Without the file no phone is told until the next pairing.

Between the phone's confirmation (message 6) and the root program's word that the pairing is made (the first
answer to 7 that isn't empty), only the root program knows which phone it has, and Beacon may never hear of it.
So Beacon notes the new phone beside the old one before it passes the confirmation on. While the list holds
two, both are told of a command and both may ask and answer; the root program's seal and its check of the
signature decide which of them can do anything. That word, or an answer that isn't empty to an approval
(message 2), leaves the phone that sent the message alone in the list. The list never has more than two: an
attempt whose end Beacon didn't hear gives way to the next one, and the phone that was paired before both
stays. If the new phone can't be saved, the confirmation isn't passed on, the phone gets `not_saved`, and
Beacon closes the program's connection, which ends the attempt with nothing changed. If the end can't be
saved, it counts until Beacon restarts, and the next approval saves it.

**The push** goes to that phone, or to both, at once or not at all. It isn't held while someone is at a computer, kept for
later, or sent again, and it needs `push_version` 5. It counts toward the phone's allowance (step 7). Its
payload is `{"aps": {"category": "ROOT_REQUEST"}, "server"}`, and it ends after 90 seconds; the gateway writes the
words, which say nothing of the command (Gateway/README.md). With `private` (step 5) they leave out the
computer's name. Whether the phone may get it (its account, `push_version`, not paused) is looked at again
right before the request goes out. It comes from the Rex server that the phone was paired through, and from no other of this
computer: the app may have the computer twice, and has the keys for that one alone. `root_ask` and `root_answer` are taken
through it alone, too. It names the server as the phone does (`known_as`, read right before the request as for
every push), or by its Tailscale address. Without either, or while that server isn't connected and set up, nothing is
sent, since the path of a socket says nothing to a phone. If it can't be sent to any phone, paused phones and an older gateway included, `pteron-sudo` hears
at once that no phone can be asked. A pairing sends none.

The log has the action, the phone's name, the outcome and the size of the answer, nothing of what was said.

## Desk presence

While the person sits at a computer whose Rex app shows the agent's server, the pushes they
would see there anyway are held, so the phone's Lock Screen doesn't fill up while they work.
An urgent question still reaches the phone: when they leave, or after 10 minutes at most.

It works at two places:

- **This computer's desk** (local): Beacon reads whether someone is at this computer, and holds
  the pushes of a server whose Rex app runs here.
- **A desk elsewhere** (through the push gateway): a Beacon on a computer nobody sits at
  (workdesk) learns from the gateway that the person is at a desk that shows its server (the
  MacBook, whose Rex app shows workdesk over SSH). The desk's Beacon writes leases at the
  gateway; the agent's Beacon names the desks that show its server in `hold_if_desk`, and the
  gateway holds the push while one of them has a lease (Gateway/README.md, Desk presence).
  This needs the phone's presence key (`presence_key` in step 3), which the app gives only to
  computers it confirmed as its owner's own, and a gateway that has presence. Without either,
  the phone is pushed to as before, as by Beacon 0.4.0.

There is no switch.

**At this computer's desk** means all of these, read when an event comes, every 30 s while a
question is held, and every 30 s while a Rex desktop app runs here and a phone has a presence
key; anything unknown means not at the desk:

- macOS only. On Linux and Windows nothing is known, so pushes go out as before.
- A key, click, scroll or drag within the last 5 minutes (`CGEventSourceSecondsSinceLastEventType`, no
  permission needed). A mere move of the pointer doesn't count: apps that keep a Mac awake, such as
  Caffeine, make one every minute or two.
- The window server gives a session (`CGSessionCopyCurrentDictionary`), the screen is not
  locked, this user has the console (not switched away from), and the main display is awake
  (`CGDisplayIsAsleep`), so a dark wake or Power Nap never counts.
- The server has a connected Rex desktop app client (kind `app`, not iOS) whose
  `principal.pid` is the main program of an app bundle (`….app/Contents/MacOS/…`), runs as
  Beacon's user and was started by launchd. The Mac app of another computer reaches a server
  through SSH as a bridge process that sshd started, so it doesn't count here; it is that
  computer's desk, which its own Beacon leases.
- Not between "will sleep" and wake (`IORegisterForSystemPower`, on a dispatch queue of its
  own). On "will sleep" Beacon sends what it holds and removes its leases, and then allows the
  sleep, 3 s at most.

| Event | Nobody at a desk | At this computer's desk | At a desk elsewhere (the gateway holds it) |
|---|---|---|---|
| `blocked` | push | **held**; pushed when the desk goes, or after 10 min held, once | **held**; pushed when a probe finds nobody there, or after 10 min held, once |
| `blocked`, new words for the held record | push | the held text is updated; the 10 minutes run on | the same |
| `blocked`, new record of a held pane | push | held anew; its 10 minutes start now | the same |
| `blocked`, new record while the phone shows this pane's earlier question | push | **push** (it replaces the stale one) | push, which a desk elsewhere may hold |
| `done` / `error`, last thing the phone got for the pane was its question | push (passive) under that question's collapse id, so it replaces it | **the same** | **the same**; never holdable |
| `done` / `error`, otherwise | push (passive) | dropped | dropped |
| desktop notification | push | dropped | dropped |
| test notification | push | push | push |
| Pteron in front (a live claim, below) | a question is **held** until the claim ends, anything else skipped | the same | the same |

A question held for a desk elsewhere is asked about again once a minute per phone and server
(the push itself, with `hold_if_desk` once more: a **probe**). Held again, it waits on; sent,
nobody is at that desk now, and the phone's other questions of that server go too.

A held question stops being held when its agent moves on (works, idles, finishes, its record
is removed, the pane closes), when the phone is paused or unregistered, or when it is sent. One
that could not be sent (rate limit, no network) stays held and is tried again as "Questions
that go later" says; one for a phone whose app is in front then goes once the app has left the
front.

**Rex has the last word.** Right before a question leaves, whatever sends it (at once, after the
debounce, at a desk's end, at its 10 minutes, as a probe), `Relay::send_one` asks Rex for the pane's
status in the session the pane is in now (`still_waits`): one call per question and phone. It goes
only if that very question still waits, and names that session and Rex's newest report. Answered,
removed, or followed by another (which has a push of its own, also when it has the same words), it
is dropped. The policy numbers the waits, and that number decides (`PushPolicy::waits`). Without an
answer (Rex is away, the read fails, the pane is between two sessions) it stays held, or is held
now, and is tried at the next look; so no question is sent unseen, not even at its 10 minutes or
before sleep. With 256 held already, Rex is asked again until it answers, after a second at first
and a minute at most, for an hour. One question goes to one phone by one way at a time (`Going`).

**A pane that moves is not one that closed.** Rex tells of a pane that moves to another session as
of one that closes in the old session (`block_closed`) and one that opens in the new
(`block_created`), with the same id, and gives the same reason as for a real close. So Beacon
takes a pane that closed for gone only after 2 s (`relay::MOVE_WAIT`), or at once when its session
closes, and forgets nothing of it until then. When a question of it waits, only Rex can say that the
pane is gone: every session is read and none has it (`Relay::find`). If one can't be read, the
question stays and the sessions are read again before it goes. If the pane turns up in another
session, in whichever order the two events come, its agents are read there, again and again while a
question of it waits, until Rex answers. A session that closes takes the questions held
for its panes with it, and undoing that does not bring them back. A pane that closed while Beacon
was not connected is found the same way.

Questions read back from `parked.json` at start are watched from then on. One whose 10 minutes end
before Rex is reached goes once Rex says that it still waits.

Holding takes no rate-limit token; only a send does (a push the gateway held gives its token
back). Only a fresh event and a probe may be held at the gateway (`hold::SendKind::may_hold`).
The sends that end a hold (10 minutes, this computer's desk going, sleep, a `done` that
replaces a question) are never holdable anywhere, so a desk that wrongly looks present
(Screen Sharing, a mouse jiggler, someone else at the Mac) delays a question by 10 minutes at
most.

### Questions that go later

A fresh question that does not get through (no network, `429`, `5xx`, Beacon's own rate limit),
and one asked while Pteron is in front, is held in `parked.json` too (`later`). Rex may not know
yet that a phone in front has lost its network, so "in front" only delays a question. It is sent
at the next look, when the claim has ended, the phone's wait is over and nobody is at a desk that
shows the server.

- **Only while the agent waits.** It is dropped as any held question is, is replaced by a newer
  question of its pane, and is dropped an hour after it was asked. Rex has the last word on it
  as on any other.
- **The wait is the phone's**, not the question's (`Holds::failed`): 15 s after the first
  failure, doubled each time up to 5 minutes, each up to half as long again at random, or what
  `Retry-After` asks (and up to half as long again). One question is tried when it is over; if that fails the
  others wait with it. So a gateway that is down gets at most one retry per phone and wait. After
  a `429` a fresh question waits as well. The waits are in memory: a restart tries once.
- **No second alert.** Every send of a question has the same collapse id, so a later one takes
  the first one's place. When nobody said what came of the first (a request that went out and got
  no answer, a `5xx` that doesn't say), the phone may have it, and the later one has no sound
  (`maybe`). The price is that a first one that was truly lost arrives silent. The later one
  sounds like a first alert when the first surely reached no phone: the request never left (DNS,
  connect, TLS), Beacon's own rate limit, a `429`, or a gateway that says so (`apns_error`,
  `not_sent`).
- **Not for** a paused or unregistered phone, or one whose secret the gateway refuses.

**Asked while Beacon was away.** After each connect Beacon reads every pane's status once
(`Relay::catch_up`) and sends the questions it has never seen. A pane that changes its session
meanwhile is read where it arrives. `questions.json` notes every
question that came to it, by pane, record, fingerprint and a digest of its words, whatever became of it, so a restart or
an update repeats none. The first time it reads a server (that file is new, lost or damaged, or
the computer is), it can't tell and stays silent. Nothing is sent for an agent that finished
meanwhile.

**Leases** (`src/presence.rs`). While someone is at this computer, Beacon holds a lease at the
gateway of each phone that has a presence key, for each Rex desktop app that runs here (its tag
is `base64url(HMAC-SHA256(presence key, "rexduo-desk-v1\n" + the app's label))[:22]`): 10
minutes, written on arrival and again every 5 minutes, removed (`ttl: 0`) as soon as nobody
is here (lock, 5 minutes without input, another user, display asleep, sleep, the app quit). A
removal that fails is tried again every 30 s until the lease would have ended by itself; none
is renewed while the display sleeps. The gateway's answers:

| Answer | Then |
|---|---|
| `200 {"stored": true}` | held, or removed |
| `200 {"stored": false}` | the gateway doesn't count this computer as the phone owner's: no lease for that phone until it registers again |
| `404` | a gateway without presence: asked again in a day |
| `429` | waits `Retry-After` |
| `401` (the gateway's own) or `410` | as for a push: the secret counts a strike, or the phone is gone |
| anything else (no network, `503`) | tried again at the next look |

The leases are kept in memory: after a restart, one left at the gateway ends within 10 minutes.
A dry run sends none (but with `--send-local`, to a gateway on this machine).

**In front means a live claim.** `push_presence {active: true}` claims the front for 3
minutes; the app renews it every 60 s. A connection alone, or a claim older than 3 minutes,
`{active: false}`, `client_left`, a client the list shows as `lost` (removed then) and a Beacon
restart all end it. A renewal is logged only at `--verbose`.

**One stack per server.** `thread-id` is the server's address, or the phone's name for it (`known_as`) (at most 256 bytes), and a
pane's notices share the collapse id `<block>-n`, so a second replaces the first.

**No notices from status panes.** A desktop notification is looked at after 1 s: from a pane
that has an OSC 7501 record now (`terminal.program_status`) or lost one less than 10 s ago, it
is not pushed; that agent says the same through its status. A pane that runs an agent but
reports no status, and one Rex can't tell about, push as before. An OSC 9;4 progress report an
older Rex passes on as a notification is not pushed either.

Kept in the state folder, written as `devices.json` is (mode 0600, through a rename), never by a
dry run:

- `parked.json`: the held questions, each with the phone, the event, when it was held and
  whether a desk elsewhere holds it (`remote`). After a restart or a reconnect Beacon reads every
  pane (`terminal.program_status`) and drops the questions whose agent no longer waits; one Rex
  can't answer for stays held. Times are counted on both the wall clock and a
  monotonic one, and the longer count wins; a wall clock set back makes a wait over. So no clock
  change or missed sleep lengthens a hold.
- `questions.json`: per server (by the address Beacon connects to), its last known Tailscale
  address and the questions that came to Beacon and still wait: pane, record id, fingerprint,
  and a digest of the words it shows, since a fingerprint knows no title. No words.
- `delivered.json`: per phone and pane, what was last sent (category, record id, collapse id),
  at most 512 entries, the oldest out. An entry changes when something new is sent for the pane
  (a `done` replaces its question), and goes when its record is removed or the pane closes. An
  agent that was answered and works again keeps it, so its `done` still replaces the question.

A file that doesn't read in full is logged, kept as `parked.json.bad` (or `delivered.json.bad`)
and read for what it can be; Beacon carries on.

Fixed choices (`src/desk.rs`, `src/hold.rs`, `src/presence.rs`): away after 5 minutes without
input; a hold lasts 10 minutes at most; the desk is read every 30 s while it matters; a claim
lasts 3 minutes; sleep waits 3 s at most; at most 256 questions are held (past that one is
sent); a pane that closed has 2 s to turn up in another session; a notification waits 1 s, and a pane that lost a record counts as having one for 10 s;
a lease lasts 10 minutes and is renewed every 5; a question held elsewhere is asked about once
a minute; a push names at most 8 desks; a gateway without presence is asked again after a day.

Idle time, lock and display state never leave the computer: only "present until T" does, as a
tag the gateway can't read back, and only to the gateway of a phone that gave this computer its
key. The log says "desk present", "desk away (why)" and "desk lease for <phone>: present /
removed", with no labels, tags or keys.

To try it by hand, with the background Beacon left running: a dry run with its own state folder,
under another client name so the phone app never takes it for the helper, attached to a
throwaway session only, with the desk as a file says.

```sh
rex new zz-desk-try --json -- sh -c 'sleep 3600'       # note its session_id
mkdir -p /tmp/desk-try && echo present > /tmp/desk-try/desk
rex-duo-helper run --dry-run --state-dir /tmp/desk-try --client-name rex-push-relay-test \
  --session session:<id> --desk-file /tmp/desk-try/desk --idle-away 20
rex kill zz-desk-try
```

With `--send-local`, a gateway run by `wrangler dev` on this machine gets the pushes and leases
for real; nothing else does. `--idle-away`, `--client-name`, `--session`, `--desk-file`,
`--hold-cap` and `--send-local` are refused without `--dry-run`.

## Debounce and rate limits

- **Blocked:** pushed when a record enters `blocked`, or reports a new message while blocked.
  At most one push per block per 30 s. A block that flaps (blocked, working, blocked) inside the
  window gets one trailing push when the window ends, and only if it's still blocked then.
- **Done / error:** pushed on entering the state, once per block and state per 30 s.
- **Notifications:** identical title and body from the same block within 30 s are dropped.
- **Rate limit:** per device, a burst of 10, then 10 per minute. A question past it waits.
- Re-reports of an unchanged state never push.

## Verify by hand

Stop the background Beacon (only one runs per user), run a dry run in the foreground, and drive a
throwaway session from another terminal:

```sh
# Mac: launchctl kill TERM gui/$(id -u)/dev.abrahamgonzalez.rexduo.agent
# Linux: systemctl --user stop rex-duo-helper
rex-duo-helper run --dry-run
rex new zz-push-test -- sh -c 'sleep 2
  printf "\033]7501;state=blocked:app=claude:msg=%s\033\\\\" "$(printf "Ready?" | base64)"
  printf "\033]9;Build finished\a"; sleep 30'
rex kill zz-push-test
# Mac: launchctl kickstart gui/$(id -u)/dev.abrahamgonzalez.rexduo.agent
# Linux: systemctl --user start rex-duo-helper
```

On Windows, `.\rex-duo-helper.exe uninstall` stops the background Beacon and
`.\rex-duo-helper.exe install` starts it again; `install --dry-run --session <id>` runs it in the
background as a dry run of one session instead.

The dry run logs one `AGENT_BLOCKED` and one `NOTICE` push, and sends nothing to the gateway. `rex client list` shows Beacon as
`rex-push-relay` over unix.
