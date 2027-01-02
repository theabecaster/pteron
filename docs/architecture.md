# Architecture

## Layers

App → Features → State → RexKit. State also uses RexSSH, which uses RexKit. Features also use DesignSystem. Nothing points back up.
The app and its extensions use `Packages/RexGlance`, which uses nothing of ours.

| Layer | Owns | Doesn't |
|---|---|---|
| `Packages/RexKit` | sockets, RPC, JSON → models, terminal byte stream | import UIKit or SwiftUI, read settings |
| `Packages/RexSSH` | the sockets of a computer reached over SSH: the connection, the host key check, the sign-in, WebSockets over its channels (SSH, below) | decide when to connect or try again (`RexControl`), store a key or a password, ask the person anything |
| `Packages/NIOSSH` | the SSH protocol: a copy of swift-nio-ssh with our patches | get used by anything but RexSSH |
| `Pteron/State` | `AppModel`, one `ServerConnection` per server, `Prefs`, `AgentNotifier`, `PushRegistrar` and its `PushReconciler` | build views |
| `Pteron/Features` | screens, and UIKit where the terminal needs it | talk to `RexControl` for session changes (go through `ServerConnection`) |
| `Pteron/DesignSystem` | `TermTheme`, chrome colors, fonts, reading a theme file (`ThemeImport`) and making its colors readable in the interface | hold state |
| `Packages/RexGlance` (`GlanceModel`) | what the app shares with its extensions: the links that open the app (`DeepLink`, `PaneLink`), the snapshot of the agents and everything decided from it (`GlanceSnapshot`, `GlanceSummary`, `GlanceSince`, `GlanceFreshness`, `GlanceDigest`, `WriteThrottle`, `GlanceStore`), and the hand-over from the share sheet (`ShareBox`, `ShareTargets`) | import anything but Foundation (no RexKit, no SwiftUI) |
| `Packages/RexGlance` (`GlanceUI`) | what the widgets draw with: colors from a snapshot's palette, the ring, the type | import anything but SwiftUI and `GlanceModel` (no WidgetKit, no UIKit, so a watch target can use it) |
| `PteronWatch`, `PteronWatchWidgets` (watch app and its extension) | the agents on the wrist: the snapshot the phone sent, the complications, and Enter or Interrupt for a waiting agent, sent to the phone after a confirmation ([glance.md](glance.md), The watch) | import RexKit, app code or the engine; connect to anything; send the phone anything but a confirmed action |
| `PteronWidgets` (app extension) | the agents widget (Home Screen and Lock Screen), the controls for Control Center, the Lock Screen and the Action button, and `OpenLinkIntent`, which the app compiles too | import RexKit, app code or the engine; connect to anything; write the snapshot (it only reads it) |
| `PteronShare` (app extension) | Pteron in other apps' share sheets: copies what is shared into the App Group for the agent the person picks (Share to Pteron, below) | import RexKit, app code or the engine; connect to anything; read a file into memory; write the list of agents |

`Relay/` is a separate Rust crate (Beacon, the push helper for macOS, Linux and Windows). It
shares no code with the app; it speaks the same control protocol over Rex's Unix socket, or its
named pipe on Windows.

Targets (`project.yml`): `Pteron` (the app; it embeds `PteronWidgets`, so every build and test
of the app builds the extension, `PteronShare`, and `PteronWatch`, which embeds
`PteronWatchWidgets`), `PteronWidgets`, `PteronTests` (which also compiles `PteronWidgets/Views`
and `PteronShare/Views` to draw them), and
`PteronWatchTests` (in the scheme `PteronWatch`, on a watchOS simulator).

## Data flow

1. `PteronApp` owns `Prefs` and `AppModel` as `@State`; `AppWindow`, what a window shows, injects
   both with `.environment`. `WindowGroup` gets `AppWindow.maker`, never a closure written in
   `PteronApp.body`: SwiftUI calls it on its rendering thread at times, where a closure of the
   main actor stops the app.
2. `AppModel` builds a `ServerConnection` per configured server (Settings → Computers). Each owns
   one `RexControl`, a `KeymapStore` and its `ServerCapabilities` (what that server can do;
   [rex-protocol.md](rex-protocol.md), API revisions). None connects until a scene shows
   (Launch, below).
3. On connect, `ServerConnection.bootstrap` calls `session.bootstrap`, which attaches the sessions it
   names, attaches the rest, loads block metadata (program status, title, process), hosts and the keymap. The first sync
   with a server process also reads the creator list.
4. Server events update `ServerConnection` (`ServerConnection+Events.swift`). For an event the
   server had to drop, only what it would have changed is read again. An event that comes while its
   pane is read is newer than the answer: the title, the program or the status records it names stay
   as it said, and the answer gives the rest, so nothing is read twice for it. An answer to an older
   read than one already taken, or from an earlier connection, is refused whole. Block events are coalesced
   (about 150 ms) and a status stays on screen at least a second, except a new "blocked", which
   shows at once. Each block's metadata sits in its own observable box, so one pane's change
   re-renders only its readers.
5. User actions call `ServerConnection` methods, then re-read the session's view. The server's
   `session_view_changed` is the truth for layout; nothing guesses a layout locally.
6. Each visible pane is `PaneView` → `TerminalHost` (UIKit) → `TerminalStream` (RexKit).
   Settings and theme are pushed into the host from `updateUIView`. Each `ServerConnection` also
   owns an `EchoGate`, which its panes' streams feed with their writes' round trips and their
   hosts follow ([terminal.md](terminal.md), Predicted echo).
7. Reconnects and an event `seq` gap trigger a full resync. So does returning to the foreground,
   unless the connection proves that nothing was missed (`ReturnRead`; Return to the front, below).
   A sync whose connection was lost before its reads finished changes no session or view: the last
   screen stays until the next connection's sync, which also takes away sessions that are gone.
8. Removing a computer (`AppModel.rebuildServers`) stops its connection for good: at once when it
   is down or has nothing to clean up, else after its Beacon has let go of this phone
   and the tunnel and file blocks this phone made there are closed, within 5 s (`removalLimit`). Its parked panes go too. If the tab on screen
   was on it, another is picked as at launch.

Phone-only view state (zoomed tabs, when agents started waiting) lives in `PhoneState` and never
goes to the server, so the Mac's layout doesn't change because of the phone.

Four things from outside put a tab on screen, and all end in `WindowModel.openRequest`, which
`RootView` takes and shows once (`takeOpenRequest`). One that comes while the system builds the
scene anew waits there for the new root, unless the person picks a tab first:

- a tapped push: `AppDelegate` → `AppModel.open(_ route:)` ([notifications.md](notifications.md));
- a tapped toast: `WindowModel.openPane`;
- a link from a control: `OpenLinkIntent` (run in the app) opens the URL → `AppWindow`'s
  `onOpenURL` → `AppModel.openLink` → `openWaiting()`, with the rules in `OpenWaiting`
  ([glance.md](glance.md)). `rexduo://open` only brings the app forward;
- a link from a widget's row: `onOpenURL` → `AppModel.openLink` → `openPane(link:)`, with the
  rules in `OpenPaneLink`.

## Windows

What a window shows is `WindowModel`'s; what the app knows is `AppModel`'s.

- `WindowModel` (`State/WindowModel.swift`): the tab on screen and the way back, the panes it
  shows, the palette (`GoToCenter`), the last command, the sheets and covers (Settings, Agents,
  Ports, New Task, an action's card, an agent's answer, pairing, the guide, the board) and the
  `UIWindow` its root is in. Views take it as `@Environment(WindowModel.self) private var appWindow`:
  Rex's word for a tab is window, and `window` is one there. A sheet that is given `AppModel` is
  given it too.
- `AppModel`: the computers and their connections, the panes' terminals (`TerminalHostPool`;
  [terminal.md](terminal.md), Fit and mirror), settings, the lock, notifications, shares,
  drafts, replies, tasks, results, ports and link notices, and the runs of actions that go on
  behind their card.
- `AppModel` makes the first window and owns it, before any scene exists: a link, a tapped
  notification or a widget may come first. The window holds the app `unowned`, and what lives in
  the window holds the window weakly, so neither keeps the other and an answer that comes after the
  window closed finds none. A closure the root
  gives the window's palette captures the one binding it writes, never the root. Work that waits runs on
  `AppModel` and keeps the window that was in front when it began.
- What a server has one hook for goes through the app: `Questions` gives each question of an action to
  one window ([goto.md](goto.md), Questions). `Notice.show(in:)` keeps a notice to one window.
- Code that needs the `UIWindow` (what covers it, what to present over, which panes are in view)
  asks `WindowModel.uiWindow`, which the root sets (`WindowReader`), not for the key window.
- What lies over the window's panes is `WindowPanes`, the root's own: `WindowModel.panes` is nil
  while there is no root. The keyboard the palette owes one is the window's (`OwedKeyboard`): a new
  root's pane takes it in time, else it runs out and the palette's hold ends.
- `HostFactory` makes a pane's terminal with what it needs of the app, for a view or before there is one. Its closures
  look up the window that shows the pane when they run.
- `TabsAhead` loads the tabs of the open session into the pool before a view asks for them. `ParkWatcher` in the root tells it
  which they are, the pool what becomes of them, and `AppWindows` and the streams what the person does.
- The pool outlives every root, so a terminal kept off screen holds no view: it gives up the view's
  callbacks when it has settled, and the container that shows it next gives its own
  (`PaneHostView.Container.giveCallbacks`). It gives up its views' traits too: they carry SwiftUI's
  environment, and with it the app (`TerminalHost.forgetTraits`).
- A root goes with its window, and at most one old root is alive (`WindowPanesTests`). One that goes
  in the moment the palette closes onto another pane stays until the next root has gone the same way:
  of five in a row only the newest was left, also 12 s later. Of five that showed a pane with its key
  bar, or whose palette had closed before, none was left after 2 s. So nothing may count on an old
  root being gone: the palette's field drops its closures as it closes (`PaletteField.letGo`), and
  work that must end belongs to the window or the app.

### Several windows

`AppWindows` (`AppModel.windowList`) holds every window. Each rule below begins with "another
window of ours", so with one window none of them applies.

- **The window in use** (`AppModel.front`, `FrontWindow`): of the windows on screen the active one,
  then the one used last (a touch or a key). A window that was asked for comes before both until the
  person uses another or the system draws another as active anew. `isKeyWindow` is true for
  every window at once and decides nothing. Shortcuts, the palette's commands, links, notices and
  toasts go to it.
- **One tab, one window** (`TabHolder`). A pane has one size on its computer, so a tab is live in
  one window: among those that have it, one on screen comes before one that isn't, then the last to
  take it. The other shows `TabElsewhere`, with Show Here. When the holder leaves the screen the
  other shows the tab again, and keeps it when the first returns.
- **What began in a window acts there or not at all** (`WindowModel.mayAct`, `PanePlace`). A pick in
  the palette, a question over a pane, a split or a move that comes back, a sheet that hands the
  keyboard back: each asks at the moment it acts whether its window still has the pane's tab. If not,
  nothing happens, and a notice says where the tab is when the person asked for it. What was sent to
  a pane itself (a message, files) goes to that pane, wherever it shows. A computer
  that was added opens its tab in the window that added it, however long it takes to connect
  (`AppModel.land`), and Connect with SSH ends with its window (`AppModel.windowClosed`).
- **A root command has one sheet and one answer** ([root-commands.md](root-commands.md)). The sheet is
  the window's (`WindowModel.root`): asked for in another, it moves there, unless its answer is on
  the way. The answers go through one `RootCenter`, which takes one for each request. The setup ends with its
  window too.
- **One keyboard.** iOS keeps a first responder for each window, each with its key bar. Switching
  windows resizes nothing, moves nothing and doesn't make the keyboard blink: a pane that has the
  keyboard keeps it and its bar while another window is in use, as on the Mac, because the bar takes
  rows and letting go would resize the pane on the computer. A key on the bar goes to the bar's own
  pane and brings its window into use (`KeyBar.onKey`). No pane *takes* the keyboard while another
  window is in use: what a sheet, find, the guide or a move in the layout hands back is noted, and
  taken once the pane's window is in use again (`TerminalHost.setOtherWindowInUse`, `waitsForWindow`).
- **A window off the screen** draws nothing, claims nothing and wakes no computer: its panes get
  what they get when the app goes to the background (`TerminalHost.setWindowAway`). The app's scene
  phase changes only when the last window goes or the first one comes.
- **Who may take a pane** (`WindowPanes.mayTake`). The system can keep an old root for a while, and it
  still follows the tab. A root whose window is gone, that another root replaced, or whose window is
  in the background takes, changes and parks no pane; the pool asks before it moves a terminal. A
  window that comes back gets then what its tab asked for meanwhile.
- **Watchers run once**, in `AppWindows.watcher` (`AppWatchers`): waiting agents, the widgets'
  snapshot, keeping the screen on, results seen and parked panes.
- **A new window** (`AppWindows.open`): a ticket says what it shows, a tab to move or nothing. The
  tab leaves its window only when the new one is there, which is then the window in use, so nothing
  typed lands in the tab left behind. The ticket's number travels in the request's user activity
  (`WindowRequest`), and `AppDelegate` reads it from the scene the system makes: a window that comes
  back by itself meanwhile takes nothing. A refusal or 5 s without a window drops the ticket.
