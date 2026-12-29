# Notifications

Two paths: toasts while the app runs, pushes from Pteron Beacon while it is closed.

## While the app runs: toasts, no system notifications

`ServerConnection` watches block events. A program status record turning `blocked` posts an
`AgentAlert` ("<Agent> needs permission / has a question / needs a password / is waiting for you")
to `AgentNotifier` (one instance for all servers), which also plays a warning haptic at most
once every 3 s (`AgentNotifier.hapticInterval`). Both are always on; iOS's System Haptics setting
mutes the haptic.

A desktop notification (OSC 9 / 777, the `desktop_notification` block event) becomes a notice.
`ServerConnection.receiveNotice` waits 1 s, so an agent status sent right after it still counts,
then drops it (`NoticeFilter`) when the pane runs an agent (by its status app, foreground or
title), has any OSC 7501 record, or lost one less than 10 s ago: agents already alert through
their status. It also drops an empty one, one whose body starts with `4;` (an older server
passing an OSC 9;4 progress report through), and one whose connection changed during the wait.
Else it posts an `AgentAlert` of kind `.notice` (`AgentNotifier.postNotice`): the program's
title, or the tab's name for OSC 9, and "session › tab — text", cleaned of control characters
and direction overrides (`AlertCopy`), so a program can't pose as the app. No haptic. Only
servers whose terminal creator lists the event get notices ([rex-protocol.md](rex-protocol.md),
Progress and notices).

`Features/Notifications` turns alerts into a toast. `.agentToasts()` is applied once, in
`PteronApp`. The rules are in `ToastPolicy` (tested):

- Only while the app is active, and only for a pane that isn't on screen. `VisiblePanes` reads
  the visible panes from UIKit (`TerminalHost` views at least half inside their window), over
  every window on screen; the Waiting pill asks it too. The toast shows in the window in use.
- One toast at a time. A new alert updates the toast on screen ("2 more agents are waiting").
- A sheet, cover or alert holds the toast until it closes (dropped after 2 minutes or once the
  agent stops waiting). The same pane toasts at most once per 30 s.
- No toast while the agent board shows (tent mode, [duo-layout.md](duo-layout.md)): it lists
  every waiting agent itself. A toast already up goes when the board comes.
- It fades after 6 s and can be swiped up. A tap opens the pane (`WindowModel.openPane`).

Waiting alerts read `AgentNotifier.latest`, so posts in one main-actor turn collapse to the
newest and nothing queues behind them (`WaitingSequenceTests`). Notices have their own rules
(`ToastState`, `ToastPolicy.decideNotice`):

