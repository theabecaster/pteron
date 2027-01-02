# Terminal: stream, sizing, gestures and input

One `TerminalStream` (RexKit) per pane feeds one `TerminalHost` (UIKit), which wraps the
terminal engine view. Output arrives on a data socket; input goes over the control socket. The
panes on screen stream; the few that left it last are parked (Parking).

## Engine

The engine is Ghostty: libghostty-vt for parsing and terminal state, and our own Metal renderer
(`Features/Terminal/Ghostty/`). It restores the snapshot that starts every stream, parses off the
main thread, and reflows on a resize the way the server does, because the server's terminal is
Ghostty too. How it is built: [ghostty-engine.md](ghostty-engine.md). Upstream C API notes:
[ghostty-api-notes.md](ghostty-api-notes.md).

`TerminalHost` holds the engine's view, `GhosttyTerminalView`, directly, and hears from it through
`TerminalEngineDelegate` (grid changes, bytes for the program). The host owns the gestures, the
clipboard, the edit menu and the hardware keymap; the view owns the screen, scrolling, the
selected range and key encoding. What must keep working, and the manual script for a device:
[terminal-checklist.md](terminal-checklist.md).

## Start

1. `data.connect` → a base64url ticket (16 bytes, good once, for 60 s).
2. `wss://<server>/api/data`, subprotocol `rex.data.terminal.v1`, opened in the turn the ticket
   is asked for (The early socket, below). Handshake in `DataFrame`: send `0x01 + ticket`
   (HELLO); the first frame is `0x82 <reason>` (REJECT) or a 32-byte `0x81` WELCOME with the
   resume token (bytes 1–16), the server's keep time for a dropped stream (UInt32 LE ms, bytes
   20–23; 60 s today) and the nonce (UInt64 LE, bytes 24–31).
3. The stream's first bytes are a Ghostty snapshot (`GHOSTSNP`): screen, scrollback, modes and
   size. `APCFilter` walks its record framing and hands it to the host in parts
   (`streamGhosttySnapshot`: `begin`, `bytes`…, `ready`, `bytes`…, `end`), all before the first
   Rex message. The host restores it into a new terminal.

No size or screen read comes before the stream: the snapshot is the screen, and the `resize`
message after it carries the size and the owner. So a fitted pane starts its stream at its first
layout, beside its fit claim (Fit and mirror).

Until the first screen can be drawn the pane shows `GlideLoader` in its center (Glide's outline,
about 44 pt, a stroke gliding along it in a 1.2 s loop; a slow breathing mark with Reduce Motion),
in the theme's text color. It fades in over 180 ms only after 400 ms, and out over 150 ms, so a
fast pane shows nothing. "Connecting…" under it waits 2.5 s. Core Animation runs it: no
main-thread work per frame. A pane that has a screen never shows it.

### The early picture

A snapshot begins with the screen, up to its READY record; the history behind it can take many
seconds on a slow connection. On such a link the pane that is in use shows that screen as one still image
(`EarlyPicture`, TerminalHost+EarlyPicture.swift; how it is drawn: [ghostty-engine.md](ghostty-engine.md),
Restoring the snapshot).

- **When.** Where the computer's link is known to be slow (`EarlyPicture.linkIsSlow`, which `PaneView` takes from
  `RexControl.linkIsSlow`), at READY. Where it is known to be good, never. Where nobody knows (the control
  connection is down and was not slow; or it is cellular with quick answers, which say nothing of how much it carries), the pane reads it off its own bytes (`HistoryPace`): first
  0.5 s after READY, then every 0.25 s, it is slow if less than 512 KB a second came since READY, counted
  as unpacked (a colored transcript on 3G unpacks to 384 KB a second). A look that is over 0.1 s late
  says nothing: the main thread was busy, and what came may still wait for it. So a link known to be good
  costs no timer, and one that nobody knows a timer that runs from READY to the snapshot's end.
  A picture made because the link is slow is asked about once more before it shows: if the link is fast by then, only
  the pane's own look brings it.
- **One in the app** (`EarlyPictureTurn`; an image can take 48 MB): the active pane's, in the window in
  use, while it is seen (`TerminalHost.pictureFollowsUse`). It goes as the pane stops being that one.
  There is one try per snapshot, and a pane that isn't in use, or is off screen, under the agent board or
  the app's lock, keeps its own: once the person comes to the pane, if the history still arrives, it is
  made at once on a slow link, and where nobody knows the link the pane looks as its next look is due, or
  at once if that was meanwhile. No timer runs while it isn't seen.
- **None is made** for a READY part over 1 MB, with VoiceOver on (it can't read a picture), or while the
  user reads an old screen: scrolled up, selecting, finding. The same is asked again before it shows. A
  finger down on the pane, or a pane with no size yet, only puts it off, 0.25 s at a time.
- **Under the tab's saved text** one is made too, and the text goes for it (docs/architecture.md, Last
  tab), unless a finger is on the text: then as it lifts. Nothing can be typed at either.
- **Place.** An opaque view over the whole pane, below the status chip; the loader is hidden meanwhile. The
  screen lies in it at its own grid, made narrower to fit the pane and never larger: at the top, or
  with its last row above the keyboard or a sheet, as far as the cursor's row stays in view. The
  keyboard only moves it.
- **It is only a picture.** Nothing typed while it shows is held or sent (The catch-up fence, Under a
  picture). A paste, a file or photo, a key's action, an action from the palette, Clear Terminal and Compose's
  Send are refused with a notice before anything is asked, at one place (`TerminalHost.refusesUnseen`), as
  they are picked: the palette runs its row a turn later, when the live screen may be there. Insert Path's
  browser doesn't open. The file browser does, to read.
  What only moves panes and tabs works. No gesture reaches the pane under it. A touch makes the pane the
  active one. If the pane had a screen as the picture came, a touch also uncovers that screen, and so do
  find, Copy, Select All and the scroll keys, which then do their work there; on a pane that had none
  those do nothing.
- **Nothing goes on across it.** As it comes and as it goes, whatever was begun at the screen before ends
  (`letGoOfKeys`): a key held down, on a keyboard or the key bar, a composition, dictation, a drag of the
  space bar or the trackpad key, and a modifier meant for the next key. A locked modifier stays. Typing with
  no picture there or before it asks none of this.
  - A keyboard's key that was down then goes nowhere while UIKit repeats it, as text or as a ⌘ shortcut that
    types (`repeatsHeldKey`): until it comes up, another text key goes down, or the terminal loses the
    keyboard or its window; 10 s at most where the keyboard doesn't say what is down (`KeyRepeater`).
  - Dictation ends because the keyboard is told that the text changed. No call ends it for certain: words that
    still come after that are typed at the live screen, as text without a Return.
  - The screens have numbers (`GhosttyInputState.screens`). A finger that lifts from a key of the bar at another
    screen than it came down at does nothing, unless it came down on a key of Compose's message and still edits
    it (`KeyCap.counts`). Photos, files, a paste, a drop and a path from the browser go only to the screen they
    were picked at, which is the one their picker opened at: asked as they are sent, after they were read and the
    pane was waited for, with Try Again for files. So does what a Rex action's late answer types; what only moves
    panes and tabs in it runs.
- **Compose is there.** On the active pane that had no screen a tap brings the keyboard and the key bar
  up, as on a live pane, and the picture stays. A message can be written meanwhile, and stays open over
  the change to the live screen (Compose, Open until closed), with its composition, its dictation and the
  bar's keys that edit it. Keys typed at the picture go nowhere, also not into Compose.
- **It goes** in the turn the fence comes down, before anything the fence kept is let go: input is the live
  pane's from then on. The image alone stays until a frame of the live screen has been shown (1 s at most),
  and takes no touch. The renderer tells when a frame is handed to the GPU, so the image waits for the
  second. It also goes, image and all, with whatever makes it wrong or unseen: a new snapshot, one
  that fails or is refused, a lost connection, a closed pane, parking, warming, stopping, the agent board,
  the background, VoiceOver, another theme, font, text size or width.
- **"Loading history…"** shows at the top 2.5 s after the picture, unless another chip is up.

### The early socket

A fresh start opens its data socket in the same turn it asks for the ticket, and sends the HELLO
when both are there (`EarlySocket`, `TerminalStream.openEarly`). The server ends a socket that
has sent no HELLO 5 s after its upgrade (REJECT `0x05`, close 1002), pinged or not. So:

- The HELLO goes on the early socket only while it is younger than 4 s (`EarlySocket.ageLimit`)
  and has not ended. The stream listens on it from the start, so it knows when the server ended
  it.
- A ticket for a socket that ended or grew too old goes on a new socket. That is not a failed
  start and counts toward no backoff.
- A ticket refused with `conflict` keeps the socket open through the wait for the session's
  attach (Reconnect), for what is left of the 4 s; the ticket asked after the attach goes on it.
  The age limit, the wait's cap and a cancelled wait close it, and so does a start that has to
  wait for another pane's snapshot (`SnapshotTurns`).
- Any other ticket failure closes the socket at once, and the start fails.
- `stop()`, `park()`, `restart()`, a newer start and the background close it. No socket outlives
  its start.
- It goes through the same gate as every data socket (`mayOpen`, `RexControl.openDataSocket`; a launch's
  spare one, below, has a gate of its own):
  none without a control welcome, none in the background. A dropped computer takes it along.
- The handshake's one deadline starts when the socket opens and covers the wait for the ticket.
- A RESUME needs no ticket and opens its socket directly. A busy terminal's retries (REJECT
  `0x02`) ask for the ticket first and open the socket after it.

**At a launch the connection opens one ahead** (`SpareSocket`, owned by `RexControl`): the first pane starts after the
welcome and the sync's answer, and would only then begin to dial.

- It is dialled when the control socket has taken the hello, which is after the computer answered that socket's upgrade:
  a computer that is away or never answers gets none. Only with the app in front, and only over HTTPS: a channel of an
  SSH connection opens in one round trip (`RexTransport.supportsSpareDataSocket`).
- Only for the computer of the tab viewed last (`RexControl.opensTab`, `AppModel.launchComputer`), and only while the
  launch goes there. A tab, link, notification, pairing or window that leads to another computer, the computer's sync
  with no tab to show and its removal take the wish back and close the socket in that turn (`AppModel.launchLeads`). So
  does the failure of the first attempt.
- Another tab of the same computer takes the socket. Where nothing does (that tab has no terminal, or its window
  closed), it is one unused socket for 4 s. A link that turns out to lead nowhere takes the wish back too: the tab then
  opens as it does without a spare.
- One for each control socket, never two at a time. Whatever ends the attempt closes it, and so do a lost connection,
  the background and a new route, whose own control socket may dial another. Its dial has the control connection's
  deadline, which is over as it opens. Nobody took it 4 s after it opened: closed.
- The first fresh start takes it as its early socket, for a HELLO and never for a RESUME. In that turn the
  handshake's deadline begins and nothing of the connection's can close it any more. Its 4 s count from its opening.
- One that ended before the HELLO was handed to it, or whose dial fails or runs into its deadline with the HELLO still
  waiting, is no failed start: the same ticket goes on a new socket at once, as long as the same control connection is
  up. That takes the closed socket's proof that nothing left on it (`StreamSocket.provedUnsent`). Without it the HELLO
  counts as sent, and the start goes the way of any other that failed, as after a REJECT that answers the HELLO.
- A HELLO that still waits for its socket when the control connection drops is not taken back. If the socket opens after
  all it leaves with the old ticket, as on any early socket: the server refuses that, and the start goes the usual way.

REJECT `0x02` means this client still has a connection to the terminal. Right after a `restart()`
that is the old socket, whose close the server hasn't handled yet, so the first start asks again
with a new ticket up to 6 times, 50 ms apart.

### If the snapshot can't be restored

The host returns false for a part, the snapshot ends incomplete, or the restore fails afterwards
(`TerminalStream.snapshotRestoreFailed(of:)`). The data stream stays open. Once the snapshot's bytes
have gone by, the stream reads `terminal.size` and `terminal.format` (`vt`, then `blob_read` until
`eof`: the screen and the newest 1 MB of scrollback as escape sequences) and the host resets and
feeds that. Output during the read is dropped. From then on that stream reads the screen this way
on every start, and `resync()` re-reads it on the open stream. The host refuses a snapshot over
16 MiB (`SnapshotBuffer`), so a huge history takes this path too, and so does every pane of the
sample computer, which sends no snapshot. A size the stream itself has said stands over the one
read: the claim's own resize can come between the two calls, and the size from before it, reported
last, would read as another client's (the chip, Fit and mirror). A text read for another size than
that is read again, three reads at most (`TerminalStream.screenReads`), then drawn as it is. A
read is owed across a drop or a park: one that was cut runs again after the RESUME, and one runs
for a restore that failed meanwhile. The fence waits for it. A failure names its snapshot
(`snapshotSerial`), so one from before a restart is ignored. Until a cold pane's snapshot is
decoded, or its text parsed, the stream counts the pane as having no screen. A pane that parks and
returns while either is still being worked on treats it as something that arrived: keys go only if
the screen comes back the same.

## Output