- **After a restart** each window shows its own last tab (`Prefs.windowTabs`, by scene session),
  else the most recent one no other window shows, else the empty state. When the system let go of
  every window but the app ran on, the model of the last one goes on in the next root: with its tab
  in the same scene, with that scene's own in another (`WindowModel.came`).
- **A link never makes a window** (`handlesExternalEvents` on the root). A tapped notification
  opens where its tab already shows, else in the window it was tapped in, else in the one in use.

## Which tab a launch opens

Every posture and both navigation styles open the same tab (`LaunchTab`, `State/LaunchTab.swift`,
run by `WindowModel.autoSelect()`):

1. The tab viewed last (`Prefs.lastSelection`, the newest of the viewing history), while it is
   still there.
2. Else the top tab of its session, in the sidebar's order.
3. Else the top tab of the first session with tabs on that machine.
4. Else, or with nothing saved, the first session with tabs on any machine, at the tab it shows.
   With nothing at all, the empty state.

- **From what is saved and synced.** No call of its own: the tab is picked from the machine's
  first sync, and selected without `session.focus_window`.
- **No tab swapped for another.** Until the machine viewed last has synced, the launch waits for
  it, so a machine that answers sooner doesn't put its own tab up first. A machine that is down
  or no longer added goes to rule 4.

## When the tab on screen closes

Rex keeps a session whose last pane closed: it stays listed with no tabs (`session.view` has no
`windows` and no `active_window_id`) until someone kills it, whatever the server's `exit-empty`
says (that one is about the server stopping). The app doesn't kill it either, as Rex.app
doesn't. It moves the screen instead, by one rule (`CloseNext`, `State/CloseNext.swift`):

1. A pane of the closed tab is now in another tab of the session (Move Pane to Tab took the
   last one): that tab.
2. The session still has tabs: the one viewed most recently, else the closed tab's next
   neighbour, then the previous one. The tab Rex makes active doesn't count: newer servers go
   back to the tab you were in, which may be another screen's.
3. The session is empty or gone: the session viewed most recently on the same machine, then on
   another machine that is online, each at the tab viewed last there (else its active tab).
4. None viewed: the first session with tabs on the same machine, then on another online machine.
   Not in a test launch (`-autoOpen`), which only goes back where it was in that run.
5. Nothing left: the empty state.

- **Only the tab on screen.** `ServerConnection` hands every change of `views`, with the views
  before it, to `AppModel` in the same turn; only a change that took the selected tab away moves
  the screen. A tab or session closing elsewhere moves nothing, and so does a sync that couldn't
  read a session it still lists.
- **No empty state in between.** The move happens in the turn that changed the views, before
  anything draws. The phone's own Close Tab moves as soon as the server answers
  (`WindowModel.closedTab`), without waiting for the view.
- **A tab that may be moving.** Where the server moves tabs between sessions (revision 22), the
  tab on screen that leaves its session's view and is in no other stays there for 0.4 s first,
  longer if a `window_created` names it elsewhere, since another client's move shows the session
  it leaves first (`LeavingTab`; [sidebar.md](sidebar.md), Move to Session). Then the rule runs.
- **Moving is selecting.** The next tab is shown as a tap would (`select`, which sends
  `session.focus_window`); nothing is opened, resized or closed for it beyond what showing a tab
  does (fit mode takes its pane).
- **History.** `AppModel.recentTabs` (`TabHistory`): the last 32 tabs viewed, newest first, each
  once, saved in `Prefs.recentTabs`; a test launch starts empty and saves nothing. Rex.app keeps
  the same kind of list (Go to Recent Session).

## Close questions

Close Session, Close Tab, Close Other Tabs, Close Pane and Close Other Panes ask with a
`CloseQuestion` wherever they are asked: the sidebar, the strip and its popover, the palette and the
keys, the pane menu, a card of All Tabs. It holds the ids it was asked about, the connection
(`connectionSerial`) and what its words said, and its answer is checked at the tap
(`ServerConnection.mayClose`). A read of the agents, the session's layout or one of those panes that
is under way then is waited for, 3 s at most: after an event the layout is known again in about
0.1 s. After that what is known decides, so a read that fails never keeps a close from a computer
that answers. Close Other Tabs closes one tab after another and waits for nothing in between: it
ends when the connection dropped, or when the next tab is known to hold a pane the question didn't
(`mayGoOn`). The question stays up until it is answered: one that went by itself could leave a tap
to land on the terminal under it. The answer closes nothing, and a notice says why, when:

- **The connection dropped since**, also when it is back: "Couldn't close the session. The
  connection to Desk dropped."
- **What the computer holds isn't known**: its tabs and agents haven't been read on this connection
  (`agentStatesKnown`): "Desk is still reconnecting. Try again in a moment."
- **What it said is no longer true**: the session has another name, the number of panes or tabs it
  gave is another, an agent started or ended where it speaks of agents, or what it asked about, or
  the tab or pane that was to stay, is gone or on its way to another session. Also when a pane would
  close that wasn't there, or a tab is on its way into the session: "The session changed. Nothing was
  closed." An agent that reports no status, in a pane whose program couldn't be read, isn't seen.

Anything else that changes, such as a tab's title, a tab's place or an agent's state, leaves the
question as it is. A pane that closed in a session leaves Close Session as it is too.

## Launch

A launch opens no connection until the app is on its way to the screen.

- `AppModel.init` builds every `ServerConnection` and starts none.
- `PteronApp` reads one thing, the scene phase, and `ScenePhases` says what each phase asks:
  `.inactive` → `AppModel.sceneVisible()`; `.active` → `sceneVisible()`, then the resync and the
  helpers' "in front"; `.background` → the background steps.
- `sceneVisible()` starts every server, once (`mayConnect`). After it, `rebuildServers()` starts
  a new server at once; before it, a changed server list starts nothing.
- A launch iOS makes in the background (prewarming, a message from a watch, a notification
  action) has no scene, so it gets no visible phase: no server is started, no helper hears that
  the phone is in front ([notifications.md](notifications.md), In front), and no snapshot is
  written.
- The app reads no other launch state. `UIApplication.applicationState` is not usable for this:
  SwiftUI runs `App.init` before `UIApplicationMain`, where it reads as active, and
  `didFinishLaunching` reports background for an ordinary launch too.
- Until the computer answers, the tab last on screen shows as it was (Last tab, below).
- A Debug build logs one `SCENE_VISIBLE servers=<n>` line when the servers are started.
- The first body makes the Metal pipelines in the background: the launch peel's
  (`StickerPeel.prewarm`) and the terminal's (`GhosttyMetal.warm`), so the first pane's first
  frame doesn't wait for them. Both shader files are compiled with the app.

### The opening

The splash peels off and the hole it leaves grows over the app (`LaunchSplashView`): 1.42 s, begun 0.6 s after the
process at the soonest. On a good link the tab is live while that runs, and the splash was all that hid it.

- **It gets shorter once the tab is live, and only shorter.** `LaunchPace` (pure) turns the time since the start into a
  position in the choreography: 1 to 1, until the tab is live, then 1.9 times as fast to the end. The sticker's renderer and
  the hole's Core Animation keyframes (`LaunchHole`) are both drawn for that position, so they stay together, and nothing
  jumps or is left out. A change under way eases in over 0.12 s. A tab that is live before the peel has the whole opening
  over in 0.75 s, with the hole opening after 0.33 s.
  A tab that is live only once the sticker has gone still shortens the rest of the hole.
- **Live** (`LaunchLive`) is the active pane on the display, in this window, while the pane is current
  (`TerminalHost.liveFrame`, `hasLiveScreen`), with no sheet, guide, drawer, board or cover of the app's over it. An early
  picture, also one that fades, and the saved text are not: where the saved text shows, it goes first, by the same frame.
  It is asked anew each time there is news, and said once.
- **On the display** is what the drawable's presented handler says (`GhosttyRenderer.whenOnDisplay`), of the frame that the
  fence's fall draws anyway. Where the display passed the frame over, or says nothing for 0.25 s after the GPU is done, the saved
  text goes all the same, and the splash waits for another frame (`FrameWord`): two in a row at most, and after that only news of the
  screen asks for one, so a display that never says so costs two frames and the opening takes its time. The simulator's display says nothing: there
  it is when the GPU has drawn the frame. Only panes that somebody waits to see are asked (`WindowPanes.awaitsLiveFrame`). A frame counts
  only for the fence and the place it was asked for in: if the stream fell behind meanwhile, also behind a fence nobody sees, if the
  pane moved, or the app was away, another one is asked for once the pane is current.
- **As before, in 1.42 s and with the same animations:** with nothing live in time, with no computer, in a launch that
  starts locked (Require Face ID), once another tab or pane was chosen or the launch's pane was gone, if only for a moment, and with a link, a
  notification or a request still to be opened (`AppModel.leavesLaunchTab`). The Core Animation fold, which stands in when
  Metal isn't ready, and the fade of Reduce Motion have one pace. A tab chosen after the hurry has begun changes nothing.
- **One end**, on every path. What the splash holds back has one owner from the moment the splash hides the app
  (`LaunchSplashView.Held`): it opens once and then ends once, also where the window goes before anything has moved. A change of pace puts new keyframes in the place of the old, whose transaction then ends
  at once; `Run.serial` tells that end from the last one. `opens` runs as the hole begins to open, and always before the end.
- **Until the hole begins to open nothing reaches a terminal** (`WindowModel.underSplash`). The splash takes every touch. The
  panes take no key, text or paste, by whichever of the text system's calls it comes (`GhosttyTerminalView.sendInput` is the one gate),
  and none of it is kept: if something would have been typed, the window says so once as its hole opens (`WindowModel.lostKeys`). Their
  programs hear nothing of the focus. Compose gets no keyboard; where it is open or was asked for, it has it as the hole opens. The app's own
  shortcuts don't run in that window. With a hardware keyboard the pane holds the keyboard all the same, with its key bar unseen: the
  bar takes rows, and one that came as the hole opens would resize the pane on the computer just then.

## Return to the front

A return to the front reads a connected computer again unless `ReturnRead` (pure) says that what
the app shows is still what the server has:

- The last full read was whole (no session's or pane's read failed) and was made on the
  connection that is up now. Events have come in on it since with no gap; a gap, a drop, a failed
  read, and a sync or an event's own read that is still out take that away.
