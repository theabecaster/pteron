# Rex control protocol, as Pteron uses it

The source of truth is `https://<server>/llms.txt` on any Rex server. This file records what the
app relies on; update it when you use a new method or event.

## Connection

- `wss://<server>/api/control`, subprotocol `rex.control.v1`. Only servers with Rex's Tailscale on
  are reachable (`rex server tailscale on`), and the phone must be on the same tailnet and user.
- Over SSH the same endpoints are `ws://localhost/api/…` on Rex's Unix socket
  ([architecture.md](architecture.md), SSH). Nothing else differs, and Rex compresses its messages
  there too when asked, on control and data sockets. `rex server status --json`
  there, always with `--autostart=false`, says where the socket is; "is not running" with exit
  code 1 is the only answer read as a server that isn't running.
- The client sends `hello` with `api_revision` (`RexControl.apiRevision`, 69), `client`
  (`kind`, `platform`, `name` "Pteron", `version`, `label` = device name) and
  `reconnect_token` when resuming, and no `api_min_revision` (see API revisions). The server
  answers `welcome` with `client.id`, `client.reconnect_token`, `limits.max_message_bytes` and
  the revisions. A welcome that answers a hello with a token also has `client.resumed`: true when the
  server continued the client (same ID, attachments and streams), left out (Rex 1.0.1) or false when it
  started a new one with a new ID (the token was unknown or expired). The app counts the new
  clients (`RexControl.clientGeneration`): a pane's stream opened under an earlier client is not
  resumed (docs/terminal.md, Reconnect). A welcome that doesn't name
  `rex.control.v1` as its `protocol` is a failed attempt, nothing of it is kept, and nothing that comes before the
  welcome counts. The client's ID and token are the latest welcome's: one that names none leaves none.
- The app pings when nothing came in for a while and on each return to the foreground; a missed
  pong is a drop. On a drop, or a failed first connect, it reconnects with the token, then
  resyncs, since events may have been missed. Deadlines and waits are `ReconnectPolicy`'s
  ([architecture.md](architecture.md), Offline). A refused upgrade's HTTP status (401/403: not
  allowed; 404/5xx: not Rex), the close code and its reason are kept for the offline screen.
- Close code 1008 has two reasons, and only one of them stops the retries. `no common API
  revision: …` means a retry would be refused the same way: `RexControl` stops (`retryStopped`)
  until the user taps Try Again or the app comes back, and the offline screen says which side to
  update, from the end of the reason ("update the server": "Update Rex on <server>"; "update the
  client": "Update Pteron"; neither: the text for any other 1008). `event backlog exceeded` (the
  phone fell 8 MiB of events behind) is an ordinary drop: reconnect and resync.

## API revisions

Every server speaks revisions 0 up to its own newest, and translates each connection to the
revision its welcome names. The app says 69 and no minimum, so the server picks the newest
revision both have: an older server connects at its own revision, a newer one translates down
to 69. What each revision added, as the app uses it:

| Revision | Added | The app |
| --- | --- | --- |
| 14, 15 | tunnels; `terminal.ports`, `ports_changed` | Ports |
| 17, 18 | the prompt events; `event_dropped` | Prompts, Dropped events |
| 19 | `focus_history.reverse`; an event too large to send becomes `event_dropped` | gated, not called (Focus history) |
| 20 | `client.undo_close`; `undoable` on `block.close`, `session.close_window`, `session.destroy` | Undo Close |
| 21 | two zooms per window: `tiled_zoomed_block_id`, and a layout change no longer ends a zoom | Zoom |
| 22 | `session.transfer_window` | Move to Session (below) |
| 24 at the latest | the `com.superlogical.fs` block (tar upload and download), `terminal.program_resume_records` | folders and several items (The fs block); `program_resume_records` used by Beacon only |
| 33 | `undoable_for_secs` in place of `undoable`, which is then accepted and ignored | Undo Close |
| 36 | `creator_name`, `flavor` and `label` on `block_created` and `block_closed`, a `reason` on `block_closed`; `layer_id` in `session.list_blocks` | not used |
| 42 | `availability` on blocks, `block_availability_changed` | not used |
| 43, 44 | `block_creators_changed`; `plugins_changed`, `plugins` in `server.status` | `block_creators_changed` reads the creators, as `creator_changed` does, which still comes in the same moment: one read for both. The rest isn't used |
| 47 | `ui` on blocks and flavors | Blocks of other creators |
| 57 at the latest | `drop` (what can be dropped on it) and `drag` on blocks, in `session.view`, `session.list_blocks` and `block_created`, and on flavors | not used |
| 64 at the latest | `open` on flavors | not used |
| 69 | `action` and `keys` in the creator list; `block_type` on the bindings of `client.keymap`, where such a key says `super` for `cmd` | Actions of a pane; Keymap |

69 is the lowest revision that says which panes a key is for, and the newest thing the app needs. Of 25
to 47, the revisions not in the table (25 to 32, 34, 35, 37 to 41, 45, 46) changed nothing the app
calls or reads. The server documents no changes per revision, so this was found on 2026-12-23 by
making the app's calls and collecting its events at each revision against Rex 1.0.1 (revision 31)
and 1.1.0-preview.3 (revision 65), and by comparing the two servers' API listings. Revisions 32 and
later were in previews only at that time: a server that lacks one of them loses that feature and
nothing else.

47 and 69 were compared on 2026-12-27, side by side on servers at 57, 64, 65, 69 (1.1.0-preview.4)
and 75 (a snapshot): every call the app makes, with its arguments, on two sessions of one server (a call
that needs a wrong argument to be tried safely was refused alike), the terminal's data stream with its
snapshot, and the events of sessions, tabs, panes, programs, ports, notices, prompts, actions, plugins and
the configuration. Only what the table names differs, and all of it is added. Servers reached over
Tailscale weren't tried: `server.status` and `server.whoami` only gained fields between the server pages of
1.0.1 and preview.4.

