# Pteron Beacon: install and update

Pteron Beacon sends your phone a notification while the Pteron app is closed: when an agent
needs you, finishes, or a terminal asks for attention. Install it on each computer that runs a Rex
server. It needs no account and no key, and it keeps itself up to date.

Don't have the app yet? Get Pteron from the [App Store](https://apps.apple.com/app/id6835558559), or
[join the beta on TestFlight](https://testflight.apple.com/join/zf8heFAX).

Works with Rex by Superlogical. Not affiliated.

## From the phone

After you add a computer, Pteron offers to install Beacon on it: tap **Install**. The same
offer is in Settings → Notifications. Pteron opens a tab on the computer, which downloads the
Beacon, checks it and starts it; nothing runs as an administrator. It needs a computer you own
with a recent Rex: a Mac, Linux, or 64-bit Windows on an Intel or AMD processor. To install by
hand instead:

## Mac

1. Download `Beacon-macOS.zip` (`Rex-DUO-Beacon.zip` in a release before 0.4.0) from the
   newest "Pteron Beacon" release at
   <https://github.com/theabecaster/pteron/releases>.
2. Unzip it and drag **Pteron Beacon** to Applications.
3. Open it once. It asks to send notifications (for the one "Pteron connected" notice per phone),
   then runs in the background and starts again at login.

Pteron Beacon had two names before: `Rex DUO Helper` (version 0.3.0) and `Rex DUO Beacon`
(version 0.3.1). A Mac that has one of those apps keeps everything it allowed and every
registered phone: the next update or install leaves one app, `Pteron Beacon.app`, in the same
Applications folder, by itself. The command-line program is still `rex-duo-helper`, and the
state folder and the log keep their earlier name (`Rex DUO Helper`), as do the bundle identifier
and the address releases come from.

The background job is the LaunchAgent `dev.abrahamgonzalez.rexduo.agent`
(`~/Library/LaunchAgents/dev.abrahamgonzalez.rexduo.agent.plist`). Its label was
`dev.abrahamgonzalez.rexduo.helper` in version 0.3.0 and `dev.abrahamgonzalez.rexduo.beacon` in
version 0.3.1. macOS names a job in System Settings → General → Login Items after the app it
found when the job's file first appeared, so the label moves when the app's name does. An
updated Beacon first runs in the folder and under the label its earlier updater knew, and about
30 seconds later renames the app, tells Launch Services, and moves the job, in one step with one
restart; if it does not report in under the new label within 20 s, everything goes back and the
next start tries again (Relay/README.md, Updates, has the steps). `rex-duo-helper status` names
the label in use.

In Login Items a new entry named **Pteron Beacon** appears, with its icon, and macOS shows its
"Background Items Added" notice once. Nothing has to be allowed again. The earlier entries go
about a minute after the earlier file is deleted. Someone who switched Beacon off in Login Items
keeps it off: nothing runs there, so nothing moves, until they install or open it again.

### Older copies of the app

The Pteron app carries the installer, so a copy of the app from before the name carries an
installer that knows the two earlier names alone. Against a release that has the name
(`Relay/test-install.sh` holds these outcomes):

- **A new install** works and pushes reach the phone. Beacon takes its name as it starts, but
  the installer goes on with the path it put the app at: the Mac is not asked whether Beacon may
  show its own notice, and the installer's last sentence names a path that is gone.
- **An install over a Beacon that has its name** downloads the app once more; the copy it
  places gives way to the one that is there. The outcome is the same.
- **Remove** does not find the app or its background job. It deletes the state folder, so the
  phones registered on that computer are forgotten, while Beacon stays installed and running
  under `dev.abrahamgonzalez.rexduo.agent`. The app says Beacon was removed. Removing it from
  a current copy of the app, or by hand with the current script, finishes the job.

Those copies of the app are withdrawn (their TestFlight builds expired) once a release with
the name is out; until then, update the app before removing Beacon from it.

## Linux

```sh
curl -fsSL https://github.com/theabecaster/pteron/releases/download/helper-latest/install.sh | sh
```

The script downloads the newest release for x86_64 or aarch64, checks its signature, puts
`rex-duo-helper` in `~/.local/bin` and sets up a systemd user service. It needs `curl` and
`openssl` 3 and runs nothing as root. To read it first, download it and run `sh install.sh`.

The script prints the fingerprint of the key it checks the download with. It must be one of:

```
7b705fff0a944df37850e01668fc078f23c24aae7ab75075892ac84613cbd792   release key
f8de1b767a622ab0bd2671e32f34d63961edd993af28a6ad7fcb9179a76299f3   recovery key
```

(SHA-256 of the key's 32 bytes; the keys are in `Relay/update-key.pub`.)

To check the script before you run it, download it and compare its SHA-256 with this value for
the current release:

<!-- install-sha -->
```
b003df8726dde40ca43793e026c42668ea063f08cbdea16c4be3d36602ce92a2  install.sh
```
<!-- /install-sha -->

## Windows

Beacon runs on Windows from version 0.8.0. The phone offers it on 64-bit Windows on an Intel or
AMD processor. On Windows on Arm it says Beacon isn't available there yet; the command below
still installs it on Windows 11 on Arm.

Beacon for Windows needs 64-bit Windows 10 version 1809 or later (Windows 11 on Arm runs it
under x64 emulation; Windows 10 on Arm can't) and Rex for Windows. Nothing runs as an
administrator. In PowerShell or a Rex tab:

```powershell
irm https://github.com/theabecaster/pteron/releases/download/helper-latest/install.ps1 | iex
```

The script (`Relay/install.ps1`) downloads the signed list of releases and checks its signature
against the two keys below itself, in PowerShell alone, then refuses a list that expired. It
prints the keys' fingerprints, which must be the ones under Linux above. It then downloads
Windows's two programs and checks each one's size, SHA-256 and signature before anything runs,
puts them in `%LOCALAPPDATA%\Programs\Pteron Beacon` (Windows's folder for one user's
programs: no administrator, and Beacon can update itself there) and runs
`rex-duo-helper.exe install`. Run again, it replaces the installed Beacon, which keeps running
until both new programs are in its folder and checked, and comes back if the new one fails to
go in or start. It installs the same version again or a newer one, never an older one: to go
back to an older version, remove Beacon first. Its exit codes and what each refusal says are at
the top of the script. To read it first, download it, read it, then run it:
`& ([scriptblock]::Create((Get-Content -Raw .\install.ps1)))`.

If it says the release list expired and that is not so, this computer's clock is wrong (a PC
that also starts another system often is): Settings, Time & language, Date & time, Sync now.

The two programs are `rex-duo-helper.exe`, which you run in PowerShell or a Rex tab, and
`rex-duo-helperw.exe`, the one that runs in the background and never opens a window:

```powershell
cd "$env:LOCALAPPDATA\Programs\Pteron Beacon"
.\rex-duo-helper.exe status      # is it running, and how does it start
.\rex-duo-helper.exe doctor      # check Rex, the logon task and the state folder
.\rex-duo-helper.exe install     # start it now and at every logon (the script does this)
.\rex-duo-helper.exe uninstall   # stop it and remove the logon task
```

`install` adds a task named `Pteron Beacon-<your SID>` to Task Scheduler (Task Scheduler
Library, the top folder). It starts Beacon when you log on and checks every five minutes that
it still runs, on battery too and with no time limit. Where Task Scheduler refuses the task,
`install` adds a `Pteron Beacon` entry to your Startup programs (the `Run` key of your
registry) instead, as Rex's own `install --user` does; `status` says which one is in use.

Beacon runs while you are logged on. After a restart, pushes start again once you log in, as
with Rex itself when it was set up with `install --user`.

Its log is `%LOCALAPPDATA%\Pteron Beacon\helper.log`, next to the registered phones and its
other files. Beacon updates both programs itself, as on a Mac or Linux. If a new version does
not start, it puts the previous one back. `doctor` says whether updates work and how the last
one went.

**Windows security.** The programs are not code-signed with a Windows certificate; their own
signatures, which the script and every update check, are what vouch for them. A file the
script downloads gets no "downloaded from the internet" mark, and the logon task does not start
it through Explorer, so SmartScreen does not ask about it. Microsoft Defender scans both like
any program. If Defender or another antivirus program removes one, the script says so (exit
code 22) and installs nothing: Windows Security, Protection history shows what it found. Where
a policy puts PowerShell in Constrained Language mode, the script can't run (exit code 23):
download the two programs from the release by hand (`rex-duo-helper-windows-x86_64.exe` as
`rex-duo-helper.exe`, `rex-duo-helper-windows-x86_64-run.exe` as `rex-duo-helperw.exe`, in one
folder of your own) and run `.\rex-duo-helper.exe install` there.

**WSL.** Beacon for Windows works with Rex for Windows. For a Rex server inside WSL, install the
Linux Beacon inside WSL (Linux, above).

**Not on Windows yet.** Beacon for Windows doesn't share a dev server with the phone's browsers
(Opening a dev server in the phone's browser, below). It can't tell whether someone sits at the
PC, so sitting there doesn't hold pushes back (Relay/README.md, Desk presence).

How Windows support was planned and built is in
[history/windows-beacon-plan.md](history/windows-beacon-plan.md): what probes of Rex for
Windows found ("Probe results" and "Slice E probe") and the risks that were accepted ("Residual
risks").

### The app's bootstrap

Pteron (from the version that offers Windows) runs the same script. It checks the signed release
list on the phone, then starts `Relay/install-bootstrap.ps1` in a tab on the computer as
`powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand <the bootstrap, UTF-16LE,
base64>`. The bootstrap downloads `install.ps1` of that release from the list's
`windows_install_url` (under `helper-v<version>`, never `helper-latest`), checks it against the
list's `windows_install_sha256`, and runs it from memory, never from a file, with the version,
the two programs' SHA-256 and sizes and the keys the phone trusts. Windows PowerShell is named
by its absolute path (`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`), and the
block is created with `shell: "none"`, so Rex starts it with no shell around it
(`WindowsBootstrap`).

The one-time setup code is no argument: `rex-duo-helper.exe install --setup-nonce-console`
reads it from the tab. Beacon turns the console's echo off, throws away any key typed before,
and only then reports the step `code` itself (an OSC 7501 record on the console, since
install.ps1 reads Beacon's output). Rex for Windows names the program in front when a record
arrives (the record's `owner`, pid and file name; it drops fields a writer adds), and the request
belongs to that Beacon alone. The app types the code once, after that record, and only when two
looks at Rex's `process` 0.3 s apart both show that same Beacon (by pid) from Beacon's folder in
front, as the direct child of the block's own `powershell.exe` (`WindowsCodeGate.Request`). Once
it was seen there, anything else in front, a `process_changed` to another program, or its record
going away (`program_status_removed`) ends the request for good: a run asks once, and a later
Beacon, such as the earlier one install.ps1 starts again when it puts it back after a wrong
code, never gets the code. Rex for Windows can't say whether a terminal echoes, so the program
in front stands in for it. If that doesn't hold within 15 s, or the request ends, the app types
nothing; the installer gets 60 s to end by itself (it may be putting the earlier Beacon back),
then its tab closes, at once when the Beacon that asked still waits in front. Rex has no
conditional write, so the Beacon that asked can still leave between the last look and the write
(as on a Mac or Linux between `input_mode` and the write); the code then waits unread, since
nothing else in the tab reads the console, and it is worth nothing: the phone asks for no proof
once a run failed or was stopped (`PushReconciler.setupFailed`), and every run makes a new code. Removal is the
same bootstrap with `-Uninstall`, and needs only the installer from the release list. The
phone takes its secret back only once the removal ended well (docs/notifications.md, Remove
Beacon), since the computer downloads the installer first. The filled-in command is about 8,400 characters, well under
Windows's limit of 32,767; the app makes none over 30,000.

## On the phone

Settings → Notifications: one switch for notifications and one per computer. A computer's row
says when its Beacon needs something, with one button for it, and its menu has **Send Test
Notification**, **Show Details** (Beacon's version and the computer's system), **Reinstall
Beacon** and **Remove Beacon…**. Reinstall and Remove run the installer, so they are only on the
menu of a computer the phone can install on: a Mac, Linux, or 64-bit Windows on an Intel or AMD
processor.

## Updates

Beacon checks for a new release twice a day and installs it by itself. `rex-duo-helper update`
does it now; `rex-duo-helper update --check` only looks. To turn the automatic check off, set
`"auto_update": false` in Beacon's `config.json` (Relay/README.md has its location).

Before a new version replaces the running one, Beacon checks it:

- the list of releases is signed with the project's release key;
- the download has the size and SHA-256 that list names;
- on a Mac, the app is signed by the project's Apple developer team and notarized by Apple; on
  Linux and Windows, each program carries its own signature from the release key. Windows
  takes its two programs together, or neither.

If the new version doesn't start, Beacon puts the previous one back.

Beacon holds the pushes its person would see at a computer anyway, at this computer's desk or at
a desk elsewhere through the push gateway, until they leave or for 10 minutes at most
(Relay/README.md, Desk presence). It has no switch; a `desk` field in the release list belonged to
one that never shipped, and every reader ignores it.

## On a network with a proxy or its own certificates

Beacon uses the proxy this computer is set to use, for pushes and for updates, and there is
nothing to set in Beacon. It takes `HTTPS_PROXY` or `ALL_PROXY` from its environment, or else the
system's setting: on a Mac System Settings → Network → your network → Details → Proxies, "Secure
web proxy (HTTPS)"; on Windows Settings → Network & internet → Proxy, the manual one. `NO_PROXY`
and the system's own exceptions are respected. A change to the system's setting counts at once.

Beacon runs in the background and does not see variables set in a shell's startup file:

- Linux: put `HTTPS_PROXY=http://proxy.example:3128` in `~/.config/environment.d/proxy.conf`, then
  log out and in again (with lingering on, restart the computer).
- Windows: use the system's setting, or add the variable to your user's environment variables and
  log in again.
- Mac: use the system's setting.

It has to be an `http://` proxy. Automatic setup scripts (PAC), SOCKS proxies, and logins other
than a name and password in the address are not supported. If the proxy doesn't work, Beacon tries
without it. It never uses a proxy for Rex, for this computer or for anything on your tailnet, and
a proxy's address or password never appears in its log.

If your organisation inspects encrypted traffic with its own certificate authority, Beacon accepts
it once the computer does: it must be in the Mac's keychain as trusted, in Linux's system
certificates, or in Windows's Trusted Root Certification Authorities. Whoever carries the
download, an update is installed only with the project's own signatures (above).

This is about the running Beacon. The installers download with the system's `curl` or PowerShell,
which have their own rules: in a terminal, `curl` follows `HTTPS_PROXY`.

## Opening a dev server in the phone's browser

From 0.7.0. Pteron shows a dev server's page inside the app. For "Open in Browser", which
opens the page in Safari or any other browser on the phone, the computer's Beacon shares the
server's port with that phone for as long as it is used. This works only on a computer that
runs the regular Tailscale app, signed in to the same tailnet as the phone, and not on Windows
yet; on any other computer the app does not offer it: Beacon's status answer says whether a
share could work (`share_possible`), which it finds out by asking the Tailscale app at most once
a minute.

What a share exposes, and to whom:

- One port of the computer, as a web page, at the computer's Tailscale name or address
  (`http://desk.example.ts.net:3000`). Beacon listens on the Tailscale address only: nothing
  is opened on your Wi-Fi or to the internet.
- Only the phone that asked can connect, by its own Tailscale address. Only a phone that is
  registered with this Beacon can ask, and Tailscale has to say that the phone is a device
  of the same Tailscale user as the computer. A connection from any other device is closed
  unread.
- Only web traffic passes (HTTP and WebSockets), and only to that one port. The dev server
  sees the request as a local one, so servers that only answer as `localhost` work.
- Only a port that one of your own programs listens on is shared, from 1024 up (or 80).
  The usual ports of debuggers, databases and the like are refused.
- At most eight shares exist at once, with at most 64 connections between them.

When it closes, by itself:

- 30 minutes after the phone's last connection to it closed;
- 10 minutes after the dev server stopped. Until then the address shows a small page that
  says nothing is running there, and it loads the real page again as soon as the server is
  back;
- when the phone turns notifications from this computer off or is removed with
  `rex-duo-helper forget`, and when Beacon stops or restarts.

To turn it off on a computer, put `"port_share": false` into Beacon's `config.json`
(Relay/README.md has its location) and start Beacon again. Then nothing is shared, nothing
listens, and the app does not offer "Open in Browser" for that computer.

Pteron's publisher can also turn it off in every Beacon at once, through the signed release
list that Beacons already read for updates. A Beacon follows it at its next update check,
within about 12 hours, and looks at the list again whenever a share is asked for and its
last look is more than 10 minutes old: open shares close, and nothing is shared until a
later list turns it back on. Only a list that carries the publisher's signature can do either, and an older copy
of the list can't undo a newer one on a Beacon that has seen the newer one. A Beacon that was
just installed has seen none: it follows whichever signed list it is given first, as long as
that list has not expired (a list is good for 180 days), until it sees a later one. Nothing else on a computer can be switched this way.

Beacon also answers the app's question of which processes are behind a port, for your own
processes only: each one's id, its parent's, its group and session, its name and program file,
its working folder, and its arguments. That lets Stop and Restart in the app's Ports list work
for a server started through `npm run dev` and the like. The answer also counts the programs the
shell started side by side for that job (`job_members`: 1 for a plain command, more for a
pipeline such as `npm run dev | tee log`, nothing when it can't tell), so that the app offers
Restart only for a plain command. Beacon only reports: it never stops, signals or starts a
process itself. Arguments go to your phone in that one answer and nowhere else: not to the log,
a file or the push gateway. Environment variables are never read out.

A limit on the arguments: the system hands them over as a run of text the program itself can
write to, with nothing marking where they end. Beacon returns no arguments at all for a process
when any of them looks like an environment variable (`NAME=value` with the name in capitals,
and a few known forms that are not in capitals), or when the last one holds a `=` and only empty
ones follow it. That costs a few programs their Restart (`make CC=clang`). A program that wrote
over its own arguments and left no end mark can still have the text that follows them in
memory, possibly from its environment, returned as part of its last argument. Programs that set
their own title usually leave an end mark.

The details of both are in `Relay/README.md`, steps 8 and 9.

## What it sends, and where

Beacon never holds an Apple key or your phone's notification token. Your phone registers with
the Pteron push gateway (`Gateway/`), gets a secret and hands that to your Beacons through Rex.
A Beacon sends the notification's text to the gateway with that secret, and the gateway passes it
to Apple. The secret can notify your phone and nothing else. Turning notifications off in the app
pauses them: Beacon keeps the secret and sends nothing until you turn them on again. Remove Beacon,
or removing the computer from the app, deletes it.

A question that can't be sent (no network, a fault at the gateway) waits in Beacon and goes later,
for an hour at most and only while the agent still waits. Beacon's log says that a push was sent or
failed, never what an agent or a notification said, and only your own account can read it.

A phone can ask for notifications without names and words. Beacon then sends the gateway only that an
agent needs you or finished, and which pane to open.

## Reading an agent's last answer

A phone can ask Beacon for the answer an agent finished with, once it was allowed on that computer. Allow in
the app opens a tab there, in which the app runs `rex-duo-helper allow-agents` and hands Beacon a code from
the phone. From then on Beacon notes which session file an agent uses when its turn begins and ends. It reads
the file only when that phone asks, sends the final answer to that phone through Rex, and keeps and logs none
of it. The gateway has no part in it. It works for Claude Code, Codex (not on Windows), Pi and Qwen Code (on
Linux only). When it is not certain which answer belongs to the turn, it gives none.

To take it back: Settings → Notifications, the computer's menu, **Agent Access…**. Removing Beacon, or the
computer from the app, ends it too. How Beacon does it: `Relay/README.md`, step 12. How the app does it:
[last-answer.md](last-answer.md).

## Answering what an agent asks

A phone can also be allowed to answer the permissions and questions an agent waits with. It is off until
someone allows it on that computer, as for the last answer. Beacon then passes on the agent's own request, and gives the
agent the answer chosen on the phone, for that request only. The prompt in the pane stays, and the first
answer counts.

A short permission is shown whole in the notification, with its command, so the gateway and Apple pass that
on. Longer ones, and those that need a closer look, only say what kind of request it is. With notifications
without names and words nothing of it is in there.

### The line above a request

Beacon writes one plain line above each permission, such as "Delete build and everything in it". It works that
out on the computer, by fixed rules, from the command itself, and never from what the agent says about it. The
line says what is asked for, not what will come of it. Where no rule fits for certain it is "Run a command".
Beacon also names what it recognizes, such as "Runs as administrator" or "Hard to check. Read it closely.". That
nothing is named doesn't mean that a request does no harm: read the command. A command that Beacon can't follow
can be named for a word in it, such as `sudo`.

- Codex (macOS and Linux) needs nothing more.
- Claude Code, and Qwen Code on Linux, need an entry in their settings, which Beacon adds only when that is
  allowed too: a `PermissionRequest` hook that runs `rex-duo-helper agent-event`, in
  `~/.claude/settings.json` or `~/.qwen/settings.json`. Nothing else in the file is changed, and it is as it was once
  no phone is allowed any more or Beacon is removed.
- Qwen Code can be answered only from a notification that shows the whole request, with Deny and Allow Once. While
  nobody can be looking at the pane, it then shows its question up to 50 seconds later than without the entry. Longer
  or risky commands, its other tools and its own questions are answered in the pane, where they show at once.

Beacon keeps the texts in memory while the request is open, and logs none of them. How it works:
`Relay/README.md`, step 13.

## Keeping the computer awake

From 0.12.0 Beacon can keep its computer from going to sleep by itself while an agent works. It is
off until someone with a phone registered there switches it on. It holds only on mains power, for 10
minutes more after the last agent stopped, and ends at once when it is switched off, when that
person's last phone goes or when Beacon stops. The switch is in the app: Settings → Computers, hold
the computer, Keep Awake While Agents Work. Closing a laptop's lid still puts it to sleep. The
same phones can ask whether the computer is busy: yes or no, no figures. Rules, systems and what is
not tried yet: Relay/README.md, steps 6 and 11.

## Removing Beacon

From the phone: Settings → Notifications, the computer's menu, **Remove Beacon**. Pteron opens a
tab on the computer that stops Beacon and deletes it. By hand, on a Mac or on Linux, the
same script does it when it gets the two arguments `3 -`:

```sh
curl -fsSL https://github.com/theabecaster/pteron/releases/download/helper-latest/install.sh | sh -s -- 3 -
```

It downloads nothing and runs nothing as an administrator. It stops Beacon's background
service, removes its entry from launchd or systemd, and deletes what is listed below. On a Mac
the app stops its own service, and it is run only after its code signature was checked. On
Linux nothing that is installed is run: `systemctl --user disable --now rex-duo-helper` stops
the service.

- Mac: `Pteron Beacon.app` in `/Applications` and `~/Applications` (and a copy an update set
  aside, and the same under the earlier names `Rex DUO Beacon.app` and `Rex DUO Helper.app`),
  `~/Library/Application Support/Rex DUO Helper` and Beacon's log in
  `~/Library/Logs` (both keep the name the program first had);
- Linux: `~/.local/bin/rex-duo-helper` (and a copy an update set aside) and
  `~/.local/state/rex-duo-helper`.

The state folder holds the phones registered on that computer, so they are forgotten; installing
Beacon again starts fresh. Lingering on Linux stays as it is. On a Mac an app folder is deleted
only after it passes the code signature check; one that does not pass stays where it is. If
something can't be stopped or deleted, or stays, the script names it and ends with code 15.

Beacon's entry in the settings of Claude Code or Qwen Code goes first, while Beacon still runs. When it
can't be taken out, the script ends with 15 too and names the settings file. The entry does nothing any more.
Delete it there and remove Beacon again, or install Beacon again, which takes it out. The script looks in the files that
Beacon noted in `hooks.json` in its state folder. When it can't read that note for certain, it names the note and keeps it.

On Windows the same is `install.ps1 -Uninstall`, which also downloads nothing:

```powershell
& ([scriptblock]::Create((irm https://github.com/theabecaster/pteron/releases/download/helper-latest/install.ps1))) -Uninstall
```

It runs Beacon's own `uninstall` and waits for it to end, which stops Beacon and removes its
logon task and Startup entry, then deletes both programs in
`%LOCALAPPDATA%\Programs\Pteron Beacon` and what updates left beside them (`.previous`,
`.failed-<n>` and downloads), the folder itself when nothing else is in it, the state folder
`%LOCALAPPDATA%\Pteron Beacon` (the registered phones and the log) and the script's own
temporary folders. A link in its way is removed, never followed. Without the script: run
`rex-duo-helper.exe uninstall`, then delete the two programs and `%LOCALAPPDATA%\Pteron Beacon`.

Without the script: on a Mac run
`"/Applications/Pteron Beacon.app/Contents/MacOS/rex-duo-helper" uninstall`, then move the app
to the Trash; on Linux run `rex-duo-helper uninstall`, which also deletes
`~/.local/bin/rex-duo-helper`. Both leave the state folder.