- Rex messages are APC sequences, `ESC _ rex1;<nonce>;<json> ESC \`, and can split across frames.
  `APCFilter` removes them in stream order: `resize {cols, rows, owner}`, `theme`,
  `child_exited {exit_code}`. Everything else goes to the engine unchanged, as views into the
  received chunk.
- The host passes each chunk to the engine at once; the engine copies it to its feed queue and
  parses there. The main thread does no parsing and no pacing.
- **Backpressure.** Over 4 MB unparsed the engine says so (`GhosttyCore.isBackedUp`) and the host
  calls `TerminalStream.pauseReading()`: the stream takes the message it is waiting for and asks
  the socket for no other. Below 1 MB, `resumeReading()`. So a fast writer fills the socket's and
  the server's buffers, not the phone's memory. Input and control calls are not held, and a
  RESUME still counts only the bytes taken. Past 64 MB unparsed (a source that never pauses) the
  engine drops the backlog (`GhosttyCore.droppedBytes`).
- A `resize` applies at its place in the stream: the grid changes between the bytes before and
  after it.

## Reconnect

`RexControl` is the only thing that retries a lost control connection, by `ReconnectPolicy`
([architecture.md](architecture.md), Offline). A stream never retries on its behalf and opens no
socket to a host whose control connection has no welcome; it waits on
`RexControl.observeConnected`.

- Close code 4000: the pane closed. The stream ends (`.ended`).
- Any other drop of the data socket: one RESUME, 400 ms later, with
  `0x02 + token + bytes received (UInt64 LE)`. It needs no ticket and goes on from the first byte not yet received: no new
  snapshot. It waits for the control connection like every socket (no welcome, in the
  background, or back before that connection answered), keeping its token. Not tried after close
  1013 (the server dropped the stream) or past the server's keep time.
- **No RESUME for a stream whose client has left the server** (`ClientContinuity`). A control
  connection lost without a close frame leaves its client on the server for a while; the next
  hello carries the last welcome's reconnect token, and a welcome whose `client` says `resumed: true` continues
  it, streams included. A welcome that gives another client ID or says `resumed: false` started a
  new client (Rex 1.0.1 leaves `resumed` out then, so the ID decides). The server stops a departed
  client's streams, so the RESUME is skipped and the fresh start follows at once.
  `RexControl.clientGeneration` counts clients; a stream notes it at its WELCOME and resumes only
  under the same one. A server that doesn't say changes nothing: the RESUME is tried. A fresh
  start keeps the fence up throughout, so nothing typed at the old screen is sent, and input that
  had left is never sent again.
- If the RESUME fails or can't be tried: a fresh start (ticket, HELLO, snapshot). That needs the
  control connection. Without one the stream shows "Reconnecting…" and does nothing; when
  `RexControl` is back it makes exactly one start: a RESUME if the server can still have the
  stream, else a fresh one.
- A fresh start that fails with the control connection up (a refused ticket or HELLO, a socket
  that won't open) is retried after 3, 6, 12, 24 and 30 s, then every 30 s, one ticket each. The
  next WELCOME resets that.
- **A handshake does not wait for ever.** A HELLO or RESUME has one deadline, the connect deadline
  of the current path: 10 s on Wi-Fi, 15 s on cellular (`RexControl.dataHandshakeWait`,
  `HandshakeClock`). Over SSH it starts again while the connection's bytes come, up to
  60 s in all (`ProgressWait`). A handshake has one end, set in one turn: the answer, the deadline, or
  the stream moving on (`park`, `stop`, `restart`, the background, a dead host). What comes second does nothing.
  - Each end but the answer ends the socket, also one that nobody else holds any more, and the wait for it
    (`HandshakeClock.endSocket`): a RESUME's is dropped and a HELLO's is closed, whoever ends it, and once. An
    answer that the stream hasn't taken yet leaves the socket to the clock, so the stream can still move on. A `send` that the system never answers ends with its socket (`SendWaits`), so
    it holds neither the stream nor the socket.
  - A RESUME with no answer is dropped without a status 1000 close, so the server keeps the
    stream and the token stays good; the fence is already up. The stream asks the control
    connection whether the host is there (`RexControl.checkLiveness`, a ping with the pong
    deadline). No pong drops the host, and its next welcome resumes the stream. After a pong the
    stream retries itself after 3, 6, 12, 24, then every 30 s: a RESUME within the keep time, a
    fresh start after. One retry waits at a time; the control connection's verdict or welcome,
    or a fresh start, replaces it.
  - A HELLO with no answer is closed with status 1000, which also ends a stream the server may
    have opened. It is a failed start, and the control connection is asked the same way.
  - In the background a handshake under way is given up at once: nothing waits or fires there.
    After the return the stream waits for the control connection's verdict; its next handshake
    has its own deadline.
  - A file's socket (`FileUploader`, `FileDownloader`) and a tunnel's connection
    (`TunnelSession.open`) have the same deadline: no answer is a lost connection. A tunnel's WELCOME and
    its deadline are one of the two as well, whichever is first.
- `stop()`, `park()`, `restart()` and a newer start end whatever was waiting.
- `resync()` (a fresh stream, for its snapshot) does nothing while a start is under way or owed.
- **A ticket refused with `conflict`** right after a reconnect (the app hasn't attached the session
  again yet) waits for that attach and asks again the moment it is answered
  (`TerminalStream.awaitAttach`, `AttachWaits`), not every 250 ms. `RexControl` learns of an
  attach from the answer to its own `session.attach` or `session.bootstrap`, which lists the
  sessions it attached. Every welcome starts with nothing attached, also where the client goes on after a gap:
  a session closed and brought back meanwhile has nobody attached. `session_destroyed` ends the
  session's attachment, and an attach asked before it counts for nothing.
  - The wait only waits: nothing is opened or asked until the ticket, which goes through the
    usual gate. The refused start's early socket stays open while young enough and takes the
    HELLO after the attach (Start, The early socket).
  - Hard cap 2 s. At the cap, or with nothing to wait for (the session is attached, so the
    refusal has another reason), the start retries after 250 ms, up to 8 times, then backs off.
  - `stop()`, `park()`, `restart()`, a lost control connection, the background and a removed
    computer end the wait; the next start finds no connection and waits for it.
- Back from the background the host calls `wake()`: the stream pings its data socket. A socket
  that fails is read to its end, 0.5 s at most whatever else comes or is asked, so the RESUME that follows
  counts all that came. From the failure on no pong of it counts, no ping leaves and no Ctrl-C passes the fence. A ping
  that fails while the app is in the background, or failed just before, has the socket dropped at once at the return. One that
  doesn't answer (half open after a suspension) has no deadline of its own: if the control connection gets no pong,
  the data socket is dropped with it; if it does, the data socket has 0.5 s more. Transient chips
  ("Reconnecting…") wait out the wake's grace (`ForegroundWake.grace`). The fence is up from the
  wake until the socket has answered and the stream is quiet.
  - **One small check says all of this** (`WakeCheck`): its own ping leaves at once, whatever is still out, and it
    ends with that ping's pong, the drop, another socket or the background. What was typed, a screen read, a snapshot's
    end or a replaced control connection neither begins it anew nor ends it. They may ask for a later pong before the
    fence comes down (The catch-up fence, below).
  - **Its own bytes keep it.** The pong comes behind all output already on the way, which on a slow
    link takes far longer than those waits. A socket that delivered since the last look has 2.5 s
    more, for a minute in all (`SocketWatch.life`); then it is dropped, and the RESUME goes on. What came
    before the control connection's answer counts at the first look.
  - **Over SSH the connection's bytes keep it too**, for its pong waits behind what comes for the other panes. Only
    those after the control connection's answer count, so on a quiet connection a dead channel has the 0.5 s.
  - **A snapshot is silent between its messages.** Rex cuts it every 65,536 bytes, and URLSession
    shows a message only when it is whole: 8 s each at 8 KB/s. While one is under way each of those
    waits is the connect deadline, 10 s (15 s on cellular) (`TerminalStream.silence`).
  - While reading is paused no pong can come: no ping leaves, and the wait starts over when reading goes on. The
    pause is no part of the minute.
  - Each return asks anew: an older one's pong says nothing about it, and a
    pong that comes while the app is away again lowers no fence. A pane that nobody shows is
    checked too, once the control connection has given its verdict, if its socket was being asked as the app left.
  - A control connection that is replaced before its verdict gives it too: the 0.5 s start.
  - Typed text that nothing came after has its own, longer time (below), which a late control pong leaves as it is.
    At a return the check alone counts, whatever was typed before. Where the control connection's answer came before
    the pane, the socket has 2.5 s.
  - If the server started a new client, the old one's data socket is dropped at the welcome, behind
    the fence, even one that has answered: its stream is over.
  - The pong is asked for behind the messages (`StreamSocket.pingBehindMessages`): it counts once
    everything before it was read and used.
- When a ping of the control connection is late and waits on only because other sockets deliver,
  each pane checks its own socket in the same way (`TerminalStream.controlLate`), behind the fence.
  Not a pane whose snapshot or screen read is under way (it is fenced for that), nor one whose check is open. Any other
  open question is asked afresh: its pong may have left before a prompt that is still on its way. A socket that was
  typed at keeps the longer time it has, any other has the 2.5 s from then on.
- **A data socket that died while the control connection works** is found by typing. The
  watch begins when the control connection has answered a write of typed text, of any length, and the data
  socket has brought nothing since the text left. Between the pieces of a long paste it waits for the last answer;
  a next key that is out by then doesn't put it off. A report is nothing typed. The watch ends with any byte, or with the pong of a ping that left after the
  answer, and with nothing else.
  1. Nothing came for 3 s, or for 6 of the link's round trips if that is longer: one ping on the
     data socket, and no fence. Most often the program has nothing to say, as at a password prompt,
     and the pong ends the matter. From this ping on the socket has 20 s (30 s on cellular), and more
     where several panes share the link (The catch-up fence, below).
  2. No pong for as long again: the quiet fence goes up, so nothing more is typed blind (about 6 s
     after the key), and a second ping goes with it. An older one's pong may have passed a
     prompt that the program wrote since. No third one follows: a socket delivers in order, so where a ping has no
     pong, a later one gets none sooner.
  3. Still nothing when its time is over: the socket is dropped, about 23 s after the key. Nothing proves a
     dead one sooner. A message shows nothing before it is whole, which takes 8 s at 8 KB/s and longer where
     others share the link, and after an outage each connection recovers in its own time.
  4. Bytes that come behind the fence keep the socket for as long as they come.

  Text that is still out is the control connection's to ask after: 5 s without an answer (10 s on
  cellular), and it pings. The pane's socket isn't asked then.

  While reading is paused nothing is asked or judged, and the watch starts over when it goes on. Going on without a
  pause changes nothing. The
  text that began it was written once and is never written again. Where programs answer, this costs
  no packet.
- **A socket that was given up has no more say** (`TerminalStream.drop`): from that turn on the stream isn't live and
  its fence is up, and no pong, ping or answer of a write counts for it, though its reader may hear of the end later.
- **Known, and not built:**
  - A data socket that dies at rest while the control connection works is found only once somebody types or the pane
    comes back: who only watches an agent sees an old screen.
  - Over SSH a snapshot whose channel stopped is kept for as long as the connection's other channels bring something.
  - A return can drop a healthy socket on a very slow link over HTTPS: nothing shows of a message that is still
    under way, and one can take longer than the check's waits, or, where several panes load, than a snapshot's 10 s
    (15 s on cellular).
  - Over SSH a channel that is dead alone, on a connection that still brings bytes, is kept for the whole minute
    after a return.
  - So can a large answer on the control connection beside two panes' messages: only the panes are counted.
  - A single key that never left is not said to be lost if the pane was left before that was known.
  - A tunnel's connection that was let through can still be dialled a moment after the host died.
- **Rex refuses the RESUME of a socket that swallowed output** (REJECT `0x03`, seen with Rex 1.0.1):
  it keeps what a stream says while no socket is there, but not what it had already sent. So a dead
  socket on which the program answered costs a fresh start, with its snapshot, and one that swallowed
  nothing doesn't.
- **A snapshot that falls silent** is watched from the WELCOME to its end, and nothing is asked: a pong
  would come behind the message under way. Nothing for 30 s (45 s on cellular), times the number of this
  connection's live streams, drops the socket: four panes with a message of 64 KB each, be it history or
  output, take 32 s at 8 KB/s. Then a RESUME
  follows, or the fresh start after its refusal. Any message starts the time over, and over SSH any byte of the link. It doesn't run while reading is paused,
  nor in the background.
- When the control socket gets no answer (a missed pong, a timeout), every data socket to the
  host is dropped at once, without a status 1000 close: the fence goes up and
  the token is kept. If the server still has the client at the welcome, each stream comes back
  with only the bytes it missed. So that it has, over HTTPS the silent control socket is not
  cancelled before that welcome, or for 60 s (`RexControl.keep`): URLSession's cancel sends a close
  frame, and one that arrives ends the client.
- URLSession can call a pong handler twice (the second time with an error, when the socket drops
  while the ping waits), so the ping and the socket's receive resume through `ResumeOnce`
  (`URLSessionStreamSocket.ping`): only the first call counts. A second resume of a checked
  continuation is a fatal error.

## The catch-up fence

Input has no sequence number and is never sent twice (Input), so a key typed at a screen that is
behind the program can't be taken back. `CatchUpFence` (RexKit, one per stream) keeps input away
from a program state the user has not seen.

One question decides for everything that types or acts on the screen: `TerminalStream.isCurrent`. It is
yes while the stream runs, with the fence down and the control connection there. A stream that stopped,
parked or whose pane closed is not current. What is typed otherwise waits as one batch (below); everything
else is refused.

**One gate** stands between the input queue and the socket (`TerminalStream.mayLeave`): the pane is current,
or the item is a Ctrl-C that may pass. It is asked as an item's turn comes, and again right before every
request that did not leave in that turn (`request`): a server action, a forwarded key, `sendOnce` after its
hold, a report, and text on a link that couldn't take it. There the stream's `inputStamp` must also be the
one of its turn. What fails there never leaves and never waits again, and what was typed behind it goes with
it, with one notice: typed text is dropped, a message and `sendOnce` end unsent, an action and a forwarded key
are refused. Without a connection that holds for what is typed next, too (`TerminalStream.dropTurned`).

- **Up**: from `start()` until the first screen, and on every data socket drop, wake, return from
  the park and fresh restart. Raising it while up keeps the same fence, and withdraws an arrival: the
  stream has to arrive anew.
- **Up, and nobody sees it** (`raise(quietly:)`): a control connection that was lost is back (below), an
  action was refused without one, or the app left and its frame is kept (Back from the background). The first
  key shows it: that moment's screen is the one typed at. So does a paste as it is asked about
  (`TerminalStream.holdScreen`), which goes later. Compose's ↑ is off meanwhile.
- **Down**, only when all hold:
  1. the stream has arrived: the data socket's pong is there, to a ping that left at a RESUME's
     WELCOME with no snapshot and no screen read outstanding, at the end of a fresh snapshot (or of
     the screen read that stands in for it), at a wake, or as a lost control connection is back
     (`TerminalStream.ask`; The arrival's pong, below). The end of a short snapshot needs no pong (A short snapshot,
     below). A snapshot still coming in has not arrived, whatever else answers:
     after a drop in the middle of one, the RESUME brings the rest, and its end is what counts;
  2. no fit claim is on its way (`TerminalStream.setClaimPending`, set by the host from the
     request until the resize returned, the claim is released or the pane is lost);
  3. no byte and no Rex message for 40 ms, or 60 ms once our own `resize` came back in the
     stream. After our resize changed the size over a screen the user saw, the wait for the
     redraw's first byte is 700 ms, beside the quiet and never in its place (Our resize's redraw, below);
  4. the engine has parsed everything fed (`streamWhenParsed`), and nothing came meanwhile;
  5. at a pane's first showing, that screen was on the display (below).
- **A pane's first showing** (`TerminalStream.firstShown`): its stream ran before anybody looked at it (Parking, Panes
  ahead), so its screen is whole and nobody has seen it. The keyboard may be up already, from the tab before or on the
  desk. So until the fence is down nothing typed is taken, Ctrl-C included, also where the pane never goes quiet and in
  mirror mode; what is typed is lost, with the notice.
  - A ping leaves as the pane comes on screen, whatever came last: the socket may have died unseen. A claim's answer asks
    once more. The end of a short snapshot stands in for the pong only if its HELLO left after the pane came on screen.
  - Then the host shows the screen (`TerminalSink.streamPresents`), ends the hold of a frame from before the app left, and
    says when a frame of the screen was on the display (`GhosttyRenderer.whenOnDisplay`), or 0.25 s after the GPU was done
    with it where the display doesn't say. A claim, a wake or a new arrival meanwhile makes that screen an old one, and the
    next one is shown and waited for in the same way.
  - A pane that is left before that has its first showing still to come. Later returns are ordinary ones.
  - It costs one round trip, or the claim's two and one more, and one frame. The redraw after a change of size is waited for as at any return.
- **A pane that never goes quiet** (`yes`, a build log) would never pass 3, not even for Ctrl-C.
  So 300 ms after 1 and 2 hold, the fence comes down once the engine has parsed what it has.
- **The arrival's pong.** What the server had still to say can take far longer than 40 ms to come:
  a 64 KB message of a replay is 11 KB compressed, 110 ms at 780 kbit/s, and what the program wrote
  during a snapshot is right behind its end. No quiet at this end tells that from an idle pane. Rex
  answers a ping behind all it has written to the socket, so the pong does.
  - The ping leaves at the WELCOME, never with the RESUME: Rex 1.0.1 begins the replay 0.5 to 1.2 ms
    after its WELCOME, and answers a ping that came with the RESUME before it.
  - Each boundary (a wake, a WELCOME, the end of a snapshot or a screen read, a control connection that is
    back) asks anew, and only a ping that left after the last one counts (`TerminalStream.ask`). An older
    ping's pong says no more than that the socket lives.
  - A pong with output in front of it that took over 150 ms more than the shortest one of its socket is
    old, as the program wrote on meanwhile: another ping leaves, twice at most, and then the pong counts.
    The shortest is forgotten with the socket and as the phone's route changes, and a ping from before that
    change measures nothing. Before the first, 300 ms in all count.
  - It costs one round trip after the WELCOME or the snapshot's end (5 ms on a 5 ms link, 200 ms on
    a 200 ms one), and one more behind an old pong. A warm pane's return asks
    nothing, as its stream ran on, unless nothing came on its socket for 10 s or more (Parking).
  - **A short snapshot** is its own arrival (`TerminalStream.arriveWithSnapshot`). Rex takes it as the HELLO
    arrives ([rex-protocol.md](rex-protocol.md), The snapshot's moment), so its end answers the HELLO as a pong
    answers a ping, and is held to the same age: no more than 150 ms over the shortest round trip, counted
    from the moment the open socket was given the HELLO. This saves the first visit to a shell one round trip.
    - It is not counted from the WELCOME: that and the end can sit in one stall and come together, seconds old.
    - The round trip is the control connection's shortest on this route (`LinkSpeed.shortestTrip`), as the new
      socket has none yet.
    - The pong decides as before after a RESUME, a screen read or the second HELLO of one start, with no round trip
      measured, with a claim out or answered since the HELLO, and with a server below revision 24.
    - It decides too when iOS reported another path since the HELLO (`RexControl.pathReports`), if only a
      suspicion: the age would be held to one route's trip on another. Such a report also forgets the shortest trip,
      and the answer to anything sent before it sets no new one.
    - Everything else the fence waits for stays, the 40 ms of quiet for what comes right behind the end too.
    - URLSession takes a message before its socket is open and doesn't say when it sends it. So the HELLO
      is held until then (`SocketOpening`). Over SSH the time counts from before the channel opens, and the pong
      decides more often.
  - **Ctrl-C** alone passes the fence before that. A pane that never pauses can have megabytes in front of
    the pong, so once the question is a second old, output came, no ping of the socket failed and the control connection is up, Ctrl-C goes
    (`TerminalStream.letPast`), pressed once or many times, with those that wait already. What else was typed before it is dropped, with
    the notice. A long replay looks the same, so nothing else goes: it may end in a question.
    - It is known in each form the app writes it in (`InterruptKey`): `03`, `CSI 99;5u` with its event
      types, Caps Lock, Num Lock and other layouts, and `CSI 27;5;99~`. Not with Shift, Alt or Command, nor in a
      paste or a message from Compose, whatever that holds.
    - The permission is for that fence, and ends with the next boundary, with a ping that failed, without the connection and under a picture:
      a Ctrl-C that still waits behind a write then waits like any key, and one that had its turn and has not left
      is dropped. A new client, a restart, a picture and a closed pane drop it.
    - Its release (`CSI 99;5:3u`) shares its press's fate: it goes right behind one that passed, waits with one
      that waits, and is left out when that was dropped, however many boundaries come before it.
  - **What is known of the socket is in one place** (`SocketWatch`, which has no timer, no socket and no clock), but
    for how long a silent one is kept at a return (`WakeCheck`, above):
    whether typed text is out, since when answered text has nothing behind it, the pings without a pong, and the
    time at which the socket counts as dead. Events only change that: text leaves or is answered, bytes, a pong,
    another route, reading paused or going on, the background, a return, a boundary. After each of them
    `SocketWatch.next` says what follows, a ping, the fence, a drop or nothing, and when to ask again; the stream
    does it, and sets its one timer for that time (`TerminalStream.look`). A ping asks once more, in the turn in
    which it leaves, whether it still may.
  - **One rule lowers the fence** for every boundary: the pong of a ping that left after it, and after the
    answer to the last typed text, with no typed text out. What the text does to the screen comes behind its
    answer, or a moment after it.
  - **A minute** is the most a question lasts, whatever comes and however often it is asked again, and only a
    return, a late control pong or the end of a pause begins a new one. Only after typed text it has no end while the socket's own bytes come:
    Rex refuses the RESUME of a socket dropped with output on its way, and the whole history would come
    again.
  - **A socket that stays silent** is dropped, and a RESUME follows. At a return that is after the short
    waits above. Any other boundary shows that the socket has just worked, and there it is after twice the
    connect deadline (20 s, 30 s on cellular). Only a socket that was typed at, or whose
    RESUME has brought nothing but the WELCOME, has that
    for every two live streams of the connection: panes that share a slow link can each have a message of
    65,536 bytes under way, 8 s at 8 KB/s, of which nothing shows before it is whole. Streams that go live later
    count too, from the start of that time (each tells the others: `RexControl.streamWentLive`), and it gets no shorter as they end. Over SSH the pong waits behind
    everything the computer sends, and those bytes count as life.
  - What is left: the program may have written in the last round trip, as for any key typed on that
    link, or in the 150 ms before a pong, or longer ago where a pane wrote through three pongs. A ping
    that takes under about 1 ms can pass the replay; then the 40 ms are the guard, and a replay that
    begins later than that is not covered.
- **After a lost control connection** that goes on with the same client, the data socket has to answer
  a ping behind its messages before anything leaves: it may be cut or stalled as well, and the stream
  hears of that only after it has read what came before.
  - A pane that nobody types into shows no fence for it.
  - The first thing typed without a connection, or before that answer, shows the fence
    (`TerminalStream.fenceTyped`), so the screen of that moment is the one to compare with.
  - Where nothing came at all, the answer lowers the fence at once, with no quiet behind it: 5 ms on a 5 ms link.
  - A file send waits for the answer, and for the screen to show what came in front of it.
  - A new client's welcome says that the server ended the stream: what was typed for it is dropped.
- **Keys, pastes and messages while it is up** wait in the one input queue, in order, as one batch. It
  leaves whole, or it ends whole.
  - It goes as the fence comes down, only over the screen it was typed at: the parsed screen is the one on
    show when the fence went up, with the same text and styles in every row, same cursor, modes and
    keyboard modes, same grid (`GhosttyCore.showsHeldScreen`). That is asked every time, also where the
    stream says that nothing came: output it had passed on may not have been parsed as the key was typed. An
    idle shell, a waiting agent and a program that only redrew for a resize pass; it feels local.
  - Another screen: it is dropped with one notice, "The pane changed. Nothing was sent." Key bytes
    depend on modes that may have changed, so they never go to another screen. Once the screen's hold is over
    (1 s, or the size report that ends it sooner, below) and the user can see the change, that happens at once
    and not at the fence's end. If nothing was typed by then, the first key after it is dropped with the same
    notice: it was typed at a screen that nobody kept (`CatchUpFence.leftScreen`).
  - It has the connect deadline of the path, 10 s or 15 s on cellular, from its first key
    (`TerminalStream.armWait`). Nothing renews that. Then it is dropped with "Not sent: the pane was still
    reconnecting."
  - A refused action (below) ends it too, and so do a park and a lost client.
  - Both notices are neutral (`TerminalStream.onFenceNotice`): nothing failed.
  - After that every later key of the same fence is dropped silently: the rest of a line must
    not arrive alone. At most one notice per fence, none when nothing was typed.
  - A pane that shows nothing yet has no screen to type at: keys before its first screen are
    dropped ("Not sent: the pane was still reconnecting."). Keys typed during a fresh start go
    only if its snapshot restores the screen they were typed at.
- **Input still queued when it goes up** (behind a request that is out, or never taken by a connection
  that broke) is part of that batch: a Return never arrives without its line under "Nothing was sent". Typed
  text that is out shows the fence too, as the link may still say that it never took it. A request that had
  left is never sent again.
- **Under a picture** (`screenCovered`; Start, The early picture) what waits is dropped,
  with the notice, and nothing more is taken or sent until the fence is down, also when the picture
  goes first and even if the screen comes back the same.
- **Refused while the screen isn't current, never held**: mouse and wheel reports and the keys a tap or
  drag makes (`engineSendReport`, `TerminalStream.send(report:)`), silently, and those that waited behind a
  write are dropped as the fence goes up; key-bound server
  actions, forwarded keys, palette runs and Insert Path, with the notice, and what was typed before them
  is dropped with them (`TerminalStream.noteFenceDrop`): what follows an action assumes that it ran.
  `sendOnce` (the watch) is told it never left. A focus report is dropped behind a fence that shows.
- **Said again when it comes down**: the focus report. A program that asked for focus reports
  (mode 1004) is told where its pane is (`GhosttyTerminalView.sayFocus`): a report made before may never
  have arrived. One still queued goes as the fence shows: another program may be in front by then.
- **A program's focus is the front pane's** (`PaneFront`, `ProgramFocus`), not the keyboard's:
  the tab's active pane, on screen, in the app in front, with no agent board, sheet, full-screen
  cover, alert, menu or palette over it. It hears `CSI I` when its pane becomes the front pane and `CSI O` when it
  stops (`TerminalHost.refreshProgramFocus`).
  - The keyboard says nothing: hiding it, a scrollback drag that puts it away, and a hardware
    keyboard's quiet hold leave the program focused. Only the cursor (solid or hollow) follows
    the keyboard.
  - In a split only the active pane's program has the focus.
  - The app leaving the front takes the focus: another app, the Home Screen, and Control Center,
    Notification Center and the app switcher, which make the app inactive. It returns when the
    app is active again.
  - A pane that leaves its window says so only after 0.5 s away, so a fold says nothing. A pane
    that parks says so before its stream parks. A tab switch does not wait: the old tab's pane
    loses focus as the new one gains it (`TerminalHost.leftForAnother`).
  - Accepted: two programs can both hold the focus while a narrow window's split panes slide
    (the leaving pane keeps it until the other is active), and with the app in two windows
    (each window's active pane counts; the rule knows the app, not the window).
  - A program that turns focus reports on while front is told `CSI I`. One that never asked is
    told nothing.
  - A pane whose `CSI I` never left, as one that was dropped, never says `CSI O` (`ProgramFocus.tellsLoss`), also as its fence comes
    down or its stream is back after a drop: its program may be in use at the computer. Such a pane is one of
    a split that was never the active one, or one left before its stream was current. A `CSI O` that was handed on
    once is said again each time the fence comes down, as it may have been lost with the connection; also where the
    `CSI I` before it was lost with it.
  - Not built: a `CSI I` counts as sent when it is handed on. One that the connection then refuses, or a quiet fence
    drops from the queue, still lets its `CSI O` go.
  - The right to write the pasteboard (OSC 52) asks the same question, so a covered pane has
    neither.
- **A file send** waits for the fence, then goes: the user picked a file, not a place on screen
  (`whenCurrent`). At most 10 s; if the pane is still behind, leaves the screen or closes first:
  "Didn't send <files>: the pane was still reconnecting. Try again in a moment." with Try Again.
- **Always allowed**: scrolling, selection, copy, find, opening links, menus.
- **Look**: the screen as it was, no dimming or badge; only the cursor is hollow. The engine holds
  the screen on show and draws what arrived as one frame when the fence comes down
  ([ghostty-engine.md](ghostty-engine.md), From bytes to a frame, the catch-up hold), for 1 s at
  most; after that the screen follows the bytes while the fence stays up. A pane that opens at
  the size it will keep draws its first screen at the size report after its snapshot; after a
  resize of its own from another size it does not (that report may be the echo, redraw still to
  come) and waits for the fence. A scroll, a selection and find draw through the hold, and so
  does a new keyboard cover while the grid is unchanged; once the grid changed under the hold,
  the frame that ends it takes the cover.
- **Our resize's redraw.** A program redraws for a new size; an agent reprints its transcript
  after laying it out (Claude Code 2.1.300 to 2.1.352 blanks the screen's rows and writes its
  last part anew at the new width, in one synchronized update. It clears no history: what the
  reflow pushed up there stays, rewrapped, right above the new text, in any terminal). When our
  own resize changed the size behind a fence over a screen the user saw (its echo shows another
  size than the stream had, or the claim's answer came while the fence was up, as when a fresh
  snapshot already has the new size), the fence waits for that redraw: up to 700 ms for its first
  byte, then 60 ms quiet, 2.5 s after the resize at most. The screen holds still and draws the
  redraw as one frame. A pane that opens does not wait.
  - The 700 ms run once, from the later of the resize's answer and its size in the stream
    (`CatchUpFence.waitForRedraw`). Neither the arrival nor another message starts them over, so a program that
    redraws nothing is waited for no longer than that. An older server names no owner with a size, so a size that
    changed without one counts as ours and starts them anew; the same size again doesn't.
  - Their end stands in for the redraw only: the quiet after the arrival and after the last byte runs beside them,
    and the later of the two lowers the fence.
  - A shell's resize to the size it had redraws nothing, and the stream shows it: after a RESUME every change of size
    comes as a `resize` message, in order and before the resize's answer. So the arrival's pong ends the wait
    (`TerminalStream.showsNoRedraw`), if its ping left after that answer, the answer was to the newest size asked for,
    the stream has that size, and no size changed behind the fence, whoever's it was. Nothing is asked for this: an
    answer that comes after the arrival's ping left has the 700 ms.
  - A fresh start and a screen read may have missed a change, so they wait, and so does a RESUME after a park in the
    middle of one, or of a redraw: what may have changed counts until a fence comes down by itself.
  - A redraw still waited for as the pane parks is waited for after a quick return too, until the same moment: a
    pane that fits claims nothing then, and nothing else would say that a redraw is due. So is the redraw of a resize
    that is answered only while the pane is parked: its 700 ms run from that answer, unless the stream had said that
    size and the redraw had begun before the pane parked.
  - Not built: the output that follows one resize counts as the redraw of a later one that is answered behind the same
    fence, so a key may go before the later redraw begins.
  - Why: with only the 60 ms quiet wait the fence fell while the program was still laying out its
    reprint; a key typed then reached the program first, and the reprint scrolled under the
    user's typing.
- A fence over a screen still up after 2.5 s shows "Reconnecting…".
- A `resize` from another client counts as "Resized on another screen" only on a current stream
  or after our own resize has come by: a size from before ours can arrive after the claim's
  answer. A claim whose resize was left out (the server had the size) has no echo, so its answer
  counts as the echo.

### Back from the background

The screen the user left stays on show when the app comes back, at its own size, until the
return has caught up (`AwayFrame`, `GhosttyTerminalView.holdWhileAway`).

- **Why.** A fitted pane goes back to the Mac 10 s after the app leaves (below), and the Mac's
  size and redraw can arrive while the app still runs in the background, where nothing draws.
  Without the hold iOS shows the last frame stretched to the Mac's grid on return, then the
  Mac's grid, then the pane's.
- **What it does.** As the app leaves, a pane showing a screen keeps that screen's grid for its
  view and the engine holds the frame: the catch-up hold, with no time limit. Everything that
  comes meanwhile is parsed in stream order, resizes included. Back in front the wake raises the
  fence and the claim takes the pane again; the frame stays until the stream's hold ends or its
  fence comes down, and the caught-up screen shows as one frame. With no stream running the
  terminal shows at once.
- A snapshot restored under it (a fresh start after a long absence) keeps the held rows on show
  until the hold ends: never an empty frame.
- With the control connection down the frame stays, with "Reconnecting…" after 2.5 s. Scrolling,
  a selection and find draw through it.
- **A short absence sends nothing** (`BackgroundGrace`). A fitted pane on screen keeps its claim
  for 10 s after the app leaves the front, inside a background task, so a quick return finds the
  pane at its size: no take, resize or redraw, and the wake's fence comes down over the screen
  the user left. After 10 s the claim is given back (as a parked pane's claim grace, Parking) and
  the task ends once the give-back has left. The Mac's own take wins at any moment: the phone
  shows the chip on return instead of taking the pane back. A claim still on its way as the app
  leaves is given up at once.
- Back after the grace, the one claim and its resize go out, and the fence waits for the redraw
  (Our resize's redraw, above).
- **Input after it.** The stream ran on under the kept frame, and may have lowered its fence, so a
  quiet return proves nothing about what the user sees. The host says when it keeps a frame
  (`TerminalStream.leftFront`): a quiet fence goes up that only the return's check takes down, so what waits
  behind a write that is out stays too. It goes then only
  if the screen is still that frame (`GhosttyCore.showsHeldScreen`). It is asked only when input waits. Behind a
  fence that showed already, whatever came under the frame ends it: the screen counts as another one
  (`CatchUpFence.leftScreen`), and nothing is taken until the fence is down.
- A pane that parks, warms, stops or leaves the screen drops it.

## A tab that moves

A tab moved to another session of its computer (docs/sidebar.md, Move to Session) keeps its
panes' hosts: terminals, screens, history, scroll positions and compose drafts, now under the new
session (`TerminalHostPool.moved`). Only the session the stream and the pane's calls use changes.

- **Before the phone's own move** each stream is told (`TerminalStream.expectMove`): the server
  ends streams opened through the old session, and that end, whatever its close code, neither
  ends the stream ("This pane closed.") nor resumes it. The fence goes up; the screen stays.
- **After it** (`TerminalStream.moved(to:)`) a stream on screen or warm starts afresh through the
  new session: one ticket, one HELLO, one snapshot (a RESUME could only be refused). The old
  screen stays under the catch-up hold until the new snapshot, and the fence comes down by its
  usual rules. A parked stream does this when shown again.
- **Input.** Keys typed meanwhile wait and are then judged, as for any fresh start; input queued before
  named the old session and is dropped with the fence's notice. A request that had left is
  never sent again.
- **Fit.** The claim stays; the size is the same, so the fresh size report needs no resize.
  Files, sharing, ports and the actions of a pane that is no shell go through the new session.
- **A failed move** (`moveFailed()`) leaves the stream where it was; an end that came meanwhile
  is treated as a drop (RESUME or fresh start).
- **Another client's move** ends the streams first, with a close's status (4000). Where the
  server moves tabs (revision 22) a close waits like a moving stream, fence up and screen kept,
  for `TerminalStream.closeHold` (0.8 s) at most: the app's word normally comes first. A
  `window_created` naming the tab in another session, or the tab on screen leaving its session's
  view, makes it a move (`expectMove`); the view showing the tab in its new session starts the
  stream afresh, and the pane hears its owner and typing-aid news again
  (`TerminalHost.moved(to:)`). With no such view the wait ends as a close: "This pane closed.",
  in the turn the app moves off a tab on screen, so the words never show on it. A pane that parks
  during the wait ends it, and starts afresh when shown again. Below revision 22 a close ends at
  once.

## Parking

A pane that leaves the screen (a pane or tab switch) parks instead of stopping, so coming back
is not a cold start.

- **Parking** (`TerminalHost.park`, 0.5 s after the pane left its window, since a fold moves a
  pane within that): the host, its terminal, and the stream's resume token, byte count and place
  stay. The data socket is dropped without a status 1000 close (the server keeps the stream 60
  s), input that waits is dropped (typed keys with "Not sent: the pane was still
  reconnecting."), the drawables are freed, find closes, and no timer or ping
  runs: no CPU, no network.
- **The 0.5 s wait holds the host** (`TerminalHost.scheduleStop`): its main-queue timer keeps a
  host that left its window alive until it runs, so the stream is parked or stopped even when
  nothing else owns the host. A test that takes a host out of a window sees it freed only after
  that.
- **Coming back**: the same host is on screen in its first frame with its last screen and no
  loader. The fence goes up and one RESUME starts at once (no ticket, no control call); only the
  missed bytes arrive. Keys typed on an idle pane go as the fence comes down; on a changed screen
  they are dropped with the notice.
- **RESUME refused or past its window**: a fresh start, keeping the old screen until the new
  snapshot begins; the fence stays up throughout.
- **Claim grace**: a parked pane keeps its fit claim 10 s after it left the screen
  (`LeaveTiming.claimGrace`), so switching back and forth resizes neither pane and the screen can
  be exact. Then the Mac gets its size back, and a later return claims again beside its RESUME.
  Going to the background releases a parked pane's claim at once; a pane on screen keeps its own
  10 s (Back from the background).
- **How many** (`TerminalHostPool`, `ParkPolicy`): 12 panes off screen, within 96 MB of
  terminal memory by the engine's own figure (`GhosttyCore.memoryBytes`, read when a pane leaves
  the screen, when its history is whole, after every 128 KB that a pane off screen got and as it parks: `TerminalHost.keptBytes`).
  Panes nobody has opened go first, the least likely of them before the others, then the oldest. Panes
  on screen don't count.
- **Warm panes** (`WarmPolicy`, `TerminalHost.warm`): the 2 panes left last don't park. Their
  streams go on off screen, parsed and never drawn (no drawables, find or timers), so the screen
  is current the moment one is back: no RESUME, no round trip. They count toward the 12 and the
  96 MB.
  - Foreground only. The background, Low Power Mode and a thermal state of serious or worse park
    every warm pane at once; on an expensive network (`NetworkSnapshot.expensive`) one stays warm, not
    two.
  - A warm pane writing over 64 KB/s on average over 2 s parks (`WarmRate`, checked as bytes
    arrive, no timer): a build log is not followed unseen.
  - A warm pane comes back with no fence when nothing will change (`WarmReturn`): a mirror pane
    always, and a fitted pane still holding its claim at the size that fits, inside its 10 s
    grace. It streamed at that size throughout, so typing goes at once, even on a busy pane. If
    nothing came for 10 s or more, its socket may have died unseen: it is asked behind a quiet fence
    (`TerminalStream.returnedWarm`), which a key typed at once waits out for one round trip. Typed
    text that is already being asked after gets that fence and a ping of this return. A pong counts as
    a byte, so the next return soon after asks nothing. What the control connection hears is no sign of this
    socket, and while reading is paused the ping waits behind the fence until it goes on. Coming back is nothing typed: a dead socket is dropped
    after twice the connect deadline (The catch-up fence), however many panes there are. It can keep a dead control
    connection too: the pong of a return right after that connection's ping left counts as life, up to 12 s more. A
    fitted pane whose claim lapsed, or that fits another grid now, is fenced
    (`TerminalStream.returned`) until the new claim's resize landed and the stream is quiet.
  - A warm pane whose stream drops reconnects as a pane on screen does, behind its fence.
- **Panes ahead** (`TerminalHost.isAhead`): a pane can be loaded before anybody has looked at it
  (`TerminalHostPool.openAhead`). It is warm or parked, and nothing but its stream runs until it is on screen for the
  first time (`cameBackOnScreen`).
  - Nothing changes on the computer: no claim, no size, no focus report. Its stream sends nothing, and refuses what is
    typed as it comes (`TerminalStream.wasShown`), so nothing counts as typed there or leaves later.
  - It is made that way (`HostFactory.make(ahead:)`). The questions about how its computer takes files, the upload of its
    draft's files, the typing aids and the benchmark's probe leave it alone. The first showing starts them
    (`TerminalHost.shownFirst`).
  - Nobody takes it for an open pane. `TerminalHostPool.host(for:)` and `RexControl.stream(block:)` don't give it out,
    so the palette, Compose, notification and watch answers, ports and seen marks act as if it had no terminal here.
    Only the view that is about to show it finds it (`hostToShow`).
  - What its program copies is dropped where it is parsed (`GhosttyClipboard.setDeaf`), until the pane is current for the
    first time. A copy made before that never reaches the pasteboard later.
  - Its stream repairs nothing by itself. A lost socket, a terminal that is busy, a snapshot that can't
    be restored, a move, a close, or the end of the control connection before the next attempt at one
    (`TerminalStream.controlLost`) ends it, and `TerminalStream.onUnseenEnded` says so. The pane then parks if it has a
    screen and the server can go on with the stream (`TerminalHost.waitsAhead`), and else it is let go. It never falls back to
    reading the screen: what a failed snapshot left is loaded anew. Once parked it stays so until it is opened, and is a
    parked pane like any other then. A pane that closed is never dialled for again (`TerminalStream.unpark`).
  - A view in no window does nothing to it: SwiftUI makes views it never shows. The pane is the view's as that comes into a
    window (`TerminalHostPool.show`).
  - It lengthens the patience of the others only while it loads, or brought something in the last 10 s
    (`TerminalStream.isWaitedFor`), and takes no turn for its snapshot (`SnapshotTurns`).
  - An answer from the watch or a notification goes past the stream while there is none to use, or over a short connection
    of its own. If the pane is shown before that write is answered, what is typed waits for it
    (`InputActivity.writePast`), also when the job no longer does. Over the short connection that wait ends after 30 s
    at the latest (`OneShotActionChannel.close`).
- **Which panes are loaded ahead** (`AheadPolicy` has the rules and their numbers, `TabsAhead` asks and acts): the active pane
  of each tab of the open session, on the computer on screen. Where Next Agent goes comes first, then the tabs viewed
  last, then the neighbours in the strip. They stay live, so that a first visit is a round trip and no load.
  - **When.** Once every pane on screen is current, nothing typed is on its way, and nobody has touched or typed for 1 s.
    On screen is what a window of a scene in front shows, also behind Control Center. With no pane on screen, as
    under a full-screen cover, nothing begins and nothing ends.
    Never in the background or behind the lock, in Low Power Mode, in Low Data Mode or on a hot phone, for a server that takes no
    snapshot as the HELLO arrives (`RexAPI.snapshotAtHello`), or without a connection that has answered since the app came back.
  - **On a link measured fast** six load at once, and typing or another tab ends none of them.
  - **On any other, on a paid network and over SSH**, where one connection carries everything, one after the other; on a slow
    link those known to be short first. Over SSH four stay live at most.
  - **What ends a load.** On a slow link and over SSH what is under way stands in front of the next key, and a load that
    is cut is lost whole: a RESUME inside it is refused. So a key, a paste, a message that is sent and another tab
    end it in their own turn. A tab that was loading as it is opened goes on. Nothing begins within 3 s of a key; after typing cut a load,
    not until 10 s without one, then 30, then 60. Going to another tab makes that no shorter, and adds nothing to it: the next load begins
    once that tab has been current for 1 s. The keyboard alone holds
    nothing back, nor does Compose before Send: people read an agent with the keyboard up, and go to the next tab from there.
    A pane on screen that falls behind (`TerminalStream.onCurrencyChanged`) ends the load in that turn and holds the next back as a key does.
  - **A try** is a load that ended by itself, and a stream that did so after its screen came. It counts only if the same control
    connection answers after it, since the phone may lose every socket before it hears that it lost the connection. Two in an
    hour, and the pane isn't loaded again. What the app or the phone ended is none: typing, a switch, the background, memory, Low Power Mode, a lost connection.
    A load that brought nothing for 20 s ends, and that is one.
  - **A link that brings less than 15 KB/s** over the first 10 s of a load, counted from its first byte, gets none any more, until it is measured fast
    or the route changes.
  - **What their programs write.** One that writes too much (`WarmPolicy.rateLimit`) parks as a warm pane does. On a slow link and a
    paid network all of them together may write 30 KB in 30 s; then the loudest parks.
  - **On a paid network** (`NetworkSnapshot.expensive`) everything that comes for panes ahead counts, lost loads too:
    10 MB in an hour, as it is once unpacked, since nobody tells the app how well a connection compresses. Then all of them
    park, until the hour has gone by. Panes the person was at are no part of that.
  - **Memory.** A load needs a place and room for its terminal within the 96 MB, 8 MB while nobody knows its size. Two snapshots over
    4 MB come at once at most. After a memory warning nothing is loaded for 10 minutes.
  - **Nothing asks at rest.** `TabsAhead` looks when something changed, and has one timer at most: for the moment a load that is allowed may
    begin, or one without a byte ends.
  - **The computer's own reads** wait for the loads on a slow link (docs/architecture.md, Offline).
- **On a link measured slow a left load goes** (`RexControl.linkIsMeasuredSlow`; cellular that isn't measured yet
  doesn't count). Loads share the link, so the history of a tab nobody sees would hold up the screen of the one on
  show. As a pane is about to dial for its first screen (`TerminalStream.onOpening`), every pane of the same
  computer that was left and whose snapshot isn't whole (`TerminalStream.loadsHistory`) stops first, and so does one
  that is left while another still waits for its first screen (`TerminalHostPool.endLoad`). One with a screen of its
  own parks, and keeps that screen, its claim's grace and the notice about keys that waited; one without is let go
  once its 0.5 s are over, so a quick way back loses nothing.
  - A pane was left when it is off screen and no window of the app has its tab selected (`TerminalHostPool.isSelected`):
    every pane of the tab, not only the one that had the focus, and at once, since the next tab is selected before it
    draws. Off screen for any other reason (a fold, a sheet, a move to another window, another pane of the
    same tab) it goes on loading.
  - A stream parked inside a snapshot on such a link starts fresh when it comes back: what the cut left on its way
    makes its byte count no basis for a RESUME, and the phone frees what it had of the snapshot. A socket that had
    dropped by itself inside one still tries it, for the 60 s from that drop on.
- **The tab somebody goes to keeps its terminals** (`TerminalHostPool.isAwaited`): a tab is opened in one turn, its view is made
  in another and comes into the window in a third, and nothing that runs in between lets go of its panes or cuts their
  loads, in whichever window. One that left the window with its tab selected, as under a full-screen cover, is a pane off screen like any other.
- **A view keeps the terminal it has**, whatever became of that in the pool: after a memory warning under a cover, or
  Undo Close, which gives up the ended stream of a pane. Such a terminal is the pane's again
  as its view comes into the window (`TerminalHostPool.show`): back in the pool, drawn, and started as a pane that is opened. If
  the pane got another terminal meanwhile, the view shows that one.
- **All of them go** on a memory warning, on return after 10 minutes in the background, when
  their server is left or removed, and when their session closes (`ParkWatcher`). A pane on screen
  as its server is removed, or whose session closes before its 0.5 s are over, goes instead of
  being kept. A pane let go stops: status 1000, claim released.

## Saved text

What a pane showed can be read while its computer doesn't answer. It is drawn from text, never from
the live terminal, which goes on as it is underneath.

- **The text** (`GhosttyCore.savedText`): the last 500 rows with the screen among them, as VT text.
  Soft-wrapped rows are one line, so Copy gives a command as it was typed and another width reflows
  it. Blank rows at the bottom and the cursor's place are kept, so a replay puts every row where it
  was. Over 256 KB it takes half the rows, then the screen alone, then nothing. Text and grid come
  from one `termLock` section, off the main thread.
- **The view** (`SavedPaneView`): a `GhosttyTerminalView` with no delegate and `locked` set. It
  scrolls, selects and copies as a pane does; its menu is Copy and Select All. Nothing in it can
  reach a program. It draws the same pixels as the live pane does at the same grid.
- **How old it is** (`TerminalHost.lastCurrent`): the moment the pane's fence went up, it parked, or
  the app left with it. Nil while the pane is current. Coming back from a park changes nothing.
- **When the pane is live again** (`TerminalHost.hasLiveScreen`): a live stream, no fence, a screen,
  and the pane not closed. The text goes once the frame that the fence's fall draws has been on the display
  (`TerminalHost.liveFrame`), or 0.25 s after the GPU was done with it where the display doesn't say. That is one with every glyph in place, but it is not waited for longer than
  0.5 s of frames that lack some (`GhosttyRenderer.wholeFrameWait`): output that brings new
  clusters all the time has no whole frame.

### Under the saved text

While a tab's saved text shows over it (docs/architecture.md, Last tab), a pane is locked
(`TerminalHost.setUnderSaved`), and besides:

- The program hears nothing of its focus. When the text goes, it is told once where it is, by the
  modes it has then.
- No mouse, wheel or tap report leaves (`engineSendReport`). A drag or flick that was scrolling the
  program ends as the text comes, and doesn't go on when it goes.
- A paste, Insert Path and files are refused with a notice; files keep Try Again. So is what an action's
  late answer would type. A send of
  files is asked as its upload starts, after every wait and question, and once more before the computer
  is told that the last file is whole (`FileSender.isBehind`): only that makes it type. The same is
  asked of an early picture, where moreover nothing new is picked, pasted or dropped, but not of the
  catch-up fence: a large upload can raise that itself on a slow link. Try Again is a new send, which waits for the pane as the first did, for a folder too: up to 10 s,
  then, or when the pane parks, it is said not to be sent, with Try Again. A new send into a parked
  pane is refused the same way. A folder
  that lands meanwhile, or behind the fence, is said to be sent, with Copy Path: nothing is typed or asked.
- A keyboard that was up goes and comes back. Meanwhile the pane and the ones beside it keep the
  grid they asked for, as under find's hold, so a program on the alternate screen isn't resized twice
  for nothing. The hold ends with a new width or font, or 0.4 s after the text went.

## Fit and mirror

- Fit: after layout settles (120 ms), `session.own_block` (take), then `terminal.resize` to the
  largest grid that fits (`TerminalLayout.fitGrid`, at least 12×4), while the stream starts
  beside it. `session.disown_block` goes at once on a switch to mirror, 10 s after the app goes
  to the background (Back from the background), and 10 s after the pane is left (Parking, claim
  grace); the Mac then gets its size back. If another client resizes the pane, the host stops and offers "Resized
  on another screen · tap to fit here", showing the server's grid as mirror does until then. A
  pinch there fits the pane here too (Gestures).
- Ownership. A pane follows its owner's size; a resize from a non-owner is answered and only kept
  for later ([rex-protocol.md](rex-protocol.md), Block ownership). The Rex Mac app takes the
  panes it shows. So:
  - Every claim moment takes the pane before it sizes it: the pane comes on screen (a first view,
    a return from park or warm, a fold), the app comes back, the chip is tapped. A refit of a pane
    that stayed on screen (the keyboard on the alternate screen, find's hold) resizes under its
    claim, and a return inside the grace at the size in place sends nothing
    (`FitClaim.request(reassert:)`).
  - A resize to the size the pane has is not sent (`FitResize`). After a take, the claim compares
    with the size the server last reported in the pane's stream, never the size the phone last
    sent: a pane another client resized is resized back, and one already at the size gets the
    take alone. The server's word counts only from a live stream that said the size since its last
    fresh start; a parked pane's stream is down as it returns, so its resize is sent. If the server
    then reports another size for a pane still ours, the resize goes after all
    (`FitClaim.serverReported`).
  - Nothing counts as claimed that the server didn't answer. A take or resize the connection lost
    is asked again, take first, once the control connection is back; until then the claim is on
    its way and the fence waits. `conflict` (session not attached again yet) is retried after
    250 ms, up to 8 times; a server's no ends the claim with the chip; a server from before
    ownership (`method_not_found`) is resized only.
  - A release the connection lost is not sent again. One that began while its claim waited for the connection hasn't
    left: it goes once the same client is back, since the server gives that client its panes back at the phone's size. A
    new client has nothing to give back.
  - The server tells clients apart, not the claims of one. A pane that is let go and opened again at once has a new
    host, whose claim sends nothing until the old one is through: its last call has ended, whatever the answer, and
    nothing waits for the connection (`FitClaim.follows`, `isReleasing`). The release would take the pane from it. For
    the same reason the pause after a `conflict` is cut short as the host goes, and what it may have is given back at
    once (`FitClaim.end`).
  - No take, resize or disown leaves before the pane's session is attached on the connection
    (`AttachGatedFitTransport`, `RexControl.mayCall`, `AttachWaits`). After a reconnect that
    started a new client, the server answers an early take with `conflict` before the app's
    `session.bootstrap`, and with a plain `bad_request` between the bootstrap and the attach,
    which can't be told from a real no and would end the claim. So the call waits for the attach's
    answer, 2 s at most (`TerminalStream.attachWaitCap`), and a take or resize that the pane no
    longer wants by then doesn't leave at all. A wait that ends without the attach
    (connection dropped, background, cap) counts as `conflict`. After a wait that hit its cap the
    next call for that session is not held, so an attach the connection's calls don't show (an
    older server) still ends in a take. With no connection nothing waits: the call fails unsent.
  - Answered is not applied. 1 s after a claim's answer, a size from another client, or the fence
    coming down (`checkFit`, `FitCheck`), a pane on screen with nothing on its way checks its
    grid: a claimed size the server doesn't have, or another owner in the session's view, shows
    the chip with the server's grid scaled. A pane at another grid with nothing claimed (no path
    should leave it so) claims once and logs `FIT_GUARD`; if that fails too, the chip. Never per
    frame.
  - Not fought over: a pane another client asked for is never taken back by itself, not at a later
    claim moment either; the chip's tap or a pinch does. It also leaves the line (`disown_block`,
    which changes nothing for the owner), so the pane never passes back to a phone that isn't
    asking. Mirror never takes, resizes or gives back.
  - Lost to an absence, not to a client (`FitTenure`). When the phone's client drops or ends, the
    server passes its panes to the next client in line (the Mac app when it shows the pane), and
    the pane takes that client's size ([rex-protocol.md](rex-protocol.md), Block ownership).
    Nobody asked, so a pane on screen gets its size back on return, with no chip. Events from the
    time away are lost, so the pane goes by what it can know:
    - The control connection never dropped since the claim's answer: another client's size or
      name on the pane is that client's doing. The chip.
    - Another client asked for the pane (`block_owner_changed` with `take` or `request`, heard on
      the connection) and the phone has not taken it since: the chip, whatever else happened,
      also when the other client's size equals the phone's and no resize comes.
    - The connection dropped and the server started a new client: the phone was away longer than
      the server keeps a client (60 s), or the app itself closed the socket (missed pong, route
      change, timeout), which ends the client at once. Its panes went on because it was gone
      (`disconnect`), and no event says whether anybody asked since. The return is a claim
      moment: the pane is taken again at the size that fits (`FIT_TAKE_BACK`).
    - The connection dropped and the server kept the same client (no close frame, back within
      60 s): the server gives it its panes back at its size unless their owner changed again. The
      client isn't told, but its stream replays the time away: the other size, then its own. So
      the other size is history until the pane has caught up, and nothing is sent. Still there
      after that (`checkFit`): the owner changed again, which only a client's own call does. The
      chip.
    - Which of the two it was is `RexControl.clientGeneration`'s word (it goes up at a welcome
      that started a new client).
    - The connection is down now: nothing is decided or sent. The welcome looks again
      (`TerminalHost.controlCameBack`), and so does the fence coming down.

    A take back is one reasserting claim: one take, and a resize unless the server has the size.
    If the connection loses it, it is asked again once when the connection is back; the pane makes
    no attempt of its own. Its answer starts a new tenure, so a later other size is another
    client: the chip, never a second take back. Only a pane the user is looking at is taken back:
    not one that left the screen (parked, warm, past its grace), one under the agent board, or one
    in a backgrounded app.
  - A pane showing the chip that the server gives back at the size that fits here is the phone's
    again, with no call (`FIT_BACK`).
- The software keyboard covers a fitted pane; it doesn't resize it. The grid stays the one that
  fits with the keyboard down (`TerminalLayout.fitSize`, from the tab's canvas measured with the
  keyboard down, `PaneLayout`), so a program on the main screen gets no resize and nothing to
  redraw when the keyboard moves. The engine view keeps the grid's height, the pane shows its top
  part, and the engine draws the rows shifted up so the last row with content sits above the key
  bar, or the cursor's row when the rows below it don't fit (`GhosttyScrollState`, "The cover"
  and "The cursor"). The scroll view has that much more room at the bottom: dragging down shows
  the covered rows, then the scrollback, in one motion. Typing returns to the bottom. A view in
  the scrollback doesn't move when the keyboard shows or hides.
  - Stick to the bottom, as chat apps and terminals do. At the pin the view follows the screen:
    output, a cover change and a refit keep the newest rows and the cursor above the key bar. Any
    scroll off the pin leaves it, and output never brings the view back: new rows take the shift
    down by as much, so what the user reads holds still, and past the covered rows the view goes
    into the scrollback, where output leaves it alone. A drag a row or more past the covered rows
    puts the keyboard away (Gestures).
  - The view sticks again at the pin: a scroll there, a drag or fling resting within a row of it,
    above or below (UIKit ends it at the pin; a nudge while tapping sticks too), any key or paste,
    the jump-to-bottom button, and the keyboard showing again over a view at the bottom. The button
    counts rows from the pin, so it shows for a view half a screen up among the covered rows too.
  - It also sticks again when the rows that were read are gone (`GhosttyScrollState.startAnew`): a
    fresh snapshot's terminal, a reset (the program's own `ESC c` too), the text fallback, a program
    that clears its history, or a change to or from the alternate screen. New text that fills the
    history again within the same frame hides none of it: a reset has its callback, and a reference
    to the history's newest row, held only while the user reads the covered rows, loses its value
    when that row is erased. A shift or a resting cursor row kept from before left the
    new screen's last rows behind the keyboard, with the button up. A resize moves rows, which are
    still there, so the place stays.
  - The cursor's row stays in view. A program can draw rows below the typing row (Claude Code's
    status lines and a row per running subagent), enough to fill what shows above the key bar.
    When the rows below the cursor don't fit, the pin keeps the cursor's row a third of the way
    down what shows, so a wrapped prompt's lines above it show too, and the rows below stay
    covered until scrolled to (`GhosttyScrollMath.pin(cover:rows:contentRows:cursorRow:cellHeight:)`).
    A drag past that pin shows them and holds under output, no further than the last row with
    content; a key or paste returns to the pin. A shell's cursor is on its last row: its pin is
    the content's.
    - Only a cursor at rest counts: shown, on the same row two frames in a row
      (`GhosttyScrollState.noteCursor`). A program that redraws without synchronized output hides
      the cursor, passes through the rows below its prompt, and shows it on the prompt at the end,
      so a mid-redraw frame finds it hidden or passing, and neither moves the view. A
      hidden cursor keeps its resting row for half a second (`hiddenCursorHold`); a program that
      hides it for good, or a shown cursor that keeps moving, gets the content's pin. The row
      counts only if rows with content were below it when the cursor last showed there, so a
      shell prompt's row never holds the view while output streams. On the alternate screen the
      cursor doesn't count.
  - A scroll at the bottom follows if it is at the pin of the frame that applies it or at the last
    frame's, which the finger saw: a cover change (the keyboard's top measured again, the emoji
    keyboard) or output that moves the pin in the same frame is no scroll off it.
  - On the alternate screen (an editor, a pager) the grid fits above the keyboard, since its rows
    can't scroll: one resize when the program enters or leaves it with the keyboard up, and one
    when the keyboard moves while it is there. The host hears of the screen from each frame
    (`alternateScreenHook`), and of a snapshot's screen once restored, from the parsed terminal
    (`GhosttyScroller.screenRestored`): a fenced pane draws no frame, and would otherwise claim
    the keyboard-down grid first and the above-keyboard grid second. When the snapshot is in
    before the claim's settle time ends, the first claim is right; on a slow link the claim can
    still go first.
  - The key bar alone (hardware keyboard) takes room from the layout; the grid fits above it.
  - The keyboard-down canvas is worked out from each layout, never kept (`PaneLayout.restCanvas`):
    the canvas plus the room the keyboard takes from the root's bottom (`KeyboardInset`, handed
    down as `keyboardRoom`) and as much of the home indicator under it as the window's corners
    allow (`PaneBottom`, [duo-layout.md](duo-layout.md), Bottom edge), less a title bar or strip
    that stepped aside for it, and in tabletop no taller than the region above the crease. Both
    are read with the size they made, each taking whichever comes first as the keyboard moves, so
    no in-between layout gives another size. So a fold, rotation or Split View with the keyboard
    up is one resize (new columns, keyboard-down rows), and the keyboard going down sends none. A
    kept height would give the old posture's rows, then a second resize.
  - Only rows the pane is meant to have count as covered
    (`TerminalLayout.cover(terminal:fits:pane:)`). Right after a fold or rotation the old grid can
    be taller than the new pane until the resize lands; nothing is shifted for that.
  - The shift under a cover is corrected once. When a cover shrinks, the render side puts the
    shift inside it and moves the terminal itself; each snapshot names the cover its shift was
    decided against (`GhosttyScrollState.Snapshot.covered`), and the main thread corrects a shift
    only inside that cover and gives the scroll view its room (`contentInset`) with that
    snapshot, never before it. Otherwise a late snapshot takes the shift off twice, leaving the
    view rows up in the scrollback.
  - A rubber band at the bottom starts at the cover, where the scroll view's room ends, not at the
    pin. Output leaves it to the scroll view, which brings it back. A cover change moves that end, so
    the band ends first (`GhosttyScroller.endRubberBand`) and the view follows the new pin, also
    above a prompt's status rows. Where a scroll comes to rest past the pin, the scroll view says so
    (`.rest`): on a short screen only blank rows show there, and the view goes back to its rows
    without waiting for output.
  - The scroll view's own offset is never taken for the terminal's place. UIKit pulls it inside
    the content at once when the content, the inset or the room shrinks, also under a finger and
    while it decelerates, and the terminal reports the same rows as a rebase. So
    `GhosttyScroller` starts every correction from the offset it last set or the user scrolled to
    (`place`), and an offset that changes between a new size and its layout is no scroll, even if
    the size comes back first (`contentLaidOutFor`): sent on, two sizes before one layout left
    the view up in the scrollback with no finger on it. Counted twice, a turn there and back (a
    wider grid has fewer rows) under a finger or a flick left it there too, at the program's old
    frame, as if scrolled there.
  - A pane laid out outside a window (the view a fold leaves) claims nothing; back in a window it
    lays out again. A layout that finds the claimed size while another request settles asks for
    the claimed size again, superseding it, so an in-between size is never sent.
  - Another client's size after our resize's echo but before the claim's answer (the echo comes
    first in the stream) counts as "Resized on another screen", as one after the answer does.
    Taken silently, the claim would answer "ours" over a wider server grid, and later layouts
    would send nothing: lines cut at the right edge.
- Mirror: never claims or resizes; shows the server's grid scaled to the view's width; drag pans.
  Users always get fit; mirror is only the `-sizing mirror` launch argument.
- Fit really resizes panes on the Mac. Test it only in `zz-` sessions you created.

## Gestures

- **Tap**: focus the pane, clear a selection, raise the keyboard on the first tap. A tap on a pane
  that is not active only makes it active and focuses it, as does every tap under VoiceOver.
  `TerminalTap.swift` has the order, `Ghostty/GhosttyTap.swift` the engine's part.
  - In a program that tracks the mouse the first tap on the active pane is also its click, as on
    a Mac terminal. The keyboard comes up once the server has taken the click, so the resize the
    keyboard can bring never passes it. A click that can't go (catching up, no connection, a
    scrollback row) is dropped and the keyboard comes up at once.
  - A click less than 0.45 s after the program was told it gained focus waits out the rest:
    programs drop a press that soon as the focusing click. The time runs from when that report
    left (a write of its own). The click waits in the input queue from the tap, so keys typed
    meanwhile go behind it; it is dropped if the stream caught up again, the pane left the front
    or the program stopped tracking the mouse. The keyboard after a click comes only while the
    pane is still front with no sheet over it, nothing else was done to it, and the answer came
    within 2 s.
  - A tap on a link (OSC 8 or a web address in the text) opens it every time, also on the first
    tap and with the keyboard down; the keyboard stays as it was. In a mouse-tracking program a
    link tap opens the link and sends no click (the phone's Cmd-click); a tap anywhere else is the
    click. A program that wants clicks on its own URLs loses them; a long press still selects.
  - On a focused pane a tap elsewhere moves the shell's cursor on its prompt.
  - A tap that catches moving scrollback, or within 0.15 s of it stopping, only stops it: no
    keyboard, link, Paste menu or click (`TerminalScrollTouch`).
  - A tapped link that can't open says why in a short notice (a malformed hyperlink, Safari
    refusing it, every failure under Ports); none fails silently.
- **Vertical drag** scrolls the scrollback (a native scroll view). On the alternate screen or when
  the program tracks the mouse it sends wheel reports, and arrow keys on the alternate screen with
  mode 1007 and no tracking (on unless the program turns it off, as in Ghostty): one per row the
  finger travels. A flick to the program coasts on after the lift, slowing as the scrollback does
  (`GhosttyWheelCoast`, the scroll view's normal deceleration), as a Mac trackpad's momentum
  scrolls a program in Ghostty; without it a pager on the alternate screen (one that reads arrows)
  moved only as far as the finger did. The coast keeps the wheel budget and ends when the program
  stops taking drags that way, when no one sees the pane (off screen or parked, under the agent
  board, the app inactive or in the background), when frames stop, and when the stream catches up:
  every reconnect, wake and re-read raises the fence first, so a flick never goes on into a
  restored screen (`programCoastMayRun`, checked before every step too). A touch stops it and is
  no tap; the keyboard, a selection and the edit menu all start with one.
  A drag into the scrollback with the software keyboard up puts the
  keyboard away, as the hide key does; nothing moves under the finger, and the covered rows come
  into view below. A tap brings the keyboard back.
- **Jump to bottom**: while the view is half a screen or more (at least 3 rows) into the
  scrollback, a small glass down-arrow button shows in the pane's bottom trailing corner, and goes
  within a row of the bottom (`JumpToBottomRule`). A tap only returns to the newest line (no
  keyboard, no focus). The arrow takes the cursor's color once output arrived below. None during
  a selection or pinch, or while the program takes drags (mouse tracking, the alternate screen).
- **Horizontal swipe**: next or previous pane, only for a drag at least twice as sideways as
  vertical that doesn't catch moving scrollback. Past the last pane it goes on to the session's
  next tab and before the first to the previous, wrapping (`TabNav.step`, `TabNav.wrapped`). A tab
  with one pane or with its splits laid out goes straight to the tab beside; a session with one
  tab bumps. The panes' area slides the swipe's way (crossfade with Reduce Motion), with the pane
  swipe's haptic. A paging tab shows its first pane going forward and its last going back, on the
  phone only: the Mac hears only the tab change. A tab with a float on screen, and the float
  sheet, keep to their own panes, bumping at either end. A swipe on the title bar is Next or
  Previous Tab, no wrap.
- **Two-finger tap**: zoom the pane (phone-only zoom, `PhoneState`).
- **Long press**: select a word (haptic, loupe), drag to extend; on release copy (copy-on-select,
  shimmer, confirming haptic), handles, and the edit menu. Double tap selects a word, triple tap
  a line. Mouse or trackpad drags select directly. The menu's items and the rest:
  [selection.md](selection.md).
- **Pinch** sets the text size in every state (`TerminalPinch`). The text scales under the
  fingers; on release the size is stored (`Prefs.fontSize`) and applied, and fit claims one new
  grid. On a pane resized elsewhere it also fits the pane here, as the chip does. Mirror draws the
  server's grid at the new size, still scaled to the width. No pinch starts during a selection
  drag. The canvas never zooms.
- **Split borders** on the unfolded Duo are draggable (`SplitGeometry`), with a detent at 50%; in
  book mode the border on the crease has no handle ([duo-layout.md](duo-layout.md), Book mode).
  A border drag only resizes, once on release: no pane becomes active, the keyboard stays. The
  border's touch area (44 pt) reaches over the panes beside it, as the sidebar's edge does; there
  a pane's taps and drags wait for the grip, which starts only on a drag across the strip
  (`HandleStrips`). Taps, long presses and drags along the strip are the pane's.
- A tab shows its splits as the Mac lays them out while every pane keeps 40×8 cells
  (`SplitGeometry.legible`); otherwise one pane at a time, with dots in the title bar and sideways
  swipes between panes.
- Resizing or toggling the sidebar changes the tab's frame once (on release, or after the slide),
  never per frame, so fit claims one new size ([duo-layout.md](duo-layout.md)).
- A width change (fold, unfold, rotation, resize) claims the new size and nothing else: the
  engine reflows as the server does, so nothing is read again.
- `TerminalHostPool` keeps each pane's `TerminalHost` alive while a fold swaps the view tree; the
  new `PaneView` takes the host over, so stream, screen and keyboard focus carry over. It also
  keeps the panes that left the screen last (Parking). `AppModel` owns the one pool, so a pane has
  one host, one stream and one fit claim whatever root shows it, and its terminal is still there
  when the system builds the scene anew.
- What a window has over its panes is `WindowPanes`, owned by its root: the agent board and the
  drawer over them, the vertical bar's Hide Keyboard, and which of them is in front. The keyboard
  the palette owes one is the window's (`WindowModel.owedKeyboard`). A host becomes a window's as
  that window's container takes it (`WindowPanes.take`), and leaves behind what lay over it before.
- With several windows a pane is live in one of them. A pane of a window that isn't in use has no
  focus, takes no keyboard and stops repeating a held key (`otherWindowInUse`); one of a window off
  the screen doesn't draw or claim (`windowAway`). [architecture.md](architecture.md), Several windows.

## Input

Every byte goes through `TerminalStream.send`. The rules follow from the server's
`com.superlogical.terminal.write` (API revision 14): one argument, `data`, a string; no sequence
number or idempotency key; and the server doesn't order block methods ("wait for the first
call's response before you send the second").

- **One request at a time, in order.** Typed text and key-bound server calls
  (`perform(action:)` → `client.action`, `forward(key:)` → `client.key`) share one queue. Text
  typed while a request is out goes together as the next write. An action waits for the text
  typed before it, and text after it waits for the action, at most 1.5 s (a Lua action can run
  for seconds). `sendOnce` and a report of its own are writes: what is typed behind one waits for
  its answer, however long that takes, as Rex doesn't order writes. Whatever it waited for
  first (`first`, a held question let go), an item passes the one gate right before its request (The
  catch-up fence).
- **Text leaves in the turn it is its turn.** Its write is handed to the control socket at once
  (`StreamLink.start`, `RexControl.start`), before `send` returns when no request is out: no task
  first, and nothing can change between its turn and its request. The item is marked in flight
  before the hand-off; its answer comes later through the same `finished` as every request. A
  key-bound server call and `sendOnce` start in a task, and so does text on a link that can't take
  it now (no connection, a simulated delay, a missing method; `call` then says why it never left).
  All of those go through the gate again right before they leave.
- **Long text goes as several writes.** A request over the server's `limits.max_message_bytes`
  would close the control connection with 1009 (docs/rex-protocol.md, Message size). Text at the
  queue's front that one write can't carry (a paste) gives up its first piece and the rest stays
  first; each piece leaves once the previous was answered, and keys typed meanwhile join the rest
  (`TerminalStream.cutFront`). A write carries at most 64 KiB, request included, whatever the
  limit, so the control connection's pings never wait long behind one (`URLSessionWebSocketTask`
  sends a message whole, in one frame). Cuts fall between grapheme clusters (never inside an
  emoji, a flag, a letter with its accents or CR LF); a single cluster too long for a write is
  cut between scalars (`WriteChunks`). Only the last piece acknowledges its input for predicted
  echo. A connection lost mid-paste drops the rest, as for any write.
- **Held while offline.** Without a control connection nothing is sent; what is typed waits behind
  the fence, 10 s at most (15 s on cellular). When `RexControl` is back in that time it goes out in order
  once the stream has caught up, only over the screen it was typed at (The catch-up fence); otherwise it is
  dropped with the fence's notice.
- **Nothing leaves behind the fence.** The queue is not pumped while the fence is up.
- **Never sent twice.** A request that fails:
  - never left this client (no connection, or the socket didn't take it; `RexError.neverSent`):
    it stays first in the queue and is judged as what is typed offline. Only on the same client, and only
    if no fence came and went since (`TerminalStream.goesAgain`): else it is dropped with the fence's notice. If the
    connection still stands, the data socket is asked and the fence shows until it has answered;
  - was refused by the server (the pane closed): dropped;
  - was sent and the connection broke before the answer: nobody knows whether it ran. Sending
    `rm x⏎` again could run it twice, worse than a visible lost keystroke. It is dropped with
    everything queued behind it (typed assuming it arrived), with a notice ("The connection
    dropped while sending. Check the pane before typing that again."), what waits for the fence
    included, so a Return never goes without its line. Only a lost focus report takes nothing along:
    it leaves nothing half typed.
  A message of Compose is never joined with other text, and what fails for one of its writes
  ends all of it, also when that write never left (Compose, One fate). When a part of it had
  arrived, what was queued behind it is dropped too: a Return there would run the half line. So it
  is when nothing of the message arrived: the Return would run what stood there before it. The loss
  is counted (`InputStamp.losses`, `InputActivity.typed`), so a message being saved and an answer
  from the watch or a notification see it. `dropQueue` does both for every way the queue is
  emptied, before anyone is told; a focus report alone is no input. A message that had begun to leave says
  so last, so its warning stays on screen.
- **`stop()` and `park()` drop the queue**: a closed or left pane must not get old keys when
  opened again. So does a tab's move, with the fence's notice, as the pane stays on screen. `restart()` leaves it to the fence, whose new snapshot drops it.
- **UTF-8 only.** `data` is a JSON string, so invalid UTF-8 can't be typed. `send` drops such a
  call whole and returns false rather than type U+FFFD. In practice that is a legacy X10 mouse
  report beyond column 95 (the column is one raw byte ≥ 128). The mouse encoder uses the format
  the program asked for; programs that track wide screens ask for SGR (1006) or UTF-8 (1005).
- **Pixel reports are in the pane's pixels on the server.** A program that asked for SGR-Pixels
  (mode 1016) divides a report by the cell size it was told: the server pane's (8 x 16 on Rex),
  not the phone's. The stream keeps the newest one Rex sends (`TerminalStream.cellPixels`, from
  `terminal.size` and each `resize`), and the touch's place in cells, fractions included, is
  scaled to it (`PanePixelMap`), at any zoom and in any split. While the server doesn't say (an
  older server, or 0), the report is an SGR cell report. The phone never sends a cell size in
  `terminal.resize`: that would change how the program sizes images, on the Mac too.

Before the stream, on the main thread, the engine view keeps a shadow of the line being typed for
the keyboard (`GhosttyInputDocument`). `UITextInput` has the view tell the keyboard of a change
(`selectionWillChange` and `textWillChange` before, `textDidChange` and `selectionDidChange`
after), but only of a change the keyboard did not make:

- **The keyboard's own edits are not told**: `insertText`, `deleteBackward`, marked text
  (`setMarkedText`, `unmarkText`), a replacement the view makes (`replace(_:withText:)`) and the
  keyboard's selection (`selectedTextRange`). Each leaves the shadow as the keyboard expects. To
  iOS a told change is an outside edit: the keyboard drops its input state, which ends dictation
  after about a word, and spends about 20 ms per key on the did-change calls. A stock text view
  never tells the keyboard of its own edits either.
- **Dropped text** (`TerminalStream.onInputDropped`: the fence, a dropped queue, a write refused or
  lost with the connection, a stream stopped or parked). What the program's line holds of the text
  so far is then unknown, so the shadow marks all of it lost (`GhosttyInputDocument.loseSent`): no
  Backspace, arrow or retyping is sent for it again. The text itself and a composition stay and
  the keyboard is not told, so dictation and an input method go on. A correction that touches lost
  text is refused and resets the shadow; dictation's next guess is typed whole, so a guess that had
  arrived in part before the drop shows twice; the Delete key sends one Backspace, as with an empty
  shadow.
- **Told, before any send**: a reset of the shadow (Return after typed text, a line past 4096
  units, the key bar's other keys, raw sends, a paste, Compose's message, hardware keys encoded
  here, taps), a replacement the view refuses (it sends nothing; Typing aids, below), the key
  bar's printable keys (the app typed them into the shadow; Typing aids, below), and the
  space-bar trackpad's caret.
- **One plain key** (`GhosttyPlainInsertion`) is sent at once, in the same turn as its
  `insertText`: text that is one character (an emoji or wide character counts as one), typed at
  the program's cursor with nothing selected, no composition before or after it, not dictated,
  and leaving the shadow within its 4096 units. A hardware key that types and a letter after
  the key bar's one-shot ctrl or alt are plain keys too. Anything else is checked first (the
  line's limit, an edit away from the program's cursor), then sent the same way.
- **Dictated** text is what `insertDictationResult` brings, what comes while the input mode's
  `textInputMode?.primaryLanguage` is `dictation` (read once per mode, again after the mode
  changes or the keyboard comes or goes; a phone keeps its own language there while dictating),
  and, for revisions, text that came whole (next).
- **Text that came whole** (`GhosttyInputDocument.isRevision`). As the user speaks, iOS replaces
  its last guess with a longer one through `replace(_:withText:)`, first looking for the last
  guess in the text. If a refused revision left the old guess there, iOS cancels ("Could not find
  the last hypothesis … Canceling dictation"), after a word or two. No public call says that
  dictation is on, so the shadow keeps where its text came from: more than one character in one
  insertion, or a made replacement, came whole; keys did not. The record follows the text through
  edits and goes with it (deleted, sent, reset). These replacements are revisions, always made:
  - of nothing (an empty range): the text is new;
  - of a range that holds text that came whole and no word typed key by key. A guess can grow by
    pieces of one character, which look like keys: spaces, a letter or digit that starts a word,
    marks that end one. A key typed onto a word that came whole makes it a typed word;
  - of one character alone, such a first guess: a digit, or a letter that grows into several
    words (`I` to `I think`). The keyboard corrects neither way.

  What this cannot tell apart: a swiped word, a suggestion or a text shortcut also came whole, so
  the keyboard may correct it even in a path. And a one-letter first guess that touches a code
  mark, is on a `!` line or is in a shell under an agent's keyboard is taken for a key while it
  grows into one longer word (`I` to `It`): that revision is refused and dictation ends.
- Every send goes the same way: the fence holds or drops it, a guess is drawn (Predicted echo)
  before it is queued, and an idle queue hands the write to the socket in the same turn, so a
  key is on the wire before `insertText` returns.

**Typing aids: corrections in an agent's prompt.** A terminal takes what is typed as is, so the
system keyboard's aids are off, except while an agent is the program in front, where people type
prose (`TypingAids`). Nothing to set.

| Trait | Agent | Everything else |
| --- | --- | --- |
| Autocorrection, spell checking | on | off |
| Capitals at a sentence's start | off | off |
| Smart quotes, smart dashes, smart insert and delete, inline predictions | off | off |

- **Which panes.** The foreground program is an agent (`AgentKind.fromProgram`), or, while `ssh`,
  `mosh` or a program the server can't name is in front, the agent's own OSC 7501 record says so.
  A shell in front is never one, whatever an agent left behind, and a title never counts (it
  outlives the agent; over `ssh` before its record arrives the pane types raw). A shell command
  the agent runs (`!ls` in Claude Code) runs under it, so the agent stays in front. The rule runs
  only when the program in front or the record changes (`TypingAidsWatch`), never per key.
- **Why only agents.** In a shell, editor or pager a correction is another command (`ls` →
  `last`, `npm` → `mom`).
- **Why no capitals.** The shadow is empty after every Return, so every line's first letter would
  be capitalized: `y` at an agent's question, a `j` in vim mode. Autocorrection still capitalizes
  `i` and names.
- **When the keyboard changes.** Either aid brings the suggestion bar (27 pt). Changed under a
  keyboard that is up (`reloadInputViews`), the keyboard snaps 27 pt through a frame without the
  key bar, moving the bar and resizing the panes on the computer. So the keyboard reads a pane's
  aids only as it comes up (from no keyboard, or from a hardware keyboard's quiet hold). A pane
  that takes the keyboard from another keeps that keyboard's aids, so switching between an agent
  and a shell moves nothing.
- **Until then the pane's own want holds corrections back.** A shell pane under an agent's
  keyboard makes no correction (the bar may still show one); an agent pane under a shell's
  keyboard corrects nothing until the keyboard next comes up.
- **How a correction is sent.** The keyboard replaces the word with `replace(_:withText:)` as the
  space, punctuation or Return after it comes, before that key's `insertText`: the word's
  Backspaces and the new word go as one write, then the key. A tapped suggestion and the period
  shortcut (double space) come the same way. No revert bubble (the view draws no underline); the
  bar shows the typed word in quotes, and a Backspace into the word offers it back.
- **Not corrected** (`TypingAids.keepsTyped`), whatever the keyboard offered: a word touching a
  code mark (`/`, `\`, `.`, `@`, `-`, `_`, `~`, `:`, `=`, `$`, `#`, a backtick, `*`, `<`, `>`,
  `|`; the keyboard would make `src/compnent.tsx`'s `tsx` `tax`), a word with digits or symbols,
  a line starting with `!` (a command for the agent), and text the shadow no longer holds (reset
  since the keyboard read it; its place is unknown). Nothing is sent and the keyboard is told the
  text changed, so it rereads. Revisions of text that came whole, as dictation's does, are
  made (above). A plain word (`npm`, `ls` alone)
  is the keyboard's call: the bar offers the correction first, and tapping the typed word keeps
  it. The key bar's printable keys (`/`, `-`, `~`, `|`) are shadow text, not a reset, so the
  keyboard sees `src/` before the next word.
