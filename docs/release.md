# Release

TestFlight uploads run on GitHub's machines (TestFlight, below). Device builds, and an upload by hand,
run on a build Mac over ssh, because signing needs its unlocked GUI keychain. Run these only when
asked: they install on a real phone or upload to App Store Connect.

The scripts default to the maintainer's setup. Point them at yours with `PTERON_BUILD_HOST` (the
build Mac's ssh host), `PTERON_DEVICE` (the phone's UDID), and `ASC_KEY_ID` and `ASC_KEY` (the App
Store Connect key). The scripts' file names still say `macdesk`; any build Mac works.

- Bundle id `dev.abrahamgonzalez.rexduo` (fixed: App Store Connect and the APNs topic depend on
  it), team `R2PVQ496X7`, automatic signing. Display name "Pteron" (`CFBundleDisplayName`, from
  `APP_DISPLAY_NAME` in project.yml), product `Pteron.app`.
- The build number is passed as `CURRENT_PROJECT_VERSION`; it must be higher than the last upload.
- The project is generated and the build Mac needs no XcodeGen, so every flow through it generates
  the project locally and copies the result. GitHub's machine generates its own.

## Copying the tree to the build Mac

`scripts/sync-macdesk.sh [-n] [remote-dir]` does the copy for both flows below. It checks the
Ghostty framework (`scripts/check-ghostty.sh`), runs `xcodegen generate` and rsyncs the tree to
`~/rexduo-build/` on the build Mac (or `remote-dir`). `-n` is a dry run.

- The copy uses `rsync --delete`, so the script refuses any `remote-dir` that is not a single
  folder name starting with `rexduo-build` under the build Mac's home.
- Keys never go across: `.asc.env` and other `.env` files, `Relay/dist`, `Relay/.stage` and
  `Relay/target`, and any `*.p8`, `*.p12`, `*.pem`, `*.key`, `*.cer`, `*.mobileprovision` or
  `*.provisionprofile`.
- libghostty-vt is built on the developer's Mac by `scripts/build-ghostty.sh` and copied; the
  build Mac never builds it. So the binary that ships is the one the tests and benchmarks ran
  against (two builds of the same pin differ byte for byte), and the build Mac needs no Zig or
  Ghostty checkout. `Vendor/GhosttyVt.stamp` travels with the framework and records the Ghostty
  commit, Zig version and patches it came from.
- From `Vendor/` only `GhosttyVt.xcframework` (all three slices) and `GhosttyVt.stamp` are sent;
  unchanged files are skipped. The copy works when `Vendor` is a symlink (agent worktrees).
- `ship-macdesk.sh` and the app target's pre-build phase run the same check on the build Mac, so a
  copy with a missing or stale framework fails with one line instead of a link error. The check
  also fails if `project.yml`'s iOS deployment target is below 17.4, which the framework needs.

## Install on the iPhone Duo

With the phone paired to the Mac you work on, `scripts/install-duo.sh [build]` builds Release
there and installs it with `devicectl`; the build log is `build/install-duo.log`.
`VIA=<ssh host> scripts/install-duo.sh` does the same on that host (after `sync-macdesk.sh`) for
when the phone is paired there.

## The gate

`scripts/gate.sh` is the check before a release, run on the developer's Mac. It creates a fresh
simulator (`GATE_DEVICE`, default iPhone 17 Pro, on the newest plain iOS runtime or
`GATE_RUNTIME`), runs the app's tests and a Release build on it, fails on any warning from our
code, and runs `scripts/check-brand.sh`. The tests run in one process
(`-parallel-testing-enabled NO`): with parallel workers the Mac's load makes about 20 of them
miss their time limits. It prints the load before the tests, the test summary and the failure
lines, then deletes the simulator and `build/` (only its own folders there when `build/` was there
before). When a step fails it copies the two logs to a temporary folder first, prints the path,
and exits 1.

## Branches

| Branch | Holds |
| --- | --- |
| `main` | What is on the App Store, and the docs of the Beacon that is live. The default branch. |
| `dev` | What is on TestFlight, and the work after it. `MARKETING_VERSION` in `project.yml` is already the next version. |
| `release/<version>` | The exact commit a store version was built from, for looking back or a hotfix. |

- Work branches start from `dev` and merge into `dev`. TestFlight builds come from `dev`.
- When a version goes live on the App Store: create `release/<version>` at the commit of its
  build, merge that commit into `main`, then raise `MARKETING_VERSION` on `dev`.
- A change made on `main` itself (a link, a doc) is merged back into `dev` right away.
- `main` and `dev` can't be deleted or force-pushed, and take changes through a reviewed pull
  request with CI passing. Only the owner's account can bypass that.

## TestFlight

**Pushing to `dev` ships it.** When all of CI's test jobs pass, `ci.yml` runs
`.github/workflows/testflight.yml`: it archives and uploads `dev`, sets the notes, submits the
build to Beta App Review and adds it to the testers' group. No job waits for the review: the build
notifies testers automatically, so TestFlight should hand it out when Apple approves it.
The latest build is always the latest commit of `dev` that passed.