The oldest revision the app serves stays 13: servers at 13, 18, 19, 24, 31, 40, 47 and 69 connect and work
(`RevisionTests`, `ServerEventsTests`).

Beacon says 24, for `program_resume_records`, and no minimum (`API_REVISION` in `Relay/src/rex.rs`).
Through 0.11 it said 14, and servers at 24 and 31 refuse that call to such a connection. On
2026-12-27 its calls, their replies and the events of sessions, tabs, panes, statuses, notices,
ports, prompts and actions were compared at 14 and 24, side by side, on servers at 24, 31 and 69:
nothing else differs for a client of its kind (`other`), which is sent no prompts, but for
`event_dropped` from 19 on: when the lost event is one Beacon reads, or isn't named, it connects again and reads
everything, as after the 1009 before (`Missed` in `Relay/src/relay.rs`). Servers at 14, 18
and 19 connect at their own revision and have no `program_resume_records` at all.

- `RexControl` keeps `negotiatedRevision` (the welcome's `api_revision`; left out means 0),
  `serverRevision` (`api_server_revision`) and `features`, from every welcome, a resumed one
  included: a server can be updated or downgraded between two connections.
- A method newer than 13 is listed with its revision in `RexAPI.minimumRevision`. A call on a
  connection below it fails in the app with `revision_too_low` and is never sent.
- A feature never reads a version string. It asks `ServerCapabilities` (one per server):
  `supports(revision)`; the creator list (`block_creator.list`, whose `api.methods`, `api.events`
  and `flavors` say what each host's blocks can do, per `host_id`); and a probe slot per method
  and host, filled by the feature's own first call. A missing capability hides the feature's
  entry points for that server only.
- "Absent" means `method_not_found`, `revision_too_low`, a missing creator or flavor, or
  `not_found` when the target is known to exist (servers from before `method_not_found` say
  `not_found` for a missing method, and for a missing block too). Any other error leaves the
  answer unknown: the probe is asked once more on that connection, no sooner than 60 s later,
  and again on the next connection.
- The creator list has three states: unknown, known and failed. Unknown and failed both mean no
  answer. A creator that sends no `api.methods` (or no `api.events`) is unknown for methods (or
  events), never "missing".
- The list is 70 to 180 KB, so it is read once per server process (`server_status.instance_id`)
  and revision, on the first sync that meets them, and after that only on `creator_changed`,
  `block_creators_changed` and `hosts_changed`. A resync and a reconnect to the same process at the same revision read
  nothing. A server that names no process is read once per connection. Across a reconnect at the
  same revision the last list stays in use. A read that fails never replaces a known list: the
  list stays, and the next sync reads again. A server's error for the first read is `failed`,
  and is not asked for again.
- Unknown welcome fields, features, creators, flavors, events and error codes are ignored; an
  unknown error code is handled by its `status`.
- `session.create` leaves the new blocks without an owner at every revision: a pane is owned
  once fit mode takes it (`session.own_block`).
- Block ownership. A block follows its owner's size. `terminal.resize` from a client that
  doesn't own the block answers `{}` and is only kept for later: it applies when that client
  becomes the owner. `own_block` `take` makes the caller the owner at once (its answer lists each
  block's owner) and every attached client gets `block_owner_changed {block_id, owner, previous,
  reason}`. When the owner gives a block up, detaches or loses its connection, it passes to the
  connected client in line that claimed it most recently, any `take` ahead of every `request`; a
  `disown_block` from a client that isn't the owner changes nothing for the owner and takes that
  client out of the line. `session.view` names each block's `owner`. Fit mode relies on all of
  it ([terminal.md](terminal.md), Fit and mirror).
- `own_block` and `disown_block` need the caller attached to the session. Before the client's
  `session.bootstrap` the answer is `conflict` (409, "stream is not attached to session …");
  after it and before `session.attach` is answered it is `bad_request` (400, "the caller must be
  a client attached to the session"). The app sends neither before the attach is answered
  on this connection, also where the server went on with its client: `session_destroyed {session_id}`
  detaches every client, and a session that was closed meanwhile and brought back has the same IDs and
  nobody attached.
  - `reason` says why the owner changed (`BlockOwnerChange.Reason`): `create` (the new owner
    made the block), `take` or `request` (the new owner called `own_block` with that mode),
    `disown` (the previous owner called `disown_block`), `lost` (the previous owner's
    connection dropped), `disconnect` (the previous owner detached, or its client ended) and
    `restore` (the owner reconnected and got the block back). A value the app doesn't know is
    no reason. Only `take` and `request` are a client asking for the pane.
  - A client whose connection drops without a close frame is kept for 60 s. Its blocks pass on
    at once (`lost`). If it reconnects with its token inside that time (the same client id
    again), it gets each block back, at its own size, unless that block's owner changed again
    meanwhile. After that time the client ends (`disconnect`), and a reconnect is a new client
    that owns nothing.
  - A client that closes its socket ends at once, with no 60 s: its blocks pass on with
    `disconnect`, and the token it held is void. The app's own drop of its control socket
    (`URLSessionWebSocketTask.cancel()`, as after a missed pong) ends its client this way: the
    welcome that follows is a new client's.
  - Events from while a client has no connection are lost: the phone never hears the `lost`
    or `disconnect` of its own drop, nor the `restore` the other clients get as it reconnects.
    Its stream says it: the sizes of the time away come with a RESUME, the other client's and
    then its own.

## Messages

- Request `{type: "request", id, method, payload}` → `{type: "response", id, payload}` or
  `{…, error: {code, message, status}}` (thrown as `RexError`).
- Event `{type: "event", seq, payload: {type, payload}}`. `seq` counts from 1 per connection with
  no gaps; a gap triggers a resync.
- Block methods take `{session_id, block_id, args}`; terminal ones are
  `com.superlogical.terminal.<name>`. The server doesn't order concurrent block calls.

## Message size

The welcome's `limits.max_message_bytes` (1 MiB by default, 64 KiB at the least) caps every
message. A request over it closes the connection with 1009, which would fail every call out and
drop every stream with it. Rex's page says: check the size before sending, fail only that
request, and write a large request in fragments so that pings and pongs can go out while it is
on its way.

- `RexControl.send` measures each request's encoded bytes, exactly as they go on the wire,
  against `maxMessageBytes` (64 KiB until a welcome says). A request over it never leaves: it
  fails alone with `message_too_large` (413), and the connection stays. It is not `neverSent`,
  because sending it again can't help; typed input counts it as refused. `post` returns false.
  The same holds at every revision.
- Typed input, the one request that grows with what the user does, goes as consecutive
  `terminal.write`s of at most 64 KiB each, request included, each after the one before it was
  answered (docs/terminal.md, Input). A cut never falls inside a grapheme cluster when it can
  help it, and never inside a Unicode scalar. The size of `data` is reckoned high, as JSON
  escapes it (a control character as six bytes), with 256 bytes to spare.
- `URLSessionWebSocketTask` has no fragments: it sends each message whole, in one frame, and a
  ping waits behind a message on its way. So requests stay small instead: no request the app
  makes is near 64 KiB except typed input, which is cut to that size; at 1 Mbit/s a 64 KiB write
  takes 0.5 s, well inside the pong's deadline.
- Events: up to revision 18 an event over the limit closed the connection with 1009 (`event
  exceeds message limit`), an ordinary drop. From revision 19 the server sends `event_dropped`
  with the same `seq` in its place and the connection stays (Dropped events, below).

## The snapshot's moment

Rex takes a terminal's snapshot as the HELLO arrives, not as `data.connect` gives the ticket: the first line behind a
snapshot is from about one way before the WELCOME was read, also with 1.5 s between ticket and HELLO. Measured
on 2027-01-01 with a program that writes its clock every 5 ms, on 0.1.0-preview.25 (revision 24), 1.0.1 (31),
1.1.0-preview.2 (64) and 1.1.0-preview.5 (77), the newest. The server's page doesn't say it, so below 24 nothing relies on it
(`RexAPI.snapshotAtHello`; [terminal.md](terminal.md), The arrival's pong). From 24 on the app does, also on revisions
nobody measured, so measure it again on a new server.

## Undo Close (revision 20)

`block.close`, `session.close_window` and `session.destroy` take `undoable: true` at revisions 20 to
32, and `undoable_for_secs` (up to 600; the app sends 60) from 33 (`RexAPI.undoFields`). A server
takes the wrong one of the two without an error and the close can't be undone. The server holds
what closed for that time (about a minute with `undoable`), out of every view, and `client.undo_close` (no arguments) puts the
caller's newest one back with its old IDs and answers `session_id`, `window_id` and `block_id`;
`not_found` means nothing is left. The app sends the field only for a close a person made, and
only at revision 20 or later (an older connection refuses the field). A held block's
`block_closed` comes when it is freed, up to a minute later; the app follows the view, as
always. Its streams end at the close (data close 4000), so a pane kept for it is let go when Undo
brings it back (docs/goto.md, Undo Close). A destroyed session that comes back is announced with
`session_created` and attached like a new one.

## Zoom (revision 21)

From revision 21 a window has two zooms. `tiled_zoomed_block_id` is the tiled layer's zoomed
pane, drawn over the window behind the floating layers; it outlives a float taking focus and
ends when focus moves to another tiled pane. `zoomed_block_id` is now the focused block if it is
zoomed: the tiled zoom when the two are equal, else a float's, drawn in front of every layer.
Before 21, `zoomed_block_id` was the one zoom, which covered the window and ended when focus
moved. `WindowInfo` reads both into `tiledZoomedBlockID` and `floatZoomedBlockID`, the same at
every revision, and `zoomsApart` (the field is there) says how a tiled zoom is drawn
(`zoomCoveringWindow`, `tiledZoomUnderFloats`; docs/terminal.md, Floating windows). The app
never decides when a zoom ends; it shows whatever the view reports.

## `session.transfer_window` (revision 22)

Moves a tab with its running programs to another session: Move to Session (docs/sidebar.md).

- Sent with `session_id`, `window_id`, `to_session_id`, `focus` (true only for the tab on
  screen) and, from a drop, `before_window_id`. It is ordered, like
  `session.move_window`. The answer's `revision` and `to_revision` are what the app holds the
  move against (`TabTransfer`).
- The window and its blocks keep their IDs. The session it leaves sends `window_closed` and a
  `block_closed` for each block; the destination sends `block_created` for each and then
  `window_created`. The app follows the IDs (`TabMoves`); a `block_closed` for a block of the
  phone's own move forgets nothing.
- The streams opened through the old session end; they are opened again through the new one,
  with a new ticket (docs/terminal.md, A tab that moves).
- The caller becomes the blocks' owner when it is attached to the destination, which the app
  always is.
- `bad_request` for the same session (never sent), `conflict` (the destination is full, or a block
  is starting or moving), `session_not_found`, `not_found`: each a notice, the tab where it was.

## Program Resume (Beacon only)

`com.superlogical.terminal.program_resume_records` lists the commands programs reported with
OSC 7577 to restart them; a command can hold a secret. The app does not use it. Beacon reads it
to know which session an agent has open (`Relay/README.md`, step 12), and never logs or sends it.

## The fs block (`com.superlogical.fs`, revision 24 at the latest)

Folders, several items in one stream and folder downloads go through an fs block
(`FsUploader`, `FsDownloader`, `TarPlan`, `TarReader` in RexKit; `TreeBlocks` in the app;
[terminal.md](terminal.md), Files).

- **Where a block comes from.** `session.new_block` with flavor `com.superlogical.fs.fs`, in the
  pane's session, label `Pteron #<tag>` (the tunnels' tag; the flavor tells them apart), no
  options (`working_dir` defaults to home; the app sends absolute paths). It starts detached, owned
  by its maker, and is in no view: `session.list_blocks` lists it (`placement` detached), and no
  client shows it, the Mac app included. Its `block_created`, `block_owner_changed` and
  `block_closed` reach every attached client; the app's own change no view. Rex never removes
  one, so the app closes it (`block.close`) when the transfer ends and sweeps leftovers on sync.
  `rex cp` works the same way.
- **Detection.** The creator list names `com.superlogical.fs` with the flavor and
  `upload_begin` and `download_begin` in `api.methods` for the server's own `host_id`. A pane on
  another host has no fs block of its own, so it keeps the terminal's methods; so does a Windows
  server (the landing folder is `/tmp`, and Go's patterns there read `\` as a separator). No
  revision is checked and no `RexAPI` entry is needed: a server with the block lists the creator
  at every revision it serves, and an older one doesn't list it.
- **Upload.** `upload_begin` takes `ref` (`upload:<uuid>`), `path`, `roots`, `entries` and `size`
  and answers `ticket`, `expires_in_ms` (60000) and the absolute `path`. Then HELLO, WELCOME,
  the archive in binary messages of at most 64 KiB, and one empty message; the server closes with
  1000 once everything is in place. The app always sends `path: "/tmp"` and one top-level folder
  of its own, `pteron-<12 hex>`, so nothing is ever replaced.
  - Nothing appears at the destination before the end: a stream closed early (1000 included) or
    dropped leaves the destination as it was.
  - `upload_begin` answers at once: nothing is walked. The server writes the archive into
    `/tmp/.rex-fs-<id>` and moves it to the destination when done, about 210 to 220 entries a
    second from the stream's start (30,032 small files took 143 s); a large file is written as
    it arrives and confirmed about 40 ms after the end. Nothing shows that work: the data
    connection answers no ping until it is over, and no event comes. Meanwhile `block.close`
    answers at once and stops it (the stream closes with 4000, the staging folder goes, nothing
    lands); a client that closes its data connection doesn't stop it.
  - An existing folder is merged into and an existing file replaced, silently: why the app
    never uploads into a folder that may hold the same names.
  - A top-level count other than `roots`, an entry with `..` or an absolute path, and an entry
    whose folder came in no entry before it close with 4006. `entries` and `size` are not
    checked against the archive.
  - `size` is checked against the destination's room: `too_large` (413) when it needs more than
    the free space less 2 GiB.
  - `path` that is not a directory takes a single root under that name; with more roots it is
    `bad_request` ("2 sources cannot share one name"); a trailing `/` that names no directory is
    `bad_request`.
  - Ustar, PAX and GNU archives are all taken (Go's archive/tar). The app writes ustar with a PAX
    record only for a name or link over 100 bytes or a size of 8 GiB or more; files keep their
    mode and mtime.
- **Download.** `download_begin` takes `ref`, `paths` and `recursive` and answers `ticket`,
  `expires_in_ms`, `roots`, `entries` and `size`. `paths` are patterns (`*`, `?`, `[...]`, Go's
  filepath.Match), so the app escapes each of them and the backslash. A folder without
  `recursive` is `bad_request`, a path that matches nothing `not_found`, an empty list
  `bad_request`. The stream is a PAX archive (each entry with a PAX header carrying the path and a
  fractional mtime), with links as links, and ends with 1000.
- **No resume, short tickets.** A RESUME of either direction is refused (REJECT 0x03), and a
  ticket used after `expires_in_ms` is refused with 0x01: a lost transfer starts over with a new
  `…_begin`. The app opens the data connection right after the answer.

## Blocks of other creators

Rex 1.x has blocks of other creators than `com.superlogical.terminal`: the onboarding, 1.1's file
viewer (`com.superlogical.viewer.file`) and file browser (`com.superlogical.fs.browser`), and the
panes of plugins. Two questions are kept apart:

- **Is it drawn as a terminal?** (`BlockInfo.drawsAsTerminal`) From revision 47 a block has `ui`,
  the kinds of interface it presents: with `terminal` in it the block serves the terminal's data
  stream and methods. Null, empty or missing means it presents nothing. Below 47 no block has it,
  and the viewer and the browser are known by flavor; plugin panes are not drawn there. A block of
  the terminal creator, or with no creator named, is always drawn. For the rest `NoTerminalPane`
  stands in the pane's place: no stream, no claim.
- **Is it a shell?** (`BlockInfo.isShell`) Only the terminal creator's blocks run programs. Other
  panes are asked for their title and nothing else, are never an agent whatever that title says
  (`BlockMeta.isShell`), and get no ports, no files, no attach key and no Clear Terminal.

A method named in full (`com.superlogical.terminal.write`) answers `conflict` on another creator's
block. `BlockCall` sends it as `block.method` instead, with the short name in `method` beside
`session_id`, `block_id` and `args`. `<creator>.write` works too, but not while the creator's
plugin is unloaded. Checked at revisions 24, 40 and 47: `size`, `resize`, `write`, `format`,
`blob_read`, `title` and the data stream, with its snapshot. `input_mode`, `ports` and `list_dir`
answer `method_not_found`. The viewer and the browser draw nothing until their first `resize`,
one to the size they already have included, so fit mode always sends it to them.

## Actions of a block

`block_creator.list` names what a creator's blocks can do, in `api.methods.<method>`: an `action`
object (`title`, `description`, `category`, `keywords`; revision 69), or an `actions` list whose
entries have a `name` of their own and maybe fixed `args`. A plugin's method may have both, one
saying the other again. `CreatorInfo.actions` reads both and lists each once, with cleaned titles;
an entry with no title is skipped, and so is everything of a creator whose `availability` is
`unavailable`. Rex's own `close` and `shortcuts` are left out.

They run as `client.action {action: "<creator>.<name>", block_id, origin}` with no `args`. An action
whose method requires an argument (`input_schema.required`) then makes the pane ask for it, from the
server's own revision 75 (`RexAPI.paneQuestions`). Before that it is refused, so it isn't listed;
the list itself looks the same on both sides, and no method's schema says so.

A block that copies sends `block_event` `clipboard_written` with `text`. The app takes it for blocks
that aren't shells only: a shell's copy is in its output too (OSC 52).

## Pairing codes

- `rex server tailscale pair` shows the server's https address and nothing else, which is what the
  app pairs with.
- Rex 1.x also shows `rex://pair?a=…&n=…&t=…`, for pairing without Tailscale. `t` is a one-time
  token. The app doesn't support it: `PairingCode.isDirect` reads the scheme and the host only, the
  scanner says to show the Tailscale code, and the rest is never kept or logged.

## Focus history (`focus_history.reverse`, revision 19)

"Step back through the focus changes the calling principal made." The app lists the method in
`RexAPI.minimumRevision` (19, so it is never sent below that) and does not call it: Navigate
Back and Forward keep the phone's own history (docs/goto.md). Why, from probes:

- The principal is who the server says the connection is (`server.whoami`). The phone over
  Tailscale is `kind: tailscale` with the login's `user_id` and the device's `node`; the Rex Mac
  app on the same computer is `kind: peer`, `uid 501`. Each has a history of its own: a
  Tailscale client's step back ignores what the Mac's principal did.
- Clients of one principal share its history across connections. Whether two devices of one
  Tailscale login share one history is not known (the server compares `user_id`); if so, the
  phone's Back would step through another device's moves.
- Focus is the session's, not the client's: a step back moves the session's active tab and
  focused pane for every client attached to it, the Mac app included.
- The server records focus after the session methods a client calls (`session.view` reads
  record nothing). The phone's focus_window and focus_block are recorded; the panes the phone
  pages on its own (a tab swipe's landing, docs/terminal.md) are not.
- There is no method to step forward.

## Methods used

- Sessions: `session.bootstrap` (`event_scope: "all"`, `attach_session_ids`: the sessions the app knew;
  the views come from `attached_sessions`; [architecture.md](architecture.md), What a launch and a
  sync ask of the tunnel), `attach`, `view`, `list`, `create`,
  `destroy`, `set_label`, `new_window`, `close_window`, `set_window_label`, `focus_window`,
  `new_split`, `focus_block`, `zoom_block`, `resize_pane` (ratio 0.05–0.95), `own_block`
  (`mode: "take"`), `disown_block`, `transfer_window`, and for Arrange and the sidebar's reorder
  `swap_blocks`, `move_block`, `move_window` and `move` ([terminal.md](terminal.md), Arrange;
  [sidebar.md](sidebar.md), Reorder), and for floating windows `set_layer_state` (raise with
  `focus`, Minimize, show again; [terminal.md](terminal.md), Floating windows). The phone never
  sends `resize_layer`, `raise_layer`, `close_layer` or `float_block`.
- A new tab or split sends its shell with `options: {cwd}` when the terminal creator's shell flavor
  lists `cwd` in its `options_schema` for the server's own host (`ServerCapabilities.hasOption`):
  option objects are closed, so an older server may refuse one it doesn't know. The folder is
  `foreground.cwd` from `terminal.process`, else the first of `ancestors` with one, else
  `child.cwd` (`PaneFolder`). A `cwd` that is empty, missing, not a folder or not allowed starts
  the shell in the home folder; the call doesn't fail.
- New Task ([new-task.md](new-task.md)) also sends `command`, the program and its arguments as a
  list, and `interactive: true`, which runs it through the person's interactive shell, each only when
  the schema lists it. `session.create` answers with the new tab in `initial_windows[0]`
  (`window_id`, `block_ids`).
- Floating layers come in the view: `layers[]` back to front, the tiled one first. A floating
  layer's `bounds` and its layout's rects are window fractions; `state: "minimized"` isn't
  drawn. An unknown `kind` is drawn as floating, an unknown `state` as normal, a null
  `layer_id` gets an ID from the layer's first block, and a layer without four numbers in
  `bounds` isn't drawn.
- A session outlives its last tab: after the last pane closes (`block_closed`, `window_closed`) it
  stays listed with an empty `session.view` (with `exit-empty: false`). `session.close_window` on
  the active tab makes the next tab active, else the previous one. What the app shows then:
  [architecture.md](architecture.md), When the tab on screen closes.
- Other: `block.close`, `hosts.list`, `block_creator.list`, `data.connect`, `client.keymap`,
  `client.action`, `client.key`, `client.reply`, `client.undo_close`, and for the push helper
  `client.list` and `client.perform` ([notifications.md](notifications.md), Contract between
  app and helper).
- Folders: `session.new_block`, `session.list_blocks` and `block.close` for fs blocks, and
  `com.superlogical.fs.upload_begin` and `download_begin` (The fs block).
- Ports: `session.new_block` (dial tunnels), `session.list_blocks` (the sweep),
  `com.superlogical.terminal.ports`. Several `block.close` go through `RexControl.callInOrder`,
  which sends them in one turn, in order.
- Before a server is added (`ServerPreview`, one short connection that attaches to nothing):
  `server.status` (owner, session count), `server.version` (platform), `server.whoami` (account,
  this device's login), `session.list`, `client.list` (is a helper there).
- Terminal block: `size`, `format` (`vt` with the `extra_*` flags for the screen, and with `extra_cursor` alone before a reply from a notification, `text` for tab
  previews, `text` with `trim` and `unwrap` or `html` for Share's All Output), `blob_read`,
  `write`, `resize`, `clear`, `title`, `process`, `program_status`, `modes` (bracketed paste, before a reply
  from a notification), `input_mode` (predicted echo,
  [terminal.md](terminal.md), Predicted echo; installing the helper,
  [notifications.md](notifications.md)), `upload_begin`,
  `download_begin`, `list_dir`, `ports`.

## Ordered calls

The server runs its ordered methods (`move_block`, `move_window`, `swap_blocks`, `block.close`,
`new_window`, from revision 13) one at a time in arrival order on a connection; others, and
responses, can come in any order. `RexControl.callInOrder` hands every request of a sequence to
the socket in one turn of the main actor, which keeps their order on the wire, then waits for all
the answers. Separate calls, `async let` or a task group promise no order. Move to New Tab,
Close Other Panes, a float's raise (`set_layer_state`, then `focus_block`) and Minimize All use
it. `session.move` isn't ordered, so the app sends one at a time.

## Share's All Output (`format`, `blob_read`)

- `format` with `max_bytes` answers `content`, and `id` and `total` while more remains; `eof` only
  on newer servers, so the reader checks `id`. A reply without `id` is the whole output.
- `blob_read` with that `id`, `offset` (bytes of content received so far) and `max_bytes` answers
  `data`, `total` and `eof`. `max_bytes` counts the JSON-encoded string, so `data` can be shorter
  than asked. `data` never ends inside a character. An `offset` inside a character returns one
  U+FFFD for each byte from there to the next character, so a read that starts at a cut counts
  each leading U+FFFD as one byte, not three.
- `id` 0 reads the newest result, whatever made it, so the reader always sends its own `id`. A
  concurrent `format` (tab previews, a reconnect's screen read, another phone) can evict it:
  `not_found`, after which the read starts over once.
- Detection: the pane's creator on its host lists `format` and `blob_read` in `api.methods`. An
  unknown or failed creator list counts as present (both exist at revision 13). No probe call.

## Folders (`list_dir`)

The file browser lists folders with `com.superlogical.terminal.list_dir` (`DirLister`, RexKit),
one call per folder shown.

- **Request.** `path` (absolute, `~` or `~/…`, relative to the working directory of the
  terminal's foreground process, or empty for that directory), `limit` 2000, `files: true`, and
  `prefix` only when a filter asks for names past a cut listing. The start folder is the empty
  path, so the server, not a reported `pwd`, says where the program is.
- **Reply.** `path` (absolute, set on failure too), `home` (may be empty), `status` (`ok`,
  `missing`, `not_dir`, `denied`; any other value shows as "Couldn't read this folder."),
  `entries` (may be `null`; each has `name`, and `file` and `symlink` when true) in the
  filesystem's order, and `truncated`. Sorting and hiding are the app's. Fields the app doesn't
  know are ignored. Names are JSON strings, so a name that isn't valid UTF-8 can't arrive as it
  is on disk.
- **Detection, per host.** The same for `upload_begin`, `download_begin` and `list_dir`, each on
  its own (`ServerConnection.has`): the terminal creator for the pane's `host_id` lists the method
  in `api.methods`, or lists its methods without it; where the creator list says nothing (unknown,
  failed, no creator for that host, no `api.methods`), one call per method asks (`FileProbe`):
  uploads and downloads with a reference the server must refuse, `list_dir` with `path: "/"`,
  `limit: 1`. `method_not_found` is no, `bad_request` or an answer is yes, and `not_found` (an
  older server's word for a missing method, and every server's for a block that went) is no
  answer: it is asked once more on the same connection after 60 s (`ServerCapabilities`), and
  what needs the method stays hidden meanwhile. An unknown error from a remote host is no answer
  either. No revision is checked: `list_dir` has the same arguments and result at revision 13.

## Files (`rex.data.bytes.v1`)

`upload_begin` and `download_begin` give a ticket for a data connection (`GET /api/data`) with
subprotocol `rex.data.bytes.v1`, with the same HELLO, WELCOME and REJECT as a terminal stream.
`/llms.txt` doesn't describe an upload's bytes; this is what probes of macOS and Linux servers
showed, and `BytesStream` in RexKit records it.

- **Upload.** After the WELCOME the client sends the file as binary messages of at most 64 KiB (a
  1 MiB message drops the connection), then one empty binary message: the file is complete. The
  server moves it into place and closes with 1000. Until then the bytes sit in `<name>.partial`.
- **Pings.** The server answers a WebSocket ping on an upload's connection before the file's
  bytes begin, and after that only once the file has ended: the answers can't pace an upload.
  The control connection answers at once, and the app paces with it (`UploadPacer`).
- **Wrong size.** Ending short of `size`, or sending past it, closes with 4006 `data stream broke
  a rule` and aborts the batch.
- **Cancel.** Any other end before the empty message, a close with 1000 included, aborts the
  upload and its whole batch at once: the batch's files are deleted, nothing is typed, and a later
  `upload_begin` with that batch ID fails with `conflict`. A RESUME is refused (REJECT 0x03), so a
  lost upload starts again with a new `upload_begin`.
- **Batch.** A batch's files may arrive in any order; once all `count` have, the server types their
  paths in `index` order, separated by spaces, with a trailing space. A file without a batch is
  typed when it arrives; the app always sends a batch, one of a single file included. Reserving an
  index twice is `bad_request` ("already reserved"). Reserving the next index and closing its
  connection with 1000 right after the WELCOME aborts the batch and deletes its finished files,
  which is how the app cancels between files. A batch left unfinished is aborted when its client
  leaves the server. Uploads to one block can run at the same time.
- **Limits and names.** `size` up to 104857600 bytes (100 MiB), else `too_large`; a negative size
  and a `ref` without a lower-case UUID are `bad_request`; `.` and `..` are not file names. The
  server drops directories and control characters from the name (an empty one becomes `upload`)
  and cuts it to 247 bytes keeping the extension. Paths are typed escaped for a shell with
  backslashes: `it\'s\ \"q\".txt`, `\$HOME\;\`x\`\&.txt`. A leading `-` is harmless inside an
  absolute path.
- **Landing folder.** `<state>/rex/uploads/<pid>-<instance>/<block uuid>/<ref uuid>/<name>`, files
  0600 in 0700 folders: `~/.local/state/rex/uploads` on Linux, `~/Library/Application
  Support/rex/uploads` on macOS. Closing the block deletes its folder.
- **Download.** After the WELCOME the server sends the file in binary messages (32 KiB in
  practice) and closes with 1000; closing with 1000 cancels. Refusals: `not_found`, and
  `bad_request` for a folder ("is a directory"), a device ("not a regular file") or a file the
  server can't open ("permission denied"). `version` is left out while the file changed in the
  last second; with `if_none_match` set to a current version the answer is `not_modified`.
- **Support.** A server without the methods answers `method_not_found`. The app asks with a `ref`
  the server must refuse: a server that has them answers `bad_request` and reserves nothing.

## Events handled

- Top level: `session_created`, `session_destroyed`, `session_moved` (`session.list`, read as for
  a dropped one below), `hosts_changed` (hosts, then creators), `block_creators_changed`, `keymap_changed`, `client_joined`,
  `client_left`, `client_prompt_requested`, `client_prompt_ended`, `client_perform_requested`,
  `event_dropped`, `session_event`.
- Inside `session_event`: `session_view_changed` (re-read if the revision is newer),
  `session_label_changed`, `block_created`, `block_event`, `creator_changed` (re-read the
  creators), and `window_created`, `window_closed`, `window_label_changed`,
  `active_window_changed`, `block_closed`, `block_owner_changed`, which trigger a debounced
  `session.view`.
- An event of a type the app doesn't know is skipped, at the top level, in a session and in a
  block.
- `block_event` names: `title_changed`, `pwd_changed`, `process_changed`,
  `program_status_changed`, `program_status_removed`, `bell`, `child_exited`,
  `desktop_notification` (a notice toast, [notifications.md](notifications.md)), `progress_report`
  (a progress ring, [sidebar.md](sidebar.md)), `ports_changed` (a pane's ports, kept for every local
  terminal; [terminal.md](terminal.md), Ports).

### Progress and notices (terminal block events)

| Event | Payload |
| --- | --- |
| `progress_report` | `state` set, indeterminate, pause, error or remove; `progress` 0 to 100 (the schema allows 255, the app clamps). `\e]9;4;1` without a value comes as `set` with 0, `\e]9;4;2` as `error` alone. Repeats are sent, also identical ones. No method reads the current value. |
| `desktop_notification` | `title` (empty for OSC 9) and `body` |

Compatibility: neither is in any `llms.txt`; both are listed at runtime in the terminal creator's
`api.events` (`block_creator.list`). The app uses them only for blocks whose host's terminal
creator lists them (`ServerConnection.sendsEvent`); an unknown or failed creator list counts as
absent. Without them the app shows no ring and no notice. Nothing is probed or sent for either.
Unknown `state` values are ignored.

## Dropped events (`event_dropped`, revisions 17 to 19)

The server sends `event_dropped` in place of an event it couldn't send, with that event's `seq`,
so no gap shows. From revision 19 that includes an event over the message limit.
`ServerConnection.recover(dropped:)` reads back only what the lost event would have changed
(`DroppedEvent.recovery`); a full sync is the last resort, because it reads every session and
features hang work on it.

| Dropped `event_type` | Read again |
| --- | --- |
| `block_event` (with `block_id`) | that block's status, title and process, once per block for a burst, then the handlers registered for its `block_event_name` (`router.on(blockEvent:)`). The session comes from the event, or from the view that holds the block. Never a full sync. |
| `creator_changed`, `block_creators_changed` | `block_creator.list` |
| `session_created`, `session_destroyed`, `session_moved` | `session.list`, once for a burst and one at a time: gone sessions leave, new ones are attached, the order is the server's. An event while it is out asks for one more read; a read an event or a full sync came after is dropped |
| `hosts_changed` | `hosts.list` and `block_creator.list` |
| `keymap_changed` | `client.keymap` |
| `client_joined`, `client_left`, `client_changed` | the push helper's lookup |
| `client_*_requested` (prompt, call, perform) | nothing: the `call_id` to answer went with the event. A prompt then stays open on the other apps, or runs out its `timeout_ms` |
| `client_prompt_ended`, `client_performed`, `client_script_events_dropped`, `tailscale_status_changed` | nothing: the app keeps no state for them |
| any other type with a `session_id` | that session's view (`session.view`), once for a burst |
| any other type without one | a full sync |

A status read back this way doesn't toast, as after any resync. A dropped `desktop_notification`
is lost. A dropped `progress_report` clears that pane's ring until the next report (its handler).
A metadata read is older than any live event that arrives while it is out: what such an event set
(status, title or process) is kept, and the read fills in the rest.

## Prompts (`client_prompt_requested`, revision 17)

An action from the configuration file that calls `rex.ui` asks every connected app a question;
the first answer wins. The app shows the questions of actions it ran itself, and offers one at a
time of the others (docs/goto.md, Questions); every other one is declined. `ServerConnection.receivePrompt` answers each it isn't given with
`client.reply {call_id, error: {code: "not_supported"}}` in the turn the event arrives
(`RexControl.post`), which takes only this app out of the prompt: it stays open on the Mac. The
decline is the same at every revision, so a prompt that reaches an older connection isn't left
waiting.

`prompts.onPrompt` is the hook for a feature that shows prompts: it gets a `PromptRequest`
(`call_id`, `action`, the prompt, `timeout_ms`, when it came and on which `connectionSerial`) and
returns true to take it, after which it owes the reply. A prompt whose `kind` isn't `input` or
`pick` is declined without asking the hook. `prompts.onPromptEnded` passes on
`client_prompt_ended`. A `call_id` belongs to its connection: after a reconnect the holder drops
the prompt without replying (`prompts.onConnected`). `Questions` holds the hook and gives each
prompt to one window's palette.

The palette (`GoToCenter`) takes a prompt as its own only on a connection at revision 17 or later, when its
`action` names a Lua or block action this phone ran (from a key or the palette) on the same
server and connection, and on the pane of its `block_id` where it has one, whose `client.action` has left and hasn't answered yet, sent within 10 s (or
answered from here since), of kind `input` or `pick`, and the tent board isn't up. It replies
with `client.reply` straight on `RexControl`, never through the pane's input queue, where the
waiting `client.action` holds the one slot: `{"text": …}`, `{"ids": […]}` or
`{"cancelled": true}`. A `bad_request` answer keeps the question open; anything else closes it.
Questions taken while one shows wait their turn and keep their `timeout_ms`.

A client that holds a prompt gets no other: the server fails the next action's question with `busy`.
Its decline frees it only once the server has it, so the app waits for that answer before its own
`client.action`. `client_prompt_ended` says `answered` for a cancel by another client too. The panes
of a plugin ask in the same way from server revision 75, with the action's full name; `block_id`
comes from revision 74 (`PromptRequest.isPaneQuestion`). Once declined by every app, such a pane asks
in itself.

## Actions other clients ask for (`client_perform_requested`)

`client.perform` asks one client to perform one of its own actions. The server passes it on as
`client_perform_requested` (`call_id`, `action`, `args`, `origin`, unchecked `session_id` and
`block_id`, `requester`), waits 10 s for that client's `client.reply`, and holds its next request
to the client until then. The reply is `{call_id, result: null}` or an error with `not_supported`,
`refused` or `internal`, whose message the caller sees. Once a client has listed its actions with
`client.keymap`, the server itself refuses any other action for it.

The app takes one action, `client.url.open`, and lists it (`KeyActions.declared`); every other is
answered `not_supported`. The answer always goes out in the turn the event arrives
(`prompts.onPerform`, `RexControl.post`): taken means the person was shown the link, not that they
opened it. What it does: [terminal.md](terminal.md), Links a program opens.

`rex open <url>` sends it to the client that owns the pane it runs in (or the one `-C` names), and
Linux servers set `BROWSER=rex-open` in their terminals. Seen on 1.0.1 and 1.1.0-preview.3:

- `args.url` is the link as given: any scheme, `file:` for a path.
- 1.1 adds `args.forward` when a link names a loopback address to come back to (an OAuth
  `redirect_uri`): `port`, `host` as the link spells it (`localhost`, `127.0.0.1`, `::1`), and
  `address` and `pid` when a program in the pane listens on that port already. 1.0 sends the link
  alone.
- A link to localhost comes with no `forward`; the client is expected to reach the computer.
- An error makes `rex open` print the message and exit with a failure.

## Program status (OSC 7501)

Agents report records with `state` idle | working | done | blocked | error, plus `app`
(or `effective_app`), `msg`, `title`, `progress`, and for blocked a `kind` (permission, question,
auth). A block shows its most urgent record: blocked > error > working > done > idle.

`updated_at` is when the report arrived, by the server's clock (RFC 3339, with the computer's
offset on Windows). It is the only thing in a record that changes from one wait to the next, and it
changes for every report, also one that says the same again. There is no revision, count or start
time. The app keeps it as text (`ProgramStatus.reportedAt`) for blocked records, to tell the same
words asked twice apart ([glance.md](glance.md), Actions from the wrist), and for done and error
ones, to tell a new result from one already seen ([sidebar.md](sidebar.md), New results).

## Keymap

`client.keymap` returns Rex's defaults under the user's `init.lua`. The app sends the actions it
can perform (`KeyActions`) and its default layer (`KeyDefaults`), keeps single-key bindings, and
re-reads on `keymap_changed`. Bindings to actions the app lacks fall through to the next binding
or the terminal; config-file and block actions run on the server with `client.action`; keys bound
to Lua functions go to `client.key`.

A key bound to a block's action is for the panes of that creator only: in any other pane it runs the next
binding, or goes to the pane (`KeymapStore.bindings(in:)`). From revision 69 the binding says so in
`block_type`, the terminal's own actions included (a ⌘K bound to Clear Terminal is a shell's key). Below
69 it says nothing, and the server refuses the action in another pane (`conflict`), with the key lost. There
the app reads it off the action's name: a method of a creator in the creator list. Until that list is
read, or for a name no creator has, the key is taken in every pane, as the server lists it.

A sync reads it again only for another process, configuration hash (`server_status.config.hash`, empty
without a file), client or revision than the last whole read's (`KeymapStore.load(ifNot:hash:)`). The
client counts: the server keeps the actions this call declares by client, for `client.inspect` and
`client.perform`.

The request asks `server_actions: "configured"` (about 2 KB instead of about 20 KB for `all`),
and the app keeps the reply's `actions` with `kind: "lua"` for the palette's rows
(`KeymapStore.luaActions`). A server that ignores `server_actions` lists everything; only the
`lua` entries count, so the rows are the same. A key runs an action with `origin: "key"`; a row
of the palette with `origin: "palette"` (docs/goto.md, Running). With no tab on screen the
palette's `client.action` leaves out `session_id`. `pane.copy_mode.*` and `client.tab.mute` are
the Mac app's own: their keys stay unbound on the phone and never reach `client.action`.

## Ports and dial tunnels (revisions 14 and 15)

`com.superlogical.terminal.ports` (revision 15; `revision_too_low` below) answers `status` (ok,
partial, unsupported; anything else counts as partial), `ports[]` (`port`, `address` as an IP
literal, `protocol`, `first_seen_at`, `pid` when known), `processes[]` and `truncated`. It doesn't
wake an idle terminal: read it once, then follow the `ports_changed` block event, which carries
the same reply. A `ports_changed` also reaches a revision-13 connection to a newer server, so
the event is never a gate. A truncated reply keeps the entries that came; the app reads no blob.

A dial tunnel is a block of flavor `com.superlogical.tunnel.dial` (listed by
`block_creator.list` for the server's host), made with `session.new_block` and options `host`,
`port` and `client_address`. It starts detached, owned by the client that made it, and is in no
view; `session.list_blocks` lists it (`placement` detached), and so does `rex forward ls`. Its
`block_created`, `block_owner_changed` and `block_closed` reach every attached client. Rex never
removes one, and it survives a server restart without an owner, so its maker closes it
(`block.close`). Each TCP connection is a data connection: `data.connect` with `data_ref_id`
`conn:<uuid>` and subprotocol `rex.data.bytes.v1`, then HELLO and WELCOME, then bytes both ways
(`TunnelRelay` records the rules: at most 64 KiB per message from the client, an empty message
is a half-close, 1001 with no bytes is a refused target, 4000 a closed block, 4006 not the
owner). The same holds on macOS and Linux servers.