- **The other gates apply.** A correction is a multi-character write: predicted echo takes it as a
  boundary at a shell's prompt and guesses it in an agent's field, and the fence holds or drops it
  whole.
- **Hardware keyboards** type through the same text system. iOS corrects their keys only under its
  own Hardware Keyboard setting, through `replace(_:withText:)` and the same rules.

Around that:

- Paste goes through the engine's `pasteText`, so programs that asked for bracketed paste get it.
  The keyboard's suggestion of what was just copied (on its bar, where the bar shows) is the
  system's Paste action, not text: the view takes `paste(_:)` and pastes as the Paste key does.
- **Key bar** (`KeyBar`): three glass capsules above the keyboard.
  - **Left, fixed:** ⌘ opens the command palette (`RexCommand.goTo(.commands)`, as
    `client.palette.toggle`); ✎ opens or closes Compose (below), with a pill while open; the
    attach key (paperclip) opens the attach menu where the pane's computer takes files (Files).
    In a pane that isn't a shell the Actions key (a list) has that place (Actions of a pane).
  - **Middle:** the keys arranged in Settings → Keyboard (`KeyBarSetup`, below), then Shift-Return
    (⇧⏎, when shown) and Return, pinned past a hairline. They scroll sideways when they don't fit
    and fade over 18 pt at an edge with more keys past it; the fade's mask changes only when which
    edges fade changes. On a wide window (Duo unfolded, iPad) the capsule shows more keys and,
    when all fit, hugs them.
  - **Right, fixed:** the arrows key (✥, a trackpad) and the hide key. Beside the Duo's vertical
    bar the hide key is that bar's Hide Keyboard ([duo-layout.md](duo-layout.md), Key bar).
  - ctrl, option, shift and cmd: tap for one key, double-tap to lock. Shift applies to bar keys:
    ⇧⇥ is Shift-Tab; ⇧ with an arrow, Home, End, PgUp, PgDn, Delete or a function key is that
    key's shift chord (`KeyInput.bytes`); ⇧ Return is Shift-Return; a letter becomes its capital.
    The system keyboard has its own shift; a one-shot shift ends with any key.
  - Bytes are in `KeyBar.bytes(for:appCursor:)`: Backspace sends DEL (0x7f), Delete `CSI 3 ~`.
    Keys send on release; a sideways drag scrolls the middle capsule and cancels the key.
  - Keys are at least 40 pt wide, 2 pt apart, in capsules 6 pt apart and 6 pt from the sides.
  - Room for one key: the scrolling keys always keep at least 40 pt, or all their width when
    fewer (`KeyBarPlacement.tightening`). A bar short of that (a 375 pt iPhone with the attach
    key) takes it, in order, from the spaces between and beside the capsules (6 to 4 pt), then
    Shift-Return's margins (down to a 44 pt key), then the spaces down to 2 pt. No key gets
    narrower. A bar with the room (390 pt and up, the Duo, an iPad) gives up nothing. Below any
    iPhone's width (320 pt) with the attach key, the fixed keys stay whole and the scrolling keys
    get what is left.