**Uploads wait in one line**, together with the runs that only submit: one at a time, from the
upload to the testers, in the order they came. A newer push stops the tests of the older one, which
then uploads nothing. Once the older one's tests have passed it is in the line, and no push stops it.

- Update `docs/whats-new.txt` in the same push: it lists everything new in this version, a line
  for each thing. Say only what changed.
- **A build's "What to Test" text is only what is new in that build**: the lines of that file that no
  earlier build in the testers' group had. A changed line counts as new, so don't reword old ones.
  The lines of a build that never reached the testers come with the next one. A build without a
  new line says "Small fixes and improvements."
- **Apple reviews one build of a version at a time**, sometimes for most of a day. A build that
  comes meanwhile is uploaded but can't be submitted. Its run ends green with the notice "Not with
  the testers yet", and the next push submits its own, newer build. **Nothing does that for the last
  push.** If no push follows, or the next one fails its tests, submit the newest build by hand once
  the earlier review is over: `gh workflow run testflight.yml --ref dev -f submit=true`. It can be
  run at any time: too early it shows the same notice, and for a build that is already submitted it
  only checks the group. It keeps the notes the build has: `docs/whats-new.txt` may be newer than
  the build, so it is used only when the build has none. During an upload it waits in the line, then
  submits the newest.
- Running an old run again uploads nothing once `dev` has newer commits: it stops with an error,
  because older code would get the newest build number.
- A rejection comes after the run ended, so no run fails for it. App Store Connect shows it, and the
  command above fails on it while the rejected build is the newest.
- Batch pushes. Apple takes at most six builds in 24 hours for review; a run after that fails at the
  submission. A push that changes only docs makes a build too.
- `MARKETING_VERSION` must be higher than the version on the App Store: Apple refuses new builds
  of a version that is out.
- The build number is the date and time in New York. By hand:
  `gh workflow run testflight.yml --ref dev`.
- It talks to App Store Connect with an API key, held in the secrets of the repository's
  `testflight` environment. GitHub gives them to runs on dev only, so pull requests, forks and
  other branches never reach the key. Nothing prints it, and the runner deletes it.
- It archives with one lasting certificate (below) instead of making one for every upload.

### The signing certificate

`xcodebuild` signs the archive with an Apple Development certificate, and the export signs it again
for the App Store through Apple's cloud signing. On a machine without a valid development certificate
`-allowProvisioningUpdates` makes a new one, so the workflow brings the same one to every run.

- **Where it is:** the certificate with its private key (`SIGNING_CERT_P12`, a .p12 in base64) and
  its password (`SIGNING_CERT_PASSWORD`) are secrets of the `testflight` environment, for dev only,
  and nowhere else.
- **Which one it is:** serial number ending in `4C500D`, valid until **27 December 2027**. The
  developer portal calls it "Created via API", like any certificate made with an API key. Don't
  revoke it while tidying up there.
- **In a run:** `scripts/ci-certificate.sh` imports it into a keychain made for the job, which only
  codesign may use, and removes that keychain at the end, also after a failure. The secrets
  reach only the import step.
- **What stops a run before the archive:** the certificate is missing, expired, or Apple no longer
  lists it. From 30 days before the end each run warns.
- **What stops it before the upload:** the archive is signed with another certificate, or xcodebuild
  made one of its own (`== CERTIFICATE_FAILED`). This is noticed, not prevented: automatic signing
  may make one when it doesn't accept ours, and that one is then revoked by hand. The log also has the account's number of
  certificates before and after, as a number.

**Renew it** (once a year, when the warning comes). Work in a new folder under `umask 077`:

1. Make a key and a request: `openssl req -new -newkey rsa:2048 -nodes -keyout key.pem -out req.csr
   -subj "/CN=Pteron CI"`.
2. Create the certificate: `POST /v1/certificates` with `certificateType` `DEVELOPMENT` and the
   request as `csrContent` (`scripts/asc.mjs`), or in the developer portal under Certificates → "+" →
   Apple Development. The portal's download, and `certificateContent` once decoded from base64, are
   DER: `openssl x509 -inform DER -in cert.cer -out cert.pem`.
3. Pack both, with Apple's intermediate certificate that issued it (apple.com/certificateauthority),
   under a long random password (`openssl rand -hex 32 > password`): `/usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem
   -certfile intermediate.pem -passout file:password -out cert.p12`.
4. Replace both secrets from standard input: `base64 < cert.p12 | gh secret set SIGNING_CERT_P12
   --env testflight` and `tr -d '\n' < password | gh secret set SIGNING_CERT_PASSWORD --env testflight`.
5. Delete the folder, and write the new serial's end and date above. The old certificate runs out
   by itself.

