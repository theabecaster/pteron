# Debug launch arguments

Pass them after the bundle id: `xcrun simctl launch <id> dev.abrahamgonzalez.rexduo -autoOpen zz-test`.
Each is a UserDefaults key for that run only. They work only in Debug builds, except
where an entry says otherwise; `-autoOpen` and `-sizing` also work in the benchmark's `BENCH` build. Debug log lines below are read with
`xcrun simctl spawn <id> log show --last 1m --predicate 'eventMessage CONTAINS "<MARK>"'`.

## Servers, network, offline

- `-autoOpen <session label>`: open that session's first tab. A label that doesn't exist opens
  nothing. Such a launch asks only that session's ports what they answer ([terminal.md](terminal.md),
  Ports, "Which ports show"), so it makes no tunnel in another session.
- `-secondWindow <session label>`: where a new window is offered, open one on that session's first
  tab. A label that doesn't start with `zz-` is refused. It counts as a test launch by itself: no
  window opens a real tab. Use it with `-autoOpen zz-…`. `-secondWindowTimes <n>` closes the
  window and opens it again, `n` in all; the log says `SECOND_WINDOW <n> windows=… panes=…`.
- `-sizing mirror`: keep the Mac's pane sizes instead of fitting panes to the phone.
- `-servers 'Name=https://…,Other=http://127.0.0.1:8765'`: use these servers instead of the saved
  ones. A missing `.ts.net` host, a closed port or a 403 shows the real offline screens. Such a
  launch opens no tab by itself (`LaunchTab.picksOnItsOwn`), only the session `-autoOpen` names.
  Without `-autoOpen` it would open the tab viewed last or the top one, a real session, and fit
  mode would take and resize its pane. So every launch with `-servers` carries `-autoOpen zz-…`.
  `-servers x` leaves the list empty, so the app connects to nothing.
- `-sample <session>/<tab>`: the sample computer alone, with no saved or `-servers` computer,
  open at that tab (`-sample web-app/filters`, `-sample web-app/dev`, `-sample api`; with no tab,
  the session's first). Safe: it connects to nothing real. It counts as a test launch (no
  first-run guide, no remembered tab is opened or saved) and starts no push, but it is not one
  for the widgets: the snapshot is written, so widget and watch screenshots can use it. The saved
  drafts, recent messages, what was shared to the app, the results seen and the tab last on screen are
  neither read nor written.
- `-openLinks YES`: when a program asks to open a link ([terminal.md](terminal.md), Links a program
  opens), Open is tapped a second after it may be. The log says `LINK_OPEN <host> <opened>`. Use
  it with `-autoOpen zz-…` and a `rex open` of your own in that session.
- `-simulateOffline <kind>`: every server shows that offline screen and none connects. Kinds:
  `noInternet`, `offPrivateNetwork`, `hostNotFound`, `notAnswering`, `notAllowed`, `insecure`,
  `updateServer`, `updateApp`, `badAddress`, `signInRefused`, `signInCut`, `identityUnknown`,
  `identityChanged`, `sshTooOld`, `rexClosed`, `rexStopped`, `forwardingRefused`, `rexNotRunning`,
  `unknown`, `tunnelDown` (every computer silent
  together). `-simulateRetrying YES` holds Try Again in "Trying…".
- `-simulateNetwork offline|offPrivate|onPrivate`: pretend the phone has no path, is off the
  tailnet, or on it, so real errors classify as they would there. With `offPrivate`,
  `-simulateTailnetAfter <seconds>` has the phone join the tailnet that long after launch: the
  guide's pairing code then opens the scanner by itself, and a scanned code's Tailscale card
  offers Try Again.
- `-wakeTest drop|unreachable`: as the app goes to the background, drop the control connection,
  as iOS does a suspended app's sockets on a device (a simulator keeps them). `drop` reconnects
  on the return, inside the wake's grace: no offline screen. `unreachable` fails every attempt
  from then on, so the offline screen shows when the grace runs out (`ForegroundWake`).
- `-dropTest <after>,<away>`: `after` seconds after a computer's first sync the app drops its
  control connection and every data socket to it with the app in front, and no attempt gets
  through for `away` seconds (`RexControl.loseHostForTesting`). The server takes the dropped
  control socket for a closed one and ends the client at once, so the return is a new client:
  what a missed pong or a route change does on a device. Each owner event a pane hears logs
  `OWNER_EVENT <block> reason=<reason> previous=<none|me|other> owner=<none|me|other>`.
- `-netDelay <ms>`: add a simulated round trip to every server's calls and terminal streams
  (`LinkDelay`, RexKit): half before each request leaves and half after its answer; three round
  trips from the moment a new data socket is opened before its first message (TCP, TLS 1.3 and
  the WebSocket upgrade), then half per message either way. It is a model, not checked against a
  real slow link. It delays without limiting: a burst stays a burst. Events, file transfers and
  tunnels are not delayed. Typed input is checked against the screen and the connection before the
  delay, not after it, so a Return can still leave after a change within that half. Without the
  argument a write leaves in the turn it is checked. Over SSH a pane's check at a return can pass
  output that still waits in the delay (`pingBehindMessages`). Also in the benchmark's `BENCH` build.
- No argument: a Debug build logs one `CONTROL_API negotiated=<n> server=<n>` line per control
  connection (the API revision it got and the newest the server speaks), one
  `CONTROL_SYNC creators=read|kept` line per full sync (whether it read `block_creator.list`), and
  `SCENE_VISIBLE servers=<n>` when it starts its servers ([architecture.md](architecture.md),
  Launch).

## First run, pairing, Beacon, notifications

