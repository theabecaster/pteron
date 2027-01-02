# Pteron

An iOS remote for Rex, a terminal multiplexer. The app connects to a Rex server's control API and
terminal data stream over the server's Tailscale HTTPS address, draws panes with libghostty-vt and
its own Metal renderer, and creates, splits, resizes and types into real Rex sessions. It is built
for the iPhone Duo and works on any iPhone and iPad. `Relay/` holds Pteron Beacon, a Rust program for
macOS, Linux and Windows that sends push notifications for Rex events, and `Gateway/` the
Cloudflare Worker that passes them to Apple.

Stack: Swift 6 language mode, SwiftUI + UIKit, iOS 18, Xcode 27.2, XcodeGen, libghostty-vt (a
static xcframework built locally), Swift Testing and XCTest. For Rex over SSH, and only for that:
a patched copy of Apple's swift-nio-ssh (`Packages/NIOSSH`) and the Apple packages it needs, at
exact versions. No other app dependencies; a new one needs the owner's yes. Beacon is Rust
(tokio, rustls; `Relay/Cargo.lock` pins them) and the gateway is TypeScript on Cloudflare
Workers with D1. Bundle id `dev.abrahamgonzalez.rexduo`
stays fixed: App Store Connect and the APNs topic depend on it.

## Product principles

- **Mac-like.** The app is the Rex Mac app on a phone: a sidebar beside or over the tab, or, in
  tab mode, the Mac's tabs above in the title bar's place with no sidebar; splits laid
  out as the Mac lays them out, Rex's keymap. Keep chrome off the terminal: no toolbars, badges or
  standing overlays on a pane, only short-lived notices and controls that show just while they
  apply (the jump-to-bottom button, only while scrolled into history), because every point of
  chrome costs rows of text.
- **Few settings.** Settings holds only what a user would choose and understand: servers, a theme
  for Light and Dark Mode, text size, the key bar layout, notifications, Require Face ID. Pick the best value for
  everything else and record it under "Fixed choices" in `Prefs`.
- **Performance first.** The main thread only hands bytes on; parsing and drawing run elsewhere.
  `scripts/bench/budgets.mjs` holds the budgets, and a change to a measured path runs the benchmark.
- **Postures come from the window and the fold.** Layout follows the window's size and the fold's
  reserved region (`Arrangement` in `State/Posture.swift`), never the orientation, the device model
  or the hinge, so it also works in Split View and on other iPhones. The hinge is read in one
  place, `TentDetector`, and only to decide when the agent board comes and goes while the phone
  stands as a tent; the board lays itself out from its own size like everything else.

## Map

- `Packages/RexKit`: the protocol layer. `RexControl` (control socket and RPC), models,
  `TerminalStream` (data socket, reconnect, input queue, `APCFilter`, `DataFrame`), `SpareSocket` (the data socket a
  launch opens ahead of its first pane), file transfer,
  folder listing (`DirLister`), `ShellEscape`, the connection log (`ConnectionLog`) and the reconnect rules (`ReconnectPolicy`, `RouteWatch`,
  `ReconnectGovernor`; docs/architecture.md, Offline). Foundation only,
  so it tests on macOS.
- `Packages/RexSSH`: Rex over SSH (docs/architecture.md, SSH): `SSHTransport`, the `RexTransport` whose
  sockets are channels of one `SSHLink` (`SSHWebSocket`), the host key check, the sign-in and
  `SSHFailure`. A package of its own, so RexKit stays Foundation only. Its tests run an SSH
  server in the process; `scripts/ssh-check.sh` and `scripts/ssh-linux-check.sh` run some of them
  against a real `sshd`, on macOS and in a Linux container.
- `Packages/NIOSSH`: the SSH library, a copy of swift-nio-ssh with our patches (`PATCHES.md` there).
  Only RexSSH imports it. Never edit it by hand without its patch: `scripts/check-nio-ssh.sh`
  compares it with upstream, and a weekly job reports upstream's news.
