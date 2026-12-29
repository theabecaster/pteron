# Sidebar

The sidebar lists every machine (a Rex server), its sessions and their tabs, like the Rex Mac
app's sidebar, and switches to an Agents mode like the Mac's activity mode.

## What Apple says

From the HIG (Sidebars, Disclosure controls, Outline views):

- Group hierarchy with disclosure controls, so the sidebar's height stays manageable.
- Show no more than two levels where possible. With more, give each group a short, clear label.
- A disclosure triangle points to the trailing side while closed and down while open, and the
  view grows or shrinks to fit. Keep people's expansion choices and show them again next time.
- Let people hide the sidebar; keep critical actions off its bottom edge.

Rex has three levels: machine, session, tab. Each level gets its own row style, so the depth reads
at a glance: indentation, one strong top level, quiet group labels, and counts on closed groups.

## Hierarchy and visual language

All colors come from the theme's chrome (`TermTheme.Chrome`). All text uses text styles, so it
follows Dynamic Type.

| Level | Row | Type | Indent |
|---|---|---|---|
| Machine | OS glyph, name, connection dot, chevron. A down machine adds one quiet line saying why. | headline, `fg` | 0 |
| Session | name, `+` (New Tab, open sessions only), chevron | subheadline semibold, `fg` | under the machine's name |
| Tab | agent tile, title, pane count, status | 14 pt regular (scaled), `fg` at 80% | one step further |

Sessions are what people look for, so their names are full contrast and semibold; tabs are lighter.

- **Membership.** No lines: indentation, type and spacing say what holds what. A session's tabs
  sit one step in from its name, lighter and smaller than it, with no gap between them, and the next
  session starts after a gap. The selection highlight starts at the tab's indent, so a selected tab
  still reads as part of its session. Machines are separated by extra space and are the heaviest
  rows, so a session's machine is plain too.
- **OS glyph.** From `server.version`'s `platform`: Apple logo for darwin, `server.rack` for Linux,
  `pc` for Windows, `desktopcomputer` otherwise.
- **Agent tile.** A circle in the agent's tint for an agent, a rounded square for a shell, with
  the agent's glyph in the background color: its maker's mark (Claude, Codex, Gemini, opencode,
  Aider, Cursor), else an SF Symbol (`cpu` for Amp, which publishes only a wordmark, Pi and Qwen Code; `terminal`
  for a shell). One table for the whole app, `AgentGlyph` (GlanceUI); the marks and their sources
  are in `Brand/agents/README.md`. The tab strip's chips, Go to Anything and the pane menus draw
  the same glyphs. A mark is never recolored: in a tile it is knocked out in the background
  color; on its own (the board's ring) it is the foreground, or Clay for Claude.
- **Rhythm.** Tighter within a group, looser between groups: 18 pt above each machine, 6 pt above
  each session after the first, none between tabs. Machine rows are 44 pt, session and tab rows
  36 pt. The gaps scale with Dynamic Type up to 30 and 10 pt.
- **Names first.** `NameAndSummary` keeps a header's name whole, or at least 55% of the row,
  before a folded group's summary takes its smaller forms.
- **Chevrons** sit at the trailing edge (iOS sidebar convention) and turn 90° when opening.

## Collapse and expand

- Tap a machine or session header to fold it, or press Return on a focused one.
- **Motion** (`SidebarMotion`), transforms and opacity only:
  - The chevron turns a quarter on its own spring.
  - Opening: the rows unfurl from under the header, top first. Each starts 6 pt up at 97% and
    transparent and settles on the fold's spring (`SidebarCollapse.animation`, 0.32 s, a little
    bounce). The cascade is real: `SidebarReveal` adds 3 rows a frame, so each frame builds only
    those. After 10 frames the rest come at once; they are below the screen by then.
  - Folding is the reverse and quicker (0.18 s): the lower rows go first, 4 ms apart, capped at 32 ms.
  - Rows are opaque and each is drawn over the rows above it, so the content below slides over a
    group's rows as they come and go instead of through them.
  - A header's folded summary and its `+` trade places: the leaving one fades in 80 ms, then the
    other fades in.
  - With Reduce Motion, rows and summaries only fade.