- The first-run guide ([architecture.md](architecture.md), First run) shows on a fresh install by
  itself; no test launch shows it. `-onboardingDone NO` brings it back for one run on an install
  with no server (Release too: it is the saved flag's key). `-guideStep
  tour|agents|connect|pairingCode` opens it at the first card, the second card, the checklist, or
  wherever "I Have a Pairing Code" leads (the scanner on a tailnet, else the checklist at its
  Tailscale step); `-guideComputer windows|linux` picks Windows or Linux on the checklist (any
  other value, Mac); `-guideDemo YES` plays it through by itself (Get Started, Continue,
  Continue, Windows, Linux, Back, Skip, Not Now), for a recording. With `-simulateNetwork
  offPrivate` the Tailscale step shows unticked.
- `-requireFaceID YES -simulateLock <seconds>`: launch locked ([architecture.md](architecture.md),
  Require Face ID), with iOS's check played: it passes after that many seconds. `0` refuses, so
  the locked screen stays. Without `-simulateLock` iOS asks for real.
- `-simulateScan <payload>`: open "Pair via QR Code" at launch and read this payload as if the
  camera had (the simulator has no camera). `open` only opens the scanner. With `-settings
  addServer` it scans from that page, and `-simulateOffline <kind>` makes the check fail that way.
  `-simulateCamera denied|restricted|unavailable` shows the scanner in that camera state.
  `-simulateIdentity 'os=linux,account=sam,owner=sam@x.com,viewer=me@x.com,sessions=api|web,count=5,helper=no'`
  gives a scanned code that identity card with no network. `-pairHost <https address>` opens the
  flow at that address, as a tap on a known computer does.
- `-simulateSSH <page>`: open Connect with SSH at that page, with a made-up computer: `form`,
  `identify`, `changed`, `password`, `refused` (a wrong password), `key` (no passwords there),
  `readOnly` (the key can't be written), `refusedThere` (it is there and refused), a `ConnectionProblem.Kind` such as `rexStopped`, or `card`
  with `-simulateIdentity`. Nothing is sent and nothing is kept.
- `-simulateHelperSetup <state>`: show the helper install sheet in that state, with no server and
  nothing running. States: `offer`, `preparing`, `download`, `verify`, `install`, `connecting`,
  `allow`, `password`, `password-wrong`, `password-computer`, `lost`, `connected`,
  `connected-allow`, `denied`, `manual`, `changed`, `error-release`, `error-timeout` and
  `error-<exit code>` (10 to 21, or any other number for "stopped"). `-simulateHelperSetupOS linux`
  makes the computer a Linux one; `-simulateHelperSetupKind repair` titles the sheet "Repairing".
  Use it with `-servers x`.
- `-simulateNotifications <name>`: show Settings → Notifications in that state, with no server
  and nothing registered; the controls do nothing. One name per row of the two tables in
  [notifications.md](notifications.md).
  - The master switch: `master-off`, `master-not-asked`, `master-on`, `master-quiet`,
    `master-denied`, `master-no-address` (with two healthy computers where the switch lists them).
  - A computer, listed first with a healthy one under it: `healthy`, `update-available` (the
    Beacon before the newest; the simulated release list says 0.3.1), `off`, `offline`,
    `turns-off` (turned off while it could not be reached), `not-installed`, `needs-manual`,
    `setting-up`, `waiting`, `setup-failed`, `too-old`, `not-running`, `connecting` (on, and its
    Beacon has not said its version yet), `reconnecting`, `reconnect-failed`, `changed`,
    `click-allow`, `limit` (the notification service asked for an hour's wait), `too-many` (it
    holds as many computers for this phone as it takes), `removing`, `remove-failed`,
    `updating`, a test's results, `test-sent` and `test-failed`, and `agent-access` (off, and
    this phone may read agents' answers there).
  - `all` lists one computer per state under made-up names. `long-names` gives the longest lines
    a long computer name, to check how they wrap. `confirm-remove`, `confirm-trust`, `confirm-access`, `details`
    and `how` open the screen with that confirm or sheet up over the first computer; a row's menu
    has none, because iOS opens a menu only for a touch.
  - Use it with `-servers x -settings notifications`. `-settingsScroll` scrolls that page, and
    with `-settings main` opens it: `notifications` shows the master switch at the top,
    `notifications.<n>` puts its n-th computer (from 0) at the top, and `end` shows the end of
    the page. A target already partly in view stays where it is.
- `-pushToken <hex>`: use this APNs token and skip the permission check (push registration in a
  simulator).
- `-pushGateway <url>`: register with another push gateway (https, or http on this machine).
- `-notificationsScript <steps>`: act on the first computer's row in Settings → Notifications as
  taps would, for runs against a real server: steps separated by commas, from `ready`, `off`,
  `on`, `flips:<n>`, `masterflips:<n>`, `test`, `remove`, `install`, `fix:<seconds>` (the row's
  one button), `sleep:<seconds>`. Each step writes the row to the log, category
  `notifications-script` (`State/NotificationsScript.swift`).
- `-helperReleaseMirror http://127.0.0.1:<port>`: read the helper's release list from a copy of
  the release folders served on this machine (still checked against the built-in keys).
  `-autoHelperSetup install|repair`: start that on the first server to connect. With
  `-pushToken`, the install doesn't ask iOS for the notification permission.

## Layout and postures

- `-simulateDuo <posture>[,<posture>…]`: lay the root out at that window size with its size
  classes, its insets and a fake fold (red dashed line). A list cycles every `-simulateDuoEvery`
  seconds (default 10). The postures are described once in `DuoSimulation.postures`
  (`State/Posture.swift`); window in points, insets as top, leading, bottom, trailing:

  | Posture | Window | Insets | What it is |
  | --- | --- | --- | --- |
  | `unfolded` | 951×669 | 0, 0, 20, 84 | Inner screen, landscape, flat fold at 475.5 |
  | `book` | 951×669 | 0, 0, 20, 84 | The same, partly folded: a 40 pt fold from 455.5 |
  | `unfoldedPortrait` | 669×951 | 44, 0, 20, 0 | Inner screen, portrait, flat fold at 475.5 |
  | `tabletop` | 669×951 | 44, 0, 20, 0 | The same, partly folded: a 40 pt fold from 455.5 |
  | `folded` | 466×678 | 0, 0, 34, 84 | Outer screen, bar on the right |
  | `foldedLandscape` | 678×466 | 0, 0, 34, 84 | Outer screen on its side, bar on the right |
  | `foldedLandscapeBarLeft` | 678×466 | 0, 84, 34, 0 | Outer screen on its side the other way, bar on the left |
  | `halfWindow` | 475×669 | 0, 0, 20, 84 | Right half of the inner screen in Split View |
  | `halfWindowBarLeft` | 475×669 | 0, 84, 20, 0 | Left half of the inner screen in Split View, bar on the left |
  | `iPhone` | 402×874 | 62, 0, 34, 0 | iPhone, portrait |
  | `iPhoneLandscape` | 874×402 | 0, 62, 20, 62 | iPhone, landscape, Dynamic Island on either side |
  | `proMaxLandscape` | 956×440 | 0, 62, 21, 62 | iPhone Pro Max, landscape |

  - **The insets reach the sidebar and the tab.** The root is laid out inside them, so they pick
    the inline sidebar or the drawer (the outer screen on its side is 594 pt inside its bar: a
    drawer), and the sidebar and the tab get them as their safe area: panes, title bar and
    sidebar rows stay inside, except the panes' bottom with the keyboard down, which runs to the
    window's edge as on a device with square corners (the simulated window has no corners: check
    them in the device simulators, `simctl io screenshot --mask=black`). Backgrounds run under
    them to the window's edge. With the simulated keyboard up the bottom inset is gone.
  - **Where the numbers come from.** The window's `safeAreaInsets` in the simulators: the outer
    screen postures on the iPhone Duo (`foldedLandscapeBarLeft` in `landscapeRight`, where
    `verticalBarEdge` is leading); `iPhoneLandscape` on the iPhone 17, which reports the same
    insets in both landscape orientations. `halfWindowBarLeft` is `halfWindow` with the bar on
    the outer edge, where Apple puts it in Split View ([duo-layout.md](duo-layout.md)); the Duo
    simulator can't show the inner screen. The inner screen's insets, `iPhone` and
    `proMaxLandscape` are rough.
  - **Not simulated.** The vertical bar itself: `verticalBarEdge` comes from the real device, so
    the sidebar toggle and the tab's actions stay in the title bar and the inset is empty.
  - **Posture pixel matrix.** A change to layout is compared with its base in every posture
    above, each with the sidebar showing and with `-sidebar closed`, in a `zz-` session with
    `-focus none`. Run base, branch, base again: what differs between the two base runs is noise
    (the sidebar's pulsing status dots, the simulator's clock and home indicator). A new posture
    goes into this table and so into the matrix.