- A pane that floods is held back before the 1 s wait: the same text from it within 30 s is
  dropped, and at most 5 of its notices wait at once. The notifier queues at most 5 per pane
  (that pane's oldest goes) and 50 in all (the oldest of the busiest pane goes), so a noisy pane
  never pushes out another's. The toast drains the queue on each change, in order.
- A waiting agent outranks a notice: it replaces a notice toast, and a notice never updates or
  replaces a toast. A notice that can't show now (a toast is up, less than 10 s since the last
  notice toast, or its pane toasted a notice less than 30 s ago) waits in one slot, newest per
  pane, never dropped. When it may, the slot shows as one toast that counts the rest ("2 more
  notifications"), after held waiting alerts.
- A sheet or the agent board holds notices per pane, with no age limit; a notice toast up when
  the board comes goes back to the hold. They show as one toast once both are gone. Waiting
  alerts are still dropped on the board, which lists them.
- Dropped: a notice for a pane on screen (when posted or when it would show), the same text from
  the same pane within 30 s, and any notice in the first 2 s after the app comes to the front
  (what came while it was away was Beacon's to push).
- The toast: a bell in the secondary color, the same size, place, motion, swipe and tap.

`NotificationDelegate` (in `App/AppDelegate.swift`) shows no banners while the app is in front,
except the one "Send Test Notification" asks for (thread id `rexduo-test`, `PushTest`). Not even that one while a computer is
being paired for root commands ([root-commands.md](root-commands.md), Setup).

## Notices

`Notice` is the app's one small capsule for news about what the user just did: an action the
server refused, "Copied", a transfer's progress with Cancel, a job's progress, a result with Try
Again (`NoticeBanner`; the rules of its slot and job lane are on `Notice`). It is not a toast: it
names no pane and opens nothing. One notice at a time, the same capsule, place and motion
everywhere.

- It draws at the top of the app's screen, over the title bar.
- A sheet whose actions start transfers hosts it itself (`noticeHost`): while the sheet is up
  the notice draws at the top of its content, under its title and search field, so Done stays
  in reach. Only the newest host draws (`Notice.hosts`), so it never shows twice; when the sheet
  goes, the screen draws the same notice with the same Cancel.
- The file browser is such a sheet: a Save to Files… or Share… started there shows its progress
  and errors there. The progress stays, at 100%, until the system's Save or Share sheet is in.

## The screen: Settings → Notifications

One master switch, "Notifications", in a group of its own with its footer. Under it, while the
switch is on, the group "Computers": one cell per computer, with its name as the title, a
switch, one status line directly under the name, and its button, when it has one, under that.
This section is the only place that shows a computer's Beacon.

Names: user-facing text says "Pteron Beacon" where a screen first names it and "Beacon" after
that. The code, the actions and this document call it the helper; its command-line program is
`rex-duo-helper`, which the app shows only inside a command to run. A test reads every sentence
of the feature for the name (`noSentenceCallsTheProgramAnAddOnOrAHelper`).

`State/NotificationStatus.swift` is the whole mapping: plain facts in (`MasterFacts`,
`ComputerFacts`), a row out (`MasterStatus`, `ComputerStatus`: `switchOn`, `switchEnabled`,
`line` with its text, tint and spinner, `fix`, `menu`). Every word on the screen is in that
file. `PushRegistrar` gathers the facts (`master`, `computers`, `status(for:)`) from what
`PushReconciler` found ("Signing the phone up") and performs the actions (`setMaster`,
`setComputer`, `fix`, `sendTest`, `details`, `showSetupDetails`, `removeConfirm`,
`removeHelper`, `cancel`, `reinstall`). `Features/Settings/NotificationSettings.swift` only lays
the rows out and holds what is up over them: a confirm, the details sheet, the manual steps.

Rules:

1. The switch is the user's choice; the line under it is what is true. A switch never moves by
   itself, with two exceptions: the master switch shows off while iOS has notifications turned
   off, and a computer with no helper shows off until an install starts.
2. A computer where all is well shows Beacon's version and nothing after it. A problem is one
   short line in the warning tint (`chrome.blocked`) and at most one button, the fix. Something
   the app is doing by itself is a spinner and a plain line. Information is a line in the
   secondary tint.
3. Everything else is in the row's menu, opened with a long press or the `…` button, which
   shows only when the menu has items. Items that cannot work in a state are left out.
4. The app never asks at launch. The master switch asks iOS the first time it is turned on.
5. Layout: a cell with no line is as tall as any single-line cell of Settings. A line adds its
   height, and a button adds a line of its own under the words at the leading edge, never
   beside the switch, with a 44 pt touch target. Nothing truncates: long names and lines wrap,
   and the `…` button and the switch stay by the name's first line. A spinner follows the
   words. The name, the switch and the line keep their place; only the bottom edge moves.
6. A switch pauses and resumes. It never deletes anything: not the phone's registration, not a
   computer's secret, not a helper's key.

### Master switch

| State | Switch | Line | Button |
|---|---|---|---|
| Off (the user's choice) | off | none | none |
| iOS not asked yet | off | none | none; turning it on shows the iOS prompt |
| On, iOS allows | on | none | none |
| On, iOS delivers quietly (provisional, or banners and sounds both off) | on | "Notifications arrive quietly" (secondary) | Open Settings |
| iOS turned off | off; a tap opens iOS Settings and the switch stays off | "Turned off in iOS Settings" | Open Settings |
| iOS gave this phone no notification address | on | "Can't reach Apple's notification service" with a spinner | none; the app asks again every 30 s |

The computers' group shows only while the switch is on. Footer: "Get notified when an agent
finishes or needs you. Each computer needs Pteron Beacon, a small free program that sends the notifications."
With no computer that could send one (none, or only the sample computer), a group under the
switch says so and has Add Computer, whether the switch is on or off. The permission
is read at start and every time the app becomes active, so coming back from iOS Settings with
notifications allowed turns everything on again with no tap. The master choice
(`Prefs.pushEnabled`) and each computer's choice (`Prefs.notificationsOff`; a server not in it
is on) are kept while iOS or the master switch has notifications off. So are the phone's
registration, each computer's secret and each helper's pinned key.

### A computer's row

| State | Switch | Status line | Fix | Menu |
|---|---|---|---|---|
| Healthy: Beacon is the latest version or newer, or the app has no release list to compare it with | on | "Beacon <version>" (secondary) | none | Send Test Notification, Show Details, Reinstall Beacon, Remove Beacon… |
| Beacon is older than the latest version | on | "Update available" (secondary) | Update | as healthy |
| On and reachable, and Beacon has not taken this phone on this connection yet or has not said its version | on | spinner + "Connecting…" | none | Show Details, Reinstall Beacon, Remove Beacon… |
| Off by the user | off | none | none | Show Details, Remove Beacon… |
| Any state with a menu, where this phone may read agents' answers | as the state | as the state | as the state | Agent Access… too, after Show Details ([last-answer.md](last-answer.md)) |
| Any state with a menu, where this phone approves root commands or can be set up to | as the state | as the state | as the state | Approve Root Commands… too, after Show Details and Agent Access… ([root-commands.md](root-commands.md)) |
| Offline | as chosen | "Offline" (secondary) | none | none |
| Turned off while it could not be reached, until its Beacon has heard | off | "Turns off when it's back" (secondary) | none | none |
| Beacon not installed | off | "Turn on to install Beacon" (secondary) | none | none |
| Not installed, and the computer's Rex can't run the installer (or the computer is someone else's) | on | "Install Beacon by hand" | How | Show Details |
| Setting up | on | spinner + "Downloading…", "Checking…", "Installing…", "Starting…", "Connecting…" | none | Show Details, Stop Install |
| Setting up, waiting for the person | on | "Waiting for you" | Continue | Show Details, Stop Install |
| Setup failed | on | "Couldn't download Beacon", "The download didn't pass its check", "No room for Beacon", "Didn't let Beacon install", "Beacon didn't start", "Log in on the computer" or "Another install is running" | Try Again; none for "Beacon can't run here" (an unsupported computer or macOS) | Show Details, Remove Beacon… |
| Beacon too old: below the oldest version the release list allows (`min_version`), or too old to take the registration and say its version | on | "Beacon needs an update" | Update | Reinstall Beacon, Remove Beacon… |
| Updating itself, after Update or by itself | on | spinner + "Updating…" | none | Reinstall Beacon, Remove Beacon… |
| Beacon installed but not running | on | "Beacon isn't running" | Repair | Reinstall Beacon, Remove Beacon… |
| Repairing the connection to the notification service | on | spinner + "Reconnecting…" | none | Reinstall Beacon, Remove Beacon… |
| Repair did not work | on | "Couldn't reconnect" | Try Again | Reinstall Beacon, Remove Beacon… |
| The same computer is in the app twice (SSH and Tailscale), and Beacon confirmed this phone's registration for the other entry | on | "Notifications come through <its name>" ("the other <name>" where both have one name) (secondary). While that one is off or not confirmed yet: "Couldn't reconnect" | none | Show Details, Reinstall Beacon, Remove Beacon… |
| Beacon changed | on | "Beacon has changed" | Trust… (a confirm) | Reinstall Beacon, Remove Beacon… |
| The notification service holds as many computers for this phone as it takes (`409 too_many_secrets`) | on | "Too many computers for this iPhone" | Try Again; the app does not try again by itself | Reinstall Beacon, Remove Beacon… |
| Mac needs a click | on | spinner + "Click Allow for Pteron Beacon" | none | Show Details, Stop Install |
| The notification service asked the phone to wait | on | "Too many tries. Try again in N minutes." under an hour, "…in an hour." or "…in N hours." from an hour on, "…tomorrow." when the wait ends at or after the next midnight in UTC, "…later." when the service gave no time (`RateLimit.text`, from `Retry-After`) | none; the app tries again by itself when the wait is over | Remove Beacon… |
| A test was sent, for 3 s | on | "Test notification sent" (secondary), or why it was not | none | as healthy |
| Removing | off, disabled | spinner + "Removing…" | none | none |
| Remove failed | as chosen | "Couldn't remove Beacon" | Try Again | Show Details |

When two things are true the first of these decides the row: Removing, Turns off when the
computer is back, Offline, Remove failed, off, Beacon changed, an install, Updating, Beacon too
old, Beacon isn't running, Too many computers, Comes through another, Reconnecting or Couldn't reconnect, Too many
tries, Connecting, the result of a test, Update available, the version.

On a computer the app can't run the installer on (a platform other than `darwin_*`, `linux_*`
or `windows_amd64`, or one not known yet: `HelperOffer.installable` and `SetupTarget`, the same
rule as the install offer),
the row shows Beacon's state as above, less everything that would run the installer there:
Reinstall Beacon, Remove Beacon…, Repair, Update, and Retry of an install or a removal. Remove
is not offered as a phone-only "Forget": it takes the phone's secret back first, and only the
installer then stops Beacon, which would otherwise keep running without it.

No status line holds the computer's own name: the row's title is the name, right above the line.
The name is in the confirms, in the title of Show Details and in the install sheet.

A row that is on always has a line. A healthy row's line is its Beacon's version, from the
answer to `register_push` (`helper_version`) or from `helper_status` (`version`), whichever
arrives first; the app asks for the status up to three times after a registration. Until a
version is there, and before Beacon has taken this phone on this connection, the row reads
"Connecting…" with a spinner and its menu has no Send Test Notification.

**Which version is the latest.** The app decides, from the signed release list it reads itself,
and every row is compared against that one result, so two computers never disagree.
`ReleaseCheck` (`State/ReleaseCheck.swift`) reads the list with `HelperReleaseFetcher` and keeps
the latest version and `min_version` with the time of the read. `PushRegistrar` asks for it at
launch, on each return to the front, when notifications are turned on and when a Beacon takes
the phone; a result stands for an hour, so all of these and all computers share one read. A
failed read leaves the last good result in place and is tried again on the next trigger, no
sooner than five minutes later. Nothing is read while notifications are off or no computer is
listed. A Beacon supplies only its own version (`LatestRelease.standing` compares it;
`ComputerFacts.judged` turns that into the row's facts): equal or newer is healthy, older is
"Update available", below `min_version` is "Beacon needs an update". With no result yet (the
first read failed, or a version that is not three numbers) the row shows the version and claims
nothing. Beacon's own view of its version (`update_available`, `update_required`,
`latest_version`, `last_error`, `failing_since` in its status) is not read.

When a Beacon restarts, as after any update or reinstall, it is a new client on the server.
`client_joined` and `client_left` reach `PushRegistrar.helperClientChanged`, the reconciler
hands the new client the stored secret, and that registration asks Beacon's status once, so the
row shows the version that runs now without a tap. A status held from the Beacon before is
dropped when the registration names another version. On the return to the front the app also
reads each computer's client list, in case the events were missed while it was away.

"Reconnecting…" shows while a computer that is on and was signed up before has not confirmed on
this connection that it holds the phone's secret and is not paused, while the app puts right a
helper that lost the phone or holds it paused, and while a try failed and the next one is on its
way. "Couldn't reconnect" shows once the app's own tries are used up, with Try Again to start
them again.

- **Switch on:** resumes this phone on that computer (`set_push_paused` false), after signing it
  up there if it never was. With no helper there (`Prefs.helperSeen` tells "never had one" from
  "not running") it starts the install, with the install sheet.
- **Switch off:** the helper is told to hold this phone's notifications back (`set_push_paused`
  true). While the computer can't be reached the choice waits on the phone
  (`Prefs.helpersToTell`), the row reads "Turns off when it's back", and the helper is told on
  the server's next connection. Nothing at the gateway changes and no secret is taken back. An
  install under way is stopped.
- **Master off:** the same for every computer that is on, and the app goes off Apple's remote
  notifications (`unregisterForRemoteNotifications`). **Master on:** the app goes back on them,
  and each computer that is on resumes at once, with the permission as last read and the address
  the phone already has; nothing waits for iOS. A new address from iOS is one request to the
  gateway; otherwise none. However fast the switches move, each helper ends at the last choice:
  a switch moved during a run asks for one more run, which reads the choice as it is then.
- **Update:** `HelperUpdate.route` decides how. A Beacon that says it can replace itself
  (`can_update`) is asked to (`update_helper`, which has its own checks and its own pause
  between two updates); the row reads "Updating…" until Beacon reports the latest version
  (`HelperUpdate.reached`), looked at every 3 s and on the restarted Beacon's registration. The
  installer replaces Beacon instead, as a repair with the install sheet, for one that reported
  nothing about itself (too old to register), can't replace itself, refused or answered that
  nothing started, or has not reached the new version 90 s after it was asked
  (`HelperUpdate.limit`).
- **Send Test Notification:** the helper's `send_test`. "Test notification sent" shows in the
  row for 3 s. Its errors read "Wait a few seconds" (`test_too_soon`), "Too many tries. Try
  again later." (`limit_reached`; the helper does not pass the wait on), "Couldn't reach the
  notification service" (`no_connection`), "Beacon needs an update" (a helper without the
  action), "Couldn't send the test notification" (anything else). Three answers the app puts
  right by itself: `not_registered` (the helper gets the stored secret again), `paused` (it
  resumes) and `phone_gone` (the phone and its secrets go to the gateway again). `TestOutcome` is
  the mapping.
- **Show Details:** a read-only sheet titled with the computer's name: "Beacon version",
  "System" (`os`), "Last notification" (`last_push_at`: "2 minutes ago", "Never" for null, no
  row when the field is absent), from `helper_status` (`HelperDetails`), and "Update check:
  Couldn't check" when the app's last read of the release list failed. When no helper answers it
  reads "Pteron Beacon on <name> isn't answering." For a computer whose install is under way or
  failed, Show Details brings back the install's sheet instead, at the installer's output
  (`showSetupDetails`).
- **How:** beside "Install Beacon by hand". A sheet, "Install by Hand", with the step for a Mac
  (download Pteron Beacon from the releases page, drag it to Applications and open it once), and
  for Linux and for Windows the install line of docs/helper.md as a command to copy
  (`NotificationCopy.manualSteps`, `linuxInstall`, `windowsInstall`). The install sheet's "too
  old to install from here" card shows the command for the computer's system
  (`manualCommand(for:)`).
- **Trust…:** a confirm, "Trust Beacon on <name>?", "Did you reinstall or remove Beacon on
  <name>? If you did, trust it. If you didn't, don't: something else is answering for it."
  Trust, Cancel. The confirm is shown for the key the helper offers at that moment
  (`PushRegistrar.offeredKey`), and Trust pins exactly that key (`trust(_:key:)`). If the helper
  offers another key by the time Trust is tapped, nothing is pinned, the row stays at "Beacon
  has changed", and its button shows the confirm again, for the key offered then.