- The app was never in the background (Control Center, the app switcher's peek): it ran all
  along, so nothing is read. The connection is pinged, and no pong drops it as ever.
- The app was in the background and iOS did not suspend it (`SuspensionGauge`: a tick every half
  second with no gap over 1.5 s): it waits for the pong to `RexControl.wake()`'s ping, looks at
  the proof again, and then nothing is read. No pong is a drop, and the new connection reads.
- Anything else, a suspension above all, is read at once. Events that came meanwhile may still
  be on their way in when the pong is here, so the pong alone doesn't prove a screen fresh.

## Light and Dark Mode

The theme follows the system's mode (`Prefs.systemScheme`), and the app shows the theme's own mode,
since a dark theme can be the one chosen for Light Mode. `SystemSchemeReader`, a zero-size view in
the root, does both: it puts the theme's mode on the window (`overrideUserInterfaceStyle`) and
reads the system's from the window scene, on every change of the scene's trait and as the scene
comes to the front.

- **Never `preferredColorScheme` on the root.** SwiftUI puts it on the window scene too. The
  scene then reports the theme's mode, and no change of the system's reaches the app; `UIScreen`
  still has the right value, but tells nobody when it changes. Sheets may use it.
- **A scene in the background is not read.** The system turns it to both modes in turn for the
  app switcher's pictures.
- A window of the app's own beside the root's (the lock's cover) sets its mode itself.

## The snapshot for the widgets

The agents widget can't reach Rex, so the app tells it what it knows through one file
([glance.md](glance.md), The snapshot).

- **One writer per file.** `glance/snapshot.json` in the App Group is written only by the app:
  `GlanceWriter` (owned by `AppModel`) builds it on the main actor and `SnapshotFileWriter`, an
  actor, writes it. Every write carries a number, and one that arrives after a newer one has
  landed is dropped. The extension only reads. A later writer (a watch, a notification
  extension) gets a file of its own. So has the list of Rex actions a control can be given,
  `glance/actions.json`, whose writer is `ActionListWriter` (glance.md, Run Rex Action).
- **When.** `GlanceWatcher`, a zero-size view beside `WaitingWatcher`, reads only what is
  already coalesced (`waitingAgentIDs`, each server's `agentKeys`, its link, the two themes) and
  tells the writer that something changed. `WriteThrottle` turns that into writes and into
  reloads of the widgets' timeline. Going to the background writes once more, inside a
  `BackgroundTask`.
- **On to the watch.** The writer hands each written snapshot to `GlanceBridge` (owned by
  `AppModel`), which sends it over WatchConnectivity when `WatchDelivery` says so. On the watch,
  `WatchInbox` is the one writer of the watch's own copy. Nothing comes back.
- **Off** in the test host and in every test launch (`GlanceWriter.Mode`), so made-up or
  throwaway state never replaces what the widgets know.

## Require Face ID

Settings' top page has one switch, named for what the device has (Require Touch ID, Optic ID or
Passcode), off at first. With it on, the app shows nothing until iOS has checked who holds it.
Turning it on or off takes the same check. iOS's own lock on an app (touch and hold its icon,
Require Face ID) works too, but it leaves the widgets, the watch and the notifications as they are.

- **When.** `LockRules` (`State/AppLock.swift`, pure) has four states. A launch is `locked`.
  Leaving the front makes an open app `covered`, and a return within 60 s
  (`LockRules.grace`, on a clock that runs while the phone sleeps) uncovers it with no question; a
  later one is `locked`. The check starts by itself once for each stay in front; after Cancel it
  waits for Unlock. The policy is `deviceOwnerAuthentication`, so the passcode always works, also
  with Face ID turned off for the app. With no passcode on the device the cover says to set one.
- **The cover** (`Features/Lock/LockCover.swift`) is a window of its own on every scene, above
  sheets, covers, alerts and the keyboard's window with Compose. It goes up in the turn of
  `willResignActive`, before iOS takes the app switcher's picture, and goes without animation.
  Code that looks for the app's window asks its `WindowModel.uiWindow`, never for the key window.
  A window that goes to the background alone, while the app stays in front with another, is covered
  in the turn of its scene's `didEnterBackground` and until it is back (`AppLock.isAway`): iOS takes
  a picture of each. The app stays open, so no check is asked for and nothing else changes.
- **Covered** only hides: nothing under it changes, so Control Center or iOS's own panel moves
  nothing. **Locked** also takes the keyboard away, with the root's keyboard room held
  (`PadHold`), so no pane is resized, and gives it back afterwards.
  An agent's last answer ([last-answer.md](last-answer.md)) is let go of and its sheet closed, and so is
  an agent's request ([agent-choices.md](agent-choices.md)) and a root command ([root-commands.md](root-commands.md)),
  in every window. An answer to one that was tapped before the lock and
  hasn't left doesn't leave any more, and neither does Enter or Interrupt from an agent's row (`AppLock.locks`). A
  message sent from Compose does: it goes to its agent once the connection is there.
- **What goes on under it:** the connections, and the panes, which are current when it goes.
  **What doesn't:** keys, paste, dictation, drops, menu shortcuts and the focus the
  computer moves (`TerminalHost.locked`, `GhosttyTerminalView.takesNothing`), a program's
  clipboard write, VoiceOver's announcements (`UIAccessibility.announce`), toasts, and every
  hold on the idle timer.
- **Links.** A tapped notification or pane link goes to its place under the cover. What asks or
  adds something (a pairing link, the sample computer, a Rex action's card; [glance.md](glance.md),
  Run Rex Action) waits in `AppLock.whenOpen`, and so does the draft of
  a reply that wasn't sent, which opens in Compose.
- **Outside the app** `AppModel+Lock.swift` connects the setting to the snapshot
  ([glance.md](glance.md), Privacy) and to the notifications ([notifications.md](notifications.md),
  Without names and words). Enter and Interrupt from the watch or a notification type nothing
  while the setting is on (`GlanceActions.refuses`): neither shows what it would answer. A Reply types
  nothing either, and its text is kept as a draft.
- **Share to Pteron** (below): the list the share sheet reads is written again at once, without a name
  (`ShareTargets.redacted`). The sheet lists nobody and says to choose in Pteron. What is shared waits until
  the cover is gone (`ShareIntake.whenOpen`), and then the person picks its agent in the app. An item under
  way when a cover comes joins the draft, and is told of, once the cover is gone. A sheet that is open
  meanwhile reads the list again when it comes to the front and at Add, and drops its names
  (`ShareModel.askAgain`). Where the list can't be written the old one is deleted, and if that fails too the app
  says that the sheet still shows names.
- **Off,** `AppLock` observes nothing, makes no window and asks iOS nothing at a launch. The test
  host's model never has it.

## Keeping the screen on

`ScreenAwake` (`State/ScreenAwake.swift`, one, in `AppModel`) is the only owner of iOS's idle
timer: a set of reasons, and the timer is written only when the set becomes empty or stops being
empty. Only the benchmark's probe sets it as well.

- **The board** in tent mode (docs/duo-layout.md, Tent mode).
- **A working agent the person can see** (`AgentAwake`). `WindowScreen` reports the panes in view
  (`VisiblePanes.inTab`), and each pane's host says whether it is on screen with nothing over it
  (`TerminalHost.inView`, by the rule of `PaneFront`): the board, the palette, the setup guide, and
  any sheet, cover, alert or menu, whoever presents it. UIKit tells a pane of all but a
  `fullScreenCover`, so the app's own say so themselves: `WindowModel.coverShown` for the root's,
  `tabCovered` for the tab overview. A pane says so inside SwiftUI's update of its view, where a
  write to observed state can hang the app, so the views hear of it one main turn later
  (`ScreenAwake.inView`); a decision asks `inViewNow`. `AwakeWatcher`, a view of no size in the
  root, looks for a working agent among the panes in both: on a real computer, with its states
  known (`agentStatesKnown`), the pane not in `unreadStates` and its program not exited. A hidden
  split, a minimized float or a tab under the drawer doesn't count.
  - It lasts at most 15 minutes since the person last acted: the app came back from the
    background, they showed a tab or a pane, zoomed, or used the pane (typed, tapped, ran an
    action). An agent that starts again, the app moving to another tab by itself, or what a
    server's answer asks the app to do (`rex.client.queue`; `ActOrigin`) renews nothing.
  - When the agent stops, or its state is no longer known, the screen stays on 60 s more, inside
    the same 15 minutes. Then iOS's own Auto-Lock runs.
  - Low Power Mode and leaving the app end it at once.

## Results seen

`SeenResults` (`State/SeenResults.swift`, one, in `AppModel`) knows which finished and failed agents
the person has looked at ([sidebar.md](sidebar.md), New results). Rex keeps an agent's last record
while the app is closed, so the app remembers only the reports that were seen, by computer and pane,
and everything else that finished is new.

- **A result** is one report (`ResultRef`): the record's id and its `updated_at`. While no event can
  have been missed (`agentsCurrent`), the same state and words again are the same result
  (`ProgramStatus.repeats`): `ServerConnection` goes on showing the first report, so nothing draws
  again, and tells the newest (`resultRepeated`), which a later full read will give. After a
  reconnect only the report itself counts. An agent that worked in between has a new result, also
  when both changes fell into one update of the screen.
- **It begins** with the first full read of a computer (`agentsKnown`): what that finds counts as
  seen. A pane whose read failed then (`unreadStates`) begins at its own first read. While a pane is
  in `unreadStates` it has no dot, is not cleared and is no stop of Next Agent.
- **Looking.** `ResultLooker`, a view of no size in the root beside `AwakeWatcher`, reads the same
  panes in view, without those mostly under floating windows or the float sheet
  (`TabPresentation.covered`), and gives each new result there one second. The second starts when
  the pane's fence is down (`whenPaneCurrent`) and at least half of it is on screen
  (`VisiblePanes`). Every quarter of it (`ResultRules.step`) everything is asked again: the same
  fence, half on screen, the same result. A no starts it over.
- **On disk:** `Application Support/seen-results.json`, ids and times only, written off the main
  thread 1 s after a change and as the app leaves the front. The newer time of a result already
  seen, which some agents report every few seconds, waits up to 5 minutes (`lateDelay`). A file
  that can't be read counts as none. Of the panes that are gone the last 50 of each computer are
  kept, so one that Undo brings back stays seen; a computer's part goes with it. For a pane, the
  last two reports of each record are kept, 16 in all. Test launches and the sample computer save
  nothing.

## Drafts

`State/Drafts` keeps what waits in the panes' Compose. `ComposeIntake`, owned by `AppModel`, holds
the slots (`ComposeSlots`, one per pane) and is the one way for anything but typing to add to one
(docs/terminal.md, Compose).

- **On disk** (`DraftStore`): `Application Support/Drafts/drafts.json`, written whole, 0.5 s after
  a change and as the app leaves the front, protected until the phone's first unlock and left out
  of backups. It is read once, off the main thread, when the app first shows; what
  `ComposeIntake.add` gets before that waits for it. A file that can't be read yet is tried again
  at the next return and never written over; one from a newer app, or a damaged one, is moved
  aside and goes after 30 days. Nothing of a draft is logged. Test launches and the sample
  computer save nothing.
- **Comments on changes** ([changes.md](changes.md)) that aren't in Compose yet are in the same file,
  one review a pane (`ChangesReview.Saved`): the comments with the lines they were made on, half-written
  ones, and the agent each is for. All that is said here of a draft goes for them. A review read from
  disk joins what was written meanwhile.
- **A write that fails** (a full disk) is said once and tried again after 2, 10 and 60 s, then at
  the next change or return to the app.
- **Files** are copies in `Drafts/files/<id>/`, one folder each. `ComposeSlots` knows every copy
  from the moment a draft names it, and an image being prepared is in a folder that goes with the
  work. A copy goes once no draft and no message on its way needs it, after a list that doesn't
  name it was written. What no list names at a launch (the app was killed between the two) goes
  then, unless a list was set aside. The sample computer's copies are in the temporary folder and
  go at once.
- **Nothing is replaced.** Where two drafts meet (one read from disk and one typed before that, a
  message that comes back and what was typed since), one waits behind the other and comes back once
  the field is empty, one at a time. A message that comes back waits behind what was typed since.
- **On disk before it is sent.** A message leaves the field at Send, and is written with the
  drafts before a byte of it goes (`ComposeIntake.secure`, which compares the number of the write
  on disk, as another may be under way). It is on disk as a draft that may be in the pane already
  (`maybeTyped`) from then until it is known to have arrived, so a launch after the app ended at any
  moment has it, marked. If it can't be written (a full disk), it isn't sent, and a notice says so.
  A file that goes by itself (Insert) is a message of its own. An earlier version made a small file
  `sent-<id>` for each message instead: the drafts that one names are marked at the next launch, and
  the file goes with the write after that.
- **A reply from a notification** ([notifications.md](notifications.md)) has the same rule: it stays a
  draft on disk until it is known to be sent. `ComposeIntake.hold` returns only
  once it is there, with a `SavedReply` in the same file, and reads the drafts first in a launch that has
  not shown the app. The reply's id is made from the tap and the text, so a tap delivered again after
  a relaunch types nothing. A write that fails leaves the file as it was.
  A draft it leaves is for the agent it was written to, where the look at the pane told which that is
  (`ComposeDraft.recipient`).
- **Emptied by hand, a draft is another one** (`ComposeDraft.next`): a new id, for nobody, and no reply any more.
  Only the ids of what was shared into it (`joined`) go on to the next: an earlier version's
  `sent-<id>` may name a message by them alone.
- **A draft goes** when it was sent, when its computer is removed, when its session is gone, or 30
  days after its last change, from the file too at the next launch. A session counts as gone only
  when the computer's sessions and all their panes were read on this connection and there is at
  least one session: an empty or partial list deletes nothing (`ComposeSlots.keep`). A pane found in
  another session takes its draft along. A reply from a notification that the person hasn't seen in Compose
  stays although its pane or session is gone: once the app is open, one notice says that it wasn't sent, with
  Copy, and then it goes (`ComposeIntake.prune`). Seen is a draft only while Compose is open in the pane in
  front with nothing over it (`ComposeSlot.onScreen`), not when Compose is to open at the next visit.
- **Recent Messages** (`RecentMessages`, `MessageStore`) is `messages.json` beside `drafts.json`, with
  the same protection and out of backups the same way. It is written whole after each change, read
  when the drafts are, and never written over while it can't be read. One from a newer app, or larger
  than any this app writes, stays as it is, and nothing is listed then. A damaged one, or one whose
  counts, sizes or ids can't be this app's, is moved aside and goes 7 days later. An empty list leaves no file. What is too old
  goes at each return to the app, and a removed computer takes the recent messages sent to it
  along; a kept one stays until the person deletes it. A write that fails is said once and tried
  again at the next change or return. Nothing of it is logged. The sample computer's messages are
  not listed.
- **Test launches** (`LaunchFiles`) neither read nor write the drafts, the recent messages or the
  results seen, `-sample` among them, which does write the widgets' snapshot.

## Share to Pteron

From another app's share sheet the person picks Pteron, then an agent, and the text, link, pictures
or files wait in that agent's draft. Nothing is sent by itself. The extension (`PteronShare`) and
the app only meet in `share/` in the App Group (`ShareBox`, GlanceModel), and each file there has one
writer.

- **The agents** (`targets.json`, `ShareTargets`) are written by the app as it leaves the front,
  before the connections are told, and 2 s after something the list shows changed: an agent, its
  process, a name or a title (`paneRenamed`), a tab's place, the tab shown last. The list is then only
  written if it shows something else than the last one, or that one is over a minute old, so an agent
  that works or spins writes nothing. At most 24, those of the tabs shown last first. Names, places and
  the process in front: no address, no message, no state. Two agents of one name in a tab have their
  pane's title behind the place, as in the sidebar, or else the pane's number, as in the menus.
  A computer that isn't connected keeps its rows with the time they were seen. The sheet says how
  old the list is, and picks nobody beforehand. The sample computer isn't listed.
- **The extension** copies one thing after the other from disk to disk and never loads a file: the
  system ends a share extension that uses much memory. Only a picture is taken without a file behind
  it, as a screenshot's preview hands it over: up to 32 MB in memory, written straight to disk. All that is shared is kept, or the whole of it is refused with a
  sentence: several links go into the text in their order, and so does a caption beside a file. An item
  is put together in `tmp/`, `item.json` last, and gets into `inbox/` by one rename, so the app
  never sees half of one. Limits: 10 files of 100 MB, 64 KB of text and 16 KB of message, and 100
  items or 200 MB waiting in all, with the texts. Two sheets can add at once, so one lock (`lock`)
  is held from that check to the rename. When the inbox is full or the lock is taken, the sheet says so
  and Add works again. It can't open the app, so it says to.
- **The app** (`ShareIntake`, owned by `AppModel`) looks at a launch, at each return to the front,
  and at a Darwin notification for a share beside it (iPad, the open Duo). It adds an item only
  when the agent's computer was fully read on this connection, the layout around the pane is known, and
  that very run of the agent is in it, by its process (`FrontProgram`), wherever its tab moved
  (`AppModel.sharePlace`). Until then nothing is decided and the item waits. When the pane closed, the
  agent ended, a shell is in front, or it can't be told whether it is the same agent (an older Rex that
  names no process), a notice offers Choose Agent, once a visit; that list can also delete the item.
  While the pane is read again after a dropped event nothing is decided either, and `agentsKnown`
  comes when that read ends. A choice or a deletion counts from the tap: an item that is being added to
  its first agent is taken back from there, and the list goes once that is on disk. An item for a
  computer that was removed goes, with a notice. One that finds no room in the draft waits, and is tried
  again once files of drafts went; one whose draft couldn't be written, once more when that works again.
  One notice tells the outcome of all of them.