- `-simulateDuoPlain YES` with `-simulateDuo`: draw no fold line and no border, for the store
  screenshots (`scripts/store`).
- Fit mode's log (Debug): every `terminal.resize` logs `FIT_RESIZE <block> <cols>x<rows>`, to
  count what a fold costs; `-simulateDuo unfolded,book -simulateDuoEvery 0.2` flips faster than
  book mode settles and should log none. Each take before a resize logs `FIT_OWN <block>` (the
  pane came on screen, the app came back, tap to fit); a pane that finds another client has it
  logs `FIT_LOST <block> <why> server=<cols>x<rows>` (`resize`, `unapplied`, `owner`, `refused`,
  `guard`); the one claim a pane makes when it finds itself at another grid with nothing claimed
  logs `FIT_GUARD`. Each size the stream reports logs `FIT_SIZE <block> <cols>x<rows> mine=<0|1>`
  (1 when this client set it). A pane that takes its size back after the connection dropped logs
  `FIT_TAKE_BACK <block> server=<cols>x<rows>`, and one the server gave back `FIT_BACK`.
- `-simulateTent <degrees|off>[,<degrees|off>…]`: the hinge reports these angles instead of the
  real ones, one after the other every `-simulateTentEvery` seconds (default 10); `off` is no
  hinge. `-simulateTent 90` shows the agent board after the one-second hold;
  `-simulateTent off,90,17,10 -simulateTentEvery 3` goes in, stays in at 17° and leaves at 10°
  (`TentDetector`). With `-simulateDuo` the posture supplies the rest: `folded`,
  `foldedLandscape` and the iPhone postures go into tent, the postures with a fold never do, and
  neither does `halfWindow`, which doesn't fill its screen. `-simulateDuo folded,book` leaves
  tent by the fold. Entering and leaving must log no `FIT_RESIZE` line.
  `-boardReturnAfter <seconds>`: the board comes back that long after the last touch, instead of
  60 s. `-hingeLog YES`: one `HINGE angle= status= division= fills= tent=` line (log category
  `hinge`) for each change of a degree or more, of the status, of the fold or of tent, to see on
  a device what the hinge reports.