- **Remove Beacon…:** a destructive confirm, "Remove Pteron Beacon from <name>?", "<name> will
  stop sending notifications to this phone", plus "and to N other phones", where N is
  `helper_status.other_phones` or, from a helper that does not give it,
  `helper_status.devices - 1`; "and to any other phone that uses Beacon" when the helper gives
  neither. Remove, Cancel. Then, in this order (`HelperRemoval`): the phone's secret for that
  helper is deleted at the gateway (on Windows only after the installer ended well, below) and
  the helper hears `unregister_push`; the installer runs in
  its remove mode in a tab of its own (`SetupArgs.removeCommand`: `/bin/sh -c <setup.sh>
  rexduo-setup 3 -`; on Windows the bootstrap with `-Uninstall`, for which the phone first reads
  the release list for the installer's address and hash; created as an install's tab is, closed
  when the script ends well; `HelperSetupCenter.prepareRemoval` and `runRemoval`). The phone's
  secret is taken back only once the removal can run (`HelperRemoval.Steps.prepare`): when it
  can't, the phone stays registered and the row reads "Couldn't remove Beacon" with Retry. On
  exit code 0 the phone forgets the helper's key, the secret's
  entry and `helperSeen`, and the computer's switch goes off. Any other exit leaves the phone
  unregistered and the row at "Couldn't remove Beacon" with Retry. If Beacon answered
  `unregister_push` with what it couldn't take out of an agent's settings (`hooks_left`), a failed
  removal then says so in the words of Remove Access ("Access Removed" and Beacon's sentence). On a Mac and on Linux the
  secret goes first, so the computer stops reaching this phone even when the script fails: the
  script travels in the command, so only the computer itself can stop it. On Windows the computer
  first downloads the installer, which fails while Beacon still runs when it can't reach GitHub
  (exit 13) or an antivirus program blocks it, so the secret is taken back only on exit 0
  (`HelperRemoval.Order.revokeAfter`, by `clear`; a delete the gateway doesn't confirm is sent
  again later). A failed Windows removal keeps the secret, and Retry runs the whole removal
  again.

## While the app is closed: Pteron Beacon

Rex has no push support, so `Relay/` builds Pteron Beacon (`rex-duo-helper`), one Rust program
for macOS, Linux and Windows. It connects to the local Rex as a client named `rex-push-relay`, watches
every session and sends pushes to registered phones through the push gateway. Each machine with
a Rex server runs its own. It is event driven, with no polling while connected, and updates
itself from GitHub releases ([helper.md](helper.md)). [Relay/README.md](../Relay/README.md) is
the full reference: discovery, config, debounce and rate limits, desk presence, updates, the
wire contract, and how to verify by hand.

| Event | Category | Level |
|---|---|---|
| Agent becomes `blocked` | `AGENT_BLOCKED_ACT`; `AGENT_BLOCKED` when the push can't name the wait, or shows less than Enter would allow ([agent-choices.md](agent-choices.md)) | time-sensitive, sound |
| An open request that can be answered from the phone | `AGENT_CHOICE` when the notification shows it whole, else `AGENT_PICK`, for an app that registered with `push_version` 4 (`AGENT_CHOICE`: 6) ([agent-choices.md](agent-choices.md)) | time-sensitive, sound |
| A command waits for root on a Linux computer | `ROOT_REQUEST`, for an app that registered with `push_version` 5: the computer's name and nothing of the command ([root-commands.md](root-commands.md)) | time-sensitive, sound |
| Agent reports `done` or `error` | `AGENT_DONE`; `AGENT_DONE_ACT` for an app that registered with `push_version` 3 | passive |
| Desktop notification (OSC 9 / 777) | `NOTICE` | active, sound |

- The helper doesn't push notices from panes with an OSC 7501 status (now, or until 10 s after
  it went), so a Claude OSC 9 next to its `blocked` status gives one push. The app's toasts
  filter them too.
- A question's push names its wait (`record`, `fp`) and the app offers Enter and Interrupt on it
  ("Answering from a notification"). A Beacon before 0.6.0 names none and sends
  `AGENT_BLOCKED`, which has no actions.
- A server's pushes share one stack (`thread-id` is the server's address, or the app's name for it), and a pane's notices
  replace each other.
- **Desk presence.** While the person sits at a Mac whose Rex app shows the agent's server,
  Beacon holds what they would see there anyway: a question waits until they leave or for 10
  minutes at most, and a `done` or a notice isn't pushed, except a `done` that replaces a
  question the phone shows. For a server elsewhere, the Mac's Beacon writes leases at the
  gateway and the other Beacon asks the gateway to hold its pushes while one is live. That needs
  the phone's presence key, which the app gives only to computers it confirmed as its owner's
  own ("Whose computer"); without it the phone is pushed to as before. There is no switch. Rules
  and files: Relay/README.md and Gateway/README.md, Desk presence.
- **A question that can't go at once** isn't lost: no network, a fault or a limit at the gateway,
  Beacon's own rate limit, or Pteron in front. Beacon keeps it and sends it once that is over,
  while the agent still waits, for an hour at most. One asked while Beacon wasn't running or
  connected goes after it connects. A question the phone may already have replaces that one
  without a sound. Relay/README.md, "Questions that go later".
- **Without words.** A phone that asked for it (`set_push_private`) gets only "An agent needs you.",
  "An agent finished.", "A program sent a notification." or "Test notification." under the app's
  name, as `AGENT_BLOCKED`, `AGENT_DONE` or `NOTICE`, with no action. The rest never leaves the
  computer. A tap still opens the pane. Relay/README.md, steps 5 and 7. The app doesn't ask yet.
- Pteron counts as in front only while it renews a claim (`push_presence {active: true}`, good
  for 3 minutes; the app renews every 60 s: "In front" below).

Known limits of what Beacon remembers a phone shows (`delivered.json`):

- It can't see the phone. When Pteron clears a question itself (the tidy on coming to the
  front), Beacon still takes the question as shown, so the agent's `done` at the desk adds one
  passive "Finished" rather than replacing anything.
- When an agent's OSC 7501 record is removed before its `done` (the agent quit), no `done`
  comes: a question the phone shows stays there until Pteron opens.
- An entry pushed out after 512 others, or lost with the state folder, leaves its question to
  the same fate.

The push decisions (debounce, rate limit, skip phones that are in front) are in
`Relay/src/policy.rs` and `devices.rs`, tested with `cargo test`. The app doesn't share that
code.

## Installing the helper from the app

The app can install Pteron Beacon on the user's own Mac, Linux or Windows computer.
`State/HelperRelease.swift`, `HelperSetup.swift`, `HelperSetupRunner.swift` and
`WindowsSetup.swift` hold it; `Features/HelperSetup` is the sheet. Windows differs only where
"On Windows" below says.

**When it is offered** (`HelperOffer`): the server's platform is `darwin_*`, `linux_*` or
`windows_amd64` (`SetupTarget`; `windows_arm64` gets "isn't available for Windows on Arm yet"), no
helper is connected on the server's own machine, the server's owner and this iPhone's login are
not two different known logins, and no install for it is running. After pairing it is a page
after "added" ("Get notifications from <Name>?", Install / Skip; Skip is remembered in
`Prefs.helperOfferSkipped`, leaves at once and says in a toast what skipping means). In Settings
→ Notifications a computer's switch, its Retry, Update and Repair buttons and "Reinstall Beacon"
start it.

**What runs.** An install turns the master switch and that computer's switch on and asks iOS
for the notification permission if it never has (`PushRegistrar.prepareForSetup`). Whatever iOS
answers, the helper is installed and the computer registers; with notifications off in iOS the
sheet's last screen adds "Turn on notifications in iOS Settings to be notified." Then:

1. The phone fetches the release list (`manifest.json` and `.sig` on the `helper-latest`
   release) and each Linux build's `.sig`, at most 64 KiB each, on a session that keeps no
   cookies or cache and follows redirects only to the release hosts. It downloads no build.
2. It checks the list as the helper does (`Relay/src/update.rs`): a signature from a trusted key
   before anything is read, the fields, the expiry, and that the version is not below the newest
   one this phone accepted (Keychain) or `HelperRelease.floor`. Trusted keys are the two in
   `State/HelperKeys.swift` (the values of `Relay/update-key.pub`; a test compares them) and up
   to four `next_key`s from lists it accepted. Every asset address must equal the one the app
   builds itself. Each Linux build's signature must cover
   `rex-duo-helper|<version>|<platform>|<sha256>`.
3. It checks the server can run a command as a terminal's program: `server.version` reports
   `api_revision` 13 or later and the shell flavor's `options_schema` in `block_creator.list` has
   `command` and `shell`. Otherwise the sheet says how to install by hand.
4. It creates a session "Pteron Beacon setup" whose one block runs
   `/bin/sh -c <setup.sh> rexduo-setup <12 arguments>` with `shell: "none"` (`SetupBlock`). The
   script is `Relay/setup.sh`, copied into the app at build time. The arguments (`SetupArgs`) are
   the mode `2`, the version, the floor, each build's hash and size, the trusted keys joined by
   `,` (the key that signed the release list first, then the other built-in and handed-over
   keys, six at most), `ask`/`skip` for the logout setting, and a reserved `-`. Each is checked
   against its pattern; a value outside it means nothing is sent. A server at its session limit
   gets a tab in the session the app last showed instead. The app records the tab it made
   (UserDefaults) and leaves that session out of its sidebar.

**The setup code.** Each run makes a one-time code (32 random bytes as 64 hex characters,
`SetupCode`). It is in no argument, no option of the block and no log. The installer turns echo
off, reports the step `code`, and reads one line from its terminal; the app then writes the code
and a Return with `terminal.write`. It writes only while `input_mode` says echo is off and
`process` shows the block's own program in front (`foreground` is `child`, or a shell of the same
path that `child` started; `SetupCode.allows`). If that doesn't hold, or the write fails, the app
closes the tab and the sheet reads "Pteron can't get Beacon right now". The installer hands the
code to the helper it installs. The code proves something only to the run that made it, while
that run goes on: once a run failed or was stopped it asks for no proof (`setupFailed`), and Try
Again, Repair and Reinstall are new runs with new codes, so a code that leaked wins nothing.