- **Actions of a pane** (`PaneBlockActions`): what a pane of another creator (the file browser, a
  viewer, a plugin) can do, by its author's titles: the key bar's Actions key, Actions ▸ in the
  pane menu, and rows in the palette. The list is the creator's own
  ([rex-protocol.md](rex-protocol.md), Actions of a block), by category, 60 rows at most in a menu.
  The key shows only while there are any. Close isn't listed: Close Pane does it. A pick runs on
  this pane by its id, through its input queue, behind the keys typed before it. It never goes as a
  typed key, which would act on whatever has the selection on the Mac by then.
  What such a pane copies (Copy Path) reaches the phone's clipboard only as the result of the action
  the person just ran in it from the menu, the palette or a bound key (`RunCopy`): one copy, from
  the moment the request leaves (10 s at most without an answer) to 1 s after the answer. The pane
  must be the front one with nothing over it; the menu or palette the action was picked in may still
  be closing. Any other copy is dropped and none is kept for later, so one made by a key typed into
  the pane's own program stays on the computer.
- **Key bar setup** (`KeyBarSetup`, Settings → Keyboard): the middle capsule in three sections, in
  an order the user drags: **Primary** (esc, ctrl, option, shift, tab, then Shift-Tab and Command,
  hidden at first), **Shortcut Groups** and **Editing** (Backspace and Paste, then Delete, Home,
  End, Page Up, Page Down and the four arrows, hidden at first). A tap shows or hides a key, a
  drag moves it within its section; Reset Layout restores. Shift-Return is Editing's last row,
  shown at first: a tap shows or hides it, but it doesn't move, since it is pinned beside Return
  (Key bar Return, below).
  - Built-in groups: **Characters** (`~ | / - \ _ $ * . .. ? & :` and `1 2 3` for an agent's
    numbered menus), **Shortcuts** (^C ^D ^Z ^L ^R ^A ^E ^U ^W ^K, each named for what it does)
    and **Function Keys** (F1–F12). A group in the bar is one key opening a menu of its turned-on
    shortcuts; expanded, each is a key. Inside a group a tap toggles a shortcut and a drag
    reorders. Add Shortcut makes one: a label and either text, sent exactly as written (new lines
    included), or a key with ctrl, option and shift. Reset restores one group, Reset Shortcut
    Groups all.
  - The first setup is for agents: esc, ctrl, option, shift, tab, Characters expanded with
    `~ | / -`, Backspace, Paste.
  - A shortcut a bar key also sends (a character, a control letter, a function key, a plain named
    key) goes through that key's path with the bar's modifiers and cmd; other text is written as
    is, and another key as its chord with the bar's ctrl, option and shift added (`KeyStroke.bytes`,
    `pane.send_key`'s encoding). All through `TerminalStream.send` and the fence.
  - Stored in `Prefs` as versioned JSON (`keyBarSetup`), normalized on read: a missing key, section
    or group is added hidden, an unknown one dropped. Shift-Return is stored as Editing's last key;
    only its `shown` counts (`showsShiftReturn`).
  - Version 2 added Shift-Return (`KeyBarSetup.addingShiftReturn`): an older setup gets the key
    shown, nothing else changes, and `Prefs.upgradeKeyBarSetup` saves it as version 2 at once so a
    key the user hides stays hidden. A setup saved by a newer version is left as is.
  - Older installs stored a layout (`KeyBarLayout`, `Prefs.migrateKeyBar`). Once, the picked layout
    (Agents, Shell or Vim), a key list the removed editor saved (matched to its layout, or taken as
    is), or, on an install that ran with no choice saved, Agents, becomes a setup with the same
    keys (`KeyBarSetup.migrating`). Each key goes to its section in order; sections come in the
    order they first appear; characters and control keys become their group's shortcuts (group
    shown and expanded, the layout's ones on and first); a key no group has becomes its own
    shortcut. ✥, attach and Return have fixed places; Shift-Return is added shown. Only a fresh
    install starts on the first setup.

    | Layout | Primary | Shortcut Groups (expanded) | Editing |
    |---|---|---|---|
    | Agents | esc ⇧⇥ ⇥ ctrl cmd | Characters `/ 1 2 3`, Shortcuts ^C | ↑ ↓ Paste |
    | Shell | esc ⇥ ⇧⇥ ctrl option cmd | Shortcuts ^R ^C, Characters `\| ~ / -` | ↑ ↓ ← → Paste |
    | Vim | esc ctrl cmd | Characters `: / $ ~`, Shortcuts ^D ^U ^R ^W | PgUp PgDn Paste |

    Agents and Vim order their sections Primary, Shortcut Groups, Editing; Shell (arrows before
    its control keys) Primary, Editing, Shortcut Groups.
