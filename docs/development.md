# Development

How to build, test and change Pteron. [AGENTS.md](../AGENTS.md) is the full working guide (the
code map, the safety rules for testing against real sessions, and the conventions), written for
coding agents and just as useful to people. This page is the short way in.

The repository holds three programs:

- `Pteron/`, `Packages/`, `PteronWidgets/`, `PteronShare/` and `PteronWatch/`: the iOS app, its
  widgets, its place in other apps' share sheets and its
  watch app (Swift, SwiftUI and UIKit).
- `Relay/`: Pteron Beacon, which sends push notifications from a Mac, Linux or Windows computer
  (Rust).
- `Gateway/`: the push gateway that passes them to Apple (TypeScript on Cloudflare Workers).

## The name and the brand art

- The product's name is said in two places: `Brand` in `Packages/RexGlance` (the app, the
  controls and every sentence they show) and `Relay/src/brand.rs` (Beacon). `APP_DISPLAY_NAME`
  in `project.yml` repeats it for the Info.plists and `BEACON=` in `Relay/setup.sh` for the
  installer; tests hold both to the constants. Old spellings that must stay are listed in
  AGENTS.md, Conventions (bundle ids, `rexduo://`, `rex-duo-helper`): shipped apps and Beacons
  depend on them.
- `Brand/` holds the art under neutral names: `AppIcon.icon` and `BeaconIcon.icon` (Icon
  Composer documents, compiled by actool), `launch-art.png` and `launch-outline.svg` (the
  launch screen's picture and its outline), `glyph.svg`.
- After a change to the launch art run `swift -O Brand/make-launch-art.swift`. It writes the
  `LaunchMark` image set and `Pteron/App/LaunchArt.swift` (size, outline, zoom pivot, reach
  table), and stops when the picture and the outline disagree. Then run the app tests:
  `LaunchArtTests` pins the numbers, so they change in the same commit as the art.
- `scripts/check-brand.sh` fails when an earlier product name appears outside the places that
  must keep one (its header lists them). CI runs it; run it before a commit that touches text.

## Requirements

- An Apple silicon Mac with Xcode 27.2 and XcodeGen (`brew install xcodegen`).
- Xcode's Metal toolchain, a separate download (once per Xcode): `xcodebuild -downloadComponent
  MetalToolchain`. The app's shaders (`*.metal`) are compiled with it. Without it the app build
  stops with "cannot execute tool 'metal' due to missing Metal Toolchain" and that command.
  `xcrun metal --version` says whether it is there.
- Rust and Cargo, for the helper.
- Node and npm, for the gateway.
- To run the app against something real: a computer with Rex and Tailscale serving on (see the
  [README](../README.md)).

## Build the app

```sh
scripts/build-ghostty.sh   # once: builds the terminal engine into Vendor/ (about 130 s, not committed)
xcodegen generate          # the Xcode project is generated, not committed
xcrun simctl list devices available
xcodebuild -project Pteron.xcodeproj -scheme Pteron -destination id=<simulator id> \
  -derivedDataPath build/dd build
```

- Run `xcodegen generate` again after adding, moving or deleting a file. Change build settings
  in `project.yml`, never in the generated project.
- Every app build first checks that `Vendor/GhosttyVt.xcframework` matches the pins in
  `scripts/ghostty.version`, and stops with one line saying to run `scripts/build-ghostty.sh`
  when it doesn't. How the engine is built and patched, and how to re-pin it:
  [ghostty-engine.md](ghostty-engine.md), Toolchain.
- Use a concrete simulator id. The engine's simulator slice is arm64 only, so
  `generic/platform=iOS Simulator` fails to link.
- The app builds with zero warnings from our code.

## Test

```sh
xcodebuild -project Pteron.xcodeproj -scheme Pteron -destination id=<simulator id> \
  -derivedDataPath build/dd test                  # app tests in the simulator, about 1 minute
swift test --package-path Packages/RexKit         # protocol and stream tests on macOS
swift test --package-path Packages/RexGlance      # what the app shares with its extensions, on macOS
swift test --package-path Packages/RexSSH         # Rex over SSH, on macOS, against a server in the process
SSH_CHECK_REX=$(which rex) swift test --package-path Packages/RexSSH --filter SSHRexTests   # against a real Rex
scripts/ssh-check.sh                              # Rex over SSH against a real sshd
scripts/ssh-linux-check.sh                        # the same on Linux, with four login shells (needs Docker)
xcodebuild -project Pteron.xcodeproj -scheme PteronWatch -destination id=<watch simulator id> \
  -derivedDataPath build/dd-watch test            # the watch app, on a watchOS simulator
cargo test --manifest-path Relay/Cargo.toml       # the helper
(cd Gateway && npm ci && npx vitest run)          # the gateway
```

- `SSHRexTests` starts a Rex server of its own on a Unix socket in a temporary folder, with its own
  state and an empty configuration, and stops it at the end. Your server is not touched. Without
  `SSH_CHECK_REX` the test is skipped.
- `scripts/ssh-check.sh` starts an `sshd` of its own on 127.0.0.1 with its own keys and
  configuration in a temporary folder, and stops it at the end. It never reads `~/.ssh` or touches
  the system's `sshd`, and the server allows nothing but the tests' own sockets.
- A slow or lossy link is a model on the tests' clock, in RexKit's tests: `WeakLink` (delay, rate,
  loss), `WeakTransport` (a connection per WebSocket, or one for all as over SSH), `WeakRexServer`
  and `WeakRig`, which joins them to a real `RexControl` and its panes. `WeakScenarios` holds what
  happens on such a link; a rule for a weak link is proven with one of them, on both transports.
- After a change in `Packages/NIOSSH` run `swift test --package-path Packages/NIOSSH` (upstream's
  tests) and `scripts/check-nio-ssh.sh`, which fails when the copy isn't upstream plus the patches.
- A change to the terminal's feed path, renderer or main-thread work also runs the benchmark,
  `scripts/bench/run.sh <simulator id>` (about 5 minutes, no server needed). It fails when a
  number passes its budget ([ghostty-engine.md](ghostty-engine.md), Measurements).
- `scripts/record-agent-fixtures.py` records Claude Code's and Codex's message field for predicted
  echo, in the format of `scripts/record-echo-fixtures.py`. It needs Docker and `Vendor/`. `prepare`
  makes a container with both programs, an invented key and a stand-in model server, and then cuts
  its network; a run with names, or none for all, writes to `$REC_OUT` (`REC_SHOW=1` prints the
  screens); `remove` removes the container and its image. Nothing of yours is in the container, and
  no agent runs in a Rex pane. A recording goes to `PteronTests/Fixtures/echo/echo-<name>.json`.
- [terminal-checklist.md](terminal-checklist.md) lists what the terminal must do, the test for
  each item, and the manual scripts to run on a device.
- Launch arguments for testing (simulated postures, offline screens, replays, the helper setup
  sheet) are in [debug-args.md](debug-args.md).

**The app drives real sessions.** A simulator connects to real Rex servers, resizes the pane you
look at, and types into real shells. Test only in throwaway sessions you create, named `zz-…`
(`rex new zz-test`), and close them afterwards. AGENTS.md, "Safety", has the rest.

### The slow link benchmark

`scripts/bench/link` measures launches, pane switches and key echo over one slow link shared by all
connections (780 kbit/s down, 330 up, 100 ms each way), against a Rex server of its own with
content from this repository. It touches no other server: `server.mjs` starts it on a Unix socket in
a folder you name and deletes it afterwards.

- `node scripts/bench/link/proxy-check.mjs`: the links themselves against their profiles, and every event, about
  4 minutes.
- `node scripts/bench/link/stats-check.mjs`: what the tables read from an app run's marks.
- `run.mjs` with the `Harness` package: RexKit alone, on the Mac, with the app's calls in the app's
  order. Each run has a Rex server and a link of its own. `report.mjs <results> [table|faults|bytes|waterfall]` prints it.
- `against.sh <dev checkout> <new checkout> <results>`: two checkouts' RexKit, run by run in turns, and the
  difference. A change to what the app itself asks for (`ServerConnection`) doesn't show there: the harness
  has its own copy of that order.
- `app-job.sh <content folder> <results folder>`: the app itself (a `BENCH` build with `-linkMarks`), in a
  simulator and against a server made for the batch and deleted after it. `app.mjs` runs the scenarios;
  with `--against <Pteron.app>` two builds take turns run by run, which a claim under 0.3 s needs,
  with 7 runs each: some moments have two usual values 0.3 s apart. `LINK_LAYOUT=long` gives it six long tabs, for `memory`.
- `compare.mjs <baseline> <new>`: the difference, for either kind of results.

Other links are profiles of the proxy: `3greal` has the rate a phone really had on 3G, 48 KB of content a second, and belongs
beside `3g` in every comparison; `3gl10`, `3gl20` and `3gl30` lose packets, `edge` and `k64` are slower, `fast` is good
5G or Wi-Fi, `none` is no link at all. `compare.mjs` judges all of them, and a change for weak links must not cost
anything on `fast` and `none` (7 runs there: the differences are small).

**Faults.** `--only faults` runs what goes wrong on a weak link: connections that are cut inside a message, reset or silently dead, a
link that freezes, a welcome that comes late, a return from the background, at rest or in the middle of a history.
The program in the pane (`recorder.mjs`) writes down every byte it gets, so the letters that were lost, with and
without a notice, and those that arrived twice are counted there. A doubled letter fails the comparison whatever dev
does. The names of the cells are at the top of `run.mjs`, what the harness does in them in `Faults.swift`.

What the proxy models and what it leaves out is at the top of `proxy.mjs`.

## Project layout

AGENTS.md, "Map", says where each part of the app lives. [architecture.md](architecture.md)
covers the layers, the data flow and where new code goes. The other documents:

- [rex-protocol.md](rex-protocol.md): the parts of Rex's control API the app uses.
- [terminal.md](terminal.md): the data stream, reconnecting, sizing, gestures and input.
- [ghostty-engine.md](ghostty-engine.md) and [ghostty-api-notes.md](ghostty-api-notes.md): the
  terminal engine and the libghostty-vt rules it relies on.
- [selection.md](selection.md): touch selection.
- [duo-layout.md](duo-layout.md) and [sidebar.md](sidebar.md): layout, postures and the sidebar.
- [notifications.md](notifications.md): in-app toasts, push notifications, the contract between
  the app and the helper, and installing the helper from the app.
- [glance.md](glance.md): the widgets, the controls, the `rexduo:` links and the watch app.
- [helper.md](helper.md): installing the helper by hand and how it updates.
  [Relay/README.md](../Relay/README.md): the helper's internals.
  [Gateway/README.md](../Gateway/README.md): the gateway's API, limits and deploy.

## CI

`.github/workflows/ci.yml` runs these jobs side by side, all on GitHub's own machines. The owner's Macs are not
used.

- `app-tests`: the engine build and the app tests, on GitHub's `xcode-27` macOS runners (Xcode 27.2),
  for every push to main or dev, pull request and manual run. The tests run in three parts, each a
  job that builds the app and has a simulator of its own. `scripts/test-parts.mjs` makes the parts
  from xcodebuild's list of the built tests, and afterwards fails a part whose tests did not each run
  once. It keeps the times of the longest classes, only to balance the parts. The built engine is
  cached, keyed on its pins and patches, so it builds again only when they change. A test that hangs
  fails after 10 minutes (XCTest) or ends the step after 50; `Last tests started` then prints the
  tests that never ended.
- `build`: passes when every part of `app-tests` did. It is the check main and dev require.
- `packages`: the tests of RexKit, RexGlance, NIOSSH and RexSSH, `scripts/check-nio-ssh.sh` and
  `scripts/ssh-check.sh`, on the same kind of runner, and the messages of `Root/` read with
  CryptoKit.
- `watch`: the watch app's tests, on a watchOS simulator there.
- `helper`: the brand check and `cargo test` on GitHub's Linux runner.
- `root`: the tests of `Root/` there, about a minute. Nothing in it runs as root.
- `helper-windows`: `cargo test` and the self-test of Windows's installer
  (`Relay/tests-setup/install-ps1-test.ps1`, under Windows PowerShell 5.1) on GitHub's Windows
  runner.

When `Root/` changes, `root.yml` runs its program as root under systemd on machines that are thrown
away: Ubuntu 24.04 and 26.04, Debian and Arch in containers, and Fedora with SELinux in a virtual
machine. A stand-in plays Beacon and the phone, and types at a terminal. TestFlight doesn't wait for it,
so `Root/package.sh` packages only the files that such a run built and tested.

Pull requests from forks run only after the owner approves them.

`.github/workflows/ssh-library.yml` looks once a week for releases and security advisories of the
SSH library and the packages under it, and for our patches being merged there. It keeps them in one
GitHub issue, a look that failed too, and the run stays green. GitHub runs it from `main`, so it starts once `main` has it and compares with the
versions `main` holds.

## Releases

Device installs, TestFlight uploads, helper releases and gateway deploys:
[release.md](release.md). They sign, upload or publish, so they are for the maintainer.

## Contributing

Read [CONTRIBUTING.md](../CONTRIBUTING.md) for the licence terms of contributions. Commits use an
imperative subject and a plain message.