**Progress.** The installer reports one OSC 7501 record (`id` and `app` `rexduo-setup`; `title`
is the step: `download`, `verify`, `code`, `install`, `start`, `notify`, `linger`, `done`,
`fail:<CODE>`), which moves the step list; `code` is part of Installing. Its exit code
(`child_exited`, or `process.last_exit`) decides failure; the codes and their sentences are
`SetupError(exitCode:)`. `SetupState` is the whole mapping, and it is pure.

**What decides "Connected".** Not the terminal. Three things: the installer exited with 0, the
helper showed this run's setup proof, and that helper registered. Once the installer's `start`
step is over, the app asks the helper then in `client.list` for the proof: `helper_identity` with
a `setup_challenge`, answered with `setup_proof` (HMAC-SHA256 keyed by the setup code; format in
Relay/README.md, step 2). A reply without a proof is asked again after 2 s, three requests in
all (`SetupProof.requests`; the helper answers three per code). With a valid proof the helper's
key becomes the pin, also in place of a key pinned before, so a reinstall needs no "Trust"; then
the secret is minted and `register_push` sent with `setup_seal`. A wrong proof, or none in three
replies, ends the run as "Pteron Beacon on <name> has changed": nothing is pinned, no secret is
handed over, and the helper waits for "Trust…" in Settings. From the moment the code is written
until the sheet closes, no other registration with that server's helper goes out
(`HelperAdmission`); pinning a key on first use happens only outside an install. No helper
within 60 s of the exit reads "installed but didn't start", with Repair.

**What a person does.** On a Mac, a card says to click Allow on the computer; it goes when
`helper_status.notices` is no longer `undetermined`, or on Done. On Linux, when the installer
reports `blocked` / `auth`, a card asks for the account password that lets the helper keep
running after logout. The password is written to the terminal once, only while `input_mode` says
echo is off and `process.foreground.path` is `pkttyagent` or `loginctl` in `/usr/bin` or `/bin`
(`PasswordGuard`); otherwise the card says to type it on the computer. It is never stored.

**On Windows.** The run reads the server's platform again before it starts
(`SetupTarget.decide`), and the sheet words itself for Windows from then on. The release list
must name both Windows programs, each with its own signature, and the installer
(`windows_install_url` under `helper-v<version>`, `windows_install_sha256`); a list without them
reads "isn't available for this computer yet", and a bad Windows entry never affects a Mac or
Linux install (`HelperRelease.verified(for:)`). The tab runs Windows PowerShell with the
bootstrap (`WindowsBootstrap`, docs/helper.md, "The app's bootstrap"). Beacon asks for the code
itself once its echo is off, and the app types it only into that Beacon (the record's `owner`, as
Rex names it), while `WindowsCodeGate.Request` allows it (docs/helper.md, "The app's
bootstrap"). No
card asks anyone to click Allow or for a password. The exit codes are install.ps1's
(`SetupError(exitCode:computer:)`): as on a Mac, except that 21 is an unexpected stop, 22
"Windows Security on <name> blocked Pteron Beacon" (Try Again) and 23 "<name>'s security settings
don't let Pteron Beacon install from here" (Show Details, which shows the command to install by
hand).

**Without the sheet.** "Hide" (`HelperSetupCenter.hide`) closes the sheet and lets the install
go on; the computer's row shows where it stands, "Continue" or "Show Details" (`show`) brings the
sheet back, and "Stop Install" stops it. How an install ended stays for the row until the next
one (`HelperSetupCenter.failures`); one that failed with its sheet closed keeps its tab until
then, so "Show Details" still has the installer's output.

**Ending.** The setup session is the app's own, and the app closes it and nothing else
(`SetupSessionCloser`). Every tab the app makes goes into a list in UserDefaults
(`SetupSessions`) with the ids the server gave, and leaves the list when the server has closed
it. A tab is closed by those ids and only while it is in the list; a session that merely has the
installer's name is never touched.

Before anything closes, the app reads the session (`session.view`) and closes only what is still
its own (`SetupTabClose.decide`). This holds for every close: a script that ended well, Done,
Close, Try Again, "Stop Install", and a tab left over on a connection.

| What the session holds now | What is closed | The entry |
|---|---|---|
| One window with one block, the tab's, in a session the app made for it | the session (`session.destroy`) | leaves the list |
| The tab's block alone in its window, and other windows (or a session of the person's) | that window (`session.close_window`) | leaves the list |
| The tab's block beside other blocks in its window | that block (`block.close`) | leaves the list |
| No block with the tab's id, no such session, or an answer that is no view of it | nothing | leaves the list |
| No answer (the connection is gone) | nothing | stays for the next connection |

- The script exits with 0 (an install, a repair or a removal): the tab closes at once, whether
  or not the sheet is open. The run goes on to the helper's proof without it.
- The script fails: the tab stays, because "Show details" shows its terminal (mirror mode,
  taking no touches). It closes on Close or Try Again (Try Again closes the old tab before its
  run opens a new one), on Stop or the row's "Stop Install", and when the sheet goes away after
  the installer's output was on screen.
- After each sync with a server the app closes every tab in its list for that server that no
  run in this app session uses (`SetupSessionCloser.connected`): a failed run's tab when the app
  was killed, and a close the server did not take because the connection dropped. A tab is in
  use while the install runs, while its failed run keeps it for "Show Details", and while a
  removal runs.

A dropped connection leaves the installer running; after the reconnect the app reads
`program_status` and `process` and goes on.

A helper reports when its release list expires (`manifest_expires_at`);
`HelperRelease.renewalNotice` turns a date within 30 days into a line for whoever publishes
releases. No screen shows it.

Tests: `PteronTests/HelperReleaseTests.swift`, `HelperSetupTests.swift`,
`NotificationStatusTests.swift`, `PushReconcilerTests.swift`. `-simulateHelperSetup` and
`-simulateNotifications` ([debug-args.md](debug-args.md)) show each state of the sheet and of the
Notifications screen with no server.

## The push gateway

A helper holds no Apple key and never sees a phone's APNs token, so it can be a public download.
`Gateway/` is a Cloudflare Worker that holds both:

1. The phone chooses an owner key (32 random bytes) and the device id that belongs to it (the
   first 22 characters of base64url(SHA-256("rexduo-device-v1\n" + owner key))), and sends its
   APNs token and environment under them (`PUT /v1/devices/{id}`). The gateway keeps only a hash
   of the key.
2. For each server the phone chooses a secret and its id, sends them
   (`PUT /v1/devices/{id}/secrets/{secret_id}`, labelled with the server's name, with
   `presence` when it knows whose computer it is) and hands that server's helper the gateway's
   address and the secret (`register_push`).
3. For each notification the helper posts the payload to the gateway with its secret. The gateway
   adds the APNs topic and the provider token and passes it to Apple, sandbox or production as
   the phone registered. A secret can reach one phone and nothing else.
4. A rotated APNs token is the same `PUT` with the owner key; the secrets, and so every helper,
   are unaffected.

Both `PUT`s can be sent again and give the same answer: the gateway makes nothing new and writes
nothing when it already holds what the request carries.

Owner-key routes answer `401 unauthorized` for an unknown phone and for a wrong key alike. Only
that JSON body counts as "the gateway no longer has this phone"; a 401 from anything in between
is treated as the gateway being unreachable.

The gateway also keeps desk-presence leases; only a secret flagged `"presence": true` takes part,
and clearing the flag or deleting the secret removes the phone's leases (Gateway/README.md, Desk
presence). The API, limits and deploy steps are in [Gateway/README.md](../Gateway/README.md);
`PushGateway` (`State/PushGateway.swift`) is the phone's side, tested in
`PteronTests/PushGatewayTests.swift`.

## Signing the phone up

`PushReconciler` (`State/PushReconciler.swift`) owns it. `PushRegistrar` tells it what the
person wants for each computer (`PushIntent`: paused, waiting for iOS, or on with the phone's
address) and renders what it found. In normal use the gateway is contacted once per install of
the app, for the device, and once per computer, for its secret. A switch never contacts it.

**What is stored where.**

| What | Where |
|---|---|
| The master choice, each computer's choice (`notificationsOff`), where a helper was seen (`helperSeen`), which helpers still have to hear of a pause (`helpersToTell`) | UserDefaults (`Prefs`) |
| The phone's last APNs token | UserDefaults |
| The owner key and device id; the token and environment the gateway confirmed; per computer the secret id, the secret and the helper's pinned key; what the gateway has not confirmed yet (`unconfirmed`, on the device and on each secret); secrets taken back and not yet deleted (`retired`) | one Keychain item (`KeychainRegistrationStore`, `GatewayRegistration`) |

Every Keychain item of the feature is written through `KeychainItem`:
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and never synchronizable, so it stays on this
phone and is in no backup another phone can restore. The owner key and the device id are made
once and reused, also after the app is deleted and installed again, since the Keychain item
stays.

**Written before it is sent.** The owner key and device id, and each secret with its id, are
written to the Keychain, marked `unconfirmed`, before the request that carries them. A request
whose answer was lost, and an app closed before the answer, send the same request again, and the
gateway makes one device and one secret.

**One run** for a computer compares what is wanted with what is true and does the first missing
step:

1. The master switch or the computer's switch is off: the helper is paused, if it has not
   confirmed that yet. Nothing else.
2. On, and iOS has not allowed notifications or has given no address: nothing.
3. The gateway holds the device with the current token; otherwise one `PUT`. Every computer that
   asks at the same moment shares that one request.
4. The helper there proves its key (`helper_identity`) and is admitted (`HelperAdmission`). The
   computer has a secret the gateway confirmed; otherwise one `PUT`.
5. The helper holds that secret and is not paused; otherwise `register_push` (sealed after an
   install), or `set_push_paused` false for a helper that took the secret on this connection.
6. Nothing is missing: no request to the gateway and no write to the Keychain.

**When it runs.** At launch, on the return to the front, when a server's connection comes up, on
a network change (`NetworkWatch`), on a switch, at the end of an install, for a new APNs token,
and when a helper joins or leaves a server. Runs for one computer never overlap; a trigger during
a run asks for one more after it.