- The state is saved per item in `Prefs.sidebarCollapsed`: `m:<server id>` and
  `s:<server id>:<session id>`. Everything starts open. Keys of sessions a connected server no
  longer has, of removed servers, and old `p:<server id>` keys are dropped
  (`SidebarCollapse.pruned`).
- The tab on screen always has a row: when the selection changes (a tap, Jump to Waiting, a push,
  a toast, a new session), its session and machine open, animated (`SidebarCollapse.revealing`).
- At a launch, a machine that hasn't answered shows the names of the sessions and tabs it had when the
  app was left (`SavedTitlesRows`), dimmed, until it says which it has. They are text and no rows of
  `SidebarOutline`: no tap, drag, menu or search knows them. Tab mode has none.
- A connected machine without sessions shows "No sessions" with New Session. With no servers at
  all, the sidebar says how to pair, with Pair via QR Code.
- A closed header sums up what it holds: the tab count (sessions for a machine), and the waiting and
  working pills. A closed machine still shows that an agent needs you. Summaries take the widest
  form that fits (`ViewThatFits`): words ("3 tabs", "2 waiting"), then glyphs and digits, then the
  pills alone, then the most urgent pill. They stay on one line.

## Which computer

With two or more connected computers, each row of the `+` menu has a second line: "3 agents working
· 1 waiting · Busy", or "No agents working" (`ComputerLoad`). New Task's Computer menu has the same.
The user decides: nothing is sorted, colored or chosen for them.

- The counts are the app's own. While a computer's states aren't known there is no line, never "No
  agents working".
- "Busy" is its Beacon's word (`ComputerReadings`). It joins a line that is there and never makes
  one, so no row gets a line when it comes (at the largest text sizes a long one may wrap). It is
  asked for when the sidebar or New Task comes into view, when a computer connects, and when the
  menu opens, if it was last asked over 60 s ago, answered or not; an answer over 5 minutes old
  isn't shown.

## Agents mode

- The sidebar's top has a two-segment switch: **Sessions | Agents**. The Agents segment carries
  a waiting count in the blocked color when any agent waits. The mode is saved
  (`Prefs.sidebarMode`), as the Mac's sidebar keeps its mode.