- `-boardDemo <scenario>`: the agent board at launch, filled with made-up agents
  (`Features/Board/BoardDemo.swift`). The app uses no server in such a run, whatever is saved or
  passed with `-servers`, and a tile's tap does nothing. Scenarios: `none` (no machines), `0` (a
  machine, no agents), `idle`, `1`, `3`, `6`, `12` (7 tiles and "+5 more"), `machines` (two
  machines and one not connected yet), `offline` (last known tiles, dimmed), `stale` (a quiet
  machine and one that is down with a waiting agent: the headline says "Reconnecting…", not "All
  quiet"), `states` (every state), `long` (long names, messages and places), `churn` (states that
  change every 0.3 s, for the once-a-second reorder), `kinds` (one agent of each kind, for their
  marks). Use it with `-simulateDuo folded` or `foldedLandscape`, in Light and Dark Mode.
- `-sidebar closed|open`: start with the sidebar hidden, or shown (a drawer too). `-focus none`:
  don't give the active pane the keyboard. `-settings <page>`: open Settings at that page: `main`
  (the top level), `servers`, `appearance`, `keyboard`, `notifications`, `about`, or a page under
  one of them, `addServer`, `darkTheme`, `lightTheme` or `acknowledgements`, whose Back then leads
  to its parent.
- `-navigation tabs|sidebar`: use that navigation style for this run ([tab-mode.md](tab-mode.md)).
  It is the setting's own key (`Prefs.navigation`), so it works in Release too: it stands in for
  the saved choice and leaves it as it was. A change in Settings during the run applies at once
  and is saved; the next launch with the argument starts from the argument again.
- `-sidebarMode agents`: start the sidebar in Agents mode for one run.
  `-sidebarCollapsed '("m:<server id>", "s:<server id>:<session id>")'`: fold those groups for
  this run (`SidebarCollapse` keys).
- `-showAgents YES`: open the Agents sheet at launch (`AgentsSheet`, the Agents list for a layout
  without the sidebar).
- `-showNewTask <message>`: open New Task with that message once the tab on screen has loaded, with
  two agents listed. The sample computer offers it in such a run: use it with `-sample`. It lists no
  folders, so Start works there with Home Folder only, and opens a plain shell.
- `-runActionDemo <state>`: the card that asks about a Rex action (docs/glance.md, Run Rex Action)
  with a made-up action and computer; nothing runs. States: `ready`, `renamed`, `connecting`,
  `unreachable`, `running`, `ran`, `failed`, `unknown`.
- `-showPorts YES`: the first machine's ports button in the sidebar opens its popover as soon as
  it shows, once (`PortsList`). In tab mode the first computer that connects has its ports sheet
  opened instead (`PortsSheet`).