**When a step fails** the run is made again by itself: after 2 s, then twice as long each time,
at most 5 minutes, each wait up to half as long again so phones don't retry in step
(`PushBackoff`). `Retry-After` on a 429 or a 503 is obeyed, and wins when it is longer: no
request goes to the gateway before that time, whatever asks for one. One computer gets 6 tries
per stay of the app in front; after them its row reads "Couldn't reconnect" with Retry, which
starts them again, as does the app's next return to the front.

**What mends itself.**

- A helper that says it holds nothing for this phone (reinstalled with the same files, or lost
  them; `registered: false` in `helper_status` or `push_presence`): it gets the stored secret
  again, if it proves the pinned key. No request to the gateway. A helper that says so more than
  twice on one connection is left alone until Retry.
- A helper that says it holds the phone paused while the computer is on (`paused: true` in
  `helper_status`, or the `paused` answer to a test): it resumes.
- A helper that proves another key: the row reads "Beacon has changed" and nothing is sent.
  "Trust…" pins the key its confirm was shown for, deletes the old secret at the gateway and
  stores one new one. It does nothing when the helper offers another key by then.
- A helper that says the gateway no longer takes its secret (`secret_dropped`, or `phone_gone`
  from a test): the phone's address was dead. The device and each computer's secret are marked
  unconfirmed and go to the gateway again once each, under the same owner key and ids. The
  computer whose helper saw the refusal gets a new secret under its id, because a helper never
  takes again a secret it saw refused.
- The gateway's own 401 for the device: the same, and the same `PUT` makes the device again.
- An empty Keychain: a new owner key and device.

**A secret the gateway refuses.** `409 conflict` to a secret's `PUT` means the gateway holds that
value in another row. The phone makes a fresh value under the same secret id, writes it before it
is sent, and sends once more. A second `409 conflict` ends the run: no automatic try follows, and
the row reads "Couldn't reconnect" with Retry. `409 too_many_secrets` ends the run at once: the
row reads "Too many computers for this iPhone" with Retry, and the app does not try again by
itself, on a trigger or on its return to the front (`PushReconciler.full`).

**Entries for computers the app does not list** (`PushOrphans`). The Keychain item stays when the
app is deleted; the list of computers does not, and a computer that is added again has a new id.
At launch, once the computers are loaded (`PushReconciler.computersLoaded`), every stored entry
(secret id, secret, pinned key) whose computer id is not in the list is set aside.

- A computer with no entry whose helper proves the key pinned in one of them takes that entry
  over as it is, outside an install: its secret is the one that helper holds, so nothing is sent
  to the gateway.
- The rest are retired: their entries leave the store and their secrets are deleted at the
  gateway through `retired`. This happens at the end of the first run after which every listed
  computer's helper has been looked at on a connection (it proved its key, is too old to, or
  there is none), or 60 s after a computer is listed (`PushOrphans.wait`), whichever is first.
- While no computer is listed, the entries stay as they are.
- Entries of listed computers are never set aside.

**A switch off or on** is `set_push_paused` and nothing else. A helper without the action answers
`not_supported`: it then hears `unregister_push` for off and `register_push` with the same stored
secret for on.

**A secret is deleted** (`DELETE /v1/devices/{id}/secrets/{secret_id}`) only by "Remove Beacon…",
by "Trust…" of a changed Beacon, when the server is removed from the app, and for a stored entry
of a computer the app does not list. A delete the gateway did not confirm is kept (`retired`) and
sent again on a later launch or return to the front. A secret taken back while its `PUT` is on
its way is deleted once more when that request has answered, since the first delete may have
reached the gateway before the secret did; when the answer was lost it stays in `retired`. The
device itself is never deleted by the app.

**A registration an earlier app version made** (through the gateway's `POST` routes) is used as
it is: the `PUT` routes serve only a computer that has no secret yet. If the gateway no longer has that device, the phone chooses an owner key and device
as a new install does, keeping each helper's pinned key.

## Contract between app and helper

The helper opens no ports; everything goes through Rex. Wire formats (arguments, results, error
codes, the signed messages) are in [Relay/README.md](../Relay/README.md), "What the app must do".
The app's side:

1. The app ends its client label with ` #<device_id>` (8 lowercase hex).
2. It finds the relay with `client.list`: the last client named `rex-push-relay` that isn't `lost`
   and whose `principal.kind` is `peer` or `windows_peer`, which Rex asserts for a client on the
   server's own machine. A client of that name from the tailnet is ignored.
3. It asks who the helper is: `helper_identity` with a 32-byte `challenge` and `device_id`. The
   reply's ed25519 signature covers `rexduo-helper-identity-v1`, the challenge, both client ids
   and the `device_id`. The app checks the signature, that `client_id` is the client it called,
   and that the signed caller id is its own `RexControl.clientID`, so a third client can't relay
   the challenge to the real helper.
4. It pins the key the first time it meets a server's helper. The same key later: go on. Another
   key: hand over nothing and show the "changed" line; "Trust…" deletes the old helper's secret,
   pins the key its confirm was shown for and registers with a new secret. A helper that doesn't
   know `helper_identity` counts as too old. During an install from the app the first-use pin
   does not apply: the helper is pinned only after it showed the run's setup proof ("Installing
   the helper from the app").
5. It registers with `register_push`: `gateway`, `push_secret` (that server's), `environment`
   (`sandbox` for debug builds, `production` for TestFlight), `device_name`, `device_id`,
   `push_version` (what this app can take in a push, `PushRegistration.version`), and
   `paused` false. The reply carries `helper_version`. Only the registration that completes an
   install from the app adds `setup_seal` (`SetupSeal`). Only a computer confirmed as the
   person's own gets `presence_key` ("Whose computer"); every other registration leaves it out,
   and a helper that held a key lets it go. Only a computer added with SSH gets `known_as`
   ("The name of a computer over SSH").
6. It reports `push_presence {active}` on background and foreground, so the helper skips phones
   that show their own notifications. It says `true` only once the app is active on screen
   ("In front").
7. It pauses and resumes with `set_push_paused {paused}`. The helper keeps the registration and
   sends a paused phone nothing; `helper_status` reports `paused`, and `send_test` answers the
   error `paused`. `unregister_push {device_id}` is sent before the helper is removed, and to a
   helper without `set_push_paused` in place of a pause. From Beacon 0.12.0, `set_push_private
   {private}` (or `private` in `register_push`) keeps names and words out of every push to this
   phone; `helper_status` reports `private`, and a helper without that field can't do it.
8. `helper_status` reports `version`, `can_update` and `updating`; `update_helper` starts an
   update and replies before the helper restarts, with `started` false when its own check finds
   nothing newer. The helper's own view of the releases in the status is not read ("Which version
   is the latest").
9. A helper that holds nothing for this phone says `registered: false` in `push_presence` and
   `helper_status`. One that has seen the gateway refuse its secret answers `register_push` with
   `secret_dropped`. What the app does: "What mends itself".
10. `send_test` has the helper send one notification to the requester's own phone;
    `helper_status` also reports `os`, `devices`, `other_phones` and `last_push_at`. A helper
    without them answers `not_supported` or leaves the fields out, and the app says so or shows
    less.
11. `helper_status` carries `keep_awake` and `load`, and `set_keep_awake {on}` turns the first
    (from Beacon 0.12.0; "The computer itself"). The app goes by the fields, never by the version.
12. `helper_status` carries `root` on a computer that can have the root program, and `root_ask`,
    `root_answer` and `root_pair` carry messages to it and back (Relay/README.md, step 14). A command
    that waits is pushed to the paired phone alone (to the old and the new one while a pairing isn't
    known to be complete), with the category `ROOT_REQUEST`, if it registered
    with `push_version` 5. That push carries `server` and no pane, and its words are the gateway's.

**What the checks separate.** The helper's per-phone checks (who may pause, resume, test,
re-register or unregister a phone, and whose phones `other_phones` counts) tell users apart by
their Rex identity. Phones signed in to Rex as the same user are that user's own devices: each
can pause, test and re-register the others.

The first `register_push` from a `device_id` the helper has never seen posts one desktop
notification on the computer, "Pteron connected" with the phone's name (`Relay/src/notice.rs`;
on a Mac from the app's own `rex-duo-notify`, so it shows as Pteron Beacon and needs the
permission macOS asks for when the app is first opened; `notify-send` on Linux when installed).
Seen ids are kept in `seen_devices.json`, so it is once per phone.

Other pushes carry `server` (the Tailscale URL as entered in the app), `session_id`, `window_id` and
`block_id`, so a tap can open the pane. A question's push of the category `AGENT_BLOCKED_ACT`
also carries `record` (the id of the status record that reports the wait, left out when the
record has none), `fp` (the wait's
fingerprint, 16 hex characters) and, from Beacon 0.10.0, `at` (the time of its newest report, as
Rex wrote it), so an action can answer it and no other. From Beacon 0.11.0 a finish carries them too,
with the category `AGENT_DONE_ACT`, but only for an app that registers with `push_version` 3. A question
whose request can be answered carries `ask`, the request's id, in their place, with the category
`AGENT_CHOICE` (the whole permission, which can be allowed there) or `AGENT_PICK` (fixed words or the
question), for an app with `push_version` 4, and 6 for `AGENT_CHOICE` (Relay/README.md, step 13). With `opens` = `pane` beside it only the
notification's buttons can answer, and a tap opens the pane. The gateway sets the APNs topic, the
bundle id `dev.abrahamgonzalez.rexduo`. The full payload is in Relay/README.md, step 7.

## The app's side

`PushRegistrar` (`State/`, owned by `AppModel`) and its `PushReconciler` implement the contract.
Their pure parts are in `PushSupport.swift` (tested in `PteronTests/NotificationTests.swift`) and
`HelperTrust.swift` (`HelperIdentity`, `HelperFailure`, `SecretLabel`;
`PteronTests/HelperTrustTests.swift`).