- A pane runs an agent when it has an OSC 7501 record, or `BlockMeta.agentKind` names one: by
  the record's app ("claude-code", "codex", "pi", "qwen-code"), then by the foreground program's whole name
  (`claude`, `codex`, `opencode`, `cursor-agent`, `aider`, `amp`, `gemini`, `pi`, `qwen`; a generic entry script
  such as `index.js` or Python's `__main__.py` takes its package's name,
  `ProcessNames.label`, but never the name of a folder `pi` or `qwen`: `/home/pi` is a Raspberry
  Pi's home), then by the title: an agent's own format ("Claude Code…",
  "✳ …", a braille spinner before "Claude Code", "OpenCode", "Gemini - …"), or a command line
  whose first word is the agent's program, as a shell titles the pane (`claude --resume`, `aider
  --model x`), which over ssh is all there is. A path, a `user@host:path` title or a command that
  only mentions an agent (`vim CLAUDE.md`) never counts, so a shell in `~/claude-notes` is no
  agent. Checked against real panes in `AgentDetectTests` (Claude Code titles itself "Claude
  Code", then the task's name, with no spinner; Codex titles itself with the folder;
  cursor-agent sets none). Claude on Linux, reported by its version number alone, is found only
  once its OSC 7501 record or "Claude Code" title is in.
- Agents mode lists agents grouped by machine. Machines keep their order. Inside a machine, the
  order is waiting (oldest first), error, working, done, idle. Machine headers here don't fold:
  a waiting agent is never hidden.
- **New results.** An agent that finished or failed since you last looked has a small dot in the
  theme's accent beside its state; VoiceOver adds "New". Nothing else tells of it: no count, sound,
  motion or change of order, and a row that can have one keeps its room, so no text moves.
  `SeenResults` ([architecture.md](architecture.md), Results seen) decides it.
  - You looked once the pane was on screen for a second: at least half of it, floating windows over
    it counted, nothing else of the app over it, the app in front, and its screen current (`TerminalStream.isFenced`). A cover, a drop
    of the stream or another result starts the second over. A pane on screen shows no dot
    meanwhile. A row in a list, a widget or a notification is no look.
  - An answer typed at the desk makes the agent work again, and the dot goes with its result. Only
    reading at the desk can't be known, because Rex says nothing of it: the dot then stays until
    the phone looks or the agent moves.
  - The dots of a computer begin after its first read: what had finished before that is not new.
    A server that gives no `updated_at` shows none.
- Tapping an agent, or Return on a focused row, opens its tab with its pane shown. Swipe gives
  Interrupt, Enter (when waiting) and Show.
- Touching and holding a finished agent's row offers Last Answer where its computer can read it
  ([last-answer.md](last-answer.md)), and a waiting agent's row Answer
  ([agent-choices.md](agent-choices.md)).
- **Enter and Interrupt act on what the row showed.** They go through the guard the watch uses
  (`GlanceActions`; [glance.md](glance.md), Actions from the wrist), and type nothing once the
  agent has moved on: "Not sent. The agent has moved on." Success says nothing.
  - The buttons hold the row's report (`AgentReport`): the status record, what it asks, which
    report of it (`updated_at`), and the run. A new report makes a new row, so a swipe left open
    closes and never answers the next question.
  - The run is the phone's own count. It moves with every change of state seen in the pane, by an
    event or by an action's own status read, and
    whenever some may have been missed: a reconnect, a gap in the events, a trip to the
    background. So an agent that asked, was answered and works again is another run, though its
    record reads the same. A working agent's words may change; its record and run may not.
  - The report is compared at the tap, after the status read and right before the write
    (`AgentRowGuard.refusal`).
  - Only the computer's live connection is used, never a short one, and only once every agent's
    state has been read on it. A pane on screen, the active one or another
    split, types through its stream, and gets nothing without it or while it catches up.
  - What stays open: Rex reads the status and writes in two calls. A question that changes
    between them, and whose event hasn't reached the phone, gets the key. A server without
    `updated_at` tells the same words asked twice apart only by what the phone saw.
  - In a test launch (`-autoOpen <label>`) they type only into that session's panes, wherever a
    pane is by then.
- **Interrupt** stops what the agent does and keeps it open: Esc, or Ctrl-C for aider and
  programs the app doesn't know (glance.md has why). OpenCode and Amp want Esc twice while they
  work, and Qwen Code has no key that always stops it, so their row offers only Show then. So does an agent whose
  record has no id, while it works. While it waits it offers both keys, if the server says when
  the report came (`updated_at`): only that names its question.
- `cmd+.` (`client.sidebar.activity.toggle`) toggles the mode, as on the Mac: it shows the sidebar in Agents mode, or returns to Sessions when Agents is already
  showing. Jump to Waiting has its own action, `client.agents.jump_to_waiting` (`alt+cmd+.` by
  default), besides the waiting pill and the VoiceOver magic tap.
- Where there is no sidebar, the same list shows in a sheet (`AgentsSheet`, opened with
  `WindowModel.showAgents()`): the same rows, order, swipe actions and empty state, a title and
  Done. Tapping an agent opens its pane and closes the sheet. Sidebar mode never opens it.

- The empty list has New Task… under its text, and a long press on the bottom `+` lists it with New
  Session, where a connected computer can start one ([new-task.md](new-task.md)). In the sheet, the
  Agents list closes before New Task opens.

## Ports

A machine's web ports, the ports programs in its panes listen on, open from its header: a
`globe` symbol and their count, between its status and its chevron,
so a dev server's page is two taps away ([terminal.md](terminal.md), Ports). They add no row
to the list.

- The button shows only while the machine has such a port, and goes with the last one. Nothing
  else on the header changes, and nothing tells when a port comes or goes. A folded machine
  keeps it, so ports stay reachable without opening the machine.
- A tap opens the machine's ports in a popover over the sidebar (`MachinePortsButton`,
  `PortsList`): "Ports", then a row each. A row: a globe tile, what runs and its folder
  ("Next.js · anchor"), `localhost:3000` under it. Tap, or Return on a focused row, opens the
  page in the app. The menu, and VoiceOver's actions: Open in Browser, Copy Link, Show Pane,
  Restart and Stop, each only where it applies. The page, the pane, Copy Link and Open in
  Browser close the popover first; Stop leaves it up, and the address line adds "Stopping…",
  then "Still running" if the port is still held 5 s later.
- Open in Browser, Restart, and Stop for a server started through a wrapper (`npm run dev`)
  show only on a computer whose Beacon answers for them; elsewhere they are absent, with no
  setting and no hint. A row whose page is open in the iPhone's browser adds "In browser" to
  its address line: no badge, no color.
- Restart asks in the row, never in an alert: under the row, "Restart: npm run dev" in
  monospace, "Runs this command again in its pane.", and Restart or Cancel. The popover stays
  up when the pane is already on screen, and closes first when the pane has to be shown.
  While it runs the address line adds "Restarting…" and the row keeps its place although its
  port is away; if it fails, "Couldn't restart" with Show Pane under the row for 30 s.
- At the accessibility text sizes a row's address and what it says of a Stop or a Restart
  each get a line, and the Restart question's two buttons stand one over the other, so
  nothing is cut and no button's word breaks. `PortsShotsTests` draws the list in every state
  a row can be in (`PortRowFace`, `PortsListFrame`, `PortsSheetFrame`), Light and Dark, to
  the test host's `tmp/ports-shots`.
- Rows follow the sidebar's order of their panes, then the port number.
- A down machine keeps its last known ports: the button and the rows are dimmed, the popover
  says why under its title, and a tap says the machine is offline.
- Why a header button and not rows: a group of rows under each machine made the list longer
  for nothing anyone scrolls for. One quiet element, only while there is something behind it,
  as the Mac and VS Code do. The same ports stay in the pane menu (the pane's own), in Go to
  Anything ("Open localhost:3000 · Next.js") and in tapped `localhost` links.
- Tab mode has no sidebar: the session popover's machine heading has the same button, and it
  opens the machine's ports in a sheet (`PortsSheet`, `WindowModel.showPorts(_:)`) once the popover
  has closed.
- Cost: the button reads `ServerConnection.hasPortRows` while the machine has no port, which
  changes with the first and the last, and `portRowIDs`, set only when a row comes or goes,
  while it has some. A hidden sidebar's button reads neither (`PortsSeen`). The list reads
  `portRowIDs` only while it is up, and a row reads its own pane's port list, its pane's
  foreground process and its own state in its own body, so a port that changes hands redraws
  that row alone and nothing in the sidebar (`-renderCount`'s `portButtons` and `portRows`).
  A row that shows has its process read from the Beacon once per process and connection
  (`.task`); with the list closed there is no row and nothing is asked.

## Not Added

Machines in a server's `hosts.list` that aren't saved (`KnownHost.unsaved`) show under a quiet
**Not Added** header: glyph, name and an **Add** button. Add opens the pairing identity card for
that host's address (`WindowModel.startPairing(prefilled:name:guessed:)`), named after its label.
`hosts.list` mostly gives `ssh://` endpoints, so the address is often worked out from the listing
server's (`guessed: true`); a failed check then says to pair with a code. Without any address,
Add opens the scanner.

## The computers' order

Machines are in the order of `Prefs.servers`, changed in Settings → Computers alone. Edit, there
while two or more can move, shows a handle on each row (`.onMove`); VoiceOver has Move Up and Move
Down on the rows always. Headers here don't lift. A computer that is down moves too, one that is
added is last, and the sample computer stays after the saved ones, without a handle.

- Outside of Edit nothing drags, and in it a row has no menu and no swipe actions: a menu that
  opens under the finger keeps a drag down from starting, with Remove Computer in its way. Edit
  ends by itself with fewer than two to move.
- `AppModel.orderComputers` changes the lists and nothing else: the connections stay the same
  objects, nothing starts or stops, and a computer waiting its turn at a launch keeps it.
  `rebuildServers` is for a computer that comes or goes.
- Every list of computers follows at once, in every window: the sidebar's two modes, the board, the
  `+` menu, New Task, the session popover, the palette's places, notification settings, and the
  actions a control or widget can be given. What lists agents by need or by use (the waiting pill,
  Next Agent, the widgets, the watch, the share sheet, the palette's matches, recent tabs) keeps
  that order, and the computers' order only decides between equals.

## Reorder

Tabs move within their session and sessions within their machine, by dragging their rows, as on
the Mac (`Features/Sidebar/SidebarDrag.swift`). There is no visible Move item. On a computer at
revision 22 or later a tab also drops into another of its sessions (Move to Session, below).

- **Lift.** A press that moves lifts the row (`.onDrag`, beside the row's context menu, carrying
  only ids). A press that doesn't move shows the menu. A sideways move before the lift
  is the swipe; an open swipe row closes when a lift begins. Rows of a down machine don't lift,
  nor does anything in Agents mode, nor rows of a server older than revision 13 or one that
  answered `method_not_found` for `session.move_window` (tabs) or `session.move` (sessions).
- **Drop.** One drop target for the whole list. Each draggable row records its frame in the
  list's space without being observed (pruned when it leaves), and the point maps to the nearest
  gap: between two tab rows of the lifted tab's session, or above a session's header or below its
  last tab, so a session dropped over another's tabs goes to that session's nearer edge
  (`SidebarGaps`). Where the computer moves tabs between sessions, a tab's gaps are every
  session's of that computer: between any two tab rows, below a session's last tab, and under
  the header of a session that shows no tab rows (folded, or without tabs), which puts the tab
  last there (`SidebarGaps.acrossSessions`). Over another computer's rows there is no gap: the
  drop is refused and the row goes back. A 2 pt accent line at the row's indent marks the gap,
  with a selection tick when it changes, also when it moves to another session. Held in the top or bottom 44 pt, the list scrolls a step every 60 ms. Ids are
  worked out again at the drop; a row that is gone bumps.
- **Held order** (`PendingOrder`, on the server's connection). On the drop the rows move by id on
  the fold's spring and the new order shows at once, applied where the outline's lists come from
  (`orderedSessions`, `orderedWindowIDs`). A tab order is let go when a view at or above the
  revision the newest drag's `session.move_window` returned arrives; a session order when
  `session.list` (hidden sessions left out) gives it, since `session.move` returns no revision.
  Either way 2 s after the newest call returns at most, at once if the call fails, and on a new
  connection, whose lists win. A tab that is gone (`not_found`) drops the hold silently.
- **Session moves wait for each other.** `session.move` isn't ordered on the server, so a second
  drag's call waits for the first, and its neighbor is the next session of its own drop's order
  that still exists when it is sent. A call queued across a reconnect is dropped with a bump.
- **The session list** (`session_moved`, and a dropped session event) is read once for a burst,
  one read at a time. An event while a read is out asks for one more, and a read that an event or
  a full sync came after is dropped, so an older list never lands last.

## Move to Session

A tab moves to another session of the same computer with its programs running
(`session.transfer_window`, revision 22). The Rex Mac app has no such action; the CLI has
`rex window move --to`.

- **Where.** The tab row's menu: Move to Session, a submenu of the computer's other sessions in
  sidebar order, between New Tab and Close Tab (`TabRowMoveMenu`, its own view, so the session
  list it reads redraws the menu and not the row). Tab mode's chip menu has the same
  ([tab-mode.md](tab-mode.md)), the palette has Move Tab to Session… ([goto.md](goto.md)), and a
  tab row drops onto another session (Reorder, above). Below it, where a window can open beside this
  one, is Move Tab to New Window ([duo-layout.md](duo-layout.md), Several windows).
- **Gating.** Below revision 22, or where the server answered `method_not_found`, none of the
  four shows (`PaneSupport.has(.transferTab)`, `ServerConnection.movesTabs`); nor on a computer
  that is down, nor with no other session.
- **No question.** Moving destroys nothing, and the tab can move back.
- **The call** (`ServerConnection.transferTab`): `before_window_id` is the tab under the drop's
  gap (none from a menu: last); `focus` is true only for the tab on screen, which the phone
  follows and so shows as the destination's active tab, as showing a tab does; a move of any
  other tab leaves the destination's active tab as it was. A `not_found` because the tab it was
  to go before closed meanwhile is asked once more, last.
- **The tab is in one session at every moment** (`TabTransfer`). Before the answer it stays
  where it was, also when a view of the session it leaves comes in without it; a view of the
  destination that shows it moves it in one step. With the answer both sessions change in one
  step, in views older than the revisions the answer gave, and the server's own views (read at
  once) take over. The hold goes when both views reach those revisions, 2 s after the answer at
  most, at once on a failure, and on a new connection.
- **The tab on screen follows** (`AppModel.tabMoved`), in the same turn: the same tab under its
  new session, its panes with their terminals, history and fit claims (docs/terminal.md, A tab
  that moves). Nothing draws the empty state or `CloseNext` in between.
- **A move by another client** (the Rex app, `rex window move --to`) is found the same way: a tab
  ID that leaves one session's view and shows up in another's within 10 s (`TabMoves`). Its
  panes, places and the tab on screen follow it as for the phone's own move. The server sends
  the session the tab leaves first (`window_closed`, then the destination's `window_created`),
  and closes the panes' streams. So when the tab on screen leaves its session's view and is in
  no other, it stays there, with its panes' screens, for 0.4 s (`LeavingTab`): nothing new shows.
  A `window_created` with its ID in another session within that wait means a move, and the wait
  goes on for that session's view, 2 s at most (`TabArrival`). The view that shows it moves the
  tab in one step, and the screen follows. When the wait ends with no such view, the tab closes
  and `CloseNext` runs, as for any closed tab. A view that shows it later still moves it, for the
  places that name it, but the screen stays where `CloseNext` put it. Not for a pane moved to
  another tab of the session (Move Pane to Tab), a session that ends, or the phone's own Close
  Tab, which move off at once; nor below revision 22.
- **Errors**, one notice in the error style, the tab where it was: "Couldn't move the tab.
  “ops” is full, or a pane in the tab is still starting." (`conflict`), "Couldn't move the tab.
  That session closed." (`session_not_found`), "Couldn't move the tab. That tab closed."
  (`not_found`), else the app's usual words for a failed call (`TransferCopy`).
- **What follows the tab.** What the app keeps by pane is kept by block ID, which the move
  keeps: agent status and badges (`meta`), progress rings, pane names, ports, owner and typing
  aid observers. The `block_closed` the old session sends for each pane is no close for a tab the
  phone moves (`transferring`); after another client's move the ports are read again and the
  observers are made again. What names a session follows the tab: the selection, recent tabs
  and Navigate Back's places (`TabHistory.moved`, `NavHistory.moved`), the panes' hosts, parked
  and warm lists and compose drafts (`TerminalHostPool.moved`), the watched ports (`portWatch`).
  What was handed out with a session ID (a delivered notification, a widget's or the watch's
  snapshot, a push) finds the tab where it is now: `openPane`, `openPane(link:)` and the watch's
  Enter and Interrupt (`LiveActionChannel`) look up the session that holds the tab or pane, and
  the next snapshot names the new session. Fold state is per session and stays; the session the
  tab went to opens, as for any new selection.
- **A session left with no tabs** stays, empty, as after Close Tab on its last tab: its header
  with no rows.
- **The Rex app** attached to both sessions sees the tab close in one and open in the other, with
  the same IDs. The phone becomes the panes' owner, as the server makes the calling client that
  is attached to the destination; a pane's fit claim stays as it was.

## Postures

The same sidebar runs inline (200 pt to half the window), as the drawer, folded, unfolded and on
any iPhone. Long names truncate at the end on one line, or wrap to two at accessibility sizes.
Badges never wrap: they shrink to glyphs first. Pills stop growing at `accessibility1` and icons
at `xxxLarge`; text follows every size.

## Progress rings

A program that reports progress with OSC 9;4 (`progress_report`) gets a ring in its tab's status
place. Only these show it:

| Surface | Shows |
| --- | --- |
| Sidebar tab row (`TabRowLabel`) | a ring, except for panes with an OSC 7501 record |
| Overview card (`TabCard`) | the same |
| Title bar badge and its swipe neighbour | unchanged: no ring |
| Folded group pills, Agents list, agent board, Waiting pill, toasts | unchanged |

- A pane with any OSC 7501 record gives no ring: its agent badge stays the signal. Agent status
  that needs or holds attention (blocked, error, working) outranks a ring for the whole tab, so a
  tab whose agent works keeps its working dot while another pane builds; a ring outranks done
  and idle (`TabBadge`). Of several bars: an error, else the lowest percent, else indeterminate.
- Look: the 10 pt glyph box, a 1.5 pt arc over a track at 22%, in the working color; paused at
  45%, red on error; busy with no percent is the working dot. The arc moves in 0.2 s, not with
  Reduce Motion. VoiceOver: "working, 42 percent".
- A ring goes on `remove`, when the pane's program exits or the pane closes, 15 s after the last
  report (as Ghostty's bar), and on every reconnect: no method reads a bar back, so a program
  that reported once loses its ring after a reconnect until it reports again. A sync (which
  means events may have been missed) clears only the rings with no report since it began; a
  ring reported during the sync stays.

## Performance

- One flat `ForEach` over `SidebarOutline.rows`, with ids `m:`, `s:`, `t:` that never change for an
  item, so a fold is inserts and removes.
- Rows (`MachineRow`, `SessionRow`, `TabRow`) are equatable views without closures; actions and
  dialogs go through one `SidebarActions` object. A fold re-renders only the rows it changes.
- Headers get their tabs from the row, so they don't read `server.views` themselves.
- Status reads stay in leaf views: a tab's status in `WindowStatusBadge`, an agent's in
  `AgentRowLabel`, a closed group's summary in `GroupSummary`. A status change re-renders only them.
- Progress bars live in their own per-block boxes (`ServerConnection.progress`, a
  `BlockBoxTable`), written at most twice a second and only on change, and read only by
  `WindowStatusBadge`. A flood of reports re-renders that leaf and no row (`-renderCount`,
  docs/debug-args.md).
- Agents mode and the waiting count read `ServerConnection.agentKeys`: each agent's place, kind and
  state, recomputed once per main-actor turn and set only when one of those changes. A title,
  directory or status line change in some pane doesn't re-render or re-sort the list. The mode
  switch and `WaitingWatcher` share `AppModel.waitingAgentIDs`, built on it.
- Sessions mode is a `LazyVStack` in a `ScrollView`, not a `List` (below): a `List` sizes every
  visible cell again on each fold. The stack builds only the rows that come into view and never
  measures the others again.
- What `List` gave, kept by hand: swipe actions (`SidebarSwipe`: a sideways-only UIKit pan, the first
  action at the edge, full swipe for the leading one, one row open at a time, a tap closes it,
  VoiceOver gets the same actions), pull to refresh, context menus, keyboard focus and Return on
  rows and headers, header traits for the VoiceOver rotor, and the scroll position, kept by the
  sidebar across a trip to Agents mode.
- Agents mode stays a `List` (it doesn't fold), its own view, built only while it shows.
- The drawer's shadow comes from its background alone, not from every row.
- `-sidebarFoldBench` (docs/debug-args.md) measures late frames while folding; it keeps the
  user's fold state aside and puts it back, also after a run that was cut short.
- No work per event on the main thread beyond reading the boxes that changed.
- Reorder: rows stay equatable and capture ids only; their frames are recorded unobserved; only
  the gap line reads the drag. Without support no row records or lifts.

### Why a stack, not a `List`

On the iPhone Duo (120 Hz, 50-tab session, `-sidebarFoldBench`), `List` had a frame of 17 to 43 ms
in every fold and open, animated or not, even with rows of one `Text`: 68% of a fold's main-thread
time was `UICollectionView` sizing every visible cell again
(`_updatePreferredAttributesForCurrentUpdate`). Turning animation off or adding rows a few per
frame inside `List` didn't help, since every step sized the whole screen again. In the
`LazyVStack` a fold is never late (worst frame 12.5 ms, one refresh), and opening 3 rows a frame
(`SidebarReveal`) cuts the worst open frame by more than half. Measure again with
`-sidebarFoldBench` after a change to the rows or the fold.

## Accessibility

- Headers are buttons with the header trait. VoiceOver reads "devbox, computer, 3 sessions,
  1 agent waiting, collapsed". Sessions read "qr-pairing, session, 2 tabs, expanded".
- The mode switch reads as two selectable buttons, "Sessions" and "Agents, 2 waiting".
- Rows are buttons, so Full Keyboard Access moves through them and Space opens or folds.
- Tab rows say their pane count and status ("2 panes", "waiting for you").
- Where rows can be reordered, tab and session rows offer Move Up and Move Down, one place each.
- A tab row's menu, Move to Session included, is VoiceOver's way to another session.