**If it leaks:** revoke it in the developer portal (Certificates), then renew it as above. Uploads stop
until the new one is in place. Builds on TestFlight and the App Store are not signed with it and
keep working. Replace the App Store Connect key too if the whole environment may have leaked.

To ship through a build Mac instead:

```sh
scripts/testflight.sh notes.txt               # ship this checkout as build `date +%y%m%d%H%M`
scripts/testflight.sh notes.txt --build 42    # a chosen build number
scripts/testflight.sh notes.txt --newest      # upload nothing, submit the newest uploaded build
scripts/testflight.sh notes.txt --dry-run     # print the steps; changes nothing
```

`scripts/testflight.sh <notes-file> [--build N] [--skip-upload | --newest] [--dry-run]` makes the whole
release, from the checkout it is in (normally dev, committed):

1. It loads `.asc.env` from the main checkout (`ASC_ENV` overrides; a worktree finds it through the
   shared repository) and prints none of it.
2. It copies the tree with `sync-macdesk.sh` and runs `ship-macdesk.sh <build>` on the build Mac
   as below. It first checks that App Store Connect has no build with that number.
3. It polls App Store Connect every 30 s until the build is `VALID` (up to 45 minutes), and stops
   on `INVALID` or `FAILED`.
4. It sets the build's "What to Test" text (`whatsNew`, at most 4000 characters) to the lines of the
   notes file that no earlier build in the testers' group had.
   With `--newest` it keeps the notes the build has and writes only missing ones.
5. It turns on the testers' automatic notification if it is off, and submits the build to Beta App
   Review, unless it is already submitted. If Apple still reviews an earlier build of the version it
   says so and exits 0. Any other refusal, also beside that one, or a rejected build, exits 1.
6. It adds the build to the testers' group, with up to 5 tries 30 s apart. A submitted build can
   join before its approval. The script doesn't wait for that.

- The app and the group are `APP_ID` and `GROUP_ID` at the top of the script;
  `TESTFLIGHT_APP_ID` and `TESTFLIGHT_GROUP_ID` override them.
- `--skip-upload --build N` starts at step 3 with a build already uploaded, for a run that
  stopped after the upload (a failed group add).
- `--newest` does the same with the newest uploaded build of `MARKETING_VERSION`.
- A build is looked up once, by `MARKETING_VERSION` and number (two versions can have the same
  number), and used by its App Store Connect id from then on. So the checkout must have the build's version.
- `scripts/testflight-test.sh` tests all of this against a stand-in for App Store Connect.
- `--dry-run` uploads, submits and changes nothing. It checks the notes, the key, the app, the group
  and the build number with read-only App Store Connect calls, and prints the steps.
- The notes come from a file, read once at the start; never edit the script for a release. zsh
  reads a script while it runs it, so the script copies itself to a temporary file and runs that
  copy: an edit, pull or branch switch during a run does not change it.

By hand, the upload alone is:

```sh
scripts/sync-macdesk.sh
ssh <build host> "sudo launchctl asuser \$(id -u) sudo -u \$USER zsh -lc '~/rexduo-build/scripts/ship-macdesk.sh <build>'"
```

`launchctl asuser` runs the script inside the GUI session; plain ssh can't reach the keychain.
`ship-macdesk.sh` archives, exports with `destination=upload` (set `DEST=export` to only export) and
logs to `~/rexduo-build/build/ship.log` on the build Mac. Builds appear in TestFlight 5–15 minutes later.