- **Once.** `ComposeIntake.addShared` first writes the item into `drafts.json` as a draft of its own
  under its own id, and in the same file names it in `shared`. Then, in one turn, the agent is looked at
  again, the item leaves the inbox by one rename, and it is joined to the pane's
  draft, where it can be sent; that draft remembers the id (`ComposeDraft.joined`).
  So whenever the app ends, a launch finds the item once: in the inbox, or in a draft, or, sent, in
  neither. When the app ends after the send and before the next write, it is in a draft that says
  that it may be in the pane already. The id is in `shared` only between that write and the rename: a
  launch that finds it there removes the item from the inbox. When the item can't be added after all,
  the drafts are written without it at once.
- **In the draft** a picture loses its location as any other file does (Files, above). Compose is
  open when the person gets to the pane, unless the pane is on screen already; Show Pane in the
  notice goes there. That Compose is open isn't remembered by the next launch, the draft is.
- **What stays.** An item no draft took goes at the first look after 7 days; `expired` is written before
  it goes and removed after the app said so. What the extension left half done goes after an hour. Both
  sweep, and a folder's name holds its time. The files are
  protected until the first unlock and left out of backups.
- **An item without an agent** was shared while Require Face ID was on (`ShareTargets.picksInApp`). It waits as
  one whose agent is gone: a notice offers Choose Agent. With several computers the person picks one first.
- **Off** in tests and test launches, `-sample` too, as the drafts on disk (`LaunchFiles`), and where there is no App Group.

## Offline

- `RexControl` owns retries and reports each failure as a `ConnectionFailure` (error domain and
  code, the POSIX or TLS code under it, the upgrade's HTTP status, the close code). Its observer
  hears of a failure after `dormant`, `retryStopped` and `isHeld` are as that failure leaves them.
- **Why reconnecting is careful.** The phone's VPN keeps a packet for a computer that is off
  until its handshake gives up, about 90 s, out of one small pool shared by every computer, and
  each new packet starts that time over. An app that keeps asking a computer that is off can
  stop the whole tunnel. So a host that doesn't answer is asked rarely, hosts that are down share
  a budget, and nothing is asked in the background.
- **One policy.** Every number and rule is a value of `ReconnectPolicy` (RexKit, pure):
  `RexControl` keeps one host's state and `ReconnectGovernor` what the hosts share (one per app,
  made by `AppModel`), and both ask the policy. `ReconnectPolicyTests` holds the values in use.
  - *Schedule per host:* the waits before an episode's attempts are 0 to 1 s, 10 s, 2 min, then
    5 min, each a fifth shorter or longer. The first is the wait after a drop; an episode that
    begins with an attempt (`connect()`, the return to the foreground) has none, and its second
    attempt follows by the 10 s. Only a welcome starts it over.
  - *The floor:* from the third attempt on, none starts sooner than 2 min after the one before
    STARTED. `RexControl.scheduled` holds every attempt to it, whatever asked for it (the wait,
    the network, the return, the breaker letting a host go). Only a tap goes past it.
  - *Kinds of failure:* silent (a timeout, no route, a lost connection), answered (a refused
    port, a 5xx, an ordinary close: the normal schedule), final (not allowed, a 4xx, no common
    API revision, and of SSH's own a refused sign-in, three in a row that got no
    answer, a host key that isn't trusted and no common algorithm: retries stop and only the user asks again). A TLS failure is tried again on
    the normal schedule, and is final only at the third in a row while another host is
    connected: a tunnel that is half up fails TLS too. For the breaker it is an answer (bytes
    came back from the host), never a silence.
  - *Dormant:* after 5 silent failures in a row. One attempt per 10 min, counted in the
    foreground: the background stops the wait and the return goes on with what was left, so
    short visits add up to a turn.
  - *The budget:* at most 2 attempts per 100 s across hosts that are down, and 2 under way. A
    host's first attempt of an episode and a user's tap are outside it, and a welcome gives the
    budget that host's attempts back (they were not to a host that is down). A host refused only
    because 2 attempts are under way keeps no timer and logs nothing: the governor tells it when
    one of them ends.
  - *The tunnel breaker:* its states and transitions are the table at the top of
    `ReconnectGovernor`. It opens when 2 hosts go silent within 30 s, each one connected until
    then or on its first two attempts, and no host is connected. One test host is tried and the
    others are held; a test host that stays silent passes the turn to the next (the one connected
    last first), so a computer that is off never keeps healthy ones held. A dormant host is never
    held and takes no turn: it keeps its own attempt per 10 min, open breaker or not, so one that
    comes back is found within about 10 min however many others are away; dormant hosts that
    come due together go 500 ms apart and within the budget. Any welcome or answer from any host
    closes it, and the held hosts go 500 ms apart, each when its floor and the budget allow.
    A host that isn't reached through the tailnet (`RexTransport.sharesTailnet`: SSH on the same
    Wi-Fi) has no part in any of this: leaving home silences two of those together.
  - *Triggers:* a tap is Try Again, a pull to refresh, or moving to another server (a tab or a
    pane of the same server is not one). It is one attempt now, past the floor, the budget and
    the breaker, at most once per 10 s per host and with fewer than 2 attempts under way; a pull
    to refresh tries one host that is down (`refreshTarget`), not all of them. A change of route
    (`RouteWatch`: another kind of interface, other tunnel addresses, or a path after none, once
    the path has been quiet for 2 s) pings a socket that is up and never tears it down; a host
    that is down gets one attempt if its last began 2 min ago, and a dormant host is brought
    forward at most once per 10 min, its next turn staying where it would have been. Other path
    reports ask for nothing. The return to the foreground pings what is up, moves a backing-off
    host forward subject to the floor, and leaves a dormant host alone unless it is selected.
    With no path a failure counts toward nothing, and nothing is tried but a launch's one try and
    a tap's. When the phone itself refuses an episode's first try (`noInternet`) with no path from
    its start to its end, as at a launch in Airplane Mode, nothing was sent: the episode begins
    with the next one, made when the path that came back has settled (2 s) or by 3 s after its
    return, and goes on as after any launch. A try that may have left the phone counts, also one
    that began before the first path report, and so does every later one.
  - *An attempt under way:* no request cancels it or opens a second socket beside it, and the
    state is checked where the socket is opened (`openSocket`), so an attempt let through a turn
    earlier can't replace a socket that has since got its welcome or open one after a stop. A
    change of route (`RouteWatch`) alone gives the attempt a new socket, once (`moveAttempt`):
    the same attempt, with the old socket dropped, a full deadline for the new one and the floor
    counted from it. A launch opens one control socket per server (`ControlKickTests`).
  - *Liveness:* a ping when nothing came in for 30 s, and at once when a request got nothing
    back for 5 s (10 s on cellular); no pong and 10 s (20 s) of silence is a dead connection.
    What the computer sends meanwhile renews the pong's wait (`PongWait`):
    - *Over HTTPS* each socket has a connection of its own, and all take the same path. So a
      message or pong on a data or tunnel socket (`RexTransport.heardElsewhere`) or a whole
      message on the control socket says that the path lives and TCP is repairing a loss. The
      ping looks every 2.5 s and gives up after 30 s in all. What other sockets hear
      doesn't move `lastInbound`, so pings go out as often as without it. At the plain deadline
      every stream is told once that the wait goes on (`TerminalStream.controlLate`). The price: a
      control socket that is stuck beside a busy pane is found up to 35 s (40 s) after a call, not 15 s (30 s).
    - *Over SSH* every socket shares one connection, so a pong can be behind a pane's flood:
      while bytes come (`RexTransport.heard`) its wait is renewed, up to 60 s in all.
    - *At a return* the wake pong has 2.5 s (5 s) of silence. Over HTTPS it is renewed up to 10 s
      in all, but not by messages in the first second: a dead socket can still hold them from
      before the suspension. A pong within 5 s of its ping counts from the start. An attempt
      after that verdict goes at once, as after 2.5 s.

    The connect deadline is 10 s (15 s), also when the path is reported only after the dial:
    the wait asks for it each time it looks. Over SSH it and a data socket's handshake start again
    while bytes come (`ProgressWait`), up to 30 s and 60 s in all, whenever the path was reported. A computer that is off sends
    none, so an attempt to it ends as early as ever. The hold on a drop after a return
    (`ForegroundWake.grace`) is 5 s (8 s). One watchdog per connection, not a deadline per call
    (Slow calls and the watchdog, below). It neither waits nor fires in the background, and a
    wait set before a drop does nothing to the next connection (`ControlWatchdogTests`). A data
    socket's handshake has the connect deadline too ([terminal.md](terminal.md), Reconnect).
  - *Background:* `enteredBackground()` cancels every wait and the pings and gives up an attempt
    that is under way; `wake()` ends it.
- **One gate per host, for every socket.** The control connection is the only thing that asks a
  host that is down. The gate is in the code that opens a socket, so no caller can go around it:
  `RexControl.openDataSocket` (terminal streams and files) and `TunnelSession.open` (port
  tunnels; the session comes from `RexControl.makeTunnelSession`). Both refuse without the
  control connection's welcome. A terminal stream and a tunnel are also refused in the
  background and, after it, until the control connection has its verdict (`holdsData`): the
  pong to `wake()`'s ping, or a fresh welcome. A stream waits (`TerminalStream.mayOpen`) with its
  RESUME token kept, and its own ping at the return has no deadline of its own: it follows that
  verdict. A file's socket is not held in the background: it follows the answer to its
  `…_begin` call, and a send the user started goes on when they leave the app. Calls fail unsent
  before the socket, so the Ports list's reads and a folder listing open nothing either.
- **A dead control socket takes the host's other sockets with it** (`RexControl.hostDied`): when
  it gets no answer, every data socket and tunnel connection to that host is dropped at once,
  with no close frame. A stream keeps its token and raises its fence as on any drop. Over SSH,
  and after a lost connection, the server keeps the client for 60 s and the stream resumes with
  the welcome. Over HTTPS the app's cancel of a control socket sends a close frame, which would end
  the client if it arrived. So a socket that only fell silent is kept, one and unread, until the next
  welcome, `disconnect()`, the background, the end of retrying, or 60 s (`RexControl.keep`), and the
  streams resume there too. Nothing is kept where no later attempt goes on with the client: a one-shot
  connection, or one whose set-up was refused. A close the server answered with leaves them alone.
- The watch's and a notification's one-shot channel makes one attempt for one user action and
  never retries, also when the connection drops during the action (`RexControl.triesOnce`). For the watch, with a server that is dormant or while the breaker is open, it opens nothing
  and answers as a connection that failed (`UnreachableActionChannel`). A button tapped on a notification
  (Enter, Interrupt, Reply, Deny, Allow Once) gets its one attempt also then: what the app knows is from before the phone
  slept, and the notification came from that computer since. That connection has a governor of its own, so how
  it ends moves neither the breaker nor the dormant timer. `DownHostSocketCountTests`
  counts every path for a host that is down for an hour in the foreground and an hour in the
  background.
- A dormant or held server looks like any offline server: the same screen, the same sidebar
  line, Try Again. A row whose tap asks a down computer to try again (a tab or a session of a
  computer other than the one on screen) has the VoiceOver hint "Tries again."
  (`OfflineCopy.tapHint`).
- **When every computer is silent together** the offline screen of a silent server says "Can't
  reach your computers" and "If Tailscale shows a warning, turn it off and on."
  (`ConnectionProblem.Kind.tunnelDown`), in place of that server's own problem.
  - The rule is `TunnelSuspicion` (RexKit, pure): the breaker is open, the phone has a path, at
    least two servers are silent, and none is up or has answered; then ten seconds of that with
    the app in front.
  - `AppModel.checkTunnel` is the one place that reads the governor for it (`breakerOpen`,
    `tunnelHosts`): it asks when the breaker, a connection or the path changes and tells the
    servers (`tunnelNoticeChanged`); `ConnectionProblem.under` words one server.
  - A server keeps its own problem when it refused, answered over HTTP, failed TLS or turned the
    phone away, when its address is no Tailscale address, when the phone has no Tailscale
    address (that screen already says to turn Tailscale on), and when only one server is off.
  - It ends in the turn the breaker closes (a welcome, an answer) or the app leaves the front;
    `ProblemGate` has kept each server's own problem meanwhile. Once every server is dormant the
    breaker is closed and each says its own problem again: the tunnel's message is only for the
    time the app is still finding out.
  - Same screen: no alert, toast, sound or button. The sidebar's line stays the server's own.