- `-stripPopover chip` (tab mode): open the session popover from the session chip, once,
  `-stripPopoverAfter` seconds (default 3) after the chip shows. `-stripRow <name>` then taps a
  row, `-stripRowAfter` seconds (default 2) after the popover shows, as a finger does: the popover
  closes and what the row presents waits for it ([tab-mode.md](tab-mode.md), The dismissal wait).
  Rows: `settings`, `agents`, `goTo`, `renameSession` and `closeSession` (the session on screen),
  `add` (the first computer that isn't added), `ports` (the first heading with a ports globe).
  `StripPopoverTest`.
- `-stripChip close|closeOthers|rename` (tab mode): run that action on the chip of the tab on
  screen, once, `-stripChipAfter` seconds (default 3) after the chips show: `close` as a tap on
  its close button, the others as its menu's rows. In a tab with two panes or an agent, `close`
  puts up Close Tab's question by the button; the answer is left to a finger. `StripChipTest`.
- `-launchPeel fold`, `-launchSlow <factor>`, `-launchHold <seconds>`: the launch transition
  (`LaunchTransition.swift`).

## Widgets, watch, links

- Links: `xcrun simctl openurl <id> rexduo://waiting` (or `rexduo://open`, `rexduo://pair`,
  `rexduo://pane?…`) fires a control's or a widget's link. A Debug build logs
  `OPEN_LINK <link> run|queued` for each link, `OPEN_WAITING <step>` when a jump ends,
  `OPEN_PANE <step>` when a pane link ends, and `OPEN_LINK <link> refused` when a control's intent
  could not open its URL. With `-autoOpen <label>` a link jumps only to agents in that session.
  `openurl` starts a stopped app without launch arguments; [glance.md](glance.md), Testing, has
  the safe way to test a cold launch.
- `-glanceDemo <scenario>`: write a made-up snapshot for the widgets and reload them, once, when
  the app's scene shows (`GlanceDemo` in `Packages/RexGlance`). Scenarios: `quiet`, `working`,
  `error` (one error, nobody waiting), `one`, `several`, `many` (11 waiting: "+N more"),
  `machines`, `stale` (one of three machines down), `offline`, `aging` (ten minutes old), `old`
  (three hours old), `long` (more agents than the snapshot lists), `empty` (connected, no agent
  running), `unpaired`, `light-in-dark` (the light theme in both slots), `kinds` (one agent of
  each kind), `sample` (the app's Sample Computer: two generic agents wait, one is done; no
  maker's name or mark, for store screenshots), `newer` (a file from a later, incompatible app),
  `none` (no file). Use it with `-autoOpen zz-none`, so the app opens nothing; it logs
  `GLANCE_DEMO <scenario>`. Without it, a test launch (`-servers`, `-boardDemo`, `-autoOpen`,
  `-simulateOffline`) writes no snapshot at all. The scenario also goes to a paired watch simulator that has the watch app.
- The watch app takes `-glanceDemo` for its own file, and `-glanceDetail YES` to open on the
  first waiting agent (`later` opens it 2 s after launch), `-glanceDemoThen <scenario>` to replace
  the snapshot 4 s after launch, `-glanceDim YES` to draw as with the wrist down, and
  `-glanceScroll`, `-glanceAsk`, `-glanceOutcome` (with `-glanceOutcomeKind interrupt` to name the
  action) and `-glanceConfirm` for the actions ([glance.md](glance.md), The watch).
- `-glanceLive YES` with `-autoOpen <label>`: write the real snapshot in a test launch, with only
  the agents of the session with that label, so no other session's name reaches the file. A Debug
  build logs `GLANCE_WRITE seq=<n> bytes=<n>` for each write. The file is in the simulator's App
  Group container: `xcrun simctl get_app_container <id> dev.abrahamgonzalez.rexduo
  group.dev.abrahamgonzalez.rexduo`, then `glance/snapshot.json`.

## Panes, input, files (use a `zz-` session)

Most of these type into, resize or act on the pane on screen: run those only with
`-autoOpen zz-…`.

- `-typingAids prose|raw`: every pane's keyboard aids, whatever its program
  ([terminal.md](terminal.md), Input): `prose` to look at an agent's keyboard (the suggestion
  bar, corrections) in a `-replay` pane or a `zz-` session.
- `-typeTest 'text\n'`: type into the active pane once it is live. With `-scrollBackTest
  <seconds>`, scroll two pages back first and type that much later.
- `-keyboardTest '<step>;<step>…'`: show and hide the software keyboard over the active pane once
  it is live (`Features/Terminal/KeyboardTest.swift`).
  - Steps: `up`, `down`, `scroll:<points>`, `drag:<points>` (a drag let go there, which ends at
    the pin within a row of it), `type:<text>`, `jump` (a tap on the jump-to-bottom button),
    `wait:<s>`, `rotate:<portrait|landscapeLeft|landscapeRight>` (a real change of the window's
    size, traits and safe area), `tap:<column>,<row>` (a finger's tap on that cell, from 0,
    decided by the host as a real tap is; it logs `tap … keyboardUp= outcome=`), `away` (waits
    until the app has left the front and is active again), `reconnect` (restarts the pane's
    stream and waits until it is current), `compose[:<draft>]`, `close` and `yield` (open Compose
    with that draft and close it, as ✎ does, or give the terminal the keyboard with the card still
    open), and `<step>+<step>` (no pause between them: `away+tap:3,1` taps right after the return).
  - For `away`, send the app away with `xcrun simctl launch <id> com.apple.Preferences` and bring
    it back with `xcrun simctl launch <id> dev.abrahamgonzalez.rexduo`, which leaves a running app
    as it is; `openurl` would put the system's "Open in" question over it.
  - Each step logs (`KEYBOARD_TEST`) the grid, the cover, the scroll position
    (`y=<offset>/<offset at the pin>` in points), the button's state, `jump=`, `unseen=` and
    `first=` (the terminal is first responder). A second line gives, on screen, the keyboard's
    last reported end frame `kb=x,y,wxh` (`null` before any report), the key bar's frame `bar=`
    (`none` out of a window), compose's card `card=` and whether its field has the keyboard
    `compose=`, the pane's bottom `paneBottom=` (at or above the bar's top while the keyboard is
    up) and the input mode's language `mode=`.
  - The simulator shows the software keyboard only with Connect Hardware Keyboard off.
  - The Duo simulator can't fold (its inner screen stays dark), so a fold's change of window is
    driven by a turn: `-keyboardTest 'rotate:landscapeLeft;wait:3;rotate:portrait'` on the iPhone
    Duo simulator, with `up` first for a fold with the keyboard up, and `-simulateDuo
    folded,unfolded` on an iPad for the folded and unfolded sizes. After each change the step's
    line should say `active=1 following=1 shift=0` with the keyboard down, and the log one
    `FIT_RESIZE` per pane on screen. Screenshots on the Duo need `--display=1`.
- `-findScript '<step>;<step>…'`: drive find over the active pane once it is live and log each
  step with the keyboard notifications it caused (`FIND_SCRIPT`, also on stdout for
  `devicectl … --console`): `up`, `hw`, `down`, `resign`, `open`, `menu`, `type:<text>`, `esc`,
  `focus`, `done`, `next`, `prev`, `tap`, `gate`, `wait:<s>` (`Features/Terminal/Find/FindScript.swift`).
  `-findScriptEvery <s>` spaces the steps. `-findHandover spacer` tries the fallback hand-over,
  `-findHandover nil` the variant with no accessory on the find field (it lost the keyboard in the
  simulator), `-findCarriesCommands YES` the field carrying app commands itself (`FindHandover`).
- `-answerDemo <state>`: opens Last Answer over the tab on screen with a made-up answer, with nothing
  asked of any computer: `text`, `cut` (its end left out), `ask` (the question; Allow works, and is
  followed by the sentence about the next answer), `allowing` (Allow was tapped; the tab on screen
  stands in for the one it runs in), `failed` or `moved`. For example
  `-sample web-app/filters -answerDemo text`.