- **Key bar trackpad** (✥) takes a drag as the space bar's trackpad does on the iOS keyboard
  (`TrackpadEngage`). Nothing scrolls under it, so 10 pt of travel in any direction engages it,
  as does a still hold of 0.3 s (within 10 pt). Engaging plays the step tick and draws a
  cursor-colored ring; one arrow per 14 pt across or 18 pt up or down, from where the finger
  rested at the hold, or from touch-down for a drag. A tap sends nothing.
- **Key bar repeat**: arrows and PgUp/PgDn repeat while held, and stop once the finger moves more
  than 10 pt from touch-down or off the key (`RepeatSlop`). The release sends a tap's bytes if
  nothing repeated yet.
- **Keyboard room**: the root keeps clear of the keyboard's last reported frame
  ([duo-layout.md](duo-layout.md), Keyboard room) and, with the keyboard up, of the key bar's own
  top. The keyboard is sometimes reported last without its accessory (after an input-mode switch,
  ES/EN or emoji, or when a sheet, menu or the palette hands it back), which would put the typed
  line behind the bar. So the bar reports itself when it enters or leaves a window, is shown or
  hidden, or moves by a point or more (`KeyBar.frameChanged`), and `KeyboardInsetReader` reads its
  frame live and pads by the larger of the two (`KeyboardInset.padding(…keyBar:…)`). Only while
  the keyboard is shown or showing, and only for a bar in a window of this scene that the
  keyboard's top reaches and that sits above the root's bottom: hiding, the palette's or find's
  keyboard (no key bar) and a bar beside the root (Split View, the Duo's other side) leave the
  keyboard's frame in charge. An iPad's floating keyboard takes no room, but its key bar stays
  docked at the window's bottom, and the root keeps clear of it (`KeyboardInset.floats`). The
  padding is measured again 0.3 s after the keyboard's last frame change and on each input-mode
  change, unanimated and only if changed; the palette's hold (`PadHold`) ends with a fresh
  measure, not the kept value.
- **Key bar Return**: pinned at the end of the middle capsule past a hairline, in every setup (not
  part of it), so it never scrolls away. A tap sends CR, ESC CR with alt, CR with ctrl (Ctrl-M),
  and with cmd the `cmd+enter` binding; it never repeats. Held half a second (`KeyCap.holdDelay`,
  medium haptic) it sends Shift-Return through the engine's encoder as a hardware Shift-Return:
  `CSI 27;2;13~`, or `CSI 13;2u` under the Kitty protocol, which agents such as Claude Code take as
  a new line without sending; with cmd it runs `shift+cmd+enter`. VoiceOver offers it as the
  "Shift-Return" action.
- **Key bar Shift-Return** (⇧⏎, "Shift-Return" to VoiceOver): when shown, pinned right before
  Return past the same hairline; the scrolling keys get one key less. A tap sends what the held
  Return sends (`KeyBar.shiftReturn`). It never repeats; held, it is a slow tap.
- While an input method composes, Return (tap or hold) and ⇧⏎ type the composition as it stands
  and send nothing else, as the system keyboard's return does: sending Return would drop text not
  yet at the program. Under the agent board no bar key sends.
- **Key bar cmd**: ⌘ for the next key, as on a Mac keyboard; that key is never typed. A bar key
  (`KeyInput.press(barKey:mods:)`) or a key typed on the system keyboard (the engine view's
  `commandModifier` hands it to `commandKeyHook`; `KeyInput.press(typing:mods:)`) becomes the press
  a hardware keyboard reports for it, with ⌘, the bar's ctrl and alt, and shift where the US key
  needs it (`D`, `?`, `|`). `TerminalHost.keyBarShortcut` runs it through the hardware lookup
  (`KeymapStore.resolve(press:)`) and the same `perform`, so app commands, `pane.send_key`,
  `perform(action:)` and `forward(key:)` behave as for ⌘ on a keyboard. An unbound chord sends
  nothing and plays an error haptic. A held arrow or a trackpad drag runs the binding once, then
  again only if it repeats on a hardware keyboard.
- **Hardware keyboard**: the engine view's `keyHook` sees each press first. `KeymapStore` matches
  it against Rex's keymap (`KeyChord` spellings like `shift+cmd+d` or `cmd+[Digit1]`), and
  `AppAction` turns the binding into an app command, a key to send (`KeyInput.bytes`), a server
  action or a forwarded key. Unbound keys go to the engine's key encoder.
- A press is matched in tiers (`KeyInput.chordTiers`): what the key types and its position, then
  the character typed with shift (on a Spanish or German keyboard `/` is shift+7, so `cmd+/`
  arrives as shift+cmd+7), then the key's US name when what it types can't be spelled (`ñ`). A
  later tier never takes a key from a binding that names an earlier one.
- Option on a hardware keyboard is Alt (Meta) unless the layout needs it. If Option makes a
  printable ASCII character other than the key's own (`@ [ ] { } | \ ~ #`), that character is
  typed. Otherwise, on an English layout Option is always Alt, dead keys included. On other
  layouts a letter or digit key is Alt unless Option makes it a dead key, which composes (German
  and French Option+N, Space gives `~`); any other key types the layout's character.
  Option+Space, Option+Return, Option+Delete and Control+Option are always Alt. The layout's
  language comes from the keyboard's input mode.
- **Who has the keyboard** (`KeyboardFocusPolicy`): with a hardware keyboard the active pane's
  terminal is first responder, as on a Mac, and takes it back when it comes free (pane switch,
  fold, a text field done, the app active again). Never from a text field, under a sheet, or
  after the key bar's hide key. Without a hardware keyboard a pane only keeps what it had.
  What a cover took it gets back as the cover goes; if the app is not in front then (left as a
  sheet closes), when it is in front again, however long that is.
- The keymap's app commands are also menu shortcuts (`AppShortcutCommands`), so ⌘/ and the rest
  work with no terminal first responder (no tab open, keyboard put away). `AppDelegate`
  replaces the system's Settings item, whose ⌘, would open the Settings app before the keymap
  sees it (SwiftUI's own way to replace it does nothing on iOS 27).

## Compose

The key bar's ✎ opens Compose for the pane: a glass card above the bar's capsules, with a grab
handle, a plain iOS text field, + at bottom left and ↑ (Send) at bottom right (`ComposeCard`,
`TerminalHost+Compose.swift`). For writing a whole message the iOS way: autocorrect, capitals,
selection, dictation and editing are the system's. Smart quotes and dashes are off, so commands
and paths stay as typed. Only a tap on ✎ opens it.

- **Empty text** says where the message goes (`ComposePlaceholder`): "Message", the agent by the
  name it goes by or else the program in front, and the pane's folder with home as ~ ("Message
  Claude Code ~/pteron"). Read when compose opens and when the field takes the keyboard.
- **Send** (↑, or ⌘Return on a hardware keyboard), enabled while the field has text, writes the
  message through the pane's one input queue (`TerminalStream.send`) as the program takes a paste:
  bracketed (`ESC [200~ … ESC [201~`) when it asked for bracketed paste (agents and modern shells
  do), so it arrives whole and the following Return is a Return; plain text otherwise. Return (CR)
  goes as its own write after the message's write was answered
  (`TerminalStream.send(_:thenAlone:still:ended:)`), so a program reading a quick burst as a paste
  can't swallow it. Single-line text to a shell without bracketed paste is the text and CR. A
  message with a line end to a program without bracketed paste would run each line, so it is asked
  about first, as such a paste is (`PasteConfirmation`). An input method's composition is committed
  first. Emoji, CJK and long text go as their UTF-8 bytes, in one write up to 64 KiB (Input). The
  text is sent as typed, whatever the program shows (a permission prompt, a menu).
- **Not yet.** While an early picture shows, the stream isn't live, the catch-up fence is up or the computer
  isn't connected, ↑ is off as it is while files upload, ⌘Return does nothing, and VoiceOver says
  "Reconnecting…" (`TerminalHost.composeWaits`). ↑ comes on by itself with the live screen; nothing is ever sent because
  it did. In a pane that closed it is off too ("This pane closed."). Send asks the same as it runs, before
  it touches the message: ↑ can still be on for a moment after the connection to the computer went, and a tap
  then says that nothing was sent, and the draft stays.
- **On disk first.** The message is written with the drafts before it goes (docs/architecture.md,
  Drafts), which takes some milliseconds. The pane takes no key meanwhile (`GhosttyTerminalView.saving`),
  as it would overtake the message; what is typed in the field is the next draft, and Compose stays
  open for it. The sample computer's messages are never written and go at once.
- **The catch-up fence** applies as to any key when it goes up between the tap and the write: the message
  waits with what was typed around it, and goes only over the screen it was sent at. The text is one write
  and the Return the next.
- **One fate.** The text, in as many writes as it takes, and its Return are one message, and the
  stream says once what became of it (`TerminalStream.Delivery`):
  - nothing of it arrived (dropped by the fence or with the queue before it left, or its first
    write refused): it is the pane's draft again and compose reopens with it, never sent by
    itself. Where something newer is in the field by then, the message waits behind it
    (`ComposeSlot.unsent`) and comes back once the field is empty;
  - the connection broke before an answer: nobody knows whether it ran. It is the draft
    again, or waits behind one, and Compose says over it that it may be in the pane already
    (`ComposeDraft.maybeTyped`), until it is sent or emptied. Compose doesn't open for it: the notice
    says to check the pane;
  - a piece arrived and a later one was refused or dropped: nothing further of it goes, above all
    not the Return, which would answer whatever is on screen. It comes back in the same way, and the notice
    says that only a part was sent (the fence's "Nothing was sent" is left out).
- **One moment.** `TerminalHost.stampNow` notes at the tap what the message is meant for: how many
  fences went up, the connection, whether the stream stopped or parked, and how often input was lost or
  arrived in part (`InputStamp`), with the program in front. The stamp is compared after a question, after the disk, and in the turn each write
  would leave, the Return too. When it changed nothing more leaves, and the message is a draft
  again. So a Send without a connection is refused at once: the text stays in the field. A paste
  that was asked about (Paste, Insert Path) is a message without a Return, under the same stamp,
  and a path goes only while the program still takes it in the form it was made in. It is kept nowhere,
  so a notice always says that it didn't go. While a message is being saved nothing else is typed in
  its pane: `InputActivity.expects` is the one question, asked by the watch and notifications, an
  action's late answer and the palette (`TerminalHost.perform`), a paste, a click or a wheel turn, a port's
  Restart, a folder's paths, and an upload before the computer is told that its last file is whole. A message that is saved while an earlier one arrives in part doesn't go either, and
  the notice about the earlier one stays. A program that
  shows another prompt while its question is up isn't noticed: the alert takes the keyboard, which
  changes the pane's size, so the screens can't be compared.
- **One program.** A message goes to the program the person saw in front at the tap (its process
  and name, `FrontProgram`) and to no other. It is looked at again, by the newest word of it, in the
  turn each write of the message would leave (`TerminalStream.send(_:thenAlone:still:…)`), however
  long it waited behind other input or the fence. When another is there, nothing leaves, the message
  is the draft again and a notice says so. Paths go only while the app is connected and has read
  what is in front since (`programsKnown`); text alone goes over the screen it was typed at before that.
- **After a send** the field is empty and compose closes exactly as ✎ closes it: the terminal
  takes the keyboard back in the same key bar, no flicker, and the panes get one resize back to
  the keyboard-up grid. A send waiting for a paste confirmation closes compose only once it goes;
  declined, compose stays open with the draft.
- **Keyboard focus.** Opening compose gives the field the keyboard inside the key bar on screen,
  as find's accessory field does: the field gets the terminal's input view and the key bar as its
  accessory, so the keyboard doesn't go down or up. Closing gives it back the same way. While
  compose is open, whenever the pane's terminal takes the keyboard (a tap, the pane becoming
  active, a cover going), the field takes it back once the bar is shown (`refocusComposeSoon`).
  Every path that puts the keyboard away or hands it on (the hide key, Hide Keyboard in the
  vertical bar, a sheet, menu or agent board over the pane, another pane becoming active, find
  opening) first hands it to the terminal (`yieldComposeToTerminal`). Another pane takes the
  keyboard from a compose field as from a terminal (`KeyboardFocusPolicy.Holder.composeField`);
  app shortcuts don't run from it, as from any text field.
- **Text size.** The field's text follows the system's, up to 40 pt (28 pt in a short window), and
  the card is taller only above the default size, by what its lines need (`ComposeCard.height`).
- **One keyboard height.** The field's keyboard has the suggestion bar (27 pt). While compose is
  open the terminal brings the keyboard up with the same aids (`TypingAids.prose`,
  `GhosttyTerminalView.composeOpen`), and a terminal taking the keyboard from the field keeps them
  until it next comes up (Typing aids), so handing it between the two never changes its height.
  The terminal's corrections still follow its own program.
- **Bar keys while the field has the keyboard.** A key that types text (a character, a text
  shortcut, with shift its capital), Backspace, and Paste with text on the pasteboard edit the
  message. Every other key goes to the pane: esc, tab, the arrows, Return, a control shortcut. A
  keyboard key typed with the bar's ctrl, option or cmd on goes to the pane too (ctrl then c
  interrupts).
- **+** opens the attach menu (Files). The server types the files' paths into the pane, so they
  arrive before the message that follows them. Its last row is **Recent Messages…** while there are
  any; + then shows also where the pane takes no files. The key bar's attach key never has the row.
- **Recent Messages** is a sheet: **Kept**, then **Recent**, two lines a row. A tap closes it and adds
  the message at the end of the draft of the pane whose + was tapped (Adding to a draft): nothing
  written is replaced, and nothing is sent. A swipe has Keep or Don't Keep, and Delete; Clear Recent
  asks first and leaves the kept ones.
  - **What is listed** (`MessageLog`): the text of a message from Compose, without its files, once all
    of it arrived (`Delivery.delivered`): never one that came back, may not have run, or went in
    part. The last 20 for 7 days, and 30 kept ones without an end; the same text again moves its row
    up. Over 16 KB is left out.
  - **Only to an agent** (`MessageRule`, `ServerConnection.agentInFront`): the program in front is
    an agent by its own name, and it and the pane's statuses were read or heard on this connection
    with nothing missed since. A title or a status alone never counts: an earlier agent may have
    left it. An agent that waits must say for what, and not for a sign-in. The program must have
    asked for bracketed paste, which no password prompt does.
  - **Asked at Send and before every write** (`SentNote`), one that is tried again too: all of that
    holds, for the same process and record (`FrontAgent`). One that was excluded once stays so.
  - **Asked of the server once it arrived** (`isStillInFront`): the pane may show a shell before the
    events say that the agent ended, so `terminal.process` is read, after the delivery. It must name
    the same process, and between Send and its answer nothing may have cast doubt (`FrontDoubts`): a
    dropped event, a gap, a new connection, a trip to the background, another program in front, a
    question for a sign-in. The statuses are those the events brought by then. This is the one call
    a sent message costs, only for one that passed so far, and nothing waits for it. In doubt, or
    without an answer, the message isn't listed.
  - **A new pane** is read when its view arrives, whatever events came first: what isn't known
    isn't listed. A status read of it that failed is asked once more (`loadNewMeta`). An event during a read of a pane leaves its statuses known: its own records are
    the event's, the others the answer's (`applyMeta`).
- **A reply from a finished agent's notification** that isn't known to be sent is a draft here, behind one
  that is there already, and ✎ shows it as any draft. A tap on the notification that says so opens the
  pane with Compose. One that may have arrived has a line over it that says so ([notifications.md](notifications.md), Replying from a notification).
- **Open until closed.** Compose stays open for its pane across tab and pane switches until a
  send, ✎ or the handle closes it. Each pane has its own (`ComposeSlot`), open or not, with its
  draft, kept outside the pane's view and on disk, so a parked or evicted pane keeps it and so
  does an app that was closed (docs/architecture.md, Drafts). After a launch compose is closed. A
  draft goes with its pane's session or computer; a pane closing, a connection dropping, a new screen or
  a resize does nothing to it, nor to the cursor in the field.
- **A draft waiting in a closed compose** shows as ✎ in the accent color (VoiceOver: "Draft").
  Nothing is drawn on the pane.
- **Files in a draft** show as one capsule between + and ↑: `shot.png` or `3 files`, how far their
  upload is, then ✕ (Remove; a menu of names when there are several). The one-row card shows a
  paperclip with their number instead, with the same as a menu. While compose is open and the
  computer is online, `DraftUploader` prepares each file as any file sent from here (`ImagePrep`,
  the copies stay in the drafts' folder), then uploads it through an fs block of its own into a new
  folder under `/tmp`, one file at a time, with no notice and without keeping + busy. ↑ is off
  until every file is there. Nothing is ever sent because an upload ended.
  - **What waits for a tap**, on the capsule: `Try Again` after a failure; `Send with Location…` for
    an image whose location couldn't be removed, which isn't uploaded before the answer;
    `Upload 31 MB on Cellular` above 25 MB; and `Insert shot.png` where the computer has no fs
    block for it (Windows, another host's pane, an older Rex): that sends the file as + does, which
    types its path into the pane. Not with ssh, tmux or a container in front: a notice says so. The
    file is a message of its own: on disk before its upload starts (On disk first), which it does
    only in a connected pane that is as it was at the tap (One moment), and tried once. The program is looked
    at again until the turn that would tell the computer that the file is whole (`FileUploader`,
    `mayFinish`): only that makes it type. The upload may take minutes, so by then the program alone counts,
    not the stamp. The file is back in the draft when nothing was typed, and a draft of its own that
    says so when that isn't known.
  - **Send** writes the text, an empty line, then one path a line, escaped for a shell and as it is
    elsewhere (`PathInsert`), with no space at the end. With ssh, tmux or a container in front, or
    on Windows, nothing is sent: a notice offers Copy Path and the draft stays. A program that
    didn't ask for text is asked about first.
  - An upload older than 12 hours is made again, because the computer cleans `/tmp`. The copy here
    goes once the message has left. Limits: 10 files a draft, 200 MB for all drafts.
- **Adding to a draft.** Whatever isn't the person's own typing goes through `ComposeIntake.add`,
  which only ever adds at the end, after a blank line (`DraftInsert`), and never sends. The field
  on screen is edited in place, so undo and what an input method is composing stay
  (`composeAppend`). It can open compose with the keyboard (`showCompose`); for a pane that isn't
  on screen, compose is open and the keyboard is owed when the pane is. What is shared from another
  app comes in this way too ([architecture.md](architecture.md), Share to Pteron).
- **A draft for one agent.** Comments from Changes ([changes.md](changes.md)), and a reply from a
  notification that wasn't sent, are for the agent they
  were made for (`ComposeDraft.recipient`) until the field is empty. Send checks that it is in front,
  before a paste is asked about, after it, and in the turn each write leaves (One program). If it
  isn't, or that isn't known, nothing is sent, the draft stays, and the notice offers Copy.
- **New Task** puts its message here until the agent has it ([new-task.md](new-task.md)): the draft
  then goes, unless it was edited, and never while compose is open (`ComposeSlot.wasDelivered`).
- **Closing.** A send, ✎ again, or the handle dragged down. The handle is a 30 pt strip across the
  card's top (the compact card too), under the field's top edge but not under + or ↑
  (`ComposeDrag`). A drag starting there that goes down more than sideways is the handle's,
  however slow: the movement since touch-down decides and velocity only breaks a tie, because
  UIKit begins a pan only after about 10 pt and counts from there. A drag lower in the field is
  the field's; the field's scrolling waits for the handle's drag to fail. Released past 32 pt or
  on a flick down (700 pt/s), compose closes as ✎ closes it, draft kept; short of that the card
  settles back in 0.18 s. The card follows the finger; with Reduce Motion it stays put. VoiceOver:
  "Close Compose" (the handle), the field (labeled by its empty text), "Attach", "Send".
- **Size.** 112 pt, or one 52 pt row (+, field, ↑) under a short window. When Compose opens with a
  text, or something is added to it, the card takes the height that text needs, up to four lines
  (three with large text), so what was added shows. Typing never changes it: longer text scrolls
  inside, so writing resizes nothing. The key bar grows by the card and 8 pt, so the
  keyboard's frame includes the card: the root keeps clear of it (Keyboard room) and a fitted
  pane's last rows sit above it. Opening or closing changes that height once: the bar's height is
  flexible, and the responder showing it reloads its input views (`KeyBar.onHeightChange`). The
  panes end at the card's top, title bar unmoved. While Compose is open the card stays, as the key
  bar alone does, so a fitted grid fits above it; the room under the card is the keyboard's and
  is given back (`EnvironmentValues.composeRoom`, `PaneLayout.restCanvas`). Opening sends one
  resize to a grid the card's rows shorter, closing one back; the cover keeps the newest rows and
  the cursor above the card (Fit and mirror). With the keyboard down the card is down and the grid
  full. Where the card would leave fewer than three rows (`PaneLayout.composeMinRows`: a phone on
  its side with large text) the panes still end at its top but the grid keeps its size, covered
  as by the keyboard: a grid that short would show next to nothing on the Mac too. The agent
  board's software-keyboard test measures the card out (`TentModel.Input.softwareKeyboard`), so
  Compose over a hardware keyboard's key bar is still the key bar alone.
- **Postures.** The card spans the width the key bar's capsules may use: inside the safe area and
  short of the Duo's vertical bar. With a hardware keyboard the card and the bar show on their own
  at the bottom.

## Predicted echo

On a slow link a typed character shows at once, before the program's echo comes back, as mosh
does. Nothing sent changes: the guess is drawn over the grid, never written to the terminal, and
the program's output always wins. On a fast link there is no predictor and the key path is the
one without it.

**When it is on.** `EchoGate` (RexKit, one per server: its panes share one control connection)
keeps a smoothed round trip (α 1/8) of the `terminal.write` calls typing already makes, from the
write leaving to its answer. Nothing is sent to measure.

| Change | When |
| --- | --- |
| off → on | 5 samples since the last reset, and the smoothed round trip over 60 ms or two writes of 250 ms within 10 s. One spike does not turn it on. |
| on → slow | Over 80 ms, or a drawn guess still unconfirmed 300 ms after it was typed. |
| slow → on | 50 ms or less, the last 10 samples each under 250 ms. |
| → off | 40 ms or less with no spike in the last 10 samples. |
| reset to off | A new control connection, a change of route (`RexControl.observeRoute`). Every guess goes too. |

A pane shows more at once; it shows less (slow → on, → off) only once nothing is pending, so the
look never changes mid-word (`EchoPaneLevel`). 80 and 50 ms are mosh's marks; 60 and 40 are not
(mosh starts at 30) because the off path must cover a nearby computer on Wi-Fi, where an echo
lands within a few frames anyway.

**Where a key may be a guess.** At a shell's prompt, and in the main message field of Claude Code
and Codex (the next section). At a prompt every gate must agree:

- The stream classifies every input call (`EchoInputClassifier`): one printable ASCII byte or one
  Backspace can be a guess; everything else (Enter, control keys, escape sequences, a paste, a
  modified key, several characters, a report, an action) is a boundary that ends the line.
- The pane's gate on the main thread (`EchoHostGate`): a shell is in front
  (`EchoForeground.shells`), no agent runs in the pane (`BlockMeta.agentKind`), the fence is down,
  no composition, no selection, Find closed, the view at the bottom. Anything else makes the key
  a boundary. A pane whose program is unknown guesses nothing.
- The predictor on the feed queue (`EchoPredictor`), against the grid: the primary screen, the
  cursor visible, room ahead on the row.
- Proof that the program echoes. With OSC 133 marks, the prompt's `B` mark of the line being
  typed. Without them the line's first key is tracked, not drawn; once echoed, the tty's state is
  read (`terminal.input_mode`, one call per line, slow links only), and the rest of the line is
  drawn only if echo and canonical mode are both off with a local shell in front: a line editor
  reading a line. Echo off with canonical on is a password reader. Echo on proves nothing: it is
  the tty's resting state or a script reading keys, and echo can go off at any moment. No reading
  is asked when the program in front could prove nothing. Over `ssh` the reading describes the
  local client, so an `ssh` pane predicts only with OSC 133 marks from the remote shell.

So a password prompt (`sudo`, `read -s`), an editor, a pager, any other agent's input box and any
other program on the alternate screen draw no guess, typed ahead or not.

**In an agent's field.** `EchoHostGate` gives a key a place (`EchoPlace`): `.prompt`, or
`.field(agent)` when Claude Code or Codex is in front. In a field the rules differ:

- **Only finished screens count.** These programs put all their output in synchronized updates. A
  screen is finished when an update has ended and no other has begun (`EchoUpdates`). A program that
  uses none gets no guesses, and neither does a screen the app showed because an update took over 1 s.
- **Two proofs.** `AgentPrompt.mainField` finds the program's main field with the cursor at the end
  of its text, by the same rules that allow a reply to clear it: a question, a list, a side
  conversation or another agent's field is none. An empty field too needs a footer that is known: a
  dialog has another, and Codex names vim's mode there, which gets no guesses. Claude Code names only
  INSERT, so a first key that turned it on proves nothing. Then the line's first key must show with the cursor
  behind it, also when the line has ended meanwhile. It is never drawn as a guess. While an empty
  field's hint still stands, the screen is from before the key and says nothing. The tty is not
  read. A line that starts with `/`, `!`, `#` or `?` is a command and gets no guesses, and an emptied
  field needs a new proof.
- **Only its own echo proves a line.** A key that is no guess may show long after its answer
  (`EchoPredictor.owed`). So a line starts only right behind the letter typed last, and never with a
  letter that was typed unguessed and is unanswered, or was answered or dropped in the last 10 s,
  whatever was shown since. What is no letter (Backspace, an arrow, history, a completion, a paste)
  counts as every letter, and so does what was typed before predictions came on: 10 s without a new
  line. Only a Return typed alone ends this sooner, when the field had text, nothing else on its way
  could take that away, and the field is seen empty after the Return's answer. A focus report is no
  key: it ends the line, as with any input the predictor doesn't know, but stands in no later line's
  way, and a pane that was told nothing else was not typed into. The first proof is the opening text whole, as it
  was typed: a part of a swiped word, or what later keys made of it, proves nothing, and neither does
  a screen that looks as it did before the line.
- **The cursor** (`EchoFieldProgram`). Codex shows the terminal's cursor. Claude Code hides it and
  paints an inverse cell: that cell is covered and one like it is drawn after the last guess, so one
  cursor is on screen at any time. If the cursor is neither, or stands on text or would, nothing is
  drawn.
- **Words count too.** What the system keyboard types in one write (a swiped word, a correction: up
  to 64 bytes, Backspaces and then ASCII) is guessed and proven as a whole. `TerminalStream.send` is
  told so (`edit`); a paste stays a boundary whatever it holds.
- **Screens and answers come on two connections**, and either may be some 100 ms behind the other. A
  screen ahead of the answers confirms the keys answered so far.
- **The field moves.** On each finished screen the line is found again by its text, its field's mark
  and the cursor; a line that ended may be up to 4 rows higher. If two rows match, or none, it goes.
- **Being wrong.** Contrary text hides the guesses at once. It counts as wrong only when everything
  typed on the line is answered, as it may be the work of a key still on its way, and 100 ms after both
  the last answer and the first such screen: Codex takes a fast word off the screen for up to 60 ms,
  and a screen may come long after its answer. A word the program moves to
  the next row takes its guesses along, and nothing is locked. The row's last 2 cells stay free.

A tap in a field moves no cursor by arrow keys.

**Confirming.** mosh's rules. A line being guessed is an epoch. It starts only once every earlier
input is answered and 50 ms have passed, so guesses never build on output still on its way. A key
is confirmed only from the screen after its own write's answer, in typing order, never from a
grid that looks like the state before it. Only contrary screen content removes guesses: the whole
epoch's overlay goes in the frame that first draws the proof, with no notice. After wrong guesses
(30% or fewer of the last 24 judged keys right) lines are tracked undrawn until 60% are right
again. A late echo removes nothing, nor does Enter: while the prompt is not open no new key is
drawn, but what is on screen stays until confirmed. Guesses go at once when the program leaves
their screen (the alternate screen, a hidden cursor). A program's synchronized-output hold keeps
the guesses of its start with its rows, and rows drawn before it ends have none in an agent's field;
the catch-up hold of a returning pane draws none. A guess
unconfirmed 1.5 s after its write's answer is cleared silently (counted as `vanished` if drawn).
A resize, a reset, a restored snapshot, a theme, dropped output, a lost write, the fence, a park,
a stop and a reconnect clear every guess.

**Not watched, not trusted.** A park or stop, a new control connection, a restored snapshot, a
terminal reset and dropped output mean the screen was not watched being written: another program
may be in front. The proof goes with the guesses (`EchoPredictor.unprove`): no earlier
`input_mode` reading or `133;B` counts. A pane back from the park guesses nothing until the shell
announces a new prompt or, without OSC 133, a new line's first key was echoed and the tty read
again. A resize keeps the proof.

**Nothing is kept of a pane that is gone.** The stream holds its observers weakly, the core's
event handler and the gate's closures hold the host weakly, and the host's watch on the gate
(`EchoGateWatch`) leaves the gate however the host goes: closed, evicted from the park, or its
computer removed.

**How a guess looks.** The glyph the program will draw: same font and atlas, the colour and bold
of the typed cell to its left, else the theme's foreground. No background over a blank cell, so a
prompt's own background shows; a cell holding a character a pending Backspace removes gets a mask
in that cell's background. The cursor is drawn after the last guess, in the terminal's cursor
style. While the link is slow every unconfirmed character, spaces too, has a solid underline in
its own colour at half strength (full with Increase Contrast), lost in the frame that draws the
program's character. Nothing animates. VoiceOver reads the grid: confirmed text only.

- A program's own underline (a syntax highlighter's path style) looks like an unconfirmed
  character. Accepted.
- With an underline cursor the cursor sits in the cell after the trail at full strength.
- A prompt tap that moves the cursor with arrow keys goes at once while guesses are drawn,
  counted from the cursor on screen (`EchoPromptClick`): the engine's count plus pending keys on
  text the program has, the columns to the cursor on a guessed cell. Its arrows queue behind the
  typed keys. On a wrapped input line or a row with a wide character it counts from the program's
  cursor. A pending key that doesn't land as guessed leaves the cursor off by that much.
- Known limit: prompt marks are forgotten for a new program in front at the next key, not when
  the computer reports the change.

**Threads.** The main thread only hands on what it learned (a key's kind and number, a write's
answer, a clear), in order with the bytes; the predictor and its overlay live on the feed queue
(docs/ghostty-engine.md, Predicted echo). The host listens to its stream (`inputObserver`,
`writeObserver`) only while its gate is on; when the gate turns off with nothing pending, the
predictor retires and the host stops listening.

**Limits.** ASCII and Backspace only: no IME text, emoji, cursor keys or completion. No guess in
a row's last cells, on a wrapped line's next row, or beside a right-hand prompt the line reaches.
An agent still running after its status record is gone is kept out only by the other gates. In an
agent's field a sentence typed without a pause shows at once up to its row's end; after that
nothing is guessed until everything typed is answered. A hardware keyboard gains little in Codex,
which asks for key releases: each is an escape sequence, and so a boundary.

**Measuring and testing.** `-predict never|always` (Debug only) forces the gate; `-echoTest`
reports `predictedMs` and the counters; the benchmark's `predict` scenario plays a recorded
typing session on a scripted link (docs/debug-args.md, docs/ghostty-engine.md, Measurements).
`predict-agent` plays a message typed to Claude Code. Recorded sessions of real shells and of both
agents (`PteronTests/Fixtures/echo`, from `scripts/record-echo-fixtures.py` and
`scripts/record-agent-fixtures.py`) run through the real core in `EchoScriptTests`.

## Find

Find in Pane, as on the Rex Mac app: type a needle, every match on screen is tinted, the current
one stands out, and Next and Previous step through the pane's screen and history.

- **Where it searches.** The pane's own terminal, with libghostty-vt's search
  (`GhosttyCore+Find.swift`; [ghostty-api-notes.md](ghostty-api-notes.md), Search). No server
  call: the phone holds the newest 10,000 lines, and an older match has no row to show. Matching
  is the library's: byte for byte, ASCII letters folded (no regex, no case option, as on the
  Mac). The needle is the field's first line, NFC, at most 1 KB (`FindQuery`). With the history at
  its cap and nothing found, the count says "No matches in recent history".
- **Opening.** ⌘F (the keymap's `client.find.open`), "Find…" in the pane menu's section above
  Close (key text from the keymap, `KeyLabel`, hidden when nothing runs it), "Find Selection" in
  the edit menu (a one-row selection of at most 200 bytes), or another client performing
  `client.find.open`. The field starts with the last needle used in any pane, selected.
- **Keys.** Return and ⌘G: next (older, `chevron.up`); ⇧Return and ⇧⌘G: previous (newer,
  `chevron.down`). With find closed ⌘G and ⇧⌘G do nothing. Escape with text gives the keyboard to
  the terminal; with none it closes. Return and Escape belong to an input method while it
  composes. While the field edits, only app commands and the find keys stay with the pane (an
  allowlist, `FindKeys`): ⌘V, ⌘A, arrows and Delete with any modifier edit the field. ⌘W closes the
  pane, as on the Mac.
- **Two bars, one model.** `FindAccessoryBar` sits in the keyboard's accessory slot (the key bar's
  height function, so the keyboard keeps its frame) and holds the keyboard while the system
  keyboard or the key bar shows. `FindOverlayBar` floats in the pane (bottom; top on the alternate
  screen, below the status chip) whenever the field isn't in the accessory slot, and holds the
  keyboard when the terminal held it quietly (after the hide key, with a hardware keyboard). No
  view moves between the keyboard's window and the pane.
- **The hand-over** (checked on the Duo). Terminal to field: the terminal shows the find bar in
  its accessory slot (`reloadInputViews`); once the bar is in the keyboard's window its field
  becomes first responder with the terminal's input views, and the key bar is the terminal's
  accessory again at once, without a reload. Field to terminal: the terminal takes the keyboard
  back as panes do; one more reload of the same views a turn later restores the 2 pt the window is
  otherwise off by. With the keyboard down (no hardware keyboard) it rises as for a tap.
  `FindHandover.shipped` is the one switch to the fallback (the floating field with an empty
  accessory of the key bar's height, `FindSpacer`).
- **No resize.** The keyboard's frame is the same before and after every hand-over (a rise and a
  fall when it was down). Fit's grid while the field holds a rising keyboard is the newest one
  asked for (`FitClaim.wanted`, the *fit hold*), taken before the keyboard moves and released at
  once when the field stops editing, find closes, the font, width or sizing changes, or the pane
  is lost. While another surface holds the layout (the Go To palette, `FitHoldDeferral`) the
  release waits until it clears. A layout that finds the claimed size while another request
  settles asks for it again, superseding it (Fit and mirror).
- **Tints.** Every match: the theme's yellow at 30%. The current one: opaque bright yellow, text
  black or white by contrast (at least 4.5:1 on every theme), on its first four rows. Drawn
  between the backgrounds and the cursor, so a block cursor and underlines stay on top
  ([ghostty-engine.md](ghostty-engine.md), From bytes to a frame).
- **Scrolling.** A step scrolls only when the match isn't in view, putting its first row a third
  of the way down (`.reveal`). The bottom bar's height counts like the keyboard's cover for the
  last rows (`setFindInset`) but never as reading: a drag under it doesn't hide the keyboard. The
  jump-to-bottom button sits above it. On the alternate screen under the hold the keyboard hides
  the program's bottom rows, and a match there lifts the grid until the next step.
- **Focus.** The pane's own field holding the keyboard counts as the pane holding it: no reclaim
  takes it. Another pane becoming active takes it (the bar stays open there). A sheet, menu or the
  agent board takes it as from the terminal and gives it back. A fold gives the floating field its
  keyboard back.
- **Compatibility.** Local only: no method, event or capability. Keys and label come from each
  pane's server keymap, and from `KeyDefaults` (⌘F, ⌘G, ⇧⌘G) where `client.keymap` fails (any
  revision). Copy-mode actions (`pane.copy_mode.*`) stay unbound on the phone.