- `TunnelProbe`: as the breaker opens, one TCP connection to Tailscale's own service on the
  phone (100.100.100.100:53), with the app in front and a tailnet address on the phone. Its
  result is one line in the connection log (`probe`). Nothing reads it: no screen and no retry
  depends on it.
- A drop from online shows nothing for 5 s (`ServerConnection.phaseGrace`); most end sooner.
- `ServerConnection` turns failures into `ConnectionProblem`s (`State/ConnectionProblem.swift`):
  no internet, off the private network, host not on the tailnet, not answering (asleep, refused,
  or not Rex), not allowed, insecure, bad address, unknown. `NetworkWatch` (`NWPathMonitor` off
  the main thread) says whether there's a path and whether the phone has a Tailscale address; a
  path change retries every down server.
- Offline holds still: retries never show as "connecting", only a real connection leaves
  `.offline`, and `ProblemGate` changes the message only for a decisive kind or the same new kind
  twice. `recovering` keeps the screen up, saying the signal is back, until the sessions have
  reloaded.
- Waking up isn't a problem (`State/ForegroundWake.swift`). iOS suspends the app and its sockets
  die, so a return to the foreground usually finds the connection down for a moment. A drop
  while in the background, or within 5 s after the return (8 s on cellular), is held: `phase`
  stays `.online`, the tab keeps its last frame with no dim, input queues as usual, and
  `ServerConnection.waking` puts a small breathing Glide beside the tab's title if it lasts over
  a second (`WakingMark`, Core Animation, still with Reduce Motion; the sidebar's dot turns grey
  and still). On the return `RexControl.wake()` pings the connection: a failed ping, no pong in
  2.5 s (up to 10 s while other sockets' bytes come), or a drop in those seconds reconnects at once, not after the backoff. A reconnect inside
  the grace shows nothing more. No network, a decisive kind or a server that refused ends the
  hold at once, and a hold that runs out shows the offline screen. A server already offline when
  the app left keeps its screen.
- `Features/Offline`: `OfflineScreen` takes over the tab area only when no server is up (one down
  server among several is a line in the sidebar). Over a tab whose server dropped, the tab's text
  shows to read, with the problem in one line (Last tab, below); the screen comes over the stale
  tab, dimmed, where there is no text, or with a tap on that line. `SignalStatic` is Core Animation only (one noise texture,
  discrete `contentsRect` jumps, looping keyframes), off while not in a window, still with Reduce
  Motion.
- A `*.ts.net` server out of reach while this iPhone has no Tailscale address says "Tailscale
  isn't connected on this iPhone." and offers Get Tailscale (`TailscaleApp`) instead of Open
  Settings. At a `*.ts.net` address, can't-find says Tailscale here is signed in to another
  account and a refusal says Rex lets in only devices on its Tailscale account. Every other case
  is worded without naming a product, and names the computer, never "the Mac".

### Slow calls and the watchdog

No control call has a deadline in the app, and the watchdog is not one. When a call is 5 s old
(10 s on cellular) and nothing at all has come in since, the app sends one WebSocket ping. Only a
ping with no pong and 10 s (20 s) of silence drops the host (Liveness, above; more beside a large
reply, below). While any call waits (typed input is one), the silence is counted from the later of the last frame in and the oldest waiting call, with one wait
set for what is left of it; frames that keep arriving keep it quiet however long a call takes. A
pong ends the watchdog until the next request goes out, so a slow call on a host that is there
costs one ping, and its answer is taken whenever it comes. After that the 30 s keepalive is the
only thing that asks. The most the watchdog can send is one ping per 5 s (10 s) of silence, which
needs requests that keep going out with none answered (`ControlWatchdogTests`).

This rests on the server answering a ping while it works on a call. Rex answers a ping on the
control connection at once, also during an upload ([rex-protocol.md](rex-protocol.md), Files),
and does not hold one call behind another (Ordered calls). A pong during a call longer than 5 s
has not been measured on a server: if a server held its pong for 10 s (20 s), the host would be
dropped 15 s (30 s) into that call and connected again, and the call would fail as sent with no
answer.

A reply that is still arriving looks like silence over HTTPS: URLSession shows a message when it
is whole. A new connection would only ask for it again. So while a call that can answer at length
is out (`BlockCall.answersAtLength`: the sync's reads, `format`, `blob_read`, `list_dir`,
`client.keymap` and a Beacon's `git_changes`, `git_diff` and `last_answer`), an ordinary ping
allows 30 s of silence and 60 s in all. The ping of a return doesn't. A computer that dies during
such a call is found up to 32.5 s after its last byte. A reply that takes over 60 s still
drops the connection.

Calls that can be slow, from the work they do (none is measured), all get the same treatment: one
ping at 5 s if nothing else comes in.

- `format` (a screen, All Output) grows with the scrollback; its reply is at most 64 KiB.
- `blob_read` (the rest of a screen or of All Output) returns one chunk of 64 to 256 KiB, sized
  from the last one's rate (`BlobChunks`, `ChunkSizer`). A reply counts as heard only when it is
  in whole, and a pong waits behind it, so over HTTPS a chunk must arrive inside
  35 s (40 s), the watchdog's wait and the silence allowed beside a large reply. 64 KiB takes 8 s
  at 64 kbit/s, the slowest link the policy assumes (`ReconnectPolicy.slowestRate`); 256 KiB
  takes 32 s, and is only asked for on a fast one.
- `ports`, `process`, `program_status`, `title`, `size` (the host reads its processes);
  `list_dir` (a large or remote folder); `session.new_block` for a dial tunnel (the host connects
  first); `session.create`, `new_window`, `new_split` (a shell starts); `session.bootstrap`,
  `attach`, `view`, `list`, `hosts.list`, `block_creator.list`, `client.keymap` (a busy host).
- Short: `write`, `resize`, `client.key`, `client.action`, and `upload_begin`, `download_begin`,
  `data.connect` (they answer a ticket; the bytes go on a data socket with its own handshake
  deadline, [terminal.md](terminal.md), Reconnect).

An upload sends no control call per message: it paces itself with `RexControl.paceProbe()`, a
ping of its own that only measures. No pong within the pong deadline is a slow sample, which
halves the rate; it never drops the host. A host that stops answering during an upload is found
by the watchdog and the keepalive. A terminal's snapshot comes on its data socket, not as a call.

### The connection log

What happened to the connections is kept in a file, so there is evidence after the app was closed
or crashed. Nothing shows it; `ConnectionLog.export` gives it as text for a diagnostics file the
user shares.

- **Where:** `Application Support/Diagnostics/connections.clog` (`State/ConnectionDiagnostics.swift`),
  left out of backups. Application Support, not Caches, which the system may empty. The types are
  in RexKit: `ConnectionEvent` (one line), `ConnectionJournal` (the rings and the file's format),
  `ConnectionLog` (the queue and the file), `ConnectionReporter` (a `RexControl`'s states as
  events). A pane's lines come from its host (`TerminalHost.note`), which hears the owner events
  of its block from its computer's connection (`OwnerChanges`).
- **What it holds:** per server, the newest 200 events (`ConnectionEvent` lists every kind):
  - the control connection: `connecting` (with what asked: first, backoff, user, network,
    foreground, peer), `connected` (with the attempt's milliseconds), `closed` (a kind such as
    timeout, refused, dns, tls, http, auth, revision, with the error, HTTP or close code and the
    POSIX or TLS code under it), `retry`, `dormant`, `stopped`, and what a welcome said
    (`client continued` or `client new`);
  - a pane's stream on the way back: `stream refused` (with the REJECT's reason byte),
    `ticket refused` and `resume skipped`;
  - for a pane on screen, each owner change (`pane owner reason=… previous=… owner=…`, each
    client none, phone or other) and what fit mode did about another client's size
    (`pane fit lost how=…`, `pane fit taken back`, `pane fit given back`;
    [terminal.md](terminal.md), Fit and mirror), so a diagnostics file says why a pane changed
    size;
  - each time a pane comes on screen, one line (`pane shown cold|parked|warm slow=… key after=…ms`): what the phone
    still had of it ([terminal.md](terminal.md), Parking), whether the link is measured slow, and how long it took
    until a key could go to it (`TerminalStream.whenCurrent`), or that it was left or closed first. If it dialled a data socket for that, the line goes on with the last
    one's times from the same moment (`dialled= open= hello= welcome= end=`, `never` for what didn't happen;
    `open` is unknown over SSH), how many were dialled (`sockets=`) and whether the early one was used (`early=`).

  Plus 200 events of the app: each launch with its build number, each scene phase, the breaker
  opening and closing, the `TunnelProbe` result, and each network path change as four yes-or-no
  facts (satisfied, expensive, constrained, a Tailscale address). At most 12 server rings; one
  more pushes out the ring quiet longest.
- **The privacy rule:** an event is numbers only (`ConnectionEvent` has no text field). No host
  name, tailnet name, address, URL, computer label, session or pane name, terminal content or
  token can be in the file or in the exported text. A server is a hash of its id (a random UUID),
  salted with a number made on the device, and the export calls it "Computer 1", "Computer 2" in
  Settings' order; a failure keeps its codes and never its message or the server's close reason.
  `ConnectionLogTests.testNoNameOrAddressReachesTheFileOrTheExport` holds the rule. A new kind of
  event keeps it: add a number, never a string.
- **Cost:** only a change of connection state, of the network path, of the scene's phase or of a
  pane's owner, and a pane that comes on screen, records; nothing per frame, per key or on the terminal's feed path. `record`
  reads the time and hands the event to a serial utility queue (under a microsecond on the
  caller). The file is written on that queue at most once per 0.5 s, and at once when the app
  goes to the background. A write appends 32 bytes per event; every 400 appended events the file
  is rewritten from the rings, atomically, so it stays under 96 KB.
- **Damage:** every event has a check byte. A file that is not the format or holds a damaged
  event is dropped whole and started again; a file that ends inside an event (the app died in a
  write) keeps the whole events before it. A file that is there and can't be read (the phone was
  not unlocked yet) is left alone, and that launch's events stay in memory. Reading it never
  fails the launch.

### Send Diagnostics

Settings → About has a Send Diagnostics row (`AboutPage`). It is an action, not a setting: no
badge, no prompt, nothing made or sent until the tap.

- **What a tap does:** `ConnectionDiagnostics.report` builds one text: the connection log's
  export, then the crash and hang reports, newest first. `writeShareFile` writes it to a folder
  of its own in the temporary directory, and the system's share sheet opens with that file. The
  file is removed when the sheet closes (also when it ends by itself), when About is left while
  it is being written, before the next one is written, and at the next launch if the app was
  killed meanwhile. The reports are read and the file written off the main actor. A second tap
  while one is being written makes no second file.
- **Crash and hang reports:** `DiagnosticReportsSubscriber` takes MetricKit's diagnostic payloads
  from launch, and `DiagnosticReports` keeps the newest 20 as files in
  `Application Support/Diagnostics/Reports`, left out of backups; a report over 512 KB is not
  kept. The system delivers them at most once a day, usually at the launch after the crash. The
  app takes no daily metrics and runs nothing between deliveries.
- **The privacy rule holds for the whole file.** A report is the system's JSON cut down to a
  fixed list of fields before it is stored (`DiagnosticReports.clean`, the lists `groups`,
  `numbers` and `texts`): the kinds of diagnostic, the call stacks as binary names, UUIDs and
  offsets, the exception's type, code and signal, the hang's or launch's duration, the app's
  version and build, the device model, the system's version and the architecture, and the
  report's two times. Everything else is dropped, the system's free text among it (a termination
  reason, an exception's message, the memory region's description), with the bundle id, the
  region format and the process id. A binary's path is cut to its name, and a kept text with
  anything of a path, an address or a link in it is dropped. The app adds its version and
  nothing else (`DiagnosticReportsTests`).

### What a launch and a sync ask of the tunnel

Two words say what a link is, and each has its own uses:

- **The path: `RexControl.onExpensivePath`**, cellular or a hotspot. It decides what costs data or money (warm panes,
  the questions before a large transfer, New Task's look for agents), every deadline, and the order of a launch, which
  comes before anything was measured. The measure below never changes a deadline: quick answers now say nothing of a hole
  in the signal a moment later, and slow ones must not make a pane wait longer before it checks its own socket.
- **The speed: `RexControl.linkIsSlow`**, for what is only held back so that the pane on screen comes first: the wait for
  the first screens, the gate, the turns of unseen snapshots, the early picture. It is measured (`LinkSpeed`) by
  round trips on the control socket, which are there anyway: the hello's answer, every call's, every ping's.
  - Until a route was measured, cellular is slow and Wi-Fi is not. The first round trip on a connection or a route
    decides, slow from 150 ms, and that is the hello's: a fast 5G is known to be fast at the welcome, before the sync
    holds anything. Between connections the last verdict stays.
  - One answer in under 100 ms ends a slow verdict, in that turn, and so do three in a row under 150 ms. A link that
    was fast is slow only after three round trips one after another, over 5 s or more, with none under 150 ms and no
    gap of more than 5 s between two: a busy main thread, one call that takes the server long, or a burst of answers
    isn't the link.
  - What may take long for another reason counts only when it is quick: an answer of 4 KB or more, what came while a
    long answer was out or left before one was in, a timeout, and what a program or a person answers
    (`client.perform`, `client.action`, `client.key`).
  - Another route (`RexControl.pathChanged`) is measured at once, by one ping that ends no connection. Until it is
    back a fast verdict stays only from one Wi-Fi to another. The first report of the path is no change of route, and
    a lost path is no other kind of path.
  - As the app leaves the front, and as it is back over a live connection, the count begins anew. On cellular a fast
    verdict is gone, so the link is slow until one trip says otherwise; any other stays. The ping of the return can show a fast link and never a
    slow one: the radio may still be waking.
  - Times are taken where the socket calls back, before the main thread has its turn, and a question that left before
    the route changed, on another socket or before the app was away doesn't count.

Under a VPN such as Tailscale `NWPath.isExpensive` says no on cellular, so the phone's interfaces
are asked too (`CellularOnly`): cellular has an address, and no Wi-Fi or wired interface leads out.

- **A cellular launch starts one computer first** (`StartStagger`, `AppModel.startInTurns`): the
  one of the tab the launch opens (the tab viewed last), at once. The others start when it has
  settled: its first sync has the sessions and tabs in, or its connection failed, or it went
  dormant (`AppModel.leadReported`), and at the latest a second after it, then 250 to 500 ms
  apart. The path is asked once, when the scene shows (`launchPathExpensive`): on Wi-Fi, or when
  the path has not been reported by then, every computer starts at once. Nobody waits when there
  is no tab to open, after a return from the background or when the list changes; nothing starts
  in the background. It is one scheduled wait.
- **A start opens its socket and sends the hello in the caller's turn** (`RexControl.startConnecting`), on every
  path. At a launch that is the turn of the scene, ahead of the window's first layout (about 0.3 s). What becomes
  of the attempt `RexControl.state` says; only `connect()` waits for the welcome.
- **The data socket of the tab a launch opens is dialled beside the welcome** (`SpareSocket`; docs/terminal.md, The early
  socket), so its round trips don't come after the sync's. Whatever leads the launch to another computer or to no tab
  takes that back, in its own turn and in one place (`AppModel.launchLeads`).
- **Whatever the user asks of a computer, it does not wait its turn** (`AppModel.startNow`,
  `readEverythingNow`): opening it, a tapped notification, widget row or `rexduo:` pane link, an
  action from the watch, opening one of its panes, Try Again, Reconnect and
  a new session start that computer in the same turn; an action on a notification starts nothing, and uses the app's
  connection when there is one and its own short one otherwise; the link to whoever waits, the palette and
  a pull to refresh start every computer.
- **A sync's `session.bootstrap` is the first request of every connection.** It leaves in the turn of the
  welcome (`ServerConnection.beginSync`, `RexControl.callNow`), ahead of a pane's stream or anything else
  that waited for the connection (`observeConnected`).
- **The session on screen is read first**, on every path (`ServerConnection.shownFirst`).
- **A sync names the sessions the computer had when last seen** (`ServerConnection.sessionsToName`):
  `session.bootstrap` attaches them and answers with their views, so the tabs show one round trip
  earlier. On a reconnect they are the live ones; at a launch those `LastTabFile` kept with the tabs'
  titles. Those on screen go first, in every window; a session the app hides is not named, nor
  anything that is no session id, which would fail the whole call; 32 at most.
  - Only what the answer lists counts as attached. Every other session of the computer is attached
    at once with a call of its own: new ones, those past the bound, and all of them with a server that
    answers with none.
  - A server that refuses such a call may have carried out part of it, so that client gets no other sync
    (`RexControl.refusal`): the next hello names none. Until a connection has its tabs, it is closed and made
    again after the usual wait (`RexControl.startOver`). When a new client is refused the names, that
    computer's syncs name nothing for as long as the app runs, and when one is refused with nothing named, the
    connection is given up until Try Again. A refusal after the tabs came in closes nothing: what shows goes on,
    and the next full read (a pull to refresh, a return, a gap in the events) is made over a new client.
- **What is heard while a question is out is newer than its answer** (`SessionNews`, for a sync, a list
  and one session's view): a session that went stays gone, one that came stays, and of two views of a
  session the one with the higher revision shows. The question ends as the sessions are settled, and not with the
  other reads of the same work. A session list asked for after the sync began has the newer order.
- **One full read at a time.** `ServerConnection.finish` alone ends it. One asked for meanwhile takes its place; a
  return to the front that wasn't in the background (Face ID, Control Center) is answered by the one under way; and
  one that is due as another begins is dropped.
- **A sync asks for nothing more once the connection or the foreground is lost, or another sync is asked for**, on
  every link (`ServerConnection.goesOn`, asked before every step, and again when a call's turn comes at the gate; the
  ports' reads, which outlast their sync, ask `mayRead`). What it has read whole still shows; the next connection's
  sync, the return's or the other one reads everything. No sync begins in the background. What the person, the
  watch or a notification asks for is no sync's read and goes at any moment.
- **An open page of the computer is told only once the creators are known** whether the computer still makes
  tunnels (`tellForward`).
- **On a slow link a sync's other reads wait for the first screens of the panes on screen**
  (`ServerConnection.firstScreens`). The sync first makes the calls the tabs need (`session.attach` for the sessions its answer
  lacks) and shows them (`synced`). The creators' list, the panes' metadata and ports, the hosts, the version,
  whoami and the keymap wait, so none of them stands in front of a pane's ticket and its snapshot.
  - A pane's stream says whether its first screen is owed (`TerminalStream.owesFirstScreen`): from a fresh
    start until READY or the screen as text, also over a RESUME that goes on with that snapshot or still reads
    the text, and not after a RESUME over a screen that is there. A pane that is closed or off screen counts for
    nothing. While no pane is up, as right after the tabs came in, the sync waits half a second for one. All of a
    connection's syncs share one wait of 3 s by the clock from its first on (`ServerConnection.holdLeft`), and of
    6 s on a link measured slow while such a screen is arriving (`RexControl.firstScreenArrives`): the creators'
    list would go in front of its last bytes. The sample computer's don't wait.
  - The wait ends early when the person goes for what shows the reads (`ServerConnection.readNow`): the
    palette, the sidebar, the agents, the ports, the tent's board, the session popover, Jump to Waiting, Next Agent and a pull to
    refresh. Asked for before the wait, there is none. Another tab or pane is no reason: it is then the one on
    screen. It also ends when the link turns out to be fast.
  - Then the reads go in the order they are missed: the panes' metadata, the creators' list, the ports, then
    hosts, version and whoami together, then the keymap. What closed during the wait isn't read, and
    what came is read with the others, and a new pane whose statuses can't be read then is asked once more, as at
    any other time.
  - **Then the tabs of the open session load** ([terminal.md](terminal.md), Parking, Which panes are loaded ahead). While they
    do, or are about to, the sync reads the metadata of that session alone; the other sessions' and everything behind it wait,
    for 8 s on a connection at most (`ServerConnection.loadsAhead`, `aheadHold`). Nothing asks meanwhile: `TabsAhead` says when it
    needs the link no more (`looksAgain`). `readNow` ends that wait too.
  - A fast link has no wait and another order: the creators' list first, and hosts, version and whoami one
    after the other.
- **The keymap is read again only when it can have changed** (`KeymapStore.load(ifNot:hash:)`): not when
  the sync's answer names the process and the file (`server_status.config.hash`) of the last whole
  read, asked by the same client at the same revision. The client counts because the server keeps
  the actions the app declares with this call by client. A server without a file, or one that named no client, is always asked.
- **On a slow link a sync's reads take turns** (`CallGate`, `ServerConnection.syncCalls`): four at a time on a new
  connection or route and after a return, sixteen at most (`RexControl.callWidth`, `LinkSpeed.width`). The width doubles
  each time as many reads as it lets through came back with none that waited behind the others (their trips differ by
  100 ms at most), and halves when one did wait, in the turn that shows it. The next count then begins once none of its
  reads is out: on a full link each read leaves as another is back, and they all take alike. Only this gate's own short
  reads say so (`CallGate.isMeasured`), never another call or a long one such as an attach, and reads that came back
  while a long answer was on its way, or after a large one they were asked before, don't count. So 3G has sixteen under way after two round trips of them, and a link of one bar,
  where each answer waits for the one before, stays at four. They are: one `session.attach` for each session the sync's answer lacks, then `program_status`,
  `title` and `process` for each pane on screen, `program_status` for every other pane, their
  `title` and `process`, the creators' list, and each pane's `ports`. A pane's statuses are applied
  when they are in, its title and process when all three are. Whether a batch of reads is gated is asked once where
  it starts (`gatesSync`), so a change in the middle leaves it as it began; the gate of a link that is fast by then is sixteen wide, and no read is
  left waiting. A read whose turn comes after its connection is gone is not sent on the next one.
  What the user does never waits at the gate.
- **On a fast link nothing goes through the gate**, on Wi-Fi as on 5G: every attach in one turn, then every pane's reads
  in one turn, and the ports' reads at their own width of four (`portReadWidth`).
- **The panes off screen come back behind those on screen, and on a slow link one after another**
  (`SnapshotTurns`, `TerminalStream.takesTurn`): a start of a pane that streams unseen
  (`TerminalStream.isOnScreen` false), fresh or a RESUME, takes a turn. None begins before every
  pane on screen is current, or those had ten seconds (one timer, only while a start waits; `ShownFirstTests`); then they start together, or on a slow link each when the one before has its
  snapshot, or the answer to its RESUME, until the link is fast. A pane on screen never takes a turn and never waits, and a pane that comes on
  screen while it waits starts then. Only the fresh start of a pane nobody has opened takes none: `TabsAhead` counts those,
  and begins them only once the panes on screen are current. The turn is given back when the snapshot
  ends or fails, when the RESUME is answered, when the start fails, on `stop()`, `park()` and `restart()`, when the socket
  drops, when the host dies and in the background; and a turn
  ends by itself after the cellular connect deadline (15 s), with the stream left to go on beside
  the next (`StreamSnapshotTurnTests`).
- **What a slow link pays for the gate:** a sync of P panes, and S sessions its answer lacks,
  takes about two round trips more than (S + 3 P) / 16 for its reads instead of two (60 reads: six or seven), and between
  that and (S + 3 P) / 4 on a thin one. The tabs show when every session is read (`synced`), at once when S is 0. Showing the tab on screen once its own
  session is read is not built: it needs a second state beside `synced` checked by every reader,
  and a sync replaces the views whole, so a tab shown early could be taken away by the same sync.

## Last tab

A tab whose computer doesn't answer shows its text as it was last seen, to scroll, select and copy
(`SavedTabView`), over the live tab, which goes on under it. It comes when the computer of the tab
on screen goes out of reach (`showsOffline`), from the text the live panes hold; and at a launch, from
disk, until the computer answers.

- **One value, two effects.** `WindowModel.saved` holds what shows, or nil. Setting it shows the
  view and locks the live tab (`WindowPanes.setUnderSaved`); clearing it removes and unlocks in the
  same turn. Nothing else locks for it, so the tab is never locked with nothing over it.
- **Locked, not covered.** The panes under it are in the state of the app's lock: no key, text or
  paste, no keyboard, no focus; their streams, sizes and drawing go on, so the live screen is ready
  when the view goes (docs/terminal.md, Under the saved text).
- **What else is off.** A tab's commands but the ones that lead to another place
  (`RexCommand.runsOverSavedTab`, asked in `WindowModel.takes`, also while no tab is open yet); the
  pane menu, dots, Unzoom, floats and New Tab, in the bar and the strip; the target of an open
  palette; what a chip's menu does to this tab. A close of this tab is refused where every route to
  one meets (`ServerConnection.mayClose`). Other tabs, sessions and computers stay a tap away.
- **`SavedTabs`** (one for each window) decides. `look()` runs when a fact it reads changes, when a
  pane is current or closes, and when a finger lifts; `step` is the rule. The view goes at once when
  another tab or pane is shown, the pane closed, the computer was removed or its address changed, or
  its synced list lacks the tab (a session in the list whose own read failed says nothing). It goes
  for the live pane when the computer is back, no finger is on the text, and that pane has a live
  screen (`TerminalHost.hasLiveScreen`): in the frame after the pane has drawn, with everything asked
  again, and with no fade. A stream that fails and tries again leaves it up.
- **On a slow link it goes for the early picture** (docs/terminal.md, The early picture), by the same
  rule, in the turn the picture is found on show: that is laid out, so nothing empty shows between.
  Input stays refused until the live screen. When the picture goes early the pane shows its own old
  screen or the loader. If the computer then goes out of reach and the pane still has no screen of its
  own, the text that went is back (`SavedTabs.behindPicture`), with its date, and stays as at a launch; it is
  forgotten once another tab was shown.
- **Taking the text** is off the main thread, one pane after the other, once for each drop or change
  of tab. The active pane's own terminal decides whether there is any: with none, if it fails, or once
  the pane has closed, the offline screen shows and nothing is locked. All of it is asked again when
  the text is there.
- **At a launch** (`offer`, `splashOpens`) it shows once, when the splash starts to open and the file has
  been read, whichever is later: in the app's first window, if the tab is the one the launch opens
  (`LaunchTab.last`), its computer is still at that address, no other tab was opened, and its pane shows
  no screen and no early picture. So a launch that is ready under the splash pays one read of a file and makes no second
  terminal. If the pane is live while it shows, it goes, and then the rest of the opening is faster (The opening, above). With no tab picked yet the view waits; what the launch opens is `LaunchTab`'s to say, as
  without a file, and no request changes.
- **Layout** (`SavedTabLayout`). In the area and with the font the text was saved with, every pane is
  where it was, at its grid: the swap moves nothing. Otherwise the active pane alone fills the area
  and its text reflows. `WindowScreen` writes only the area it measured
  (`WindowModel.paneArea`); where the panes stand in it with the keyboard down is worked out as the text
  is taken (`PaneArea.places`), so drawing a tab costs nothing for it. A tab with a floating window on screen is always the second case.
- **The line** (`OfflineBar`) has the offline screen's title and one button: what helps where trying
  again can't (`OfflineAction.instead`), else Try Again. A tap on the title opens the offline screen,
  which always has Close, also while the sessions load. "Last seen 5 min ago" counts from when the
  pane was last current (`TerminalHost.lastCurrent`).
- **The file** is `Application Support/LastTab/tab.json`: the tab, and the names of each computer's
  sessions and tabs, for the sidebar ([sidebar.md](sidebar.md), Collapse and expand). `LastTabFile` calls and `LastTabStore`, an actor, reads the terminals and the file.
  - Read when the first scene shows, or at a return if the phone was locked then. Written by the window
    in front when the app leaves the front, and again when it goes to the background: closed in the app
    switcher, it ends before a save that begins there is done. A tab whose stream has dropped is written
    with the date it was last current. One whose pane has no screen of its own, is catching up or has closed, or whose saved
    text shows, writes nothing newer; a computer that isn't in sync keeps its names. Both keep their date.
  - A part goes 7 days after its own date, looked at as the app opens and at every return: in the file,
    in the names the sidebar holds, and on the screen, where the offline screen takes the text's place,
    also for text the panes still hold. It goes when its computer is removed, and when its address changes.
    Every call carries the computers of the app and a count, so a save under way brings nothing back.
  - Left out of backups, and closed while the phone is locked (`completeFileProtectionUnlessOpen`: a
    save can come just after the lock). A file of another version or a damaged one is deleted; one that
    can't be read now is left alone.
  - Never the sample computer, and nothing in a test launch (`LaunchFiles`).

## First run

`Features/Onboarding` is a short setup guide for an install with no computer yet.

- **Who sees it:** `AppModel.init` decides once (`FirstRun.start`): no server and
  `Prefs.onboardingDone` false. An update that finds servers sets the flag in `Prefs.init`,
  before the first frame, so existing users never see it. Test launches (`-servers`,
  `-autoOpen`, `-boardDemo`, `-simulateOffline`, `-sample`) and the test host never do.
- **Where:** `OnboardingCover`, one modifier in `RootView`, lays it over the root while
  `WindowModel.guide` is set, so the launch peel opens onto it. Otherwise nothing of it exists.
- **Steps** (`OnboardingModel`): the welcome (Glide over `SignalStatic`, Get Started, I Have a
  Pairing Code); two cards (what the app is, answering agents), paged with a spring, each with
  one motion the first time it shows; the checklist (`ChecklistCopy`): Rex on the computer (Get
  Rex, Rex's installation page; nothing ticks it), Tailscale on this iPhone, Tailscale turned on
  in Rex (Mac, Windows or Linux), the pairing code, then Scan Code, Enter Address or Connect with SSH.
  - VoiceOver reads each step as "Step n of 4, title", with done or not done only for the
    Tailscale step.
  - Back, and Skip or Not Now, are toolbar items of the guide's own navigation stack
    (`BarLabel`): a plain navigation bar on iPhones, the system's vertical bar on the Duo, where
    they carry symbols. The root's bar is hidden while the guide shows, and each step's main
    button stays at the bottom of the screen, in reach.
  - Steps cross-fade; Reduce Motion keeps only the fades. Each screen lays out like the offline
    screen (`OfflineLayout`): two pages on the unfolded Duo, nothing on the crease.
- **I Have a Pairing Code** opens the scanner only when this iPhone is on a tailnet. Off it, it
  opens the checklist with the Tailscale step marked as the one to do and a header that says why
  (`scanWhenConnected`); when `NetworkWatch` reports the tailnet up and nothing covers the
  checklist (a sheet, the App Store page, the app in the background), the scanner opens by itself
  after a beat to see the tick, once. Back, Scan Code, Enter Address and Not Now drop it.
- **The Tailscale tick** reads `NetworkWatch`, with no polling of its own (`PrivateNetwork`: IPv4
  100.64.0.0/10 only on a `utun` tunnel, since a cellular network can hand out that range; IPv6
  fd7a:115c:a1e0::/48 anywhere). Apart from the pairing code above, it only tells. Get Tailscale
  shows the App Store page in the app (`SKStoreProductViewController`; Safari where it can't
  load).
- It asks for no permission: the scanner asks for the camera when Scan Code opens it, and the
  Beacon offer after pairing asks for notifications.
- It ends with Not Now (`closeGuide`, for good) or a computer added (`addServer`, Settings' Add
  Server; `Prefs.servers` marks the first run done). The `rexduo://pair` link opens pairing and
  sets the guide aside for that run. Setup Guide, on the empty state and in Settings → About,
  opens the checklist again.
- While it shows it is a sheet to the keyboard: the pane under it gives the keyboard up, can't
  take it back, and gets it again when the guide goes (`TerminalHost.setUnderGuide`).
- Back from the checklist goes where it was opened from: the welcome or the tour's card.
- **Explore a Sample Computer**, an outlined button under the welcome's and the checklist's other
  ways in, closes the guide without ending the first run and shows the sample computer (below).

## Pairing

`rex server tailscale pair` shows the server's https address as a QR code: no credential,
nothing else. `Features/Pairing` scans it (AVFoundation; the camera permission is asked for when
the scanner opens) and `PairingModel` (`State/Pairing.swift`) takes it from there:

1. Parse and normalize (`PairingCode`). A server that is already saved is opened, not added again.
   A `rex://pair` code (Rex 1.x, without Tailscale) and a web link are turned down over the camera.
2. Check (`AppModel.check`). `ServerProbe` (RexKit) sends a plain `GET /api/control`, which Rex
   answers with 426; redirects are not followed, so only the address asked can answer. A failure
   goes through `ConnectionProblem.classify` and is worded by `PairingProblem`; a website's answer
   says so (`PairingCode.isWebsite`).
3. Identify. `ServerPreview` (RexKit) opens one control connection, makes five read-only calls
   (`server.status`, `server.version`, `server.whoami`, `session.list`, `client.list`) and
   closes. It attaches to nothing, so the server drops the client the moment it closes. It is one
   attempt, never retried, and its label has no device id, so the helper doesn't take it for the
   phone being open. A call that fails leaves its fields unknown, and `IdentityCopy` words the
   card from what the computer did say.
4. Add & Open (Add, when the computer says it has no session). The server is saved, connects and
   registers for pushes like any other, and `AppModel.openWhenReady` lands on its active tab once
   its sessions are in. A computer with none leaves the empty state saying "No sessions on <name>
   yet." with New Session (`EmptyStateCopy`).

- A tailnet name this iPhone can't reach while it is on no tailnet gets one line, "This computer
  is on a private network this iPhone isn't part of yet…", with Get Tailscale, and Try Again once
  `NetworkWatch` reports the tailnet up (`PairingProblem.offTailnet`); a tailnet name not found
  while on a tailnet is another Tailscale account. Out of range and can't-find never offer Add
  Anyway. A refusal and a guessed address that isn't there offer Scan Code.
- A typed address may be mistyped (`PairingCode.Candidate.typed`), so its two not-reached cards
  also say to check the address, and the one off the tailnet offers Try Again beside Get Tailscale
  (`typedOffTailnet`, `typedNotFound`).
- An address that can't be one keeps Add dimmed, and the section's footer says why
  (`ServerConfig.addressProblem`) once no key was typed for 1.5 s, or on leaving the field.
- An address typed in Settings → Add Computer takes the same path from step 2
  (`AppModel.preparePairing(typed:name:)`), in that page's own pairing sheet.
  `WindowModel.startPairing(prefilled:name:guessed:)` starts at step 2 for an address that didn't
  come from a code (a computer another server lists), with no camera.
- The camera's picture freezes under a dim from the moment a code is read; the cards sit on it.
  On the unfolded Duo the cards and the Beacon offer sit on the page past the crease
  (`PairingLayout.cardRect`).

### Connect with SSH

A computer without Tailscale: Settings → Computers → Add Computer, the guide's link, or
`ssh://user@host` typed as an address. It is the pairing sheet without a camera
(`WindowModel.sshStart`). `SSHModel` holds the pages and `SSHCards` draws them; what they ask of a
computer is `AppModel.sshSteps`, and tests give their own. What runs underneath is in SSH, below.

1. **Address and user name** (`SSHAddress`: a port may follow). An account that is saved is opened.
2. **Is This Your Computer?** once, with the fingerprint and a command that prints it there.
3. **The phone's key is tried.** Where it is in already, the password never shows.
4. **Password.** It goes out once, the key is added, and a sign-in with the key proves it. The
   field is emptied at the tap, and `SSHModel` has no copy.
5. **Use a Key**, with one command to run on the computer whose address the page names: where no
   password is taken, the key can't be written or isn't accepted, or the person chose it.
6. **The computer's card**, Add & Open and the Beacon offer, as above.

- **Again.** Sign In Again…, Review… and Start Rex on the offline screen (`OfflineAction`) open the
  same pages for a saved computer, without the form, and end with a reconnect.
- **iOS's question about the local network** comes with the first attempt, which may find nobody while it
  is open. The app is inactive then (`PauseWatch`): system alerts do that, though Apple doesn't promise it
  for this one. When the app is active again `SSHSession.open` makes the attempt once more by itself
  (`AppPause`), only if the first never reached the computer: nothing was sent, so the key or the password
  still goes out once. When the system says that the permission is missing (`SSHFailure.isLocalNetworkOff`,
  after 2 s in which iOS may still go on with the connection), the page says where to turn it on. For a
  `.local` name iOS may say nothing, so the page for a name nobody answers to mentions the permission as
  well, and suggests the IP address (`SSHModel.typedName`). It
  shows only when the computer was never reached (`SSHSession.NotReached`).
- **One offer per tap.** Try Again after a password starts with the key and asks for the password anew.
- **`ServerConfig`** keeps `ssh://user@host[:port]` as its address and nothing else. An app version that
  knows no SSH shows such a computer as an address that won't work and keeps it. A new phone gets
  the computers from a backup, but not the key or the trusted identities, so it asks for both again.
- **The same server twice.** Two connections would be two clients that fight over a pane's size, so
  a server whose `instance_id` is a connected computer's is opened instead (`sameServer`) when one of
  the two is reached over SSH. A computer that isn't connected at that moment can't be recognized.
- **Names.** A push names a Rex server by its Tailscale name, so an SSH address never matches one
  by its host, only by the name the server reports (`PushRoute.matches`). Open in Browser isn't
  offered: the page's address is a Tailscale one.
- **Removing** forgets the trusted identity, the refusals and the socket (`forgetUnsavedSSH`), as
  does leaving the pages before Add. The key's line stays on the computer, and the question
  before Remove says so.

## The sample computer

A made-up computer that runs inside the app, so a fresh install with no computer and no
Tailscale can try the whole app: App Review uses it, and the store screenshots come from it.

- **Where it runs:** `SampleRex` (RexKit, `Sample/`, `@_spi(Sample)`; its doc comment says what
  it holds) speaks the control API and the data stream over sockets of its own, through
  `RexControl(sample:)`. Nothing of it touches the network: its address,
  `https://sample.invalid`, is never dialled, and its connection makes no tunnel session
  (`makeTunnelSession` returns nil). The app keeps one `SampleRex`
  (`AppModel.sampleRex`) for as long as the sample is in it, so its content starts fresh at each
  launch and each time it is added.
- **In the app:** `Prefs.sampleComputer` (state, never a setting) says it is there;
  `AppModel.rebuildServers` adds `SampleComputer.config` (a fixed id, the name Sample Computer)
  after the saved computers, as a `ServerConnection` made with the sample's `control`. It is
  never in `Prefs.servers`, so it never ends the first run and Add Computer never finds it.
- **What it never gets:** push and Beacon (`push.servers`, `helperSetup.servers`, so
  Notification Settings has no row for it), the connection log, `NetworkWatch` and route news,
  the reconnect budget, Ports, file trees, and a remembered tab (`lastSelection`, `recentTabs`).
  A tapped `localhost` link in its panes says it has no pages (`PanePorts.Route.sample`).
  Nor a system: `server.version` gives platform `unknown`, so the sidebar draws the plain
  computer glyph, as for a computer of a system the app doesn't know.
- **What sees it:** everything else, as any computer: the sidebar, tab mode, the palette, the
  board, the widgets' snapshot and the watch. Enter and Interrupt from the watch reach it
  through its live connection, or a short one over the same `SampleRex` (`actionChannel`).
- **Ways in:** Explore a Sample Computer (the welcome, the checklist, the empty state,
  Settings → Computers with no computer;
  `AppModel.exploreSample`), and its pairing code `rexduo://sample` (`SampleComputer.code`, for
  the review notes' QR code), scanned or typed in Add Computer. `PairingModel` catches it before
  any check or save, and whether or not this iPhone is on a tailnet, and shows the sample's card
  with Add & Open. Off the tailnet, I Have a Pairing Code opens the checklist as before; its Scan
  Code takes the sample's code.
- **Ways out:** its sidebar menu has Set Up Your Computer (the checklist) and Remove, which asks
  nothing (`AppModel.removeSample`): the tab on screen and remembered tabs on it go, its
  connection stops, then `SampleRex.stopAll()`. Settings → Computers removes it too. With no
  real computer left the empty state returns, with Setup Guide.
- **Screenshots:** `-sample <session>/<tab>` ([debug-args.md](debug-args.md)).

## SSH

`SSHTransport` reaches Rex through the computer's own SSH server and Rex's Unix socket there.

- **One link per attempt.** Each control socket gets a new `SSHLink` (one TCP and SSH connection),
  and the terminals, files and tunnels of that connection are channels of the same link. When the
  control socket ends, the link does, and with it every channel: Rex sees streams that vanished
  and keeps them for a RESUME.
- **A socket is a channel** of the kind OpenSSH calls `direct-streamlocal` to Rex's socket, on
  which `SSHWebSocket` asks for `ws://localhost/api/…` as a program on the computer would. It
  behaves as a `URLSessionWebSocketTask`, so nothing above it knows the difference.
- **Compression.** The upgrade offers permessage-deflate with each message on its own. A server that
  doesn't answer the offer sends plain messages, and any answer but that compression ends the socket.
  Ours are never compressed: the hello holds the reconnect token, and a key is too small to gain.
  `Inflate` (the system's zlib) makes at most `maximumMessageSize` of a message and takes only a whole
  one: a message that is cut ends the socket, so the count for a RESUME, which is of inflated
  bytes, never holds a part of one. It runs on the link's event loop, off the main actor: 1 MB of
  text or JSON takes under half a millisecond on a Mac, less than a tenth of the JSON's parsing there.
- **How a socket ended** is decided in one place (`SSHWebSocket.why`), whatever came first: the failure of
  the whole link, a changed host key above all; then a message that can't be read or that a close cut
  off; then our own cancel or close, if it threw away messages nobody had read; then what the computer said.
  With a message broken, cut off or thrown away the `closeCode` is hidden, or a file that lacks a part would
  look whole (1000) and a request that was answered would be sent again (4006). Only 4000 (the block is
  closed) and 1013 (no RESUME) are told even then: no reader takes them for either, and without them a
  closed pane would connect again and a browser would keep a closed tunnel. Otherwise a code that came stays.
- **Finding the socket.** `SSHMemory` keeps where it was. Without that, or when no channel to it
  opens, the link runs `RexFinder` once: a fixed script that asks `rex server status` with
  autostart off. It only looks. What it finds also says why there is no way to Rex: it isn't open
  (a Mac), its server isn't running (Linux), `sshd` doesn't allow the forwarding, or nobody can
  tell. Rex's server is started only on a computer with Linux and only by a tap on Start Rex.
- **Commands.** Three things run on the computer, each only when needed: the finder, Start Rex and the
  key's installer. `SSHCommand` holds them to one form: `/bin/sh -c` with one fixed
  text, whatever the login shell is, no value inside it, the key on standard input, and an answer
  between two lines with a random word, so a banner or a shell's greeting is never read as one.
- **The host key comes first.** Without a trusted key nothing is sent, not the user's name either:
  the attempt ends with `hostKeyUnknown` and the key, for the person to look at. `HostKeyCheck` has
  three answers (trusted, first use, changed), and a changed key marks the host in the app's one
  `SSHMemory`: from then on no link dials it until the person trusts it anew. The library asks
  again at every later key exchange, so the answer never waits for anyone; a key that changes
  there ends every socket of the connection with that reason (`SSHLink.failure`).
- **A refused key is offered once.** Another offer could lock the account. The no is final and
  kept in `SSHMemory`, which outlives the process because iOS ends the app while it is away: no
  retry, change of network, move to the computer or launch offers the key again. `RexControl` asks
  the transport before each attempt (`RexTransport.standstill`), and then nothing is dialled and
  nothing counts as an attempt; a link asks again before it dials and before it offers. Try Again
  (`RexControl.tryAgain`) is good for one more offer, and not for a changed host key.
- **A sign-in that got no answer is no refusal:** it is a lost connection, on the normal schedule.
  But a computer that hangs up every time may be saying no, so the third in a row, counted across
  launches, stops it as a refusal does. A success starts the count over.
- **One sign-in at a time per account.** A link that has reached the computer waits for its turn in
  `SSHMemory` until the answer to the one before it is known, so two connections never both offer
  a key that is refused, and a success never hides a newer no.
- **The phone's key** (`PhoneKey`) is one P-256 key for all computers, in the Secure Enclave, or in
  the Keychain where there is none. It and `SSHMemory`'s store are Keychain items on this device
  only, in no backup, readable after the first unlock. Only something the person does makes the
  key: a connection that finds none ends as a refused sign-in.
- **A password** is good for one sign-in, which offers it once, and is gone then
  (`OneTimePassword`). It serves to add the phone's key: `SSHSession` is the connection for what the
  person does (check, sign in, add the key, start Rex). `SSHTransport`, which `RexControl` makes new
  links from, takes only the phone's key.
- **`~/.ssh/authorized_keys`** is only appended to (`KeyInstaller`), with one write of one line, so
  a cut connection leaves the file as it was or with the whole line. A file that can't be written, a
  link to nothing or something that is no file is left alone, and the person gets the command to
  run there instead, which also sets the modes. That command first looks for the trusted host key in
  `/etc/ssh/ssh_host_*.pub`, and where it isn't changes nothing and says so. That is another computer, or
  one that keeps its host keys elsewhere, which then needs a password. Neither adds a second line for a key that is there,
  which would lift what the first one restricts. The app finds it as sshd reads the file, options and
  all (`KeyInstaller.pattern`); the person's command, which must stay short enough to be read, takes
  the key anywhere in the file for it, even in a comment. The line ends in `Pteron-` and a short id of the key, so the removal
  question can name this device's own.
- **Failures.** The network's are the `URLError`s URLSession would give, with the POSIX code
  beneath, so the reconnect rules and the log sort them as before. SSH's own are `SSHFailure`, with
  fixed numbers. `socketRefused`: no channel to the socket, and the finder couldn't say why.
- **A write that failed may have arrived.** While new keys are agreed the library holds messages
  back, so the error of a send the channel had says nothing of what left. It ends with
  `SendFateUnknown`, and `RexControl` doesn't call the request unsent. A socket that ends tells
  its senders at once: the channel may keep a message for as long as the computer reads nothing.
- **How long a step may take.** The computer has 8 s to open a channel, and 8 s to answer a command. While any byte comes
  over the link the answer may be behind it, so the wait starts again, up to 60 s in all
  (`HeardLimit`). A computer that is off sends none, so there it stays 8 s.
- **A pong and the messages before it.** A pong passes messages that lie unread in the socket's inbox, so a
  ping measures the connection and not its reader. `StreamSocket.pingBehindMessages()` is for a reader that
  must have used them: its pong waits until they were taken and the next one was asked for. A message
  counts from its first fragment on, since a pong may come between two.
- **Flow.** A channel's window is 256 KiB, which bounds how long a pane's flood holds up a key in
  another pane. A socket nobody reads stops reading once 256 KiB of messages wait, as they came, and
  the computer waits. That is a threshold, looked at after each read: what one read brings, and one message
  that is still arriving (up to `maximumMessageSize`, compressed a sixteenth more), come on top. A
  compressed message is inflated when it is taken, not before: a full inbox and window could grow a thousandfold.
- **Limits against a hostile server:** 64 KiB for the answer to the upgrade, the socket's
  `maximumMessageSize` for a message (a plain one ends the socket at the fragment that
  passes it; a compressed one is held to it inflated, and may be a sixteenth larger as it comes), one pong waiting at a time, no channel the computer opens, and no messages that pile up where the
  window doesn't count them (patches 0005 and 0007). "Nothing more comes" on a channel ends its
  socket, whether or not the computer closes the channel, and a channel the computer doesn't close
  in answer is given up after 10 s (patch 0006).

## Concurrency

- Swift 6 language mode for the app and RexKit.
- UI, state, `RexControl` and `TerminalStream` are `@MainActor`.
- `RexControl` decodes control messages on URLSession's queue, then handles them on the main
  actor. A screen read reply is up to ~1 MB and takes ~4 ms to parse; events take microseconds.
  `DecodedJSON` carries the decoded value across; it is `@unchecked Sendable` because
  JSONSerialization returns immutable values.
- Models and pure helpers (`APCFilter`, `DataFrame`, `TerminalLayout`, `SplitGeometry`) are
  value types.
- Reconnects bump a generation counter; every socket callback checks it before touching state.
- `RexControl` gets its sockets from a `RexTransport` (`RexTransport.swift`): the control socket
  of each attempt, the data sockets and a browser's tunnel session. A transport only makes them;
  when one may open, and everything after that (the gate, the generations, the deadlines, the
  retries), stays in `RexControl` and `TerminalStream`. There are three: `URLSessionTransport` for
  a computer with an HTTPS address, `SSHTransport` (RexSSH) for one reached over SSH and
  `SampleTransport` for the sample computer.
- An SSH link and all its channels run on one event loop of their own, off the main actor. Whole
  messages come from it, as from URLSession's queue. An `SSHWebSocket`'s state belongs to that
  loop; what other threads read of it is under a lock.
- Time and the control socket are seams for tests too (`ControlSeam.swift`): a `ControlClock`
  (now, a wait, a repeating timer) and `ControlSocket`, whose requirements are
  `URLSessionWebSocketTask`'s own methods. Tests pass a clock they move by hand and a transport
  whose sockets' callbacks they call themselves (`ControlTimingTests`), so the backoff, the
  deadlines and the generation checks are tested without a server or a real wait.
- `ConnectionLog` is called from the main actor and from the network monitor's queue; its state
  lives on its own serial queue, where the file is read and written.
- Ports' relay (`TunnelRelay`) runs off the main actor: after `data.connect` the bytes go between
  the phone's loopback connection (Network, on its own queue) and the tunnel's data connection
  (its own URLSession per open page, with a background delegate queue), 64 KiB at a time, each
  read waiting for the send before it. Only the slot count and the block's state are on the main
  actor.

## The panes' font

`Prefs.terminalFont` is the family the person picked in Settings → Appearance (`FontRows`, the
system's font picker), nil for Pteron's own. `TerminalFonts`, owned by `AppModel`, finds it and
says what the panes draw with (`face`).

- iOS is asked off the main thread, and the faces are loaded there too. `TerminalFace.find` decides
  by the widths of five letters whether a font is fixed-width, not by the font's own flag.
- A launch asks iOS for a font that another app installed when it isn't there by itself
  (`TerminalFonts.request`), as Apple's documentation says every app must. It asks once the app is
  on its way to the screen (`AppModel.sceneVisible()`): a launch in the background, for a
  notification's action, keeps the request for then.
- What fonts come or go, or are picked, while iOS is asked counts: after its answer the font chosen
  by then is looked for again.
- **A font that is gone** is replaced by Meslo, and Settings says Not Installed. The choice stays, so
  the font is back in use when iOS has it again (`kCTFontManagerRegisteredFontsChangedNotification`)
  or when it is picked again. The first launch without the font asks iOS for it, which shows iOS's
  own dialog; `Prefs.terminalFontGone` keeps later launches from asking again. It is saved before
  iOS is asked and cleared when the font is found, so a launch that ends in between has asked too.
- **At launch** a pane that opens before the font is found starts its stream but claims no size
  (`TerminalHost.waitsForFont`), so the program is resized once. The wait ends after 0.5 s at most
  and the pane then claims, whatever was found. With Meslo nothing waits.
- Font and size reach a pane in one change (`TerminalHost.setFont`): one atlas, one resize.
- Pteron's own labels, the key bar and the diffs stay in Meslo.

## Where new code goes

- New server call: a method on `ServerConnection` using `control.call` or `blockCall`, then
  `refreshView`. Add it to [rex-protocol.md](rex-protocol.md).
- New server event: `ServerConnection.handle(event:)` or `handle(sessionID:event:)`.
- New screen: `Pteron/Features/<Name>/`. Shared view pieces: `Pteron/DesignSystem/`.
- New setting: only for a choice a user would understand and want to make; otherwise pick the
  best value and add it to "Fixed choices" in `Prefs`. A setting is a property on `Prefs` (saved
  in `didSet`), read with `@Environment(Prefs.self)`; clear a removed one's key in
  `Prefs.migrate`.
- Pure logic: its own type, with tests in `PteronTests` or `Packages/RexKit/Tests`.
- Something an extension needs too: `GlanceModel` in `Packages/RexGlance`, Foundation only, with
  tests in `Packages/RexGlance/Tests`.
- A message the user reads: the words in `State/Messages.swift` where it says something the app
  says elsewhere too (a computer is offline, not sent, the pane closed, Rex there is too old).
  An error is worded from its code (`Messages.reason`), never from the server's text, an error's
  `localizedDescription` or an action's id; RexKit reports what happened
  (`TerminalStream.Notice`) and the app words it. A computer is named by its name, never "the
  server" or "the Mac". Why an agent waits is `WatchScreen.words(why:)` in `GlanceModel`, the
  one set for the app, the widgets and the watch.