- `Packages/RexGlance`: what the app shares with its extensions (docs/glance.md). `GlanceModel`
  holds `Brand` (the product's names), the `rexduo:` links that open the app (`DeepLink`,
  `PaneLink`), and the snapshot of the agents that the app writes and the widgets read, with
  everything decided from it. Foundation only, so it tests on macOS. `GlanceUI` holds what the
  widgets draw with (colors, the ring, type): SwiftUI only.
- `PteronWidgets`: the app extension with the agents widget (Home Screen sizes and Lock Screen
  accessories), which only reads the snapshot, the widget of a Rex action, and the controls
  ("Open Pteron", "Jump to Waiting", "Run Rex Action") for Control Center, the Lock Screen and the
  Action button, which only open the app with a link; `OpenLinkIntent.swift` and
  `ActionEntity.swift` there are compiled into the app as well, where the system runs them.
  `Views/` is compiled into the app's tests too, which draw every size and state.
- `PteronShare`: the share extension: what another app shares goes into the App Group for the agent
  the person picks, and the app puts it in that agent's draft (docs/architecture.md, Share to
  Pteron). It connects to nothing. `Views/`, `ShareKind.swift` and `ShareLoader.swift` are compiled into the app's tests.
- `PteronWatch`: the watch app: the agents as the iPhone app last saw them, from the snapshot
  the phone sends (docs/glance.md, The watch). It connects to nothing, and sends the phone one
  thing: Enter or Interrupt for a waiting agent, after a confirmation. `PteronWatchWidgets`: its complications and Smart Stack widget, which reuse the
  Lock Screen views and the timeline of `PteronWidgets`. `PteronWatchTests`: their tests, run
  on a watchOS simulator with the scheme `PteronWatch`.