## Files

A pane takes files as the Rex Mac app's terminal takes a dropped file: they are copied to the
pane's computer and the server types their paths into the pane as if pasted. Enter is never sent,
so it works in a shell and in an agent alike. Open brings a file the terminal names to the phone,
and the file browser lists the folders of the pane's computer. Wire rules:
[rex-protocol.md](rex-protocol.md), The fs block, Folders and Files.

- **Sending.** The attach key (paperclip) sits in the key bar's left capsule after ⌘ and ✎, so it
  never scrolls away; Compose's + opens the same menu. One short list, no titles, subtitles or
  switches: Paste Image or Paste File (when the clipboard has one), Photos, Camera (where the
  device has one) and Files, then, after a divider, "Files on <computer>" with Browse Files… and
  Insert Path… (Browse). The send's progress and result name where the files go: the agent
  working in the pane (OSC 7501), else the computer ("Sent Photo… to Claude"). The same rows are
  under Attach in the pane menu right after Share (subtitle "or 📎 on the key bar"), for a pane
  whose keyboard is down (`AttachMenuItem`, from `PaneFiles.sections`). Close Pane and Close Tab
  stay last.
  - Paste, the paste key, ⌘V and the edit menu's Paste paste text whenever the clipboard has
    text; they send an image or files only from a clipboard with no text at all
    (`ClipboardChoice`). The edit menu also offers Paste Image (Paste File for copied files)
    whenever the clipboard has one and the host takes uploads, even with text; deciding checks
    the clipboard's types only, and the content is read when the row is picked.
  - The palette finds Insert Photo…, Insert File…, Browse Files… and Insert Path… by image, photo,
    picture, screenshot, attach, upload, file and send.
  - Images, movies and files dragged in from another app can be dropped on a pane (`PaneDrop`);
    a drag of text or a link is refused (never sent as a `.txt`), and the app's own drags, such
    as a selection, are left alone. Nothing is sent without one of these actions.