- Device id: the first 8 hex digits of `identifierForVendor`. `PushIdentity.clientLabel` builds
  `"<device name> #<id>"`, shortening the name to fit Rex's 64 bytes.
- Environment: read from the build's `embedded.mobileprovision` (`aps-environment`), so a Release
  build installed with a development profile still says `sandbox`. No profile (TestFlight, App
  Store) means `production`; the simulator is always `sandbox`.
- Sign-up runs after each server's bootstrap and on the other triggers above. What a connection
  learned of its helper belongs to that connection (`ServerConnection.connectionSerial`), so a
  resync on the same connection costs nothing, and a new connection has the helper prove its key
  and take the secret again. While the master switch is off and nothing waits to be told,
  nothing is called.
- Presence: `push_presence` false on background (inside a background task,
  `State/BackgroundTask.swift`) and true on foreground and after each registration made while
  the app is in front, since a resumed connection keeps its client id.
- **Renewal.** A helper keeps "in front" for 3 minutes after it was last told (`CLAIM_LIFE` in
  `Relay/src/desk.rs`), so a phone whose `false` never arrived stops counting by itself. While
  the app is in front it sends `push_presence {active: true}` again every 60 s to each helper
  that holds the phone, which leaves room for two lost calls. `becameActive()` starts the
  repeats, whether or not the registrar has started, and `enteredBackground()` ends them before
  it sends `false`; nothing is repeated in the background. `PresenceRenewal`
  (`State/PresenceRenewal.swift`) holds the timing, with the clock passed in
  (`PteronTests/PresenceRenewalTests.swift`).
- **In front.** `PushRegistrar.inFront` starts false, and only `becameActive()` sets it, which
  `PteronApp` calls at the `.active` scene phase. So a launch that never reaches the screen tells
  no helper that the phone is in use, and the helper goes on sending its pushes. There is no gap
  either way: a registration that ends before the app is active is followed by the
  `push_presence true` that `becameActive()` sends, and one that ends after sends its own. Such
  a launch also opens no connection at all ([architecture.md](architecture.md), Launch).
- iOS turning notifications off changes nothing on the phone, at the gateway or on a helper: the
  choices and the sign-up stay.
- A helper too old for the gateway refuses the registration, and its row reads "Beacon needs an
  update"; Update replaces it through the installer.
- `project.yml` gives the app `aps-environment` (development; export for App Store Connect
  switches it to production) and `com.apple.developer.usernotifications.time-sensitive`.

### The computer itself

`ComputerReadings` (`State/`, owned by `PushRegistrar`; `PteronTests/ComputerReadingsTests.swift`)
keeps what a Beacon says of its computer: Keep Awake While Agents Work, and whether it is busy.

- **Which Beacon.** `PushReconciler.provenRelay` finds it, also while notifications are off or
  paused there. The Beacon must prove the key pinned for the computer, once on a connection. Where
  this phone was never signed up, where the key is another one and on the sample computer, nothing
  is asked. Nothing is pinned or signed up this way.
- **Keep Awake** is in the menu of a computer's row in Settings → Computers, with a check mark, and
  one line under the address: "Kept awake: an agent is working" or "Not kept awake on battery".
  Without the field, or while the computer isn't connected, there is no switch and no line. It is
  one switch for the computer, so another phone may turn it: the page asks how it stands when it
  opens, when the app is back in front, and when a connection or a Beacon is new.
- **One place asks.** Every `helper_status` that the app reads for itself, for these and for the
  version in the Notifications rows, goes through `ComputerReadings.read`: one request per computer at
  a time, shared by all who want it meanwhile, none in the background, none for a page that opens
  within 5 seconds of the last one. After a registration or a change of the switch it asks anew, once
  a request from before has ended. ("Show Details" asks on its own, also a Beacon this phone isn't
  signed up with.)
- **A Beacon that gives no answer** may have restarted while the app was away: the computer's client
  list is read, and another Beacon there is taken as changed, so the next read finds it. This is also
  how a paused computer, which no sign-up looks at, gets its new one.
- **The check mark follows Beacon's answer, not the tap.** After a refusal or a lost answer the
  status is asked again; when that fails too, the row goes and a notice says that the change
  couldn't be confirmed. A status asked for before a change doesn't undo it. Two seconds after
  switching on the status is read once more, since Beacon takes hold a moment after its answer.
- **Busy** is shown only where a computer is chosen ([sidebar.md](sidebar.md), Which computer).
- There is no timer.

### Whose computer

The gateway keeps one flag per secret, `presence`: the secret's computer is one of the person's
own. The app sends it with the secret's `PUT` as a JSON boolean, and only when it can tell:

| What the server says | `presence` |
|---|---|
| Its owner's login and this phone's login are both known and equal, without case | `true` |
| Both are known and differ | `false` |
| Either is unknown: a tagged server, a local connection, a name that is not a login, no answer yet | not sent |

`ServerIdentity.isConfirmedOwn` (RexKit) is the first row. It is stricter than the offer to
install Beacon, which only holds back when the two logins are known to differ. A request without
the field leaves the gateway's flag as it is.

A secret confirmed before the app knew the owner has no flag yet. Once per launch and computer,
when sign-up has nothing left to do and the answer is known, the reconciler sends the same secret
once more with the flag (`PushReconciler.flagOwnership`); the gateway writes only the flag, or
nothing when it holds it already. A change of the answer is sent once in the same way. This is
no part of signing up: a request that fails changes nothing in Settings and is made again the
next time the app comes to the front. A computer that is turned off is not flagged.
`PteronTests/PushOwnershipTests.swift` counts the requests.

**The presence key.** The helpers on the person's own computers name a desk to the gateway by a
tag made with a key only those helpers and the phone hold, so the gateway can match what two of
them say without being told which desk it is. The phone makes the key: 32 bytes from the
system's random source, as base64url without padding (43 characters, `PresenceKey` in
`State/PushGateway.swift`; the helper reads it with `PresenceKey::parse`, `Relay/src/presence.rs`).

- It is made the first time a computer of the person's own is registered, written to the store
  before it is sent, and reused. It lives in the registration's Keychain item (`KeychainItem`).
  A registration that starts over starts without a key, and the next own computer to register
  gets a new one.
- It goes to a helper in `register_push`, and only for the first row of the table above: the
  same answer that sends `presence: true` (`PushReconciler.ownership`). It never goes to the
  gateway.
- A helper registered before the answer was known, or before it changed, is registered once more
  on that connection: with the key when the computer is the person's own, without it otherwise,
  which takes the key away. A paused computer stays paused and gets this with the registration
  that resumes it.
- The key has one way out, `PresenceKey.wireValue`, used for that call. Every description of it
  and of the record that holds it reads `<redacted>`.

`PteronTests/PresenceKeyTests.swift` covers all of this with stand-ins.

### The name of a computer over SSH

A push names the server it came from, by its Tailscale address. A computer added with SSH may have none, and
the app's address for it names its sshd. So the app gives such a computer's Beacon a name for it:
`pteron-computer:<ServerConfig.id>`, as `known_as` with each registration. That is a random id of the app's own. It says
nothing of the computer or its owner, is known before anything is connected, and stays when the computer is renamed, moved in the
list or given another address. Beacon 0.13.0 puts it into this phone's pushes.

- `PushRoute.matches` compares such a name with the computer's id alone, and any other `server` by host as before. So a
  tap, every button (Enter, Interrupt, Reply, Deny, Allow Once) and the clearing up find that one computer, also with the
  app closed. A computer that was removed and added again has a new id: nothing answers for the old one.
- An older Beacon ignores the argument and sends the Tailscale address, or the path of Rex's socket. A path fits no
  computer. A **tap** then opens the one computer over SSH whose loaded sessions hold the push's `session_id`
  (`AppModel.source`); with none or several nothing opens. A **button** never looks for its computer like that.
- Computers on Tailscale get no name, and nothing changes for them.
- A phone that goes back from SSH to Tailscale is refused (`not_your_device`) while its registration through SSH is
  there. Removing the computer added with SSH from the app takes it away, or it is removed at the computer: [root-commands.md](root-commands.md), Between Tailscale and SSH.
- Beacon keeps one registration for a phone, so a computer that is in the app twice, with SSH and with
  Tailscale, brings one push for each question. On a Mac and on Linux the registration through SSH wins, whichever
  came first: its pushes open the computer added with SSH, and the other one says in Settings that they come
  through that one (`Helper.through`). The app knows both by the key their Beacon proved.
- Removing a computer deletes its secret at once. Beside that, while the connection lasts and within its 5 s,
  its Beacon is asked whether the registration it has came this way, and then to forget it
  (`PushReconciler.forget`). After that the app's other entries of that computer register again, whatever came of
  it. Two entries that come the same way (both with SSH, or both with Tailscale) are one to Beacon: it is asked
  nothing, and the one that stays takes the registration over. A computer that can't be reached isn't waited
  for: its Beacon gives the phone up only after the gateway refused two pushes a minute or more apart.

`PteronTests/SSHPushTests.swift` holds this.

### Clearing notifications that no longer hold

A push about an agent stays in Notification Center after the agent was answered at the computer.
While the app is in front, `NotificationTidier` (`State/NotificationTidy.swift`) removes the ones
that say nothing true any more, with `removeDeliveredNotifications`. It shows and plays nothing.

- Only `AGENT_BLOCKED`, `AGENT_BLOCKED_ACT`, `AGENT_DONE`, `AGENT_DONE_ACT`, `AGENT_CHOICE`,
  `AGENT_PICK` and `AGENT_REPLY_KEPT` are ever removed. A `NOTICE` is its only copy and always stays, and so does the test notification.
- `AGENT_REPLY_KEPT` holds a reply that waits as a draft: it goes once that draft was seen, sent or
  emptied, whatever the agent does, and only while its pane is there. When the pane or its session is
  gone the draft may be gone with it, so the notification, the last copy of the person's words, stays. So it does when
  its computer is no longer in the app.
