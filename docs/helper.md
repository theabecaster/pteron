# Pteron Beacon: install and update

Pteron Beacon sends your phone a notification while the Pteron app is closed: when an agent
needs you, finishes, or a terminal asks for attention. Install it on each computer that runs a Rex
server. It needs no account and no key, and it keeps itself up to date.

Works with Rex by Superlogical. Not affiliated.

## From the phone

After you add a computer, Pteron offers to install Beacon on it: tap **Install**. The same
offer is in Settings → Notifications. Pteron opens a tab on the computer, which downloads the
Beacon, checks it and starts it; nothing runs as an administrator. It needs a Mac or Linux
computer you own with a recent Rex. To install by hand instead:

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
d1e43955a1b3265e765b2f4a68b7092073456e1dad63c2dacb8632250e884b1e  install.sh
```
<!-- /install-sha -->

## Windows (in progress)

No release ships Beacon for Windows yet, and the phone does not offer it there. What follows is
how it runs once it does; the release and the installer come in a later step.

Beacon for Windows is two programs that stay in one folder: `rex-duo-helper.exe`, which you run
in PowerShell or a Rex tab, and `rex-duo-helperw.exe`, the one that runs in the background,
which never opens a window. Nothing runs as an administrator.

```powershell
.\rex-duo-helper.exe install     # start it now and at every logon
.\rex-duo-helper.exe status      # is it running, and how does it start
.\rex-duo-helper.exe doctor      # check Rex, the logon task and the state folder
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
other files. `uninstall` stops Beacon and removes the task and the Startup entry; it leaves the
two programs and that folder, so delete them to remove Beacon completely and forget the phones.

Beacon updates both programs itself, as on a Mac or Linux. If a new version does not start, it
puts the previous one back. `doctor` says whether updates work and how the last one went.

## On the phone

Settings → Notifications: one switch for notifications and one per computer. A computer's row
says when its Beacon needs something, with one button for it, and its menu has **Send Test
Notification**, **Show Details** (Beacon's version and the computer's system), **Reinstall
Beacon** and **Remove Beacon…**. Reinstall and Remove run the installer, so they are only on a
Mac or Linux computer's menu.

## Updates

Beacon checks for a new release twice a day and installs it by itself. `rex-duo-helper update`
does it now; `rex-duo-helper update --check` only looks. To turn the automatic check off, set
`"auto_update": false` in Beacon's `config.json` (Relay/README.md has its location).

Before a new version replaces the running one, Beacon checks it:

- the list of releases is signed with the project's release key;
- the download has the size and SHA-256 that list names;
- on a Mac, the app is signed by the project's Apple developer team and notarized by Apple; on
  Linux, the binary carries its own signature from the release key.

If the new version doesn't start, Beacon puts the previous one back.

Beacon holds the pushes its person would see at a computer anyway, at this computer's desk or at
a desk elsewhere through the push gateway, until they leave or for 10 minutes at most
(Relay/README.md, Desk presence). It has no switch; a `desk` field in the release list belonged to
one that never shipped, and every reader ignores it.

## Opening a dev server in the phone's browser

From 0.7.0. Pteron shows a dev server's page inside the app. For "Open in Browser", which
opens the page in Safari or any other browser on the phone, the computer's Beacon shares the
server's port with that phone for as long as it is used. This works only on a computer that
runs the regular Tailscale app, signed in to the same tailnet as the phone; on any other
computer the app does not offer it: Beacon's status answer says whether a share could
work (`share_possible`), which it finds out by asking the Tailscale app at most once a
minute.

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
deletes it.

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

On Windows, run `rex-duo-helper.exe uninstall` (Windows, above), then delete the two programs
and `%LOCALAPPDATA%\Pteron Beacon`.

Without the script: on a Mac run
`"/Applications/Pteron Beacon.app/Contents/MacOS/rex-duo-helper" uninstall`, then move the app
to the Trash; on Linux run `rex-duo-helper uninstall`, which also deletes
`~/.local/bin/rex-duo-helper`. Both leave the state folder.