- `-choiceDemo <state>`: opens the sheet that answers an agent over the tab on screen with a made-up request,
  with nothing asked of any computer: `short`, `danger`, `edit`, `everywhere`, `always`, `long`, `question`, `partly`, `ask`
  (the permission; Allow works), `note` (Allow is followed by what couldn't be changed), `unread`, `pane`, and
  `unsent`, `ended` and `unsure`, which come after a button. For example `-sample web-app/filters -choiceDemo danger`.
- `-rootDemo <state>`: opens a made-up root command in its sheet, with nothing asked of any computer and nothing signed:
  `install`, `restart`, `names`, `long`, `unexplained`; `faceid` (iOS's own panel over it); how it ends: `sent`, `running`, `notrun`, `unsure`, `denied`, `answered`, `nothing`,
  `unreached`, `notours`, `unread`, `tooold`, `changed`, `unavailable`; or a step of the setup: `setup-about`, `setup-off`, `setup-noface`, `setup-problem`, `setup-lines`,
  `setup-confirm`, `setup-digits`, `setup-question`, `setup-no`, `setup-paired`. For example `-sample web-app/filters -rootDemo install`.
- `-changesDemo '<step>;<step>…'`: every terminal pane has Changes, with made-up replies in the
  Beacon's place, and the steps run in the active pane (`Features/Changes/ChangesDemo.swift` lists
  them): `-sample web-app/filters -changesDemo 'open;file:2;select:5-6;write:Why both?;done'`.
- `-filesTest '<step>;<step>…'`: drive sending files and Open in the active pane once it is live
  (`Features/Files/FilesTest.swift` lists the steps): `keyboard`, `menu`, `reveal`,
  `send:<Mac path>|<Mac path>`, `sendAsIs:…`, `sendTree:<Mac path>|…` (files and folders where
  they are, as the Files picker gives them where the computer takes folders), `paste:<image path>`,
  `open:<text>`, `cancel`, `tapNotice` (the notice's button, Cancel or Try Again, wherever it
  draws), `composeMenu`, `messages`, `pickMessage` (Compose's + and Recent Messages; Compose is
  opened by `-keyboardTest compose`), `wait:<s>`. The files land on the pane's computer and their paths are typed.
  - The file browser: `browse`, `insert`, `browseAt:<path>` open it; then `go:<path>`,
    `enter:<name>`, `up`, `filter:<text>`, `hidden`, `tap:<name>`, `insertPath:<name>`,
    `insertHere`, `share:<name>`, `save:<name>`, `shareFolder:<name>`, `saveFolder:<name>`,
    `select:<n>`, `refresh`, `done`.
  - `run:<action>` runs `pane.go_to_directory`, `pane.insert_path`, `pane.insert_file` or
    `pane.insert_photo` as a bound key does, and `lose:<method>` records that the pane's host
    lacks `list_dir`, `upload_begin` or `download_begin`.
  - The browser lists the folder the session's shell is in, and inserts type into that shell:
    start the `zz-` session in a folder made for the test (`rex new zz-test -c <folder>`).
- `-recentMessages YES`: made-up messages in Recent Messages, in a test launch (`-sample`,
  `-autoOpen`), which otherwise lists none.
- `-filesListDelay <seconds>`: every listing of the file browser waits that long first, to see it
  while it loads.
- `-shareTest '<step>;<step>…'`: drive sharing in the active pane once it is live
  (`Features/Files/ShareTest.swift` lists the steps): `screen`, `styledScreen`, `all`, `styledAll`
  (each with `:bar:leading` or `:bar:trailing` to point at that edge), `selection`, `cancel`,
  `dismiss`, `wait:<s>`. Each sheet logs `SHARE_ITEM <text|file> <bytes> <path>`.
- `-goTo anything|sessions|commands`: open the palette two seconds after the first tab shows, as
  its key would; `-goToQuery <text>` types that text into it half a second later
  (`Features/GoTo/GoToDebug.swift`); `-goToRun <seconds>` runs the selected row that long after it
  opened, as Return does (the row acts on the pane); `-goToClose <seconds>` closes it again that
  long after it opened, as Esc does.
- `-panesTest '<step>;<step>…'`: run Arrange's commands on the tab on screen, two seconds apart,
  through the same paths as the menu and the keys (`Features/Tab/PanesTest.swift`). Only in a
  `zz-` session you made.
  - Steps: `swap`, `moveTo:<n>`, `newTab`, `balance`, `closeOthers` (confirmed), `tab:+1`,
    `tab:-1`, `dragTab:<gap>`, `dragSession:<gap>`, `wait:<s>`; for floating windows
    `tapFloat:<n>` (a tap on the first pane of the n-th drawn float from the back, from 1),
    `minimize`, `minimizeAll` and `restore` (the first minimized float's row); for a narrow
    window's float sheet `sheet:large`, `sheet:medium`, `sheet:hide` (back to the tab),
    `sheet:next`, `sheet:prev` (a swipe on the grabber) and `sheet:show<n>` (the n-th float from
    the front in the floats' menu); and `swipe:+1`, `swipe:-1` (a sideways swipe on the pane
    shown: the pane beside, or past either end the tab beside).
  - After each it logs `PANES_STATE` with the session's tabs, their panes, split ratios and
    floating layers, the tab shown, the pane shown, the shown tab's focus on the computer
    (`macFocus=`) and the sheet's float and size (`sheet=<layer>/<size>`); a float tap logs
    `FLOATS_TAP` with what it sent.
- `-portsTest '<step>;<step>…'`: drive ports in the active pane once it is live
  (`Features/Ports/PortsTest.swift` lists the steps). It makes a tunnel block, so use a `zz-`
  session with a test server started in it.
  - Steps: `list`, `menu:<port>`, `link:<url>`, `yes:<url>`, `no:<url>`, `fetch:<path>`,
    `parallel:<n>`, `done`, `wait:<s>`. It logs `PORTS_LIST`, `PORTS_ROUTE`, `PORTS_FETCH`, and
    the forward logs `PORTS_LISTEN`, `PORTS_NEW_BLOCK`, `PORTS_CONN <end>`, `PORTS_CLOSE`,
    `PORTS_SWEEP`.
  - Mark Up Page's steps: `page` (a small page of the app's own, so `-sample` will do and no
    computer is asked), `scroll:<points>`, `markup`, `draw`, `next`, `pick`:
    `-sample web-app/filters -portsTest 'page;wait:3;markup;draw;next;pick'`.
  - A ports row's steps, for a port in any tab of that session: `process` (one
    `terminal.process` read, `PORTS_PROCESS`), `watch` (each change of the pane's ports and
    foreground from then on, `PORTS_EVENT`), `owner:<port>` and `row:<port>` (what the app holds
    of the port's process and what the row offers, `PORTS_ROW`), `ask:port_owner:<port>` and
    `ask:port_share:<port>` (the Beacon's own answer to an app it doesn't hold,
    `PORTS_ASK_BEACON`), `browser:<port>`, `stop:<port>`, `restart:<port>`, `confirm:<port>` and
    `cancel:<port>` (`PORTS_BROWSER`, `PORTS_STOP`, `PORTS_RESTART`).
- `-portsOwner <hex of a port_owner answer's JSON>` with `-portsTest`: answer `port_owner` with
  that object in the Beacon's place and say the Beacon can hand pages out. A simulator is no
  registered phone, so a real Beacon tells it nothing about a process; this gives a row its Stop
  through a wrapper and its Restart there. Only with facts read from the processes of your own
  `zz-` session.
- `-forceStatus '<text>'`: every pane shows its status chip with this text once it opens and each
  time it is live, to look at the chip over any output. With `-replay <file>` it needs no server.
- `-tapTest col,row[;col,row…]`: tap those cells as a focused finger would, `-tapTestAfter`
  seconds after the pane is live (default 3), and log each result to `Documents/tapTest.txt`.
  `-tapTestType <text>` types after the last tap.
- `-predict never|always`: predicted echo's gate for every server, whatever the link's round trip.
  `always` is the slow level, so every guess is underlined. Without it the gate follows the
  measured round trip; `-netDelay 150` makes a link slow enough.
- `-selectionDemo <steps>`, `-selectionDemoDelay`, `-selectionDemoStep`, `-selectionLoupe off`:
  [selection.md](selection.md), Debug launch arguments.

## Sidebar measurements

- `-renderCount YES`: log one `RENDER_COUNT` line every 5 s with how often the sidebar's bodies
  ran since launch (`sessionLists`, `tabRows`, `tabRowLabels`, `statusLeaves`, `portButtons` for
  the machines' ports buttons and `portRows` for the rows of their lists), how many progress
  values were written (`progressWrites`), how often the tab screen and the pane menu's Arrange ran
  (`windowScreens`, `paneMenuItems`), and how often the tab strip and its chips ran (`tabStrips`,
  `tabChips`), to check that progress reports re-render only the status leaf and that an agent's
  spinning title re-renders neither.
- `-sidebarFoldBench <cycles>`: 8 s after launch, fold and open every machine and session that
  many times, as a tap does, and log one `SIDEBAR_FOLD_BENCH` line (rows, frames, late frames,
  worst frame, and the worst frame of each fold and each open, sorted). `-sidebarFoldBenchScope
  session` folds only the biggest session; `-sidebarFoldBenchAnimate never` switches at once, for
  comparison. The saved fold state is put back. Read it with `--last 2m`; on a phone the line also
  goes to stdout, so `xcrun devicectl device process launch --console …` prints it. Numbers mean
  something only from an optimized build (`SWIFT_OPTIMIZATION_LEVEL=-O` on the Debug
  configuration).

## Replay and performance

Unless an entry says otherwise, these also work in the benchmark's `BENCH` Release build
([ghostty-engine.md](ghostty-engine.md), Measurements).

- `-ghosttyDemo <path>`: no server; replay a capture in a bare terminal view (`GhosttyDemoScreen`,
  Debug only). `-demoCols N -demoRows N -demoFontSize S` set its grid and font, `-demoTheme <id>`
  its theme, and `-demoScrollTest <step>` scrolls by program once the file is in (rows above the
  bottom, `top`, `bounce`, `pageup`, `fling`, which logs `SCROLLPERF`, or `type`).
  `-demoSelect c0,r0,c1,r1` (a drag), `-demoSelectWord c,r` (a long press) and
  `-demoSelectOutline YES` (outline `selectionRects` too) apply a selection for a screenshot
  (`GhosttySelectionDemo`).
- `-replay <file>`: no server; feed a capture to a real pane (`ReplayScreen`, whose header
  describes each option). `-replayCols N -replayRows N` set the grid (default: the largest that
  fits), `-replayChunk <bytes>` the chunk size for files without their own (default 16384),
  `-replayRate max|<bytes/s>` the pace (default: a timed file's own delays), `-replayDelay
  <seconds>` the wait before the first output of a file with no snapshot (default 1), and
  `-replayFontSize <points>` the font.
- `-terminalFont <PostScript name>`: draw the panes, a replay's too, in this font for one run
  (`Menlo-Regular` is on every device). A name iOS doesn't have shows Not Installed in Settings,
  and a replay stops with a line that says so, in the `-perfLog` result too. What is saved about the
  chosen font stays as it is. A replay looks for the font once, before iOS could be asked for one
  that another app installed: that one isn't there for it.
- `-replayKeys bar|compose[:draft]|reply:<draft>`: the replay's pane takes the keyboard a second in, and with
  `compose` opens Compose with that draft (`reply`: with a reply from a notification that may have
  arrived, and the line over it), to look at the key bar and the compose card without a
  computer.
- `-perfLog <name>`: measure the pane into `Documents/perf/<name>.json` (`PerfProbe`); with it,
  `-perfIdle <seconds>` and `-perfScroll <seconds>` add an idle phase and a scripted fling through
  the scrollback.
- `-perfSwitch <n>`: switch between the panes of the tab on screen n times, forward and back, as
  a swipe does, `-perfSwitchEvery <seconds>` apart (default 1.5). The result's `mounts` holds
  every pane mount (cold, parked or resumed) with its time to the first frame and to the current
  screen; a mount of the switch phase also has both times from the switch itself
  (`sinceSwitchFirstFrameMs`, `sinceSwitchCurrentMs`) and the main thread's longest slice and busy
  time in the 400 ms from it (`switchLongestSliceMs`, `switchBusyMs`). `-perfSwitchType <text>`
  types the text into each pane as it comes back from the park and records when the server
  answered the write; `-perfSwitchWalk YES` goes back for the first half of the switches and
  forward for the second, which in a tab of n / 2 + 1 panes ends on the last one with all the
  others visited. With `-autoOpen zz-…` only, since fit mode claims the panes.
- `-findTest <needle>` opens find on the replay's pane before the first byte, and `-findSteps <n>`
  then steps n matches 100 ms apart after the replay (a `find` phase).
- `-linkMarks YES`: write the moments of a launch, a pane's opening and a return, one line each, to
  `Documents/perf/link.jsonl` (`LinkMarks`): the process's start, the app's and its model's, the scene, the end of its turn, the dial, the welcome, the
  bootstrap's answer, the tabs, the saved text, each pane socket with its class and pane, a pane's mount, READY, its early picture, its
  restored screen, its first frame after the mount on the display (`shown`; the simulator takes the GPU's word), the screen of
  its first showing handed to the GPU, its fence down, and all metadata read. Debug and `BENCH` builds. For the slow
  link benchmark (`scripts/bench/link/app.mjs`; docs/development.md, The slow link benchmark).
- `-aheadClass default`: panes loaded ahead on a slow link get ordinary sockets instead of ones that give way, to compare
  both in one build. The mark `socket` names each pane socket's class. Debug and `BENCH` builds.
- `-perfClean YES` deletes `Documents/perf` and `Documents/bench` and quits.
- `-peelLeadIn <seconds>` and `-drawables 2` are A/B switches for the device benchmark.
- `-echoTest <name>`: key-to-echo on the active pane once it is live (`EchoProbe`). It types
  `-echoKeys` distinct letters (default 30) `-echoEvery` seconds apart (default 0.4) through the
  software keyboard's path, after `-echoStart` seconds (default 3), then clears the line with
  Control-U and writes `Documents/perf/<name>.json`: for each key the time to the server's answer
  to its write, to the output that echoes it, and to the first frame that shows it, with medians
  and p95. `-echoWalk YES` first goes back two panes and forward two, as `-perfSwitchWalk` does,
  which leaves two panes warm, and waits `-echoAfterWalk` seconds (default 3). It types into a
  real shell: use `-autoOpen zz-…`. Unlike `-typeTest`, which sends its text in one write, every
  key is a keypress of its own.
  - With predicted echo ([terminal.md](terminal.md), Predicted echo) each key also has
    `predictedMs` (the first frame that shows its guess; none on a fast link) and
    `firstVisibleMs` (the earlier of the guess and the echo), and the result holds the
    predictor's counters (`drawn`, `confirmed`, `mismatched`, `mismatchedDrawn` for guesses the
    user saw taken back, `vanished`, …), a `trace` line with the screen row for each wrong guess,
    cap or reset, when a key's write left (`leftMs`), and a key's cost in microseconds on the main
    thread and the feed queue (`mainSendUs` for the host's whole send, `mainKeyUs` for
    prediction's part, `mainGateUs` for the gate alone, `feedKeyUs`, `feedSliceUs`). A `-perfLog`
    result of the same run holds all of it under `echo`.
- `-echoScript <file> [-echoDelay <ms>] [-echoLoops <n>] [-echoPause <s>]`, with `-replay <capture>`: the pane
  is a real stream on a scripted link that opens with the capture (plain output gets the script's
  grid) and answers every call after the delay (default 150 ms), and a recorded typing session (`PteronTests/Fixtures/echo`) is typed
  into it at its own pace, `-echoLoops` times (default 1), `-echoPause` seconds apart (default 1). No server. The benchmark's `predict`
  scenarios; a file name without a folder is looked for beside the capture. With `-predict never`
  the pane's stream gets no gate at all (`predict-off`).
- `-portsLoop <n>`: no computer needed. Open the browser `n` times on a page the app serves to
  itself on 127.0.0.1, as fast as each page loads, closing it each time (`PortsLoop`). Use it with
  `-autoOpen zz-none -sizing mirror`, so no pane is touched.
  - It logs `PORTS_LOOP opens=<k> footprint=<MB>` after 5 opens, after 30 and after the last,
    then `PORTS_LOOP done growth=<MB>` (the last less the one after 30), and writes
    `Documents/perf/portsLoop.json`.
  - Memory can rise by about 5 MB over the first 25 or so opens and is level after, so every open
    from the 30th on must cost nothing: `scripts/bench/ports-loop.sh <sim-id>` runs 100 and fails
    when they end more than 1 MB over 30. It also prints the last reading less the one after 5,
    which fails nothing.
  - `-portsLoopHold <seconds>` keeps each page up that long, for a screenshot (`-portsLoop 1
    -portsLoopHold 10`); `-portsLoopLandscape YES` turns the iPhone on its side first;
    `-portsLoopBare YES` opens a sheet with only a `WKWebView` in place of the browser (the
    script's `--bare`); `-portsLoopReadHold <seconds>` waits after each reading, with
    `Documents/perf/portsLoop-at-<k>` written first, for a memory tool to look.