- On a server whose agents' states have all been read on a live connection
  (`ServerConnection.agentsCurrent`), a question or a "finished" goes when the agent in its pane
  does not wait now; a pane that is gone counts as not waiting. The pane is the payload's
  `block_id`, whatever the notification's identifier is.
- Any other notification from a server no longer in the app goes too, but only while every server of the
  app is known: one that is not connected has not said its name yet, so the push may be its own. One with the
  app's own name for its computer goes at once: it can be from no other.
- Anything that can't be told stays: no `server` or `block_id` in the payload, a server that is
  offline or still loading.

A pass runs when the app becomes active, when a server's agents have just been read, and when an
agent changes state while they are known, at most once a second, and never in the background.
Opening a pane starts no pass: the pass after the change of state covers a pane the person opened
and answered. `NotificationTidy.stale` is the rule (`PteronTests/NotificationTidyTests.swift`).

### Without names and words

While Require Face ID is on ([architecture.md](architecture.md), Require Face ID) each Beacon
sends plain words in place of names and messages. The place stays in the payload, so a tap still
opens the pane; there is no `record` and no `fp`, so there is no Enter and no Interrupt.

- `register_push` always carries `private`, and a switch of the setting sends `set_push_private`.
  An answer to that, or `private` in `helper_status`, confirms it. Until then the computer is in
  `Prefs.helpersToHide`, also over a restart of the app, and `PushReconciler` tries again as for
  anything else that is missing. A paused Beacon is told before it is resumed.
- A Beacon before 0.12.0 can't do it: its status has no `private` and it doesn't know the action.
  That is no failure and nothing is retried (`PushReconciler.cannotHide`). Settings names it under
  the switch: "Notifications from Studio still show their text. Update Pteron Beacon there." A
  computer that is offline is named too, "until Pteron connects there".
- Delivered notifications with words in them are removed when the setting goes on, and that
  computer's once more when its Beacon confirms (`NotificationTidier.clearWords`). Those that name
  nothing stay (`NotificationTidy.namesNothing`).
- What replaces an answered notification names nothing either: "Open Pteron to answer."
- **A Reply** (from a Beacon that still sends the fields, or a notification from before) types nothing: the
  setting is asked first of all and before each write (`GlanceActions.refuses`). The text is kept as a draft,
  and what is said of it is that same line, also the notification that is due in case iOS ends the app. A tap
  opens the draft once the app is open. When the setting goes on, what is due is removed too. The text is
  never quoted, so one that finds no room on disk while the setting is on is lost.

### Tapping a push

`AppDelegate` sets the notification delegate in `didFinishLaunching`, so it also gets the tap that
cold-launched the app; the route waits there until the app attaches its model.
`PushRoute(userInfo:)` reads `server`, `session_id`, `window_id`, `block_id`. `AppModel.open(_:)`
finds the server by host (as entered, or the Tailscale name it reports) or by the app's name for it (above), waits up to 30 s for the
session to load, focuses the pane and sets `openRequest`; `RootView` closes any sheet and shows that
tab. With `ask` and no `opens` in the payload, the sheet for that request opens over the pane, after the lock
([agent-choices.md](agent-choices.md)). `AGENT_BLOCKED`, `AGENT_DONE`, `NOTICE`, `AGENT_REPLY_KEPT`, `AGENT_PICK` and
`QUESTION` and `ROOT_REQUEST` are registered without actions; iOS groups by the payload's `thread-id`.

### Answering from a notification

Deny and Allow Once on a request that Beacon can answer are in [agent-choices.md](agent-choices.md). This is
about the question that it can only name.

Beside Show, a question's notification has Enter and Interrupt: Return (`\r`), or the
key that stops the agent and keeps it open (Esc for the agents the app knows but aider, Ctrl-C for
aider and any other program), typed into the agent's pane, as from the watch
([glance.md](glance.md), Actions from the wrist). iOS shows them when the notification is expanded or long-pressed, and nowhere else. There
is no setting, prompt, sound or haptic for them.

- **Which notifications have them.** The category `AGENT_BLOCKED_ACT`
  (`AppDelegate.notificationCategories`), which Beacon 0.6.0 and later sends for a question whose
  push names its wait (`record` and `fp`). `AGENT_BLOCKED` has no actions, so a push that can't
  name its wait shows no button that could only fail. The same goes for a dialog of Qwen Code that Beacon knows to ask
  for more than the push shows. Both actions ask for the unlocked phone
  (`.authenticationRequired`), since they type into a terminal; Interrupt is destructive. Neither
  opens the app.