- `Pteron/State`: `AppModel` (what the app knows), `WindowModel` (what one window shows;
  docs/architecture.md, Windows), `AppWindows` (every window: which is in use, which shows a tab, new
  ones), one `ServerConnection` per server, `Prefs`, `AgentNotifier`,
  `TerminalFonts` (the panes' font; docs/architecture.md), `PushRegistrar`,
  `SSHAccess` (this phone's key and what it remembers of computers over SSH; docs/architecture.md, SSH),
  `ComputerReadings` (Keep Awake and whether a computer is busy, as its Beacon says;
  docs/notifications.md, The computer itself), `Posture.swift` (arrangement, sidebar state), `ConnectionProblem`, `NetworkWatch`,
  `WindowsSetup` (installing Beacon on Windows: which installer a computer takes, the bootstrap's
  command, when the setup code may be typed there), `ConnectionDiagnostics` (the connection log's file and the file Send Diagnostics shares;
  docs/architecture.md, The connection log), `DiagnosticReports` (the system's crash and hang
  reports, the newest 20), `PaneFolder` (the folder a new shell starts in), `SavedTabs` (when a tab shows its saved text, `LastTab.swift`, in place
  of the live one, and its file for the next launch, `LastTabStore`; docs/architecture.md, Last tab), `LaunchLive` (when the launch's splash may hurry; docs/architecture.md, The opening), `Drafts/` (what waits
  in the panes' Compose, on disk, and `ComposeIntake`, the one way to add to it, the messages sent before, `RecentMessages`,
  and `ShareIntake`, what other apps shared, into the drafts; docs/architecture.md, Drafts), `StartStagger` (which computer a
  launch starts first), `ComputerOrder` (moving a computer in the list), `SessionState` (a session's top agent
  state, for the session pickers' rows),
  `TunnelProbe` (asks Tailscale's own service on the phone, for that log only),
  `TabsAhead` (loads the tabs of the open session before they are opened, by `AheadPolicy`; docs/terminal.md, Parking), `GlanceWriter` (the snapshot's one writer), `GlanceBridge` (sends each written snapshot to the
  watch), `GlanceActions` (answers the watch's Enter and Interrupt: status read, guard, one
  write), `AgentReport` (what an agent's row showed, which its swipe's Enter and Interrupt are
  held to), `SeenResults` (which finished agents the person has looked at; docs/architecture.md,
  Results seen), `NextAgent` (where Next Agent goes; docs/goto.md), `CloseUndo` (which close the Undo notice may bring back; docs/goto.md), `NotificationActions` (the same two on a question's notification, through
  `GlanceActions`, and Reply on a finished one's), `ReplySender` (a reply's one fate: a draft on disk, then
  `GlanceActions.reply`), `PaneLook` (what a reply is checked against), `AgentPrompt` (an agent's own message field on its screen),
  `ReturnRead` (whether a return to the front reads a computer again; docs/architecture.md, Return to the front), `ScenePhases` (what each scene phase asks; servers
  start at the first one that shows the app), `CloseNext` (what shows when the tab on screen
  closes; docs/architecture.md), `AppLock` (Require Face ID;
  docs/architecture.md, Require Face ID), `ScreenAwake` (the one owner of the idle timer;
  docs/architecture.md, Keeping the screen on), `SampleComputer` (the sample computer's id, name and pairing
  code; docs/architecture.md, The sample computer).
- `Pteron/Features/<Feature>`: Sidebar (machines, sessions and tabs, folding, and the Agents
  mode; docs/sidebar.md), Tab (window screen, title bar gestures, split math, floating windows, and tab mode's strip:
  `TabStrip`, its layout `StripLayout`, the chips, the session popover, `StripRoutes` and
  `DismissalWait`; docs/tab-mode.md),
  Terminal (`PaneView` → UIKit `TerminalHost` → `GhosttyTerminalView`; `PaneBlockActions` lists what a pane
  that isn't a shell can do; `HostFactory` makes a pane's terminal, `TerminalHostPool` keeps the panes on screen and parks the ones that left it last (docs/terminal.md, Parking) and `WindowPanes` what a window has over them; `Ghostty/` is the engine,
  `Selection/` the touch selection UI, `Predict/` predicted echo on a slow link (docs/terminal.md, Predicted echo), `Find/` find in history (docs/terminal.md, Find), `Perf/` the benchmark's replay and probe), KeyBar (the key bar's three capsules, the setup Settings arranges and Compose; docs/terminal.md, Input and Compose), Keyboard
  (hardware keys, Rex's keymap, `TypingAids`: the system keyboard's corrections in an agent's prompt), Settings, Notifications (toasts), Offline (the offline screen, and a tab's saved text, `SavedTabView`; docs/architecture.md, Last tab), Lock (the cover of Require
  Face ID), Onboarding (the
  first-run guide and Setup Guide's checklist; docs/architecture.md, First run),
  Pairing ("Pair via QR Code": the scanner and the check before a server is added; its logic is
  `State/Pairing.swift`; and Connect with SSH: `SSHCards`, with its logic in `State/SSHModel.swift`;
  docs/architecture.md, Pairing), Board (the agent board of tent mode; docs/duo-layout.md, Tent mode), Files (sending photos and files to a pane, drops, Open from a selection, the file
  browser of a pane and Insert Path; docs/terminal.md, Files), Ports (a computer's dev server in the app's own browser through a Rex dial
  tunnel: the pane menu's row and tapped `localhost` links, and Mark Up Page; docs/terminal.md, Ports), Links (the
  notice for a link a program asks to open, decided by `State/LinkCenter`, and the in-app page of a
  sign-in that comes back to the computer; docs/terminal.md, Links a program opens), GoTo (Go to
  Anything, Change Session and the command palette, and the questions Rex actions ask;
  docs/goto.md), RunAction (the card that asks before a Rex action from a control,
  a widget or a shortcut runs; docs/glance.md, Run Rex Action), Changes (a pane's Git changes, read by its computer's Beacon, and comments on their
  lines that go into its Compose; `State/ChangesChannel`, `State/ChangesReview`; docs/changes.md), NewTask (a folder, an agent
  and a first message, started in a new tab; docs/new-task.md), Agents (an agent's last answer as text, read by
  its computer's Beacon, and the permission for it; `State/LastAnswer`, `State/AnswerText`,
  `State/AgentAccess`; docs/last-answer.md; and answering what it asks, `State/AgentChoice`, `State/ChoiceLook`,
  `State/ChoiceAnswers`; docs/agent-choices.md), RootApproval (approving a root
  command of a Linux computer with Face ID, and its setup; `State/Root*.swift`; docs/root-commands.md).
- `Pteron/App`: entry point, `RootView` (sidebar and tab for the window and the fold), launch
  transition.
- `Pteron/DesignSystem`: terminal themes, chrome colors derived from them, fonts, glass, the
  window controls' room (`WindowControls`).
- `PteronTests`: app tests, run in the simulator. Beacon tests live in `Relay/src`.
- `Root/`: the program that runs one command as root on a Linux computer after the paired phone
  signed it, not released. `main.rs` is both sides: `serve.rs` (root, one process for each
  request, started by systemd) and `caller.rs` (`pteron-sudo`, the account's side); `setup.rs` and
  `pair.rs` are `install`, `pair` and `remove`, for an administrator at a terminal, and
  `setup.txt` is the line that installs it. The library
  holds everything that needs no rights; all `unsafe` code is in `system.rs`. `examples/stand_in`
  plays Beacon and the phone, and `machine/` prepares disposable machines for it. `package.sh`
  makes a release of the files that a green run of `root.yml` built and tested.
- `Gateway/`: the push gateway. It holds the APNs key and the phones' APNs tokens; a Beacon holds
  only a per-phone secret (`Gateway/README.md`). `Relay/release.sh` publishes Beacon releases and
  `Relay/setup.sh` is the Mac and Linux installer: the app runs it in a tab on the computer to
  install the Beacon from the phone, and it is published as `install.sh` for a manual install.
  Windows's installer is `Relay/install.ps1`, published as itself; the app runs it through
  `Relay/install-bootstrap.ps1` (docs/helper.md).
- `Brand/`: the brand art under neutral names: the app's and Beacon's icons (Icon Composer
  documents), the launch art and its outline, the glyph, and `make-launch-art.swift`, which
  writes the launch image and `Pteron/App/LaunchArt.swift` from them.
- `scripts/`: `check-brand.sh` (no earlier product name outside the places that must keep
  one), the Ghostty build and checks, the benchmark (`bench/`), the App Store art (`store/`;
  docs/release.md, Store art), release through a build Mac.
- Glossary: Rex's *window* is a tab in the UI, *block* is a pane. Code keeps Rex's names
  (`WindowInfo`, `blockID`) to match the server's `/llms.txt`; user-facing text says tab and pane.

## Build, run, test

`Pteron.xcodeproj` is generated and untracked: edit `project.yml`, and run `xcodegen generate`
after cloning and after adding, moving or deleting a file. `Vendor/` (gitignored) holds
libghostty-vt, which a fresh clone builds once before anything else (Apple silicon, about 130 s
and 1.3 GB). An agent worktree can symlink another checkout's `Vendor` instead.

```sh
scripts/build-ghostty.sh                  # builds Vendor/GhosttyVt.xcframework; no-op when current
xcodegen generate
xcrun simctl list devices available       # pick a simulator id
xcodebuild -project Pteron.xcodeproj -scheme Pteron -destination id=<sim-id> \
  -derivedDataPath build/dd build         # `test` instead of `build` runs PteronTests (~1 min)
swift test --package-path Packages/RexKit         # protocol and stream tests on macOS, ~15 s
swift test --package-path Packages/RexGlance      # links, the snapshot, the watch's rules and the widgets' colors, on macOS
swift test --package-path Packages/RexSSH         # Rex over SSH, against a server in the process, ~20 s (fetches its packages once)
scripts/ssh-check.sh                              # the same against a real sshd of its own on 127.0.0.1, never the system's
xcodebuild -project Pteron.xcodeproj -scheme PteronWatch -destination id=<watch-sim-id> \
  -derivedDataPath build/dd-watch test    # the watch app's tests; needs a watchOS simulator runtime
cargo test --manifest-path Relay/Cargo.toml       # helper: push policy, payloads, gateway client, updates
(cd Gateway && npm ci && npx vitest run)          # gateway: API, limits, the APNs call (mocked)
```

- The shaders (`*.metal`) need Xcode's Metal toolchain, a separate download (docs/development.md,
  Requirements). Never compile one from source at run time.
- Every app build runs `scripts/check-ghostty.sh` first. A missing or stale framework stops the build
  with one line saying to run `scripts/build-ghostty.sh`. How the build, patches and symbol check
  work: [docs/ghostty-engine.md](docs/ghostty-engine.md), Toolchain.
- To re-pin Ghostty: [docs/ghostty-engine.md](docs/ghostty-engine.md), Toolchain (it includes the
  licence check).
- Use a concrete simulator id: the framework's simulator slice is arm64 only, and
  `generic/platform=iOS Simulator` also builds x86_64. A Release simulator build needs
  `ONLY_ACTIVE_ARCH=YES` for the same reason.
- The app builds with zero warnings from our code. Keep it that way.
- After a change, run the tests for the layer you touched. For UI, run the app and look at a
  screenshot (`xcrun simctl io <id> screenshot --display=LCD out.png` on the Duo simulator shows the
  folded screen only). For other postures use `-simulateDuo` on an iPad simulator. An iPad
  window is laid out as the Duo's open screen when wide and as its folded screen when narrow;
  check a small window too (window controls, docs/duo-layout.md, iPad).
- Run app tests serially, never with parallel-testing flags: parallel workers give false failures.
- A test waits for something that must happen with `eventually` (`PteronTests/Eventually.swift`), never
  with a loop or a limit of its own.
- After a change to the feed path, the renderer or the host's main-thread work, run
  `scripts/bench/run.sh <sim-id>` (about 5 minutes, no server). It fails when a number passes its
  budget (docs/ghostty-engine.md, Measurements).
- `scripts/gate.sh` is the check before merging or shipping: app tests and a Release build on a
  fresh simulator, our warnings, and `check-brand.sh`.
- Heavy work (the gate, archives) can run on a build Mac: `scripts/sync-macdesk.sh [-n] [dir]`
  copies the tree (`PTERON_BUILD_HOST` picks the host), then run it there over ssh. Other work shares
  those Macs: hold the `~/rexduo-build.lock` folder (`mkdir`) while you use one, and check its load.
- Releases (device installs, TestFlight, Beacon's packaging): [docs/release.md](docs/release.md).
  Every push to `dev` that passes CI goes to TestFlight and its testers by itself, so push only
  what is ready for them and update `docs/whats-new.txt` with it.
- CI (`.github/workflows/ci.yml`) runs the app tests in three parts side by side (`app-tests`; `build`
  passes when all of them did), the package tests (`packages`) and the watch app's
  (`watch`) on GitHub's `xcode-27` runners, the brand check and `cargo test` on Linux (job `helper`),
  the tests of `Root/` there (`root`; as root on disposable machines in `root.yml`),
  and `cargo test` and install.ps1's test on Windows (job `helper-windows`), for pushes to main and
  dev and pull requests. `scripts/test-parts.mjs` splits the app tests from xcodebuild's own list, so
  a new test class needs nothing there.
  Fork pull requests run only after the owner approves them. The owner and their agents may merge
  straight to dev (admin bypass) after building and testing locally; don't wait on CI.
- Branches: work starts from `dev` and merges into it (docs/release.md, Branches). `main` holds
  what is on the App Store; it changes only when a version goes live there.

## Debug launch arguments

Pass them after the bundle id: `xcrun simctl launch <id> dev.abrahamgonzalez.rexduo -autoOpen zz-test`.
Use `-autoOpen <label>` to open a throwaway session and `-simulateDuo <posture>` to check Duo layouts.
The full list (offline, network, layout, input, replay and perf arguments) is in `docs/debug-args.md`.

## Safety: the app drives real sessions

A fresh install has no servers. A simulator connects to the servers saved in it or passed with
`-servers`, which are real Rex servers where real agent sessions run. Fit mode
claims the pane you view and resizes it on the Mac, and the key bar and `-typeTest` type into a real
shell.

- Test only in throwaway sessions you create, named `zz-…` (`rex new zz-test`), and close them
  afterwards. Don't open, type into, resize, rename, split or close any other session, and subscribe
  to events of your own sessions only (no `rex events --all`).
- Every launch with `-servers` carries `-autoOpen zz-…`: without it the app opens and fit-claims
  a real tab. For a launch check that touches no pane, use `-autoOpen zz-none -sizing mirror`.
- Don't rename the Rex session you run in, even when a hook asks: it holds other tabs.
- Unit tests run inside the app, which doesn't connect while it hosts tests.
- `scripts/install-duo.sh`, `scripts/ship-macdesk.sh <build>` and `Relay/package.sh` (without
  `--no-notarize`) install on a phone, upload or notarize. Run them only when asked.
  `scripts/sync-macdesk.sh` overwrites only a `rexduo-build*` folder in the build Mac's home; `-n`
  lists what it would change.
- Beacon runs on the developer's machines next to other agents' sessions. Test it with a
  foreground `--dry-run` after stopping the service (Relay/README.md, "Verify by hand"). Never
  restart Rex.
- Never install `Root/`'s program or run `Root/machine/` or `stand_in` on a computer that somebody
  uses: they need root and change system files. GitHub's machines run them (`root.yml`).
- `.asc.env` and `~/.appstoreconnect/private_keys/` hold App Store Connect and APNs keys, and
  `~/.config/rexduo/helper-update.key` signs Beacon releases. Don't print, copy or commit them.
  This repository is public: no key, token or secret goes into a commit. The APNs key lives only
  in the gateway's Workers Secret; Beacon binaries hold no key.
- `Gateway/scripts/deploy.sh` changes the live gateway every Beacon depends on, and
  `Relay/release.sh --publish` ships a version every installed Beacon then installs by itself.
  Run them only when asked.

## Conventions

- Inject dependencies through `init` or `@Environment`; don't add a `static let shared`.
  `Prefs.shared` is the app's one instance, read directly only where SwiftUI doesn't reach (the
  UIKit key bar and terminal host, the replay screen).
- Put pure logic (parsing, byte encoding, layout math) in its own type with tests, not in views.
- The product name lives in GlanceModel's `Brand` and `Relay/src/brand.rs`, the brand art in `Brand/`.
  Code and folders say Pteron. These keep the old spelling, because shipped apps, installed Beacons,
  App Store Connect, Gateway data and release downloads hold them (never rename one):
  - bundle ids (`dev.abrahamgonzalez.rexduo*`), the APNs topic, the App Group, the widget and control
    kinds, the `rexduo:` URL scheme, the keychain services;
  - hash and signature domains (`rexduo-*-v1`, `rex-duo-helper|…`), the setup marker `rexduo-setup`,
    the test push thread `rexduo-test`;
  - the gateway Worker, host and D1 database `rexduo-push`, and the GitHub release URL
    `github.com/theabecaster/rexduo` with its asset names;
  - the Beacon crate, binaries, launchd labels, `REXDUO_LABEL`, `REX_DUO_DRY_RUN`, state dirs and
    `~/.config/rexduo/helper-update.key`;
  - log subsystems and queue labels, the UTType, test fixtures, and the macdesk lock
    `~/rexduo-build.lock` with the `~/rexduo-build*` folders.
- RexKit doesn't import UIKit or SwiftUI; the app passes in what it needs (`ClientInfo`).
- UI and state types are `@MainActor`. Use `@unchecked Sendable` or `nonisolated(unsafe)` only with a
  comment that says why it is safe.
- Socket callbacks check their generation counter before touching state, so a stale socket can't
  overwrite fresh state after a reconnect.
- Send terminal input through `TerminalStream.send`, and key-bound server calls through its
  `perform(action:)` and `forward(key:)`. They share one queue with one request in flight because
  Rex doesn't order concurrent block calls, and a request that left is never resent because
  `terminal.write` has no sequence number (docs/terminal.md, Input). Input that answers from
  elsewhere (the watch) goes through the same queue with `sendOnce`: now or not at all.
- Nothing reaches a program state the user did not see. While a stream catches up its fence
  holds typed bytes and sends them only over an exact screen; reports and actions are dropped
  (docs/terminal.md, The catch-up fence). Bytes made from a place on the screen go through
  `engineSendReport`, never `engineSend`.
- `RexControl` is the only thing that retries a lost connection. Code that needs it waits for
  `observeConnected` instead of polling.
- Other sessions work in parallel worktrees. Keep diffs to what the task needs; move files with `git mv`.
- Put worktrees in the repository's `.claude/worktrees/<name>` (gitignored), never beside the
  checkout or in the home folder: `git worktree add .claude/worktrees/<name> -b <branch> dev`.
  Remove a worktree and its branch once the branch is merged or dropped.
- Commits: imperative subject, plain message, no AI attribution or trailers.
- Clean up what you create: simulators (`xcrun simctl delete <id>`), `build/`, `.build/`,
  `Relay/target/` and finished worktrees.

## Docs

[docs/development.md](docs/development.md) is the entry point for human developers; the README
is for users. Read the one for the area you touch:

- [docs/architecture.md](docs/architecture.md): layers, data flow, offline handling, concurrency,
  where new code goes.
- [docs/rex-protocol.md](docs/rex-protocol.md): the control API methods and events the app uses.
- [docs/terminal.md](docs/terminal.md): data stream, reconnect, fit and mirror, gestures, input.
- [docs/ghostty-engine.md](docs/ghostty-engine.md): the engine, threads and locks, snapshot restore,
  toolchain and patches, measurements. [docs/ghostty-api-notes.md](docs/ghostty-api-notes.md):
  libghostty-vt rules the engine relies on.
- [docs/selection.md](docs/selection.md): touch selection (loupe, handles, haptics).
- [docs/goto.md](docs/goto.md): the palette (Go to Anything, Change Session, commands), its
  ranking, the keyboard hold, and questions from the phone's own runs.
- [docs/new-task.md](docs/new-task.md): New Task: how each agent is started, where its message is
  until the agent has it.
- [docs/terminal-checklist.md](docs/terminal-checklist.md): what the terminal must do, the test for
  each row, and the manual device scripts.
- [docs/changes.md](docs/changes.md): a pane's Git changes, the comments on them, and which agent
  they go to.
- [docs/last-answer.md](docs/last-answer.md): an agent's last answer: when it is offered, the permission, how a wrong
  or late one is kept out.
- [docs/root-commands.md](docs/root-commands.md): approving a root command with Face ID: the sheet, the keys, the pairing.
- [docs/agent-choices.md](docs/agent-choices.md): answering an agent's permission or question from the sheet and the
  notification: the permission, what is refused, and how an answer goes once.
- [docs/duo-layout.md](docs/duo-layout.md): sidebar, postures and the Duo's vertical bar.
- [docs/tab-mode.md](docs/tab-mode.md): tab mode: the strip, the chips, the session popover,
  where the sidebar's things are, the crease, the dismissal wait.
- [docs/sidebar.md](docs/sidebar.md): the sidebar's levels, folding, Agents mode, not-added hosts.
- [docs/notifications.md](docs/notifications.md): toasts, permission, push through the helper.
- [docs/glance.md](docs/glance.md): the widgets, the snapshot they read, the watch app, the
  controls, the `rexduo:` links and what each does.
- [docs/release.md](docs/release.md): device installs, TestFlight via a build Mac, Beacon releases.
- [docs/helper.md](docs/helper.md): installing Beacon, how it updates and what it checks.