- **One batch.** One action's files go as one `upload_begin` batch, a single file included, one
  file at a time, each with a ticket asked for just before its connection (`FileUploader`,
  RexKit). The server types all the paths together, in order, escaped, once the last file
  arrived. A notice shows progress with Cancel, then the result. A connection lost before the
  last file went out whole resends the batch from the start under a new ID, at most twice (the
  server deleted the aborted batch and can't resume). Once the last file's end has gone out the
  server may type at any moment, so nothing is resent and Cancel no longer applies; a lost
  confirmation then says to check the pane.
- **Cancel** cuts off the file on its way; the server deletes the batch's earlier files and types
  nothing. Between files, when the server may hold finished files and nothing is on its way, the
  next file is reserved and cut off at once to the same effect (`FileUploader.abort`).
- **Try Again** owns the files its notice would send (`SendHold`): a tap hands them to the new send, and
  a notice that goes untapped removes the copies and ends the picker's access.
- **Folders and several items** (`SendRoute`, `FileSender.sendTree`). Where the pane's computer
  has an fs block (Rex at revision 24, the pane on the computer's own host, not Windows), a
  folder, two or more items, or a file over 100 MiB go as one archive in one stream; a single
  file goes as above. Files offers folders beside files and reads what is picked in place, under
  its security scope, so a large folder is never copied first; a dropped or pasted folder is the
  system's copy. Without an fs block the picker offers files only and a dropped folder is refused
  ("Couldn't read what was dropped.").
  - **Where they land.** A new folder, `/tmp/pteron-<12 hex>` (mode 0700), made by the upload, so
    nothing there is ever replaced and no question is needed. The server places the archive only
    once all of it arrived: a cancel, lost stream or refused archive leaves nothing. The folder
    stays until the computer clears `/tmp`.
  - **The paths.** The server types nothing for an fs upload: once it confirms, the app writes the
    items' absolute paths into the pane as Insert Path does (`PathInsert`: escaped for a shell,
    as is for an agent, "Insert anyway?" for another program), with a space and never Enter.
    Where Insert isn't offered (ssh and the like in front), or while a message from Compose is being
    saved, nothing is written, and the notice
    offers Copy Path.
  - **Before it goes.** The walk counting `roots`, `entries` and `size` runs off the main thread,
    with "Preparing …" and Cancel; a file-provider item is read through a file coordinator first,
    which downloads a cloud-only folder. Links are never followed: a link inside a chosen folder
    goes as a link when its target is relative and stays inside that folder; any other link, a
    chosen link, and sockets or FIFOs are left out, and the result says how many. The cellular
    question covers the whole archive. Too little room on the computer (Rex wants the size and
    2 GiB to spare) is said before anything goes.
  - **On the way.** The archive is read and framed as it goes, at most 64 KiB at a time, off the
    main thread; the main thread takes a pacing turn per 128 KiB (`UploadPacer`, same rate and
    window as single files) and shows whole percents. A file that changes size while read stops
    the send ("… changed while it was read"); a lost stream starts over, at most twice; after the
    end has gone out a lost confirmation says to check the pane.
  - **While the server places it.** The server takes the archive far faster than it writes the
    entries (about 210 a second on an M-series Mac) and shows no sign of that work
    (rex-protocol.md, The fs block). So the confirmation wait scales with the plan
    (`FsUploader.confirmWait`: 60 s, plus 50 ms an entry and 8 MiB of content a second, a server
    ten times slower than probed), and the percent is the lesser of bytes sent and entries likely
    placed at 200 a second (`FsUploader.shown`), stopping at 99% until the server confirms.
    Cancel applies throughout. Out of background time the send stops ("stopped in the
    background", Try Again), and the fs block's close leaves nothing.
  - **Cancel frees the sender at once.** `FsUploader.cancel` ends the send wherever it waits (the
    start's answer, the handshake, the pause before a retry, the stream, the confirmation), says
    "Didn't send what." and lets the next send start on a block of its own while the cancelled
    one's block closes behind it. Whatever that task does later (a late start answer, whose ticket
    is never used; a late data connection, which is closed; the close's end) shows nothing and
    types no path. After the end has gone out, closing the data connection doesn't stop the
    server's placing but the fs block's close does, leaving nothing; only a server that finished
    before the close leaves the whole folder in `/tmp/pteron-<12 hex>`, with no path typed. The
    next send's progress replaces the note.
  - **The fs block.** One per transfer, made in the pane's session (`session.new_block`) and
    closed when the transfer ends; detached, in no view. Rex never removes one, so each is
    remembered (`TreeBlocks`) and the next sync closes any a killed app left, as the ports' sweep
    does for tunnels.
- **Pacing** (`UploadPacer`, RexKit). A socket's send returns once the system has the bytes, so an
  unpaced file fills the uplink queue at once and the control connection's pings, calls and keys
  wait behind it, past every wake ping's 2.5 s. So messages go at a rate set from the control
  connection's ping round trip, as LEDBAT does: the queue the upload adds is kept near 100 ms, and
  messages shrink to about 100 ms of the rate (at least 8 KiB). On a fast network the rate climbs
  past what the link takes within a few round trips. On top, a window: at most 256 KiB handed to
  the socket beyond what an answered control ping vouches for, so the network never gets a
  burst. On an iPhone a burst queues inside the Tailscale extension, which iOS kills past about
  50 MB, losing the tunnel for 30 to 60 s (tailscale/tailscale#17967). The upload's own socket
  can't confirm bytes (Rex answers a ping there only after the file ended). The pacing ping
  (`RexControl.paceProbe`) is its own ping and only measures: no pong within the pong deadline
  (10 s, 20 s on cellular) is a slow sample and halves the rate; it never drops the host. In the
  background or on a lost connection its wait ends with no sample. No control connection, or no
  answer in 5 s, leaves the rate alone in charge: never a stall.
- **Where files land**: the server's uploads folder, readable by the shell and any agent in the
  pane, deleted when the pane closes (rex-protocol.md, Files, Landing folder).
- **Names** (`UploadName`). One path component, NFC, at most 200 bytes with the extension kept,
  without control characters, line separators, or characters that show nothing or turn the reading
  order (bidi marks, embeddings, overrides and isolates, the zero-width space). The share sheet
  shows and keeps the same names. The zero-width joiner and non-joiner stay (emoji,
  Persian). A nameless photo gets `Photo 2026-11-17 17.31.jpg`, a pasted image `Pasted Image …`.
- **Photos** (`ImagePrep`): fixed values for the agents that read them (Claude Code, Codex: JPEG,
  PNG, GIF, WebP, no HEIC) and for the tunnel. Photos, camera, pastes and drops are prepared
  alike, with no switch. A screenshot (a PNG, or EXIF "Screenshot") stays PNG at full size up to
  3,000 px on its long side, the most Claude takes once a conversation holds more than 20 images,
  so its text stays crisp. A photo becomes JPEG at 0.85, at most 2,048 px on its long side:
  Claude reads at most 2,576 px and 4,784 patches of 28 px, GPT-5.5 at most 2,048 px, so more
  pixels would be thrown away. HEIC, HEIF and every other still format are converted (PNG where
  there is transparency). A prepared image is about 5 MB at most (lower JPEG qualities, then a
  smaller PNG). Scaling uses ImageIO thumbnails off the main thread with the EXIF orientation
  applied; location and other metadata are always left out. A small upright JPEG or PNG is copied
  without decoding. It fails closed: each copy is checked for GPS, IPTC and XMP place names; one
  that can't be stripped is drawn again, and one that can't be drawn either is sent only after
  "Couldn't remove location. Send anyway?". Live Photos send the still; videos, moving GIFs and
  files picked in Files go as they are (Files sends a photo's exact bytes).
- **Limits.** Files up to 100 MiB (`too_large`); larger is refused before anything is sent. On an
  expensive network (cellular, a hotspot) a send over 25 MB asks first; a second send meanwhile
  is turned away with a notice. A send keeps running briefly in the background; cut off, its
  notice offers Try Again.
- **Typing during a send.** The server types the paths itself, outside the input queue, so keys
  typed while a batch is on its way land first. The app never sends keys for the paths; the
  progress notice is the cue to wait.
- **Support.** `upload_begin`, `download_begin` and `list_dir` are each known per host
  (`ServerConnection.fileSupport`; [rex-protocol.md](rex-protocol.md), Folders): two panes of one
  tab can differ when one is on a remote host with an older Rex. The attach key shows where the
  host takes uploads or lists folders. Sending rows, Paste Image, drops and the two insert keys
  need `upload_begin`; Open, Preview, Share and Save need `download_begin`; the browser and Insert
  Path need `list_dir`. Without a method its rows are absent, silently; a host with none shows no
  attach key.
- **Open.** When a small selection (at most 4 rows and about 1 KB, all in view, checked before
  its text is read) reads as a path (`PathGuess`: absolute, `~`, relative, or a name with an
  extension; shell escapes and quotes undone, `:line:column` dropped, a wrapped path joined), the
  edit menu offers Open. It downloads with `download_begin` (relative to the foreground process's
  directory) into the app's temporary folder, with progress in 1% steps and Cancel, up to 100 MB,
  writing off the main thread, and shows Quick Look (Share, Save to Files). The copy is deleted
  when Quick Look goes, so nothing is left when the pane closes or the app backgrounds. Not
  found, a folder, a device and an unreadable file each get a plain message.
- **Folder download.** With an fs block, a folder's long press in the browser also has Share… and
  Save to Files…. The folder comes as one archive (`FsDownloader`, RexKit; the path taken
  literally, never as a pattern), written into the app's `tmp/Incoming` as it arrives, off the
  main thread, in pieces of at most 64 KiB, never held whole; progress in whole percents with
  Cancel. Save to Files then moves it to the picked folder (moved, so a large folder needs its
  room on the phone once) and the share sheet gets it as a folder. The phone's room is checked
  first (the size and 200 MB to spare). Links are left out and said so; an entry with `..` or an
  absolute path stops the download as unsafe. A cancel, lost stream or early-ending archive
  deletes what arrived (no half folder) and offers Try Again where it can help.
  - **Cancel frees the browser at once.** The server answers `download_begin` only after walking
    the whole folder (seconds for a large one) and holds the fs block's `block.close` until then.
    So Cancel waits for neither: `FsDownloader.cancel` ends the download wherever it waits (the
    begin, the handshake, the archive), says "Didn't save name." and lets the next Save or Share
    start on a block of its own while the cancelled one's closes behind it. Whatever that task
    does later (the walk's late answer, by then `not_found` with no ticket; a late data
    connection, closed; the close's end) shows nothing and hands no sheet on. The next download's
    progress replaces the note.
- **Browse.** "Browse Files…" (the attach menu's "Files on <computer>", and the palette's commands
  with Insert Path…, Insert File… and Insert Photo…; [goto.md](goto.md)) opens a sheet over the
  pane at the folder the pane's program is in (`PaneBrowser`, `BrowserModel`): folders first,
  Finder's name order, hidden files out until "Show Hidden Files" in the title's menu (⇧⌘.),
  which also has the parent folders, Home and Copy Path.
  - A tap opens a folder or previews a file in Quick Look, by Open's download; a file with no
    extension that reads as text, up to 1 MB, shows as text (`TextHint`). A long press offers
    Preview, Insert Path, Copy Path, Share… and Save to Files…, which keep the file's own name.
  - The download's notice ("Saving name · 23%" with Cancel) and any error show on the browser,
    under its title and filter, not under the sheet (`noticeHost`;
    [notifications.md](notifications.md), Notices). It stays at 100% while the system's Share or
    Save sheet loads and goes once that sheet is in; Cancel meanwhile takes the sheet back and
    deletes the copy.
  - The filter matches anywhere in a name; one starting with `/` or `~` is a path, and Return goes
    there. A folder over 2,000 entries says "Showing the first N. Search to find others.", and its
    filter also asks the server for names starting with the text, 250 ms after the last key.
  - Each folder keeps its listing while the sheet is up; pull-down lists it again, as does a
    return from the background. Open on a selected folder path opens the browser there. Hardware
    keys: ↑ ↓ move, Return opens, Space previews, ⌘↑ goes up, ⌘↓ opens, Esc closes.
  - A listing is parsed, sorted and filtered off the main thread, newest request winning; the main
    thread only swaps rows in. Rows are a lazy stack identified by position, so a filter keystroke
    updates the rows on screen in place.
  - One line and at most one button for each state: an empty folder, "Only hidden files here."
    (Show Hidden Files), a folder Rex may not read (on macOS under Desktop, Documents or Downloads,
    with where to allow it) or that is gone (Go Up), a lost connection (Try Again; it relists by
    itself when the connection is back). If a reconnect lands on a server without `list_dir`, or
    the pane closes, the listing stays to read under a line, nothing in it opens or inserts, and
    nothing is sent.
- **Insert Path.** "Insert Path…" opens the browser in insert mode: a tap on a file writes its path
  into the pane and closes the sheet, the bottom button inserts the folder on screen, and "Recent"
  lists the last 8 paths inserted on that server and host. What is written, and whether, is
  decided by `PathInsert` from the foreground program's name and bracketed paste only, never from
  a title, a status record or a reported directory:
  - `ssh`, `mosh`, `tmux`, `screen`, a container tool and the like in front: Insert isn't offered,
    and the browser says whose files it shows (`ProcessNames.remoteWrappers`).
  - A shell (`sh bash zsh fish dash ksh mksh`): escaped for a shell (`ShellEscape`, RexKit: a
    backslash before each character a shell reads as syntax, every `~` but a leading `~/`, and a
    leading `=`). A macOS test reads escaped names back through zsh (plain, `extendedglob`,
    `equals`, `magicequalsubst`), bash, bash `--posix`, dash, ksh and sh, and fish where installed.
  - An agent by program name, or any program that asked for bracketed paste: the path as is.
  - Anything else: "htop isn't taking text. Insert anyway?", then the path as is.
  - The path is relative to the program's folder when under it (`./-x` for a name starting with a
    dash), `~/…` under home, absolute otherwise, then a space. Never Enter. A name with a control
    character or direction mark isn't inserted. Scalars go out as listed, unnormalized, through
    `TerminalHost.paste` (bracketed where asked). A Windows server has Browse only.
  - Known limits: a cursor inside an open quote gets the escaped text literally; under `sudo -s`,
    `~/` means root's home.
- **Keys.** The Mac's `pane.go_to_directory` (browse), `pane.insert_path`, `pane.insert_file` (the
  Files picker) and `pane.insert_photo` (the Photos picker) are declared with the Mac's titles and
  default keys (⌃⌘I for Insert Path; the others none, and the Mac's ⇧⌘G stays Find Previous
  here), so an init.lua binding does on the phone what it does on the Mac where the host has the
  method, and nothing elsewhere. They are pane actions (`AppAction.files`, `FilesCommand`): they
  run while a terminal has the keyboard, not from the find field.
- **The keyboard** goes back when the browser closes to whoever held it: the terminal shown or
  quiet, nobody, or the pane's find field (`KeyboardRecord`). With a hardware keyboard the sheet
  makes the key bar leave, as the Settings sheet does.
- **Temporary copies** live in the app's `tmp/Outgoing` and `tmp/Incoming` (downloaded folders
  too); a finished send or closed preview removes its own, and launch removes the rest.
- `-filesTest` drives all of this in the simulator, which can't tap through a picker
  ([debug-args.md](debug-args.md)). Debug builds log the SHA-256 of each file sent (`FILES_SENT`)
  and opened (`FILES_OPENED`), to check against the computer's copy.

## Share

A pane's output goes to the share sheet, as text or as an HTML file in the theme's colors
(`Features/Files/ShareOutput.swift`). Nothing new shows on a pane, and nothing runs until a Share
item is chosen.

- **Where.** "Share…" is last in the selection's edit menu, after Select All, on any non-empty
  selection: the selection as plain text, as Copy takes it. "Share ▸" sits in the pane menu after
  Find…: one submenu with Screen and All Output, then Screen with Colors and All Output with
  Colors (styled, below). Screen is the viewport as drawn (scrolled rows and rows under the
  keyboard included), one line per row. All Output is the screen and scrollback as the server
  holds it (the active screen for a full-screen program).
- **Sources.** The selection and the screen come from the pane's own terminal through the
  libghostty-vt formatter (`GhosttyCore.format(scope:emit:)`) in one `termLock` section, so only
  that pane's parsing waits. The selection is formatted at the tap, so clearing it a moment later
  changes nothing; the screen on a detached task. Both work offline and on any server. All Output
  asks the server: `terminal.format` (`text` with `trim` and `unwrap`, or `html`) with
  `max_bytes`, then `blob_read` with the same `id` until `eof` or `total` (rex-protocol.md,
  Share's All Output).
- **Chunks** (`ChunkSizer`). The first request is 64 KiB; each later one is sized to take about
  100 ms at the previous throughput, between 64 and 256 KiB. One request is out at a time, and
  before each the reader waits while any pane on that server has typed input on its way
  (`TerminalStream.hasPendingInput`, gathered in `RexControl.inputActivity`; observed, not
  polled). A stream leaves that count when it stops or goes. A dropped connection ends the wait,
  and the read checks the connection before and after it, so a drop with input queued ends the
  read at once. A keystroke's reply waits behind at most one chunk: about 100 ms, up to about
  250 ms at 2 Mbps. The reconnect `readScreen` uses 900 KB chunks.
- **Retry and connections.** A `not_found` mid-read (a concurrent `format` evicted the id, or it
  expired) restarts the read once with a new `format`. A second one, a lost connection, or a new
  connection (`connectionSerial`; the id belongs to the old one) ends the read, deletes its folder
  and shows "Couldn't read the output." with Try Again, or "The pane has closed." when it is gone.
  `method_not_found` ends it without Try Again and hides All Output on that connection.
- **Styled.** The document (`ShareHTML`) puts a Content Security Policy right after
  `<meta charset>` (`default-src 'none'; style-src 'unsafe-inline'; form-action 'none';
  base-uri 'none'`), the theme's 256 colors as `--vt-palette-N` custom properties marked
  `!important` (server HTML has no palette, and the local formatter's palette block loses to
  them), the theme's background and foreground over the wrapper's inline defaults, and Menlo
  (`ui-monospace`) over the wrapper's inline `monospace`, which iOS draws in Courier. Colors are
  `#rrggbb` from components clamped to 0...1. RGB colors programs set stay; a cell the server
  writes with an explicit hex of the computer's default colors keeps it. Inverse video comes as
  `filter: invert(100%)` on a run with no background, which would flip only the text to a color
  near the page's; such a run gets the theme's background, so both flip.
- **Links** (`LinkSanitizer`). Each `href` is decoded once as a browser does, tabs and line breaks
  removed, C0 controls and spaces trimmed at its ends, and kept only if it starts with `http:`,
  `https:` or `mailto:` in any case; otherwise the attribute goes and the text stays. The
  formatter escapes `<` and `>` in text and attributes, so a chunk holds back from its last `<`
  without a `>` and a split tag comes out whole. Non-ASCII URLs arrive as Latin-1 byte entities
  and stay so.
- **Forms and files.** Plain text up to 256 KiB goes as text; above that, and every styled share,
  as a file `<Tab title> <yyyy-MM-dd HH.mm>.txt|html` in its own folder under `tmp/Shared`,
  deleted when the sheet goes and swept at launch. Files are written off the main thread
  (`ShareFile`), styled ones through the link cleaning.
- **Limits.** All Output text over 32 MiB keeps the newest 32 MiB (`TextCap`): it reads from
  `total - 32 MiB`, drops the U+FFFD the server sends for each byte of a character the offset cut
  through, starts after the first line break (or at the first whole character) and begins with
  `[Earlier output not included: N MB]`. Styled output over 8 MiB is refused from the first
  reply's `total`, before reading on: "Too much output to share with colors." offers Share as
  Plain Text. Without a `total` in the first reply, the first `blob_read`'s total, else the bytes
  read so far, decide. On an expensive network a read over 25 MB asks first.
- **Progress** (`Notice` job lane). A read of more than one chunk shows "Reading the output · N%"
  with Cancel in the notice's job lane: a plain notice meanwhile shows its full time, then the
  progress and Cancel return, and a transfer's progress (`showProgress`) never replaces a plain
  notice that is up. One job at a time: a second share waits for the first to end or be
  cancelled. Cancel deletes the folder.
- **In the background.** An All Output read runs inside a `BackgroundTask`. When time runs out the
  read stops, the folder is deleted, the lane clears and no sheet follows; nothing resumes on
  return. A read that finishes in the background keeps its file and presents the sheet on return
  if the pane still exists.
- **Offline.** Selection and Screen work. All Output says "Needs a connection to the computer."
  and its rows stay, so the menu keeps its shape. Empty output or selection: "Nothing to share."
- **The sheet** comes from the topmost controller, always with a popover source (an iPad and
  `-simulateDuo` make it a popover): the edit menu's target for a selection, the pane's
  top-trailing corner under the title bar's menu, or the middle of the window's edge facing away
  from the system's vertical bar (`ShareAnchor`). It carries the tab's title as subject and
  header. The selection is formatted first and cleared once the sheet is up.
- **Compatibility.** Selection and Screen need no server method. All Output needs `format` and
  `blob_read` (both at revision 13 and below); its rows hide only when the pane's creator on its
  host is known to lack one, or a read on this connection found one missing.

## New tabs and splits

- New Tab and the four split actions open in the folder of the pane they start from
  (`State/PaneFolder.swift`): the active pane for New Tab, the split pane for a split, and for New
  Tab on a session (sidebar, tab overview) the current pane of its active tab (from a
  tab's own menu, of that tab). New Session opens
  in the home folder, and Move to New Tab's shell is only a placeholder.
- The folder is the running program's (`terminal.process`), asked at the tap. Never the reported
  `pwd`: over ssh it names a folder of another computer.
- The pane is settled at the tap. The answer is waited for 800 ms at most; without one the shell
  opens in the home folder, as it does for a pane of another host, a pane that is no shell, and a
  server whose shell takes no `cwd` ([rex-protocol.md](rex-protocol.md)).
- The tab or pane shown is the one whose id Rex returns (`window_id`, the first of `block_ids`),
  never "one that wasn't there before". Someone who went to another tab meanwhile (for a split,
  another pane too) stays there, and a request that hadn't left yet is sent with `focus: false`.
  The sidebar's New Tab leaves the phone's tab as it is and follows the same focus rule.

## Arrange

The Mac's pane commands, in the pane menu and on the keymap's keys
(`Features/Tab/PaneArrange.swift`, `PaneMenuItems.swift`, `State/ServerConnection+Panes.swift`).
Nothing new shows on a pane.

- **Where.** The pane menu's middle section is Find…, Share ▸, Attach ▸, Arrange ▸ and Ports, in
  that order. "Arrange ▸" shows on a tab with two or more panes: one submenu of inline titled
  sections, Swap With (the other panes), Move to Tab (the session's other tabs, then New Tab),
  Balance Splits, and Close Other Panes… in a destructive section of its own. Floating Windows is
  a separate pane-menu section while the tab has a float (Floating windows, below). No shortcut
  text and no `.keyboardShortcut`: the keymap stays the only key dispatch.
- **Names.** A pane is named by its label when someone gave one (on the Mac, from the CLI or a
  layout; not `shell` or `Block 89abcdef`), else its agent, else its program, else "Pane N" by
  place (`PaneName.menu`). Never its title, which an agent's spinner changes ten times a second:
  the names' parts live in their own per-block table (`ServerConnection.paneNames`), written only
  when the agent or program changes and read only by `PaneMenuItems`, so a spinning title
  rebuilds neither the menu nor the tab screen. Two panes of the same name say "Pane N" too. A
  tab is its label, else "Tab N", with the name of the pane a moved pane goes beside. Labels never
  become titles; there is no Rename Pane.
- **Which panes.** The tiled panes in reading order, then the floats' panes, front first, the
  minimized last. Every such list and count reads `PaneScope.arrangeable(window:)`.
- **Swap With** is `session.swap_blocks`. The pane on screen stays the one shown; with one pane at
  a time only the dots move. A minimized float's pane isn't listed: the swapped-in pane would
  vanish with it.
- **Move to Tab** is `session.move_block` beside the target tab's focused tiled pane (else its
  first), along its longer side, so a pane doesn't land in a floating layer while the tab has a
  tiled one; a tab of floats only takes it beside its focused (else front) float (`MoveAnchor`).
  When the call returns the session's view is read at once (`reloadView`, no 80 ms wait) and the
  target tab opens in the same update as the layout holding the pane, so its terminal, stream and
  fit claim carry over (well inside `scheduleStop`'s 0.5 s). If no view shows it there within 2 s
  the tab stays; if this tab is gone too, "Moved the pane to <tab>." with Open. A full target:
  "That tab can't take another pane."
- **Move to New Tab** (hidden for a tab's only pane): `session.new_window` with `focus: false` and
  no label, so the new tab's title follows its pane; then, in one turn and in order
  (`RexControl.callInOrder`), `move_block` beside the placeholder, `block.close` of the
  placeholder, and `move_window` right after this tab (left out from the last tab). A failed move
  is rolled back by the close (it empties the new tab), and the place call's `not_found` is
  expected; only the move's error shows. A suspend between the two steps leaves a tab with a
  fresh shell, visible and harmless. Nothing is resent after a reconnect.
- **Balance Splits** gives each pane in a row or column of same-direction splits the same share
  (`SplitBalance`: a split's weight is the sum of its sides' when they split the same way, else
  1), clamped to 0.05–0.95. Every changed split goes at once (`resize_pane` isn't ordered and sets
  one split outright), then one view read and at most one notice: each pane sees one layout change
  and sends one `terminal.resize`. Disabled when every split is within 0.005 of even.
- **Close Other Panes…** always asks: "Close 3 other panes?", adding "The agents running there
  stop, on the Mac too." when one runs. Panes and the agent check are taken at the tap; the dialog
  closes exactly those, in order in one turn, and a pane already gone is fine.
- **Keys** (the Mac's action names and titles): `pane.balance`, `pane.close_others`,
  `pane.move_to_tab` (a list of the tabs), `pane.move_to_new_tab`, `client.tab.move.backward` and
  `.forward` (the tab one place along). No default keys. `pane.rename` and `pane.move.<dir>` stay
  unbound and fall through. Where a command doesn't apply (one pane, the last tab) the key bumps.
- **Compatibility.** One check, `PaneArrange.isAvailable`, for the menu, the keys and the shortcut
  list: revision 13 or later (every method exists from 13), and no call on this connection found
  the command's method missing (`method_not_found`). A missing method hides only the commands
  using it, at once; the tap that found it shows the usual failure notice. Below 13 nothing shows,
  keys fall through and the pane menu has no Arrange. An open menu is a snapshot: each item checks
  again at the tap and bumps if the server can't.

## Floating windows

A tab's floating layers (Rex's floating panes, "floating windows" in the Mac's menus) are drawn
above its tiled panes where the Mac places them in a wide window, and one at a time in a sheet
over the tab in a narrow one. View-only: the phone raises, focuses, minimizes and shows them
again, never moves or resizes one (`Features/Tab/TabPresentation.swift`, `FloatLayout.swift`,
`FloatSheet.swift`, `State/ServerConnection+Floats.swift`).

- **No float, no change.** Only a tab with a floating window on screen has a `TabPresentation`.
  Every other tab, one with only minimized floats included, runs the split-or-page logic over its
  tiled panes, drawn exactly as a tab without floats.
- **One decision per body.** `TabPresentation.decide` is read by the canvas, the floats, the dots,
  the Waiting pill and Zoom. Book mode's sidebar collapse still asks about the tiled splits alone,
  with the sidebar collapsed: beside the sidebar they may show as pages under a float, and the
  float must not keep the sidebar open. Zoom (the phone's, a float's on the server, or before
  revision 21 any server zoom) gives pages: one pane at a time, tiled panes then floats' panes
  front first, minimized left out, with dots and swipes. From revision 21 a window has two zooms
  (docs/rex-protocol.md, Zoom): the tiled layer's zoomed pane is drawn alone in the tiled layer's
  place, behind the floats (wide) or under the float sheet (narrow), and stays while a float has
  focus. A narrow window gives the float sheet. A wide window draws floating windows when the
  tiled splits are legible and every float can be placed; else pages.
- **The float sheet** (narrow windows: folded, iPhone portrait, SE, half the inner screen;
  `FloatSheet`). A float is never one of the tab's pages there: the tiled panes show as in a
  narrow tab without floats (legible splits, else one at a time with title-bar dots counting tiled
  panes only), and one float at a time shows in a sheet over them, as Maps and Music do.
  - *One rule.* The sheet shows exactly while the tab's active pane is a drawn float's. Showing a
    float makes its pane active; going back to the tab makes the tiled pane under the sheet active
    again (`PhoneState.sheets` keeps which, and the size), on the phone only. Every path that
    points the phone at a pane (a tap, the Waiting pill, a link, the palette, a server focus on a
    float at open) shows or hides the sheet with it, and a hidden sheet's float never takes the
    keyboard (`ActivePane`).
  - *Sizes.* Large leaves about 15 % of the tab above it (24 pt at most while typing); Medium
    about 55 %. Compact height and a tab with no tiled pane have Large only, and a tab with no
    tiled pane can't hide it. Typing or a tap on the float lifts it to Large; Medium while typing
    puts the keyboard down.
  - *Look.* The canvas less 4 pt each side, top corners 12, the terminal's color with a stroke and
    soft shadow, running under the home indicator. A 36 pt grabber strip in the title bar's color:
    the handle, the shown pane's status and name (never its title), page dots when the float pages
    its panes, the floats' dots when there are several, and a 44 pt chevron back to the tab. No
    badge, nothing on the panes.
  - *Gestures, on the grabber only* (the panes keep theirs): up and down change the size, and a
    drag down past Medium goes back to the tab, by where the drag would coast; sideways shows the
    next or previous float, front first, no wrap; a tap switches Large and Medium. A drag picks
    its axis once, past 10 pt. A tap on the tab above goes back to it, with that pane active. A
    float whose splits keep 40 × 8 cells in the sheet shows them; else one pane at a time, walked
    by a sideways swipe on the pane. Next and Previous Pane walk the active pane's group (tiled or
    the float's), never across.
  - *The Mac.* A tap or the floats' menu raises as a tap does (`FloatTap`); a grabber swipe
    changes only the phone, unless the keyboard is up and typing goes there next. Going back to
    the tab sends nothing.
  - *No resize.* The sheet's panes claim their grid once, at Large with the keyboard down
    (`FloatSheet.Geometry.rest`). A size change moves the sheet by position only: at Medium the
    part below the screen counts as covered, as by the keyboard (`TerminalHost.setSheetCover`, set
    once the sheet rests), so the program's writing row stays in view and nothing is sent. The
    keyboard covers the sheet as any pane.
  - *Floats' control.* One glyph (`macwindow.on.rectangle`) with the count in the title bar (in tab
    mode, in the strip's slot beside the pane menu), and last in the vertical bar with the keyboard
    down when the sidebar navigates, only while the tab has a float to list. Its menu: the drawn
    floats front first (the shown one ticked), those minimized on the Mac (shown again there, then
    in the sheet), and Back to the Tab. Its own view, so tab mode's strip can host it.
  - *Motion.* The sheet slides up and between floats as pages do; Reduce Motion fades instead, a
    size change included. Only the shown float is in the view tree: the others park as off-screen
    panes do.
  - *VoiceOver.* The grabber is one adjustable element ("Floating window, <name>", "2 of 3"):
    swiping up or down shows another float; its actions switch the size and go back to the tab.
    The control says how many floating windows there are.
- **Where a float is drawn** (`FloatLayout.place`). Rex's rects are window fractions, mapped to
  the area the splits use (the canvas inset by 3 pt). A layer grows as one unit around its center
  until each of its panes keeps 40 × 8 cells, then stays inside the area. Across a vertical
  crease (`CreaseSettle`, book mode or not) it moves onto the page holding its center, narrowed if
  it must be; illegible there, the tab shows pages. The tiled layer under it is laid out exactly
  as without floats, a single pane across the fold included. A big enough float is drawn at the
  Mac's own rect.
- **Look.** Radius 8 and the split panes' stroke (1 pt, 1.5 pt active), over a backing of the
  terminal's color with one soft shadow (radius 12, y 4, black at 25 %, 35 % in Dark Mode) that
  takes no touches and never sits on the Metal view. No title strip, no buttons. A single tiled
  pane under floats keeps its 6 pt inset and radius 10. With no tiled pane left, the floats sit on
  the terminal's background.
- **View tree.** The floats are an overlay beside the tiled canvas, so one coming or going never
  rebuilds the panes below; panes keep their hosts by block, so a raise or a moved rect rebuilds
  nothing.
- **Taps** (`FloatTap`). A tap, long press, two-finger tap or pointer drag on a float makes its
  pane active. A float behind another is raised: `set_layer_state` with `focus`, then
  `focus_block` for the tapped pane when the layer holds several, in one turn. It shows in front
  at once and holds there until the server's view agrees, at most 1 s, on that connection only. A
  front float only takes focus; a front, focused one sends nothing. Without `set_layer_state` a
  tap focuses as on a tiled pane. A failed raise says nothing.
- **Active pane** (`ActivePane`). Never one in an undrawn float (minimized on the Mac, say): the
  next pane on screen takes the keyboard instead.
- **Floating Windows**, the pane menu's own section while the tab has a float
  (`FloatMenuSection`): Minimize (the active pane's float; hidden when it holds the tab's last
  panes on screen, which the server refuses), Minimize All when it does more than Minimize, and
  each minimized float by its first pane's name, which shows it again in front
  (`set_layer_state` normal with `focus`). In a narrow window the drawn floats not in the sheet
  are rows too, so the sheet stays in reach where the title bar steps aside. Keys:
  `pane.minimize_floating` and `pane.minimize_all_floating` ("Minimize Floating Window(s)", no
  default keys). Minimize All sends every drawn float's minimize in order in one turn, keeping the
  front one when no tiled pane is left; a refusal shows one notice.
- **Waiting agents.** The pill and the toasts count a drawn float as on screen, a minimized float
  or a page a swipe away as not. Jumping to an agent in a minimized float shows the float again
  first.
- **Fit.** A float claims the grid of the frame it is drawn at (grown or narrowed), as a split
  pane does, and in the sheet the sheet's grid at Large; one no longer drawn parks after 0.5 s
  (`scheduleStop`) and lets its claim go 10 s after it left (Parking). A claim resizes the float's
  pane only: the layer's bounds on the Mac stay.
- **Compatibility.** Drawing is data-driven: no `layers`, a null `layer_id` (an ID from the
  layer's first block, stable across raises) and an unknown kind (floating) or state (normal) all
  draw; a float without usable bounds is skipped. Minimize, the rows, the keys and the raise
  follow `PaneArrange.isAvailable` (revision 13 or later, and `set_layer_state` not found missing
  on this connection); without them floats still draw.

## Ports

A program in a local pane that listens on a TCP port (`npm run dev` on `localhost:5173`) opens on
the phone, in the app's own browser, through a Rex dial tunnel; servers bound to 127.0.0.1 only
work too. No port opens on the computer, and the phone listens on its own loopback only while the
page is up. Nothing shows on a pane. Each machine's sidebar header opens every such port of the
machine, so nobody scrolls a pane's history for a link (`State/ServerConnection+Ports.swift`,
`State/PortForward.swift`, `State/PortActions.swift`, `Features/Ports/`). Wire rules:
[rex-protocol.md](rex-protocol.md), Ports and dial tunnels.

- **Where.** The pane menu's last row in the section above Close: `localhost:5173` with the
  program under it for one web port, `Ports ▸` for several, nothing for none.
  - A tapped loopback link (`localhost`, `127.0.0.1`, `[::1]`, `0.0.0.0`, `[::]`) in a local pane
    opens through Rex: at once when a program in the pane listens on that port, else after "Open
    localhost:3000 from <computer>?" (not asked again when the link policy already asked).
    Debugger ports (9229, 9222, 9230) never open. Offline a notice says so; such a link never goes
    to Safari, which would reach the phone itself.
  - A link to a private address (10/8, 172.16/12, 192.168/16, 169.254/16, fd00::/8), such as
    `next dev`'s `Network: http://10.0.0.246:3000`, opens the same way (dialed at that address,
    named `localhost` in the browser) only when a program in the pane listens on that port;
    otherwise (another machine's address, an unknown port, no port list, offline) it goes to
    Safari, which reaches it on the same network.
  - Every other link, and every link on a server without tunnels or in a remote pane, opens as
    any link does.
- **No camera or microphone for a page.** `getUserMedia` fails in the page as if the person had
  said no, and iOS asks nothing (`PreviewBrowser.refusesCapture`, with the web view's delegate
  behind it). A file field still offers iOS's own Take Photo or Video: that is what the camera
  and microphone texts in the Info.plist name.
- **Never silent.** A page that can't open says why, once, in a calm notice, only after a tap:
  "Couldn't open localhost:3000: …" when the pane closed before its question could show, the app
  has no forward, the phone can't listen, the pane left the screen before the page came up, or
  the tunnel's request never reached the computer.
- **Ports.** After each sync every local terminal reads `terminal.ports` once per connection,
  panes on screen first, four calls at a time; then `ports_changed` (the whole list each time)
  keeps it, applied in the 150 ms metadata flush and written only when changed. Nothing polls:
  Rex watches ports itself. An event counts as the pane's read; a new pane's event that beats its
  view waits for the view; a dropped `ports_changed` reads the list again. On a new connection the
  old lists stay until read again, so nothing flickers on a reconnect; a failed read takes that
  pane's list. Web ports are all but debuggers, SSH, mail, DNS, databases, queues and caches, by
  number and by program (`PortRules`). The dial address is the program's loopback address;
  `0.0.0.0` dials 127.0.0.1 and `::` dials ::1.
- **Which ports show** (`PortProbe`, `PortProbeBook` in RexKit;
  `State/ServerConnection+PortProbe.swift`, `PortForward.probe`). A web port by `PortRules` may
  still be no web page: an editor plugin's WebSocket server (Claude Code's IDE link in nvim
  answers "Bad WebSocket upgrade request"), or a raw TCP service on an unknown port. So each one
  is asked once what it answers, and the Ports list, its count on the globe, the palette and the
  pane menu's row leave out only a port that gave positive evidence. A tapped link never looks at
  the probes: a link to a hidden port still opens, since the user asked. A typed address finds the
  shown rows, as the list does.
  - The question: a dial block of its own (same label, ledger and sweep as the browser's, no
    `client_address`), one data connection, `GET /` with `Host: localhost:<port>`, `Accept: */*`
    and `Connection: close`, no cookies. At most 4 KB of the reply, for at most 2 s, then the
    connection drops and the block closes. Nothing reaches a pane, nothing is kept or shown on
    failure, and the log has the verdict and reply size only, never content.
  - No web page, hidden: 426; a 400 whose headers or body say "upgrade" and "websocket" (any
    case); bytes that aren't HTTP (Redis's `-ERR`, an SSH banner, an HTTP/2 frame). A web server,
    shown: every other HTTP status, 401, 403, 404 and 500 included (a dev server's 404 at `/` is
    still one), and an HTTP/0.9 page. Unknown, shown: no reply (refused, empty close, timeout), a
    tunnel that couldn't be made, offline, and a TLS record (0x15 or 0x16 first: an HTTPS-only
    server such as `vite --https`; the browser opens `http://` only, but it keeps its row).
  - A verdict belongs to the process's port (pid, port, dial address), per computer, kept across
    reconnects while the lists stay: one port in two panes is asked once, and a dev server
    restarting under a new pid is asked again. It goes when no list holds that port for that pid.
    An answer for a port that went, or for an older ask, is dropped. Web and no-web are final;
    unknown is asked once more at the next new list of a pane holding the port (a read on a new
    connection or a `ports_changed`), so a server still starting isn't hidden or stuck. Nothing
    asks on a timer.
  - No jump. A new port is held (no list, no count) until its answer or 1.5 s, whichever comes
    first; then it shows unless the answer was no web page. One wake, set for the earliest hold,
    shows it; the globe counts shown rows only. A port replacing a shown row on the same port
    within a minute (a restart, Restart's own) isn't held. While probes can't run (offline, no
    tunnels) a new port shows at once and is asked at its next listing. After an update every
    port is new once at the first launch.
  - Cost. At most 2 asks at once per computer, only while it is online with tunnels and synced;
    the rest wait in order. Debugger and service ports are left out by `PortRules` and never
    dialed. The asks bypass `CallGate`, on cellular too: the dial tunnel is separate from the
    sync's calls, and each ask is one small request per new port. A test launch
    (`-autoOpen <label>`) asks only that session's ports.
- **A machine's ports** (`Features/Ports/MachinePorts.swift`, `PortsGroup.swift`; the UI is
  [sidebar.md](sidebar.md), Ports). The rows are `ServerConnection.portRows`: the web ports of the
  machine's local terminals in sidebar order, set only when they change. A port an agent holds
  itself (its sign-in or editor link) gets no row; a server an agent started does. A row is named
  by what runs, then its folder ("Next.js · anchor") (`PortNames`: a small table of known
  programs, else the program's name). A tap opens the page in the app, as the pane menu's row
  does. The palette lists the same ports as "Open localhost:3000 · Next.js" ([goto.md](goto.md)).
- **Stop** (`PortStop`, `PortActions`) types one Ctrl-C into the port's pane.
  - From Rex alone it is offered only when the port's holder is itself the pane's foreground
    process and the pane runs no agent: Rex names the foreground's parents, never the holder's, so
    a server started through a wrapper (`npm run dev`: `npm` in front, its child holds the port)
    can't be told from one beside the foreground.
  - Where the computer's Beacon names a port's process (**The Beacon**, below), a wrapped server
    gets Stop too: the pane's foreground process must be the holder, the leader of the holder's
    process group, or a parent of the holder in that group; the foreground group of the holder's
    terminal must be that group where the Beacon names it; and no process of the group may be an
    agent (`PortOwner.interruptReaches`, `PortStop.agentInGroup`). A server left in the
    background, one its starter put in its own group, one an agent started and a port whose
    process nobody could name get only Show Pane.
  - On the tap the pane's processes are read again (`terminal.process`), and for a wrapped server
    the Beacon is asked again, so nothing is decided from what the row showed; no longer a yes:
    nothing is typed and a notice offers Show Pane. Stop never shows the pane.
  - The Ctrl-C goes once: through the pane's input queue when it is on screen or warm
    (`sendOnce`), as one call otherwise (a parked pane has no running stream). One that doesn't
    leave the phone (the pane behind its fence, say) is a calm notice with Show Pane, never a
    later send. The row says "Stopping…"; a port still held 5 s later says "Still running" with
    Stop to tap again. The phone never sends a signal and never a second interrupt by itself. The
    row goes when Rex says the port is gone.
- **Restart** (`RestartCommand`, `PortRestart` in RexKit; `PortActions.restartNow`). Rex gives no
  command line (`terminal.process` returns each process's first argument only, and no event
  carries a shell's command marks), so Restart exists only where the Beacon names the job. It is
  offered when all hold:
  - Stop's rule above;
  - the leader of the holder's process group is in the Beacon's answer with its parent, and that
    parent is a shell (`ProcessNames.isShell`);
  - the leader's arguments are there, whole and text (`argv` not null, not `truncated`, not
    `argv_lossy`), not the shell's own (a subshell or function runs as a copy of the shell), and
    not a title the program wrote over them (`npm run dev` reports one string with the whole line
    and empty strings after it: no argument is empty, a single argument has no whitespace, and
    the first argument's last part names the process or its executable, a version suffix or
    cut-short name aside: `RestartCommand.isRetitled`);
  - the leader's folder is the shell's, so no `cd` is ever typed;
  - one command, no pipeline (the Beacon's `job_members` is 1; a pipeline's leader holds only its
    first part, and an answer without the field gives no Restart);
  - every argument has a one-line spelling (`ShellEscape`, a literal `~` kept literal; an empty
    argument, a control character or a first word with `=` gives no Restart), the line is at most
    300 characters, and no agent is in the pane or the group.

  More:
  - It is not what the user typed: variables set in front (`PORT=4000 npm run dev`) and aliases
    are not in a process's arguments, so nothing claims the command is the same. The row asks
    first, in place (sidebar.md, Ports), showing the command whole, never with a part left out: a
    program started under its full path (Homebrew's `python3`) reads as that path.
  - After the tap, in order, nothing twice (`PortRestart`): the Beacon is asked again and the
    command must read exactly as shown; the pane is shown if it isn't on screen, and nothing is
    typed until it is on screen with its fence down (5 s at most); one Ctrl-C goes as Stop sends
    it, with Stop's checks; within 10 s the port must go and the pane's processes
    (`terminal.process`, read at most three times) and Rex's events must name the very shell that
    started the job as the foreground; the command and Return go once through `sendOnce`, after a
    last look (port still gone, the events' foreground still that shell, no agent, the screen
    current); the row says "Restarting…" until the port is back, 30 s at most, keeping its place in
    the list meanwhile (`ServerConnection.holdPortRow`).
  - Its waits are events with one deadline each, never a repeating timer: the pane's host says
    when the pane shows and its stream when the fence is down (`ServerConnection.whenPaneCurrent`);
    the port lists and foreground processes are observed state written by Rex's `ports_changed`
    and `process_changed`.
  - Any step that fails ends it: one notice with Show Pane, the row says "Couldn't restart" with
    Show Pane for 30 s, and nothing is typed afterwards. A command that didn't leave is never sent
    later; one that left without an answer is never sent again.
- **Open in Browser** (`PortBrowser`, `PortActions.openInBrowserNow`): the page in the iPhone's own
  browser, at an address the computer's Beacon hands out for that port and this iPhone
  (`port_share`; [helper.md](helper.md)). The item is in a row's menu and the browser's menu only
  while all hold: the Beacon's status says the computer can (`helper_status`' `share_possible`,
  read where the app already reads the status, never for this alone; missing field means no); the
  Beacon has answered `port_owner` on this connection; no answer said otherwise
  (`not_supported`, `not_registered` and `not_your_phone` for the connection; `not_available`,
  which can only follow a yes, until the next status is read); the iPhone has a tailnet address
  (`PrivateNetwork.address`: 100.64.0.0/10 on a tunnel, or fd7a:115c:a1e0::/48); and the port is
  80 or from 1024 up on the computer's loopback. A tap asks the Beacon, then opens the address in
  the system's browser. Nothing else asks: showing a row or opening a page in the app never makes
  such an address, and a tap is never how someone learns their computer can't (the item isn't
  shown).
  - A row whose page is out there adds "In browser" to its address line, and its Copy Link gives
    that address. The app treats the address as live until a minute before the Beacon would end it
    unused (`idle_seconds`), on this connection and for the process that held the port; then the
    words go and the next tap asks again.
  - One site. While the address exists, a page opened in the app loads from it too, not from the
    phone's listener, so a login in one is the same site in the other. The app asks for it again
    at that moment, which keeps it alive and finds out if it ended (then the page loads from the
    listener). The chrome still shows the computer's address (`localhost:3000`); Copy Link and
    Share give the address that works outside the app.
  - A tap that opens nothing says why in one line (`PortBrowser.notice`), in the open browser's own
    line when tapped there; "Nothing is running on localhost:3000 now." for a port that stopped.
- **The Beacon** (`PortActions.learnOwner`, `PushRegistrar.ask`). Open in Browser, Stop for a
  wrapped server and Restart need Beacon 0.7 on the computer, holding this iPhone (notifications
  set up there). No setting. A shown row asks `port_owner` for its process once per process and
  connection; a computer with no Beacon is asked nothing, and one answering `not_supported`,
  `not_registered` or `refused` is not asked again on that connection. Nothing is asked while the
  computer's ports list is closed (it has no row then), nor on a timer. Without a Beacon all of
  the above is absent and Ports works without it, plain Stop included.
- **The browser.** `PreviewBrowser`: the app's own view, one `WKWebView` made when the page opens
  and let go when it closes, never kept warm. It loads `http://localhost:<port>/` from the menu or
  a Ports row, or the tapped link's scheme and path. The phone listens on 127.0.0.1 on the same
  port when it is free and above 1024, else on a free one, and forwards **only the opened port**:
  a frontend on 5173 can't reach its API on 3000 (open that one on its own). Done or a swipe down
  ends the forward, and the pane that had the keyboard gets it back.
  - Nothing of it exists before a page opens. The sheet's first frame is the sheet alone; its
    bars are shown on the next turn, while the sheet has only begun to rise (laying out bars is
    most of a barred sheet's main-thread cost); the web view (which WebKit makes on the main
    thread only) is made the turn after, loads at once, and joins the view a turn later. The error
    page is built on the first failed load. Pages keep cookies and storage in the app's one WebKit
    store, so a dev server login survives to the next open. Debug and benchmark builds mark an
    open's steps as signpost intervals (`PreviewTrace`: subsystem `dev.abrahamgonzalez.rexduo`,
    category `PreviewBrowser`).
  - Chrome: Done, the page's title over its address, a menu (Copy Link, Share…, and Mark Up Page
    while an agent runs on that computer; below), and back, forward and reload. No bar is the system's: the browser is the sheet itself, with no navigation
    controller, and both bars are its own views, placed and drawn as a navigation bar's and a
    toolbar's are. Why: on iOS 27.2 the system's bars outlive the sheet, one set per page opened
    (the Duo's navigation bar model is kept by a global observer with Done, the menu and their
    views; a `UIToolbar` keeps its items, buttons and model, about 90 KB). 100 opens must cost
    what 30 do (`-portsLoop`, `scripts/bench/ports-loop.sh`).
  - `PreviewBarLayout` puts each control where the system's bars would: Done, the title and the
    menu in an opaque top strip with a hairline (`PreviewBarLayout.top`; on the Duo, Done and
    the menu in the vertical bar, top down), the arrows under the page (on the Duo, in the vertical bar, bottom up, so the page
    keeps its height). Text and symbols grow up to Extra Extra Large, as a navigation bar's do;
    VoiceOver reads Done, the title and the menu first, and the arrows say Back, Forward, Reload
    and when they are off, and show large on a long press at accessibility sizes.
  - Open in Browser is in the menu only while the computer can hand the page to the iPhone's
    browser (**Open in Browser**), looked up each time the menu opens, never for another site's
    page; otherwise no button leaves for another app, since the shown address only works inside
    this one. It is a menu item, never a bar item.
  - The loop's reading sits at one of two levels in the simulator, about 32.4 MB or about 37.9 MB,
    and some runs climb from the first to the second in their first 25 or so opens. In `vmmap` the
    app had written the same amount at both levels; only at the high level were some of its pages
    compressed by the Mac. A sheet with only a `WKWebView` (`-portsLoopBare`) has not been seen at
    a high level, so whether it has one too is not known.
  - The address shown is the one the user knows from the computer (`PreviewAddress`,
    `LocalhostLink.shown`): a tapped link's own host and port as written (`localhost:3000`,
    `127.0.0.1:5173`, `0.0.0.0:8000`, `[::1]:4000`, a LAN address), and `localhost:<port>` from
    the pane menu, a Ports row or the palette. What loads underneath (the phone's listener, whose
    port may differ) is never shown, the error page included. Copy Link and Share give that
    address with the page's path. A link that leaves the server shows its own host.
  - A response the page can't show, or an attachment, downloads to the phone's temporary folder
    and goes to the share sheet. One that arrives while something else is over the page (a message
    of the page, the menu, Mark Up Page, another file's sheet) gets its sheet after that, and one
    that fails says so on the browser. A page's alert, confirm or prompt and the sign-in form wait
    in the same line, before the files (`showNext`): the page stands still until it is answered, so
    each is answered once, as cancelled when the browser closes first or UIKit keeps refusing to
    show it. A file is deleted when its share sheet is done or gone, also after the browser closed.
    A new-window link opens in the same view. Basic or Digest auth gets a small form, kept for the
    session only. A failed load shows "Couldn't load localhost:3000" with Try Again. Light and dark come from the page's own CSS.
  - A tap on the address edits it, as in Safari: the field holds the shown address and the path,
    and Go resolves it with `PortAddress`, which reads only the port lists the app holds (no call,
    no network). Forms: `localhost:3000`, `127.0.0.1:3000`, `:3000`, `[::1]:3000` and
    `0.0.0.0:3000`, with or without `http://` or `https://`, path and query kept. One connected
    computer listens there: its page opens (in place when it is the server on screen). Several: a
    list asks which, one row a computer ("Desk · Next.js · anchor"). None: "Nothing is running on
    localhost:3000 on your computers." Offline computers are left out. The address shown afterwards
    is the one typed. An address that isn't a computer's own (`example.com`, another machine's IP)
    is never loaded here: it opens in the system's browser. The same port on two computers is two
    rows in the Ports group, and a tap there opens that one with no question.
  - Not in this view, unlike Safari's: Reader, the passwords AutoFill bar, content blockers and
    Safari's cookies. None matters for a dev server's page.
- **Mark Up Page**, in the browser's menu, shows a page's fault to an agent. It is there while an
  agent runs on the page's computer and a page is on screen (`PreviewBrowser.Markup`).
  - `PageMarkup` shows a still picture of the page as it was on screen (`takeSnapshot`), to draw on
    in red: Cancel, Undo, Next. A picture that comes after the page or its address changed isn't
    used ("The page changed. Try again."). After that the page can scroll, reload or go on under it: the picture stays.
    Picture and canvas are one board as large as the picture's points, and a rotation, a fold or a
    resize only scales it, so a mark never moves on the picture. No zoom, no scrolling.
  - Next makes one PNG, at most 3000 pixels on a side, off the main thread, and shows Send To
    (`DraftTargetList`): the computer's agents, the likeliest first and checked (`AgentGuess`): the
    port's own pane, then the agent whose folder is the port's or nearest over or under it, then
    its tab, its session, and the tab shown last. The rows don't move while it is open. Meanwhile
    the page is kept compressed, for a Cancel that goes back to them.
  - A tap closes the browser, then opens that agent's pane and its Compose, with the page's address as
    the computer knows it (never the phone's or a shared one), an empty line, and the picture.
    Nothing is sent. Only the run of the agent that was listed gets it. When that ended or its pane
    closed, at the tap or as the browser closes, nothing is added: a notice says so and the list is
    there to pick another.
  - The picture is in memory alone until an agent is picked. Then it is the draft's, with the
    draft's life (Compose, Files in a draft). Cancel, or closing the browser, leaves nothing.
- **Why one listener.** A `WKWebView` with a loopback HTTP CONNECT proxy
  (`WKWebsiteDataStore.proxyConfigurations`, iOS 17) sends `localhost` through the proxy but never
  `127.0.0.1` or `[::1]`, with or without `matchDomains`: loopback IP literals always go direct, to
  the phone. So no proxy forwards every port, and the view loads from one listener for the opened
  port.
- **The tunnel.** One dial block (`session.new_block`, `com.superlogical.tunnel.dial`, options
  `host`, `port`, `client_address`), detached, in the pane's session, labeled `Pteron #<tag>`,
  made on the browser's first connection. The tag is 8 hex characters in the Keychain, this device
  only, never synchronized. Each browser connection is its own data connection (`data.connect`,
  `conn:<uuid>`, `rex.data.bytes.v1`), at most 16 at once; more wait for a slot. Connections made
  while the server isn't synced wait for it, up to 30 s. A refused target resets the browser's
  connection. A block a new client ID can't use (after a long drop) is dropped and remade; a 4006
  before any byte came back, even while the request is still going up, resends the request once
  on a new block. A full server (`conflict`), a refused block and a block request that never left
  (the connection dropped) show one notice per browser. A probe (**Which ports show**) makes its
  own block the same way, without `client_address`, and shows no notice.
- **Cleanup.** Rex never removes a tunnel block. Every block made is remembered in UserDefaults,
  and a session where one is about to be made is marked first. On each sync of a server with
  remembered blocks or a mark, and before each `new_block`, the sweep lists the session's blocks
  and closes every dial block with this phone's label that no open browser or running probe uses,
  whoever owns it. When the app goes to the background (not merely inactive), a background task
  begins at once, then `block.close` goes for the browser's block (ending its streams with 4000)
  before the listener and connections close; back in front with the page still up, the phone
  listens on the same port again and a new block is made when the page connects. A server removed
  in Settings has its blocks closed if connected, else forgotten.
- **Gates** (per server, re-read on every connection). Ports need revision 15 (`terminal.ports`)
  and no `method_not_found` from it. Tunnels need revision 14 and the dial flavor in the creator
  list for the server's host. The row needs both and a local pane (`isLocal`: the block names the
  server's host or none; on a server that names none, only blocks that name none). Without ports
  a tapped link still opens through Rex and always asks; without tunnels nothing changes. A gate
  that closes while a page is up stops the listener with one notice; when it opens again the phone
  listens again.
- **Metadata of new panes.** A block's metadata read starts when the block reaches a view, no
  sooner than 300 ms after its `block_created`. A detached tunnel never reaches one, so it costs
  no terminal calls. This app's tunnel events (`block_created` while it makes one,
  `block_owner_changed`, `block_closed`) read no view.

## Links a program opens

`rex open <url>` in a pane this app owns, and a command-line sign-in that uses `$BROWSER`, ask the
app to open a link ([rex-protocol.md](rex-protocol.md), Actions other clients ask for). A program
chose the link and the moment, so nothing opens by itself (`OpenLink`, `LinkLimiter` in RexKit;
`State/LinkCenter.swift`, `Features/Links/`).

- **The notice.** The link's host and Open, in the notice's capsule, at the top of the pane that
  asked. It makes no sound and goes after 10 s (30 s with VoiceOver). A newer link takes its
  place. A tap in its first 0.7 s, counted again when it is replaced or its tab comes back, does
  nothing: it was meant for the terminal.
- **The host** is the one the browser goes to: no user name or password before it, a name in
  another script in its `xn--` form, the port when there is one, cut at its start when it doesn't
  fit. Only `http` and `https`, at most 16 KB, no backslash, space or control character.
- **Refused, with the reason to the program,** so `rex open` fails at once and the program can
  print its link: another scheme, a pane that isn't on screen (another tab, a parked pane), the
  app in the background, more than 3 links in a minute, a port the app can't pass on. The sample
  computer has no such action. Once iOS has suspended the app nothing can answer, and `rex open`
  fails after the server's 10 s.
- **Under a sheet,** the palette, the setup guide or the agent board, the newest link waits up to a
  minute and shows when the pane is in view again.
- **Open** sends an ordinary link to the system's browser. A link to the computer's loopback opens
  through Ports, as a tapped one does. A link in a remote pane or on a server without tunnels
  that needs either of those is refused.
- **A sign-in that comes back to the computer** (`forward`, or a loopback `redirect_uri` in the link
  from an older `rex`) opens in the app in `SFSafariViewController` (`LinkSignIn`). The phone listens
  on that very port of 127.0.0.1 and passes the callback through a dial tunnel (`PortForward`,
  `exactly`).
  - Not in Safari: iOS suspends the app behind it, and nothing would listen when the page comes
    back. Not in a web view: Google and others refuse sign-ins there. The in-app browser keeps its
    own cookies, so someone signed in in Safari signs in again.
  - The listener exists from the tap on Open until 10 s after the callback was answered, until
    Done, or for 5 minutes. A trip to another app for a code stops it, and the return starts it.
  - The port must be free on the phone and above 1024, and the callback's host `localhost` or
    `127.0.0.1`. A port in use is known only at the tap: a notice says so and no page opens. The
    others are refused before anything shows.