- **Show is the first action** of every category that has any (this one, Reply's and `AGENT_CHOICE`). It opens
  the app where a tap does. A Double Tap on Apple Watch runs the first action that isn't destructive, so that one
  must never type or answer anything. A test checks it for every category.
- **Enter takes the agent's highlighted answer**, often "Yes", as on the watch and at the
  keyboard. The long press and the unlock stand in for the watch's confirmation. The button reads
  "Enter", never "Yes": it types a key, and what the key means is the agent's. An action is
  refused when the question is no longer the one the notification shows.
- **The fingerprint** is Beacon's `policy::fingerprint` and the app's `ActionGuard.fingerprint`,
  one function written twice (Relay/README.md, step 7). `Relay/fixtures/fingerprints.json` holds
  the cases; `cargo test` and the RexGlance tests both read it.
- **The same words asked again.** The fingerprint is the same for both questions. The app
  refuses an old one when the push names its report in `at`, the record's `updated_at` as Rex
  wrote it ([glance.md](glance.md), Actions from the wrist). The gateway takes `at` as an
  optional field (Gateway/README.md), and Beacon sends it from 0.10.0. A push from an older
  Beacon is checked by the words alone: one that outlived its question, because the next
  one's push was held or didn't arrive, can still answer the same words asked again.
- **A record without an id.** Most agents report on the pane's root record, whose id is empty.
  That tells no two waits apart, so only its report names it (`Target.isNamed`): with `at` the
  wait can be answered, without it never. Beacon 0.11.0 sends such a question with `fp` and `at`
  and no `record`, to phones that registered with `push_version` 2; an earlier Beacon sends it
  without actions.
- **What a tap does** (`NotificationActions`, `State/NotificationActions.swift`).
  `NotificationDelegate` hands it the response, and tells iOS the response was handled only once
  all of the following has ended, inside a background task.
  1. `PushAction.target` builds the wait from the payload: the server is found as a tapped push
     finds it (`PushRoute.matches`), and `session_id`, `block_id`, `record` and `fp` are taken as
     they are, and `at` when the push has one. An address that fits none of the app's servers, or more than one, is refused: an
     action never guesses where to type.
  2. `GlanceActions.handle` reads the pane's status now, guards and types once, as for the
     watch ([glance.md](glance.md), Actions from the wrist), so an agent that moved on after the
     tap is found out by the read. With the app in the background it uses one short connection
     that starts no server (`OneShotActionChannel`).
  3. The action's id is the request's identifier, the delivery time and the kind, so a tap that
     reaches the app twice types once. The delivery time is in it because the identifier is the
     push's collapse id, which the pane's next question from the same record has again.
- **A launch with no view.** After the app was swiped away, the system starts it for an action in
  the background and builds no scene. `PteronApp.init` leaves its model for the delegate
  (`AppDelegate.launching(with:)`), which takes it in `didFinishLaunching` and gives it to the
  actions only: no server starts and push registration does not begin. A missing model is waited
  for, 5 s at most (`NotificationActions.Parts.modelLimit`). The status read and the write have
  `GlanceActions`' limits (5 s and 8 s), and the write to Notification Center 2 s.
- **When the system's background time runs out first**, the action ends inside the expiry
  handler: the notification is put back as not sent (handed to Notification Center, not waited
  for) and iOS is told the response was handled. The run under way types nothing afterwards:
  `mayWrite` is asked right before the write, and again by the connection as the last thing
  before the text is handed over (`ActionCalls.write`). An expiry after the notification was dealt
  with changes nothing.
- **One wait is answered once, whoever asks.** The same wait can show on the watch and as a
  notification, and an agent's status needs a moment to change after a key. For 15 s after a
  write left for a wait (`GlanceActions.Parts.answeredFor`), another action for the same server,
  pane, record and fingerprint types nothing, and the watch hears `changed`. A notification is
  never removed for this, because an agent can ask the same question again within those 15 s; it
  is put back like any action that typed nothing. An action that arrives while another for the
  same wait is under way waits for that one's answer and never types.
- **The same tap delivered twice** types once, and the second leaves the notification as the
  first one left it or will leave it.
- **What the notification becomes** (`PushAction.outcome`):

  | The action | The notification |
  |---|---|
  | typed, and the computer took it | removed |
  | not typed: another action answered this same wait in the last 15 s | put back: "Already answered a moment ago. Open Pteron if it's still waiting." |
  | the same tap again | left as it is |
  | not typed: the agent no longer waits, or waits for something else | put back: "The question changed. Open Pteron to see it." |
  | not typed, or not known to be: the computer couldn't be reached or didn't answer in time, the server is not in the app or is there twice, the app's model didn't come in time, or the system's time ran out | put back: "Couldn't send. Open Pteron." |

  "Put back" is a local notification with an identifier of its own (`PushAction.unsentIdentifier`), since iOS
  cleared the one that was tapped: the question is never lost, and the agent's next one, whose push has the first one's
  identifier again, is neither replaced nor hidden by it. A later word about the same pane replaces the earlier one. For the same reason a notification is removed only while the
  one in the list is still the one that was tapped, by the time it was delivered. The word shows as a banner,
  also in front (`PushPresentation`), because the person who just tapped takes it for sent otherwise. It is
  `active`, so a Focus holds it back, and has no sound and no actions (category `AGENT_BLOCKED`), and keeps the title, the subtitle, the thread and the
  payload's fields, so a tap opens the pane and the tidier removes it like any question. This and the word about
  a reply (below) are the only notifications the app makes itself.
- **Where the app types nothing** (a test launch, `GlanceActions.enabled`), an action types
  nothing either.
- **What the two keys say.** `fp` is a hash, and `record` is the id the reporting program gave its
  status record, which Beacon sends only when it is written as an identifier (Relay/README.md,
  step 7). Neither holds the question's words.
- **An app build without the actions** has no category of that name, so iOS shows it no button,
  and a tap opens the pane. Its tidier doesn't clear `AGENT_BLOCKED_ACT`; a "finished" from the
  same record still replaces it.

Tests: `PteronTests/NotificationActionsTests.swift` (with a stand-in connection),
`Packages/RexGlance` `FingerprintVectorTests`, `Relay/src/push.rs` and `policy.rs`.

### Replying from a notification

A finished or failed agent's notification has one action, Reply: a text field, on the unlocked
phone only. What is typed goes to that agent as a message with Return, without opening the app.

- **Which notifications have it.** The category `AGENT_DONE_ACT`, which Beacon 0.11.0 and later sends
  to an app that registered with `push_version` 3 (`PushRegistration.version`), with `fp`, `at` and
  `record` as for a question. `AGENT_DONE` has no action.
- **What happens** (`ReplySender`, then `GlanceActions.reply`, over the connections the other actions use):
  1. The text becomes one line without control characters. Before anything else, also before the app's
     model is there, a local notification with the text is due in 60 s, for the case that iOS ends the
     app without a word. If Notification Center doesn't take it, nothing is typed.
  2. The text is written to disk as a draft of the pane, with a note of the reply (`SavedReply`: its id, the
     result it answers, the time; [architecture.md](architecture.md), Drafts). If that fails, nothing is typed
     and no other draft is touched. From here on the reply counts as one that may have been typed.
  3. The pane is looked at (`PaneLook`): `program_status`, `process`, `modes`, and the screen with its cursor
     (`size`, and `format` as `vt` with `extra_cursor`, drawn once by `GhosttyInputRows`). Nothing is typed
     unless all of this holds: the top record is that very result (`ReplyGuard`: record, words and `at`);
     the program in front is the very process that reported it (the record's `owner`, id and name) and the
     agent the record names, so no shell, `ssh`, editor, or other agent that this one started; bracketed
     paste is on; and the cursor stands in the agent's main message field (`AgentPrompt`) with nothing
     written in it, or with text that may be cleared (below). What was typed on this phone and is still on its way to the pane is waited for first,
     2 s at most (`InputActivity.settle`). No launcher in
     front of or behind an agent is made an exception. On Linux, where Claude Code's own installer names the
     program by its version, the agent is told by the program's path.
     - The field is known by its rows, for Claude Code (`❯` between two rules across the pane) and Codex
       (`›` down to an empty row, and no dialog's keys under it). It is empty with nothing behind the cursor
       or only the agent's hint, which is drawn faint. The same field takes text for a side conversation, a
       teammate or a new session, and only the hint tells: Codex's must start with "Ask Codex", and Claude
       Code's must not be one of those, also when a narrow pane cuts it. In a list, a filter, a question,
       shell mode, the search in earlier messages, another agent or a layout the app doesn't know, nothing is
       typed. `AgentPromptTests` holds the screens. After a release of either that draws its field
       differently, replies are kept as drafts until the rows here are brought up to date.
     - A reply that the agent would take as a command, or that ends in the name of a file or a skill
       (`/`, `!`, `@`, `$`, `#`), isn't typed either: Return would pick from the list it opens.
     - **Text left half typed in the field is deleted, and only the reply is sent.** This is for Claude Code and
       Codex, the two whose field the app knows; no other agent gets a reply typed at all. `AgentPrompt.halfTyped`
       says where. The hint that tells the main field is gone once something is typed, so the rows around it must
       tell: for Claude Code a plain rule above, or one with a name and "⏺ main" in the list below, and a mode that
       is "on"; for Codex one column, a status line that doesn't end with another agent's name, and a last row
       without hints but the known ones. The cursor must stand at the text's end, and all of the text on the screen,
       16 rows at most. All else stays as it is, and the reply is a draft: a session of Claude Code that the person
       named (a subagent's field looks the same), a message recalled from history, vim's normal mode, Codex's vim
       and plan mode.
     - A second look 1 s later must find the very same text, and 10 s must be left for the reply, asked
       again in the moment the keys leave. Then Ctrl-U goes, twice for each row, in one write and once: in both
       agents it deletes to the line's start, then the line end, and in an empty field nothing. (Claude Code ignores 64 presses in one write.) Never Ctrl-C, which can quit, or Escape,
       which opens and closes things. The pane is looked at, up to 8 times 0.3 s apart, until the field is empty by
       the strict rule above, hint included. Until then it may only hold what the look before found, or a
       beginning of that (`HalfTyped.shrinks`). More text, other text, a field or a screen that isn't recognized, or a
       field that doesn't empty in time ends it: the reply is kept, and the field is never cleared a second time.
       A look that catches the agent in the middle of drawing can't be told from somebody typing, so it may end it
       too. Then the reply is a draft though nobody typed. Text typed and deleted again between two looks isn't seen.
     - The person is told that the text was cleared only where the field was seen to be empty. Else the words say
       that it may have been cleared, and to check the pane.
     - The app keeps no copy of what it deletes. What is typed at the computer after the second look and before
       the keys arrive, about one round trip, is deleted too: Rex has no write that depends on the screen. A person who
       gave Ctrl-U another meaning in the agent's settings gets that. In a side conversation of Codex, in a narrow
       pane and with an extension's status line, nothing on the screen tells it from the main one: its text could be
       cleared, but the reply doesn't follow, as the hint then tells.
  4. The text goes once, as a bracketed paste.
  5. The pane is looked at again, up to 8 times 0.3 s apart, until the field shows the text (`AgentPrompt.holds`):
     all of the text and nothing else, wrapped or not, up to the cursor.
     The same words elsewhere, or an agent's mark for a long paste, don't count. Each look, here and in step 3, checks
     all of step 3 again, also that the result's record still names the program in front as its owner.
  6. Return goes once, as a write of its own. Anything typed on the phone in that pane since before
     the look of step 3 holds it back, and the keys of step 3 and the paste of step 4 too, whatever connection or stream it went
     through (`InputActivity.typed`). The focus a terminal reports by itself is not typing.
- **Limits.** 20 s in all after the app's model is there (`Parts.replyLimit`), inside the about 30 s iOS
  gives. When iOS's time ends first, nothing more is typed and the person is told in that moment. A text
  over 700 characters is kept as a draft: agents show such a paste as a mark, so its Return would never go.
- **Once.** A tap that reaches the app again types nothing, also after a relaunch. Another reply to the same
  result is held back for 15 s after the first was typed, and for 40 s when an earlier launch took the
  first (`ComposeIntake.replyHold`).
- **What the person sees.** Sent: nothing, and the result counts as seen (`SeenResults.answered`). iOS clears the
  notification that was answered. The app never removes it, because its identifier is the pane's and the
  record's (`collapse_id` in `Relay/src/push.rs`), which the agent's next question has too. Otherwise one
  of its own, a banner without a sound too (`reply-<id of the reply>`), says why, with the person's words:

  | What happened | Where the text is |
  |---|---|
  | nothing was typed | a draft in the pane; a tap opens it in Compose (`AGENT_REPLY_KEPT`, which goes once that very draft was seen, sent or emptied) |
  | the field was cleared, and nothing of the reply was typed | the same draft; the words say that the text in the pane was cleared |
  | the keys that clear the field left, and it wasn't seen to be empty | the same draft; the words say that the text may have been cleared |
  | nothing was typed, and there is no pane or no room on disk to keep it | in the notification |
  | typed, Return held back | in the agent's input as far as is known, and a copy as a draft |
  | nobody knows | a copy as a draft; the notification says to check the pane first |

  In the last two cases Compose says over the draft that it may already be in the pane, also after a
  relaunch (`ComposeDraft.maybeTyped`), until it is sent or emptied.

  Nothing ever sends such a draft by itself. Where the look of step 3 found the agent, the draft is for that
  one alone (`ComposeDraft.recipient`), as comments on changes are.
- **Not in Recent Messages** ([terminal.md](terminal.md)). A message is listed only when the app's own connection
  knew the agent from Send until after the arrival. A reply mostly goes over a short connection that hears no
  events, so that can't be known. The draft it may leave is listed like any other once it is sent from Compose.
- **What can't be known.** Between the last look and a write the agent can move on; Rex has no write that depends on a report.
- **An agent over `ssh`**, one the app doesn't know, and a Rex that tells no `owner` or `modes` get no
  reply: it is kept as a draft. So is one to an agent that leaves the
  terminal's cursor elsewhere than in its field.

Tests: `PteronTests/NotificationReplyTests.swift`, `AgentPromptTests`, `ReplyGuard` in `WatchActionTests`.

### Testing

- The loop: `PteronTests/PushReconcilerTests.swift` counts the requests at stand-ins for the
  gateway and the helpers, with time moved by hand (`PushStandIns.swift`).
- Simulator registration: stop the installed helper (Relay/README.md, "Verify by hand"), run
  `cargo run --manifest-path Relay/Cargo.toml -- run --dry-run --verbose` and launch the app with
  push on. Simulators on Apple silicon get sandbox tokens; `-pushToken <hex>` (debug builds)
  fakes one and skips the permission check, and `-pushGateway <url>` registers with another
  gateway.
- Push taps: `xcrun simctl push <sim> dev.abrahamgonzalez.rexduo payload.json` with the payload
  above, app in the background or not running, then tap the banner. With `"category":
  "AGENT_BLOCKED_ACT"`, `record` and `fp` in it, the expanded notification shows Enter and
  Interrupt.
- Toasts: a throwaway `zz-` session printing OSC 7501 `blocked` (Relay/README.md, "Verify by
  hand").