Every Release build (this one, the gate's, `install-duo.sh`'s and the benchmark's) is made with
`-xcconfig scripts/release.xcconfig`: the SSH packages are built for size and everything else for
speed.

The build number is required; without one the script prints its usage and exits 2. It exits 0
only when the export or upload succeeded, and the log then ends with `== done … rc=0`. A failed
step exits 1 and ends the log with `== ARCHIVE_FAILED`, `== SYMBOLS_FAILED`,
`== ENTITLEMENTS_FAILED`, `== CERTIFICATE_FAILED` (GitHub only) or `== EXPORT_FAILED`.

It runs `scripts/check-symbols.sh` twice: on the framework before archiving (a failure prints to
the caller) and on the archived app before export (`== SYMBOLS_FAILED` in the log, with the
symbols above it). Nothing is exported or uploaded when the app imports a private system symbol,
which App Store review rejects as ITMS-90338.

Before the export `scripts/check-entitlements.sh` compares the archived app, its extensions and the
watch app with their `.entitlements` files. The export takes the entitlements from the archive, so
a missing one would ship an app without its App Group or push, with no error.

What the archive holds:

- libghostty-vt is linked statically: no `Frameworks/` folder, nothing embedded, arm64 only.
- Its objects carry DWARF, so `Pteron.app.dSYM` covers it. Bitcode is not involved.
- No private system symbols: Zig's standard library called `__ulock_wait` and `__ulock_wake`,
  and `scripts/ghostty-patches/0001-tinyio-public-darwin-futex.patch` replaces them with the
  public `os_sync_wait_on_address` calls (iOS 17.4). `check-symbols.sh` guards it.
- Third-party licence notices ship in the bundle as `Acknowledgements.txt`.

The app embeds two extensions, each with its own App ID: `PteronWidgets.appex` (the widgets and the
controls; [glance.md](glance.md)), `dev.abrahamgonzalez.rexduo.widgets`, and `PteronShare.appex`
(the share sheet; [architecture.md](architecture.md), Share to Pteron),
`dev.abrahamgonzalez.rexduo.share`. The build number given on the command line applies to the
extensions too, which App Store Connect requires to match the app's.

The three App IDs carry the App Group `group.dev.abrahamgonzalez.rexduo`, where the app writes the
snapshot the widgets read and the share sheet leaves its items, and the widgets' also carries Data Protection (Complete), which
hides what the widgets mark as private while the phone is locked. The entitlements files ask for
them (`Pteron/Pteron.entitlements`, `PteronWidgets/PteronWidgets.entitlements`,
`PteronShare/PteronShare.entitlements`). With automatic
signing and `-allowProvisioningUpdates`, Xcode registers the App IDs and the group, turns the
capabilities on and makes new profiles at the next device build or archive, if the signing
account may edit identifiers. Otherwise register the identifiers in the developer portal first.
A build that stops with "Provisioning profile doesn't include the application-groups
entitlement" (or the data protection one) means Xcode could not: set the group and the
capabilities in the developer portal by hand (Identifiers → App Groups, then each App ID's App
Groups and Data Protection). A simulator build doesn't check any of this.

The app's own App ID also carries **Fonts**, for the panes' font
([architecture.md](architecture.md), The panes' font). It is set in the developer portal:
Identifiers, the app's App ID, "Fonts". The App Store Connect API has no type for it.
`Pteron/Pteron.entitlements` asks for `app-usage` alone ("Use Installed Fonts"), not
`system-installation` ("Install Fonts"). Without it the font picker offers only iOS's own fonts.
Turning it on or off makes the App Store profile of that App ID invalid, until the next signed
archive with `-allowProvisioningUpdates` makes a new one.

### The watch app

The app also embeds the watch app, `PteronWatch.app` (in `Pteron.app/Watch`), which embeds its
own extension, `PteronWatchWidgets.appex` ([glance.md](glance.md), The watch). They are
dependencies of the `Pteron` target, so every build, archive and upload of the app builds and
carries them: there is no separate step, scheme or upload, and the build number on the command
line applies to both. The watch app ships inside the iPhone app's IPA and installs from the
iPhone (Watch app → Available Apps, or by itself with Automatic App Install).

- **Two more App IDs:** `dev.abrahamgonzalez.rexduo.watchkitapp` and
  `dev.abrahamgonzalez.rexduo.watchkitapp.widgets`, both with the App Group
  `group.dev.abrahamgonzalez.rexduo` (`PteronWatch/PteronWatch.entitlements`,
  `PteronWatchWidgets/PteronWatchWidgets.entitlements`). The group is the phone's; a watch has
  its own container of it. Xcode registers them as above. If the signing account may not, the
  build stops at the watch target with "No profiles for
  'dev.abrahamgonzalez.rexduo.watchkitapp' were found"; then, in the developer portal:
  Identifiers → "+" → App IDs → App, for each of the two bundle ids, with App Groups ticked and
  the group chosen.
- **A development install on a watch** needs the watch's UDID registered (Devices → "+",
  platform watchOS; Xcode's Devices window shows the UDID of a watch paired with a connected
  iPhone). `-allowProvisioningDeviceRegistration` registers a connected one. A TestFlight or
  App Store build needs no registered watch.
- **The build Mac** needs the watchOS platform of its Xcode (the SDK) to build the watch
  targets. It needs no watchOS simulator runtime: that is only for running the watch app and
  `PteronWatchTests` on a simulator.
- **App Store Connect** shows the watch app under the same app record; it needs watch
  screenshots before a release to the store, not for TestFlight.
- Whether `scripts/install-duo.sh` also puts the watch app on a paired watch has not been tried.

`scripts/asc.mjs METHOD PATH [BODY]` makes signed App Store Connect API calls. It needs `ASC_ISS`
in the environment (`source .asc.env`; the file is gitignored) and reads the key from
`~/.appstoreconnect/private_keys/` (`ASC_KEY_ID` picks it).

## App Store

The store page is https://apps.apple.com/app/id6835558559 and the public beta is
https://testflight.apple.com/join/zf8heFAX. A store release needs, beyond a TestFlight build:

- **Privacy manifests.** Each target carries its own `PrivacyInfo.xcprivacy`, picked up from its
  folder by project.yml and copied to its bundle's root: `Pteron/Resources/`, `PteronWidgets/`,
  `PteronShare/` (file facts only, as it reads the size of what is shared),
  `PteronWatch/` and `PteronWatchWidgets/`. The app's declares the required-reason APIs it uses
  (user defaults, file timestamps, system boot time, disk space) and the data the push gateway
  keeps (a device id and the computers' names, for app functionality, linked (the gateway keeps them under the
  phone's device id), not tracking; the App Privacy answers in App Store Connect match). The widgets and the watch app declare none: their Release code uses none of
  those APIs (the watch's `UserDefaults` reads are Debug only) and collects nothing.
  - Code that starts using an API on Apple's required-reason list (in any target, RexKit,
    RexGlance or the Ghostty framework) adds its category and reason to that target's manifest.
  - Anything new the gateway stores, or anything else that leaves the device for a server of
    ours, is added to the app's `NSPrivacyCollectedDataTypes`, to App Store Connect's App
    Privacy answers, and to `PRIVACY.md`, in the same change.
  - `plutil -lint` each manifest after an edit. Xcode's archive report (Organizer → Generate
    Privacy Report) shows what the archive declares in all.
- **Privacy policy.** `PRIVACY.md` at the repository root; Settings → About → Privacy Policy
  opens it, and App Store Connect's Privacy Policy URL points to it. A change to it gets a new
  effective date.
- **Support URL.** `SUPPORT.md` at the repository root.

### Store art

The header, the search image, the screenshots and the previews are built by one command from the app
itself, showing the sample computer. Nothing it makes is committed, and it uploads nothing.

```sh
scripts/store/make.sh --capture <Pteron.app>   # photograph and film the app, then build and check
scripts/store/make.sh                          # build and check again from the captures already there
scripts/store/compose.py iphone/03             # draw one picture again while editing it
```

- `<Pteron.app>` is a Debug simulator build
  (`build/dd/Build/Products/Debug-iphonesimulator/Pteron.app`). The captures run on a build Mac (`STORE_HOST`, default
  macdesk; `local` for this Mac), inside one of its shared slots, on simulators made for the run and
  deleted after it: about 25 minutes. That Mac needs the iPhone Duo's simulator runtime too.
- This Mac needs Python with Pillow, ffmpeg and Google Chrome, which draws the pages.
- The art lands in `build/store/out`: `header.png`, `universal.png`, `search.png`, a folder each for
  `iphone`, `ipad`, `duo` and `watch`, and `preview-iphone.mp4` and `preview-ipad.mp4`.

For a new version:

1. `scripts/store/captures.json`: add or change what is photographed. Each entry is a tab of the
   sample computer with a theme, a text size and debug arguments ([debug-args.md](debug-args.md)).
2. `scripts/store/shots.json`: the pictures. Each has a size, a backdrop and the items on it in
   canvas pixels, back to front: `text` (the caption), `screen` (a capture, or a `crop` of it),
   `bird` (the icon's art from `Brand/`), `glow` and `shape`. Pictures are numbered in store order;
   the first three iPhone ones matter most.
3. `scripts/store/recordings.json`: the previews' clips, their cuts and captions.
4. Run `make.sh` and look at every picture at full size and as small as the store shows it.

`scripts/store/check.py` fails on a wrong size, an alpha channel, more than 10 pictures in a set, a
preview outside Apple's limits, or a caption with a claim, a price, an address, a dash or another
company's name.

- **Watch pictures are given files** in `scripts/store/watch` (422x514, the app's plain screens). New
  ones need a watchOS simulator runtime, which the build Macs don't have: run the watch app with
  `-glanceDemo sample` ([glance.md](glance.md), The watch) and save its screenshots there.
- The Duo simulator can't unfold, so its inner screen is photographed in an iPad simulator with
  `-simulateDuo unfolded`, without the empty strip where the system's bar would be.
- The sample computer has no ports and takes no files, so the store art shows neither.
- Screenshots and previews change only with a new version of the app. The header and the search
  image can change at any time.

## Pteron Beacon (Mac, Linux and Windows)

```sh
Relay/release.sh --no-notarize   # build and sign everything into Relay/dist/release: a local check
Relay/release.sh                 # the same, notarized
Relay/release.sh --publish       # also publish to GitHub Releases (add --skip-build to reuse the build)
```

- `Relay/package.sh` builds: the universal Mac app (Developer ID, hardened runtime, notarized with
  the App Store Connect key), static Linux binaries for x86_64 and aarch64 (`cargo-zigbuild`),
  and Windows's two x64 programs, cross-built on the Mac with `cargo xwin build --release
  --locked --target x86_64-pc-windows-msvc` (`cargo install --locked cargo-xwin`, `brew install
  llvm lld`; the C runtime is linked in, and `package.sh` refuses a program that imports the
  Visual C++ runtime). `--windows-only` builds just those, in about a minute. No key or secret
  is compiled in. The Windows programs carry no Authenticode signature (docs/helper.md, Windows).
- `Relay/release.sh` then signs the Linux and Windows files and `manifest.json` with the release
  key (`~/.config/rexduo/helper-update.key`, ed25519; public half in `Relay/update-key.pub`) and
  checks every signature against the committed public key before anything goes up.
- Windows's files in each release, beside the Mac and Linux ones:

  | File | Installed as | Manifest entry |
  |---|---|---|
  | `rex-duo-helper-windows-x86_64.exe` (+ `.sig`) | `rex-duo-helper.exe`, the console program | `windows-x86_64` |
  | `rex-duo-helper-windows-x86_64-run.exe` (+ `.sig`) | `rex-duo-helperw.exe`, the background run | `windows-x86_64-run` |
  | `install.ps1` | (Windows's installer, `Relay/install.ps1` as it is; also on `helper-latest`) | top-level `windows_install_url` and `windows_install_sha256` |

  A signature covers `rex-duo-helper|<version>|<entry>|<sha256>`; the entry is the file's name
  without `rex-duo-helper-` and `.exe`. The installer is named at the top level of the list, not
  as an entry of `assets`, because released Beacons take every entry there as a file of theirs;
  it is named under `helper-v<version>`, so its SHA-256 can't change under a list.
  `release.sh` refuses an `install.ps1` whose keys or download address differ from
  `update-key.pub` and the release address, or that is not pure ASCII.
- **Windows's build note.** The Mac can't run Windows's programs to ask their version, so
  `package.sh` writes `Relay/dist/windows-build.txt` beside them: the version it built, the
  commit, and the SHA-256 of each. `release.sh` signs them only when the note names the version
  in `Cargo.toml`, both files match their hashes byte for byte, and each carries
  `rex-duo-helper/<version>`. After raising the version, a `--skip-build` run with Windows's
  programs from the earlier build stops with "build Windows's programs again"; run
  `Relay/package.sh --windows-only`, which writes the note again.
- **The readers in the field.** Before it signs a list (a release or `--resign`), `release.sh`
  runs `Relay/released-readers.py`, which compares the release-list reader of every
  released version with the copy the tests run, and `cargo test released_beacons_take_the_release_list`,
  which reads the new list with that copy and with this Beacon's own reader. If any released
  Beacon would refuse the list or read other entries, nothing is signed. Released are the
  versions the script lists (`RELEASED`: add each one as it is published), every `helper-v*`
  tag here and, with `--publish`, every one the release repository has (`git ls-remote`); a
  version whose tag is not here, or whose tag here is not the repository's, stops the run. It
  needs the tags (`git fetch --tags`) and cargo; `READERS_CHECK=0` leaves it out of a run
  without `--publish` only.
- A local release with a key of its own, for trying the pipeline: `bash Relay/test-install.sh`
  runs copies of `release.sh` and `setup.sh` with keys it makes, stand-in programs and
  `PUBLISHED_LIST`; nothing reaches GitHub. Windows's installer has its own test,
  `Relay/tests-setup/install-ps1-test.ps1` (CI runs it on `windows-latest`), and an end-to-end
  run on a PC is in Relay/README.md, Build and ship.
- What the program is called is in one place, `Relay/src/brand.rs`, and `Relay/setup.sh` has
  it on its one `BEACON=` line (a test holds the two together). `package.sh` and `release.sh`
  ask the built binary (`rex-duo-helper brand`). The Mac icon is `Brand/BeaconIcon.icon`.
- The Mac app goes out in three zips made from the one notarized bundle, one for each folder
  name it has had, and `release.sh` checks that all three hold the same app, that it calls
  itself by the name, and that the manifest names all three (Relay/README.md, Updates):

  | File | Folder in it | Manifest entry | Who takes it |
  |---|---|---|---|
  | `Beacon-macOS.zip` | `Pteron Beacon.app` | `macos-app` | the installer, the phone app, updaters from 0.4.0 |
  | `Rex-DUO-Beacon.zip` | `Rex DUO Beacon.app` | `macos-universal-beacon` | the updater of 0.3.1 |
  | `Rex-DUO-Helper.zip` | `Rex DUO Helper.app` | `macos-universal` | the updater of 0.3.0 |

  The three file names and the three entries stay for good. Shipped copies of the phone app
  check each listed address to the letter and refuse the whole list on a mismatch, so a file
  behind an entry can never be renamed. `macos-app` and `Beacon-macOS.zip` say nothing of
  what the app is called: after another rename they hold the app under its new folder name,
  which is then added to the list of allowed folder names (`Relay/src/update.rs`,
  `Relay/setup.sh`), and older copies reach it through the zip of a name they accept and the
  rename the new version makes when it starts.
- **`MIN_VERSION`.** `release.sh` writes the release's own version as `min_version` unless
  `MIN_VERSION` says otherwise, and a phone says "Beacon needs an update" of every Beacon
  older than that, for the up to 12 hours each takes to update itself. Set `MIN_VERSION` to the
  version before for a release that changes no protocol (`MIN_VERSION=0.3.1 Relay/release.sh`,
  and the same with `--publish --skip-build`).
- **A rename.** The Mac's background job is the LaunchAgent `dev.abrahamgonzalez.rexduo.agent`.
  A Beacon updated by an earlier version starts in the folder and under the label that version
  knows, then moves the app to its name and the job to its label in one sequence with one
  restart ([helper.md](helper.md), Mac). The bundle identifier, the code signature's
  identifier, the update job's label (`dev.abrahamgonzalez.rexduo.helper.update`), the binary's
  name, the state folder, the log, the release addresses and `version --json`'s output keep what
  they have, so a release needs no other change for a rename.
- On Linux the binary and the unit keep their names. The unit's `Description` is written by
  `install` alone, so a Beacon that updated itself shows the earlier description in
  `systemctl --user status` until the next install; `rex-duo-helper status` says the name.
- Copies of the phone app from before the name carry an installer that knows the earlier
  names alone (docs/helper.md, "Older copies of the app"): its Remove deletes a renamed
  Beacon's state folder and leaves Beacon running. Once the release with the name is out and
  the app build with the name has passed Beta App Review, the earlier builds are expired in App Store Connect
  (`GET /v1/builds?filter[app]=<id>&filter[expired]=false`, then
  `PATCH /v1/builds/<id>` with `{"data":{"type":"builds","id":"<id>","attributes":{"expired":true}}}`
  for each), with the owner's go-ahead, since it reaches outside testers.
- After a release with a new name, on a Mac that had the version before: Login Items shows the
  new name and icon; `launchctl print gui/$UID/dev.abrahamgonzalez.rexduo.agent` finds the
  job; `status.json`'s `label` is the new one; `~/Library/LaunchAgents` holds no
  `….rexduo.beacon.plist` or `….rexduo.helper.plist`; `/Applications` holds `Pteron Beacon.app`
  alone. On Linux: `rex-duo-helper version` is the new version and `rex-duo-helper status`
  says the new name.
- `--publish` creates the release `helper-v<version>` with the downloads, then updates the release
  `helper-latest`, which holds only `manifest.json`, its signature, `install.sh` (a copy of
  `Relay/setup.sh`) and `install.ps1`. Installed Beacons read the manifest from there and update themselves within
  12 hours, so publishing is the deploy. Raise `version` in `Relay/Cargo.toml` first; a published
  version is never replaced.
- Two keys can sign a release: the release key and a recovery key
  (`~/.config/rexduo-recovery/helper-recovery.key`; keep it offline, away from the release key).
  Losing both means no installed Beacon accepts another update. To replace the release key, sign
  a release with either key and `NEXT_KEY=<new public key>`: Beacons that see it trust the new
  key from then on (Relay/README.md, Updates).
- **Turning the port share off everywhere.** `Relay/release.sh --resign --disable port_share
  --publish` signs the published list again with `"disabled": ["port_share"]` and uploads it;
  no file and no version changes, so nothing updates. Every Beacon from 0.7.0 on closes its
  shares and shares nothing from its next update check on (12.5 hours at most for one that is
  running and online), and refuses a new share within 10 minutes of the publish, since it looks
  at the list again before it makes one. `--enable port_share` turns it back on the same way.
  Run it first without `--publish` and read the list it wrote, then run the same command with
  `--publish`: every run starts from the published list again, whatever the run before left in
  `Relay/dist/release`. A release made while it is off keeps it off by itself: `release.sh` reads
  the published list first and carries over what it turns off (Relay/README.md, step 8, Turning
  it off).
- The manifest expires after 180 days (`EXPIRES_DAYS`). `Relay/release.sh --resign --publish`
  signs the current one again without building. An expired manifest stops updates and installs
  from the app, so re-sign before then: Beacon logs a line at each check when fewer than 30 days
  are left.

## The root program (Linux)

Not released yet. A release needs the owner's yes, and so does each install on a computer.

```sh
gh workflow run root.yml --ref <branch>   # as root on disposable machines, about 15 minutes
Root/package.sh                           # both programs into Root/dist; publishes nothing
```

- `Root/package.sh` builds nothing: it takes the files that the newest `root.yml` run of the checked-out
  commit built and that all its tests started, and compares them with the SHA-256 that GitHub has. It
  refuses if that run isn't green, if a run of the commit failed after it, and if `Root/` has changes
  that aren't committed. GitHub keeps the files for 90 days; after that, start a new run.
- `Root/dist` then holds the static programs for x86_64 and aarch64, `build.txt` with the commit, the run
  and both SHA-256, and for each program the line that installs it (`Root/setup.txt` with the SHA-256
  filled in). The app carries those two lines word for word.
- The version is the one in `Root/Cargo.toml` and `Root/Cargo.lock`. It goes into every request, and the app
  shows no request of a version below the oldest it takes (`RootVersion.oldest`, 1.0.0).
- `licences.txt` has the notices of the crates, Rust's standard library and musl. Each program carries
  it and prints it (`pteron-root --licences`). After a change of the crates or of the Rust that builds it
  (`RUSTUP_TOOLCHAIN` in `root.yml`), that workflow fails until `Root/licences.py` has written it anew
  with the same Rust.
- There is no update key: a new version is installed with the same line and a new SHA-256, and the pairing
  stays.
- **The SHA-256 come from GitHub's build**, never from a build on a Mac. `root.yml` builds each program once,
  tests that very file, and `Root/package.sh` hashes the file it downloaded from that run.
- **Is the build reproducible?** Two runs of 1.0.0, 52447431676 and 52450677888, gave the same bytes:
  x86_64 `1488bab6e4f9fd5539ca9005aa3e442b2aca494998ec9d42b9c664b2bb7797e3`, aarch64
  `5baeb51eb87a7ad5b7b197d3f0774a8bae8354eaa9e059e952a1ae8f453d970f`. Rust and the crates are pinned, but the
  runner's image and its `musl-tools` are not, so a later run may differ without a change in `Root/`. A build on
  a Mac was never compared. So the published files count, and nothing is built again for a version that is out.

### Releasing it, in this order

For 1.0.0, Beacon 0.13.0 must be out and in `RELEASED` (`Relay/released-readers.py`), and the branch must have
what `dev` has. All of it runs in one checkout of the branch, with nothing uncommitted.

1. Test the commit that is released, and take its files. Commit nothing between the run and `package.sh`,
   which takes a run of exactly the checked-out commit.

   ```sh
   git push origin HEAD
   gh workflow run root.yml --ref "$(git branch --show-current)"   # wait until it is green
   Root/package.sh
   version="$(sed -n 's/^version //p' Root/dist/build.txt)"
   commit="$(sed -n 's/^commit //p' Root/dist/build.txt)"
   ```

2. Deploy the gateway from this commit: `Gateway/scripts/deploy.sh`.
3. Publish the program. Four files go up: both programs, `licences.txt` and `build.txt`. `--latest=false` keeps
   Beacon's release as the repository's "Latest", and `helper-latest` isn't touched.

   ```sh
   git tag "root-v$version" "$commit"
   git push origin "root-v$version"
   (cd Root/dist && gh release create "root-v$version" --repo theabecaster/pteron --verify-tag --latest=false \
     --title "Pteron root program $version" \
     --notes "For Linux with systemd. The Pteron app shows the lines that install it. build.txt has the commit, the test run and the SHA-256." \
     pteron-root-x86_64 pteron-root-aarch64 licences.txt build.txt)
   ```

4. Check what is published, from the address the app uses. Both must say `OK`, and the last line must name a
   `helper-v` release.

   ```sh
   check="$(mktemp -d)"
   for arch in x86_64 aarch64; do
     curl -fL -o "$check/pteron-root-$arch" "https://github.com/theabecaster/rexduo/releases/download/root-v$version/pteron-root-$arch"
   done
   grep pteron-root- Root/dist/build.txt | (cd "$check" && shasum -a 256 -c)
   rm -r "$check"
   gh api repos/theabecaster/pteron/releases/latest --jq .tag_name
   ```

5. Put the version and both SHA-256 from `Root/dist/build.txt` into `RootProgram` (`Pteron/State/RootSetup.swift`), for 1.0.0 as
   `static let hashes: [RootArch: String] = [.x86: "<x86_64>", .arm: "<aarch64>"]`. Run `RootSetupTests` and commit.
6. Release Beacon (above). For 0.14.0, which changes nothing that older apps or Beacons need, with `MIN_VERSION=0.13.0`.
7. Merge the branch into `dev` with a merge commit. That ships the app to TestFlight.

What a wrong order breaks:

- **The hashes in an app before the files are published** (5 and 7 before 3): the setup is offered and its download
  ends with a 404. Nothing is installed.
- **Hashes of other files than the published ones**: the line stops at `sha256sum`, and nothing is installed. Only a
  new app build mends it. For the same reason never replace a file of a release that is out: raise the version.
- **The app without the hashes** (7 before 5): What's New and the Face ID text name root commands, and the setup is
  nowhere to be found.
- **Beacon before the gateway** (6 before 2): the gateway refuses the push, and `pteron-sudo` says that no phone can
  be asked.
- **The app before Beacon** (7 before 6): the setup shows on no computer until its Beacon is updated, up to 12 hours
  after Beacon's release.
- **Without `--latest=false`**: GitHub shows the root program as the repository's newest release. Beacon and the app
  go by `helper-latest` and don't notice. `gh release edit helper-v<version> --latest` puts it right.

## Push gateway

```sh
Gateway/scripts/deploy.sh                    # database, migrations, the APNs key as a secret, the Worker
Gateway/scripts/smoke.sh <worker url>        # proves the path to Apple with a token no device has
```

The gateway runs on Cloudflare Workers (Workers Paid plan) with a D1 database. Its address is compiled
into the app (`PushGateway.defaultURL`), so it must not change. `deploy.sh` reads the APNs key from
`~/.appstoreconnect/private_keys/` and sends it only to Cloudflare's secret store. Details and
limits: `Gateway/README.md`.
