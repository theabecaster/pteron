# Beacon on Windows: the plan and its history

Beacon runs on Windows from 0.8.0. This is the plan it was built from, kept for its
reasoning and its findings; where it and the code differ, the code and
[helper.md](../helper.md) (Windows) hold. It opens with the three versions of the plan, newest
first (v3 holds where they differ). Then come, in the order they happened, the probes of Rex
for Windows ("Probe results", "Slice E probe"), the plan of the app's Windows flow, its review
fixes, and the risks that were accepted ("Residual risks").

# windows-beacon: plan v3 FINAL (2026-11-20, after the independent final review). v3 SUPERSEDES v2 and v1 where they conflict

## v3 changes
0. **Ship first, small, app only:** gate Reinstall and Remove Beacon by platform (`NotificationStatus.swift:292`, `HelperSetupRunner.swift:102-123, 673-682`), so a non-Mac, non-Linux computer never gets a `/bin/sh` command or a revoked secret with Beacon left running. This ships in a TestFlight build before any Windows asset is published. Owner: lead (Opus subagent).
1. **The probe on gamedesk gates every Windows slice except the seam refactor.** It records:
   - OSC 7501 program-status records from an agent and from a script through ConPTY (if they don't arrive, Beacon can't push on Windows: stop and report);
   - bell and desktop notification events;
   - the `input_mode` replies under `[Console]::ReadKey($true)` and `Read-Host`;
   - whether `process` reports a foreground pid;
   - how Rex turns a `command` array into a command line, and the block's exit code;
   - `block_creator.list` (`command`, `shell`), `api_revision`, the platform string;
   - the endpoint format (`REX_SERVER`, `server status --json`);
   - the pipe's DACL, owner and server token SID under Rex's three start modes;
   - the Defender and Smart App Control state, `Get-ExecutionPolicy -List`, the language mode;
   - the GitHub asset's Content-Type, and `irm | iex` on PS 5.1;
   - task registration without admin, behaviour after a crash, any console flash;
   - the clock (dual boot).

   Run on gamedesk over SSH from this Mac, only once the owner says it's up.
2. **Setup code input:** no `-NonInteractive`; read keys with `[Console]::ReadKey($true)`, with no echo. The bootstrap is sent with `-EncodedCommand` (no quoting issues), and the verified script runs via `[scriptblock]::Create`, never written to disk and executed (Group Policy can override Bypass).
3. **Two exes in the manifest:** two flat asset keys, `windows-x86_64` (the console CLI) and `windows-x86_64-run` (the windows-subsystem runner), each signed. They are updated together: download and verify both before swapping either, and roll both back together. Old Beacons validate each flat entry normally.
4. **Lifecycle:**
   - a named stop event (`Local\PteronBeacon-<SID>-stop`) the runner waits on (zero idle cost), with TerminateProcess after a timeout;
   - the task also gets a repetition trigger (PT5M, indefinite, IgnoreNew) as the supervisor;
   - a single instance via `File::try_lock` (`main.rs:378-382`), not pid liveness;
   - the task is registered from XML with Command and Arguments separated (the paths contain spaces and non-ASCII); the Run-key value is quoted.
5. **Pipe security:**
   - open the pipe with `SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION`;
   - after connecting, check `GetNamedPipeServerProcessId` and that the server process's token user SID equals ours, plus the pipe owner SID;
   - refuse otherwise, with a clear error.
6. **`install.ps1`:**
   - pure ASCII; forces TLS 1.2; `-UseBasicParsing`; `$ProgressPreference='SilentlyContinue'`;
   - checks the language mode (a clear failure under Constrained Language);
   - a FIPS-safe SHA-512;
   - refuses Windows 10 on ARM64 (no x64 emulation) clearly;
   - maps Defender quarantine (ERROR_VIRUS_INFECTED 225, or the file gone after download) to a clear message;
   - uses Beacon's expiry rule and suggests checking the clock;
   - uninstall: runs `uninstall`, waits for it to exit, then deletes both exes, `.previous`, the task, the Run value, the state folder, the log and temp downloads.
7. **Signing:** decided after the probe's Smart App Control and Defender result. If unsigned exes are blocked, add Authenticode (Azure Artifact Signing) to v1.
8. **TLS:** `rustls-platform-verifier` under `[target.'cfg(windows)'.dependencies]` only (Mac and Linux dependencies unchanged).
9. **Seam safety:** the refactor auto-updates to every Mac and Linux user, so before its release run `Relay/test-install.sh` and a real update on macdesk and workdesk (Linux), plus this Mac.
10. **The manifest check:** one fixture test of the current asset validator covers 0.3.0-0.6.0 (identical code, `update.rs:229-269`); keep the new entries flat (setup.sh reads them by name).

## Order
1. v3 §0 (the app gate; lead, now).
2. The seam refactor (implementer, after tab-mode slice 1 and ports slice 2, before ports phase 2).
3. The probe on gamedesk when the owner is ready.
4. The pipe, paths and lifecycle.
5. The update.
6. `install.ps1` and the release.
7. The app's Windows flow.

---

# windows-beacon: plan v2 (2026-11-20, after the implementer's review). v2 SUPERSEDES v1 below where they conflict

## v2 decisions
1. **The platform seam comes first, as its own slice, a pure refactor verifiable on Mac and Linux:**
   - one `platform` module (unix: mac + linux; windows) for private-file writes and checks, process liveness, the process tree (for 0.7's `port_owner`), listener bind, service install, paths and system tools;
   - replace every "not macOS ⇒ Linux" branch with explicit `target_os` matches (`service.rs:160-165, 190-390`; `update.rs:548-554, 1186-1195, 1536`; `host.rs:12-13`), plus `setup.rs` (:75, :151, :180-185, :228);
   - gate the unix-only tests with `cfg(unix)` (`rename.rs:812`, `service.rs:982`, `setup.rs:378`, `tools.rs:70`, …);
   - add `.gitattributes` with `eol=lf` for fixtures and `include_str!` files;
   - Beacon 0.7's share and `port_owner` are written against this module.

   Order: after tab-mode slice 1 and ports slice 2, before ports phase 2.
2. **Probe before the app flow** (blocker): on a Windows VM or the owner's PC, check that Rex reports `input_mode.echo == false` while `Read-Host -AsSecureString` waits, and that `process` shows that program as the block's own (the app types the code only then: `HelperSetup.swift:139-141`, `HelperSetupRunner.swift:220`). Also record the endpoint format (`REX_SERVER`, `server status --json`) and the platform string.
   - If echo never reads off, the app flow's fallback is designed from the probe's facts. Options: Rex's reported mode under a different prompt method; or the phone shows the code and the user types it. The app flow ships only after the probe.
   - The manual install (`irm … | iex`) doesn't depend on it.
3. **Binaries: x64 only in v1** (arm64 later, once ring and aarch64-msvc are proven).
   - Two executables from one crate: `rex-duo-helper.exe` (console: the CLI, install and uninstall, doctor) and `rex-duo-helperw.exe` (windows subsystem: the background run; no console window ever).
   - The task launches the `w` one.
4. **Install and uninstall live in Rust:** `rex-duo-helper.exe install` / `uninstall` register and remove the per-user logon task, with the same settings as v1 (battery off, no time limit, restart on failure, IgnoreNew), and fall back to `HKCU\…\Run` if refused.
   - `install.ps1` only downloads, verifies, runs `install`, and reads its exit code and stdout.
   - The setup code goes over stdin (no code file; this replaces `setup.rs`'s uid and mode file check on Windows).
5. **Integrity parity with setup.sh:** `install.ps1` keeps the embedded Ed25519 manifest check (PowerShell 5.1; BigInteger + SHA-512) before running anything.
   - App flow: the phone-verified SHA-256 plus `Get-FileHash`.
   - `install.ps1` is published under the `helper-v<version>` tag (pinned), not only `helper-latest`, so its hash can't race the manifest (`release.sh:261, 414-417`). The manifest names that versioned URL and hash.
6. **The manifest:**
   - the new `windows-x86_64` entry follows the existing rules exactly (url under the release prefix with allowed characters, a 64-hex sha256, size ≤ 64 MiB; `update.rs:41, 257-270`); anything else goes at the top level;
   - a CI/release check runs the new manifest through the asset validation of each old Beacon tag (0.3.0, 0.3.1, 0.4.0, 0.5.0, 0.6.0) before publishing; `release.sh` refuses to publish if any would reject it;
   - `release.sh` fixes: `:182, :274, :331, :359` (key from the file name), `:377`, and the hard-coded upload list at `:408`.
7. **The app:**
   - `verified()` fetches only the target platform's `.sig` (`HelperRelease.swift:417-425`), so a missing Windows `.sig` never breaks Mac or Linux installs;
   - the Windows cases are optional in `VerifiedRelease`;
   - the platform string per the probe.
8. **Windows details:**
   - strip `\\?\` from `canonicalize()` results (`update.rs:1538-1541`; use dunce-style handling);
   - renames: never rename over an open file (`devices.rs:200`, `setup.rs:160`): write to a temp file, close it, then `MoveFileExW(REPLACE_EXISTING)` with a retry;
   - the finisher runs from `.previous`, so cleanup of `.previous` waits until the finisher has exited (on the next start).
9. **TLS on Windows:** use the OS trust store (rustls platform verifier) so PCs behind TLS inspection work. Mac and Linux keep the bundled roots (no change there).
10. **A logon-only task means no pushes after a reboot until the user logs in.** That matches Rex's own `install --user`; document it.
11. **Effort:** about 30-40 agent hours in 6 slices: seam, pipe/paths/discovery, task, update, install.ps1/release, app (after the probe). Runtime checks need Windows: CI `windows-latest` for cargo test, plus the probe and the end-to-end tests on a VM or the owner's PC. **Owner's OK needed** for either a VM on this Mac or macdesk, or using gamedesk.

---

# windows-beacon (lead dev plan v1, 2026-11-20)

Owner: Rex shipped Windows; Beacon must support Windows. Cover every base. The owner tests on a real PC later.

## Facts (research; sources in the lead's notes)
- **Rex for Windows:** in testing (a Discord subset); Windows 10 1809+, x64 and ARM64.
  - One personal server per account. It starts in one of three ways: on demand, `install --user` (HKCU Run), or a per-user Windows service `RexServer-<SID>`.
  - Endpoint: the named pipe `\\.\pipe\rex-<SID>` (a `REX_RUNTIME_DIR` suffix possible); no AF_UNIX.
  - Paths: `%AppData%\rex\init.lua`, `%LocalAppData%\rex`; `rex.exe` installed via WinGet, an MSI (`%ProgramFiles%\Rex Server`) or a zip.
  - `--tailscale` uses its embedded node; the shell is pwsh, then powershell, then cmd, under ConPTY.
  - `server.whoami` principal `windows_peer:<SID>` (Beacon's auth already accepts it, `auth.rs:32`, `devices.rs:436`).
- **Beacon doesn't compile for Windows:**
  - unguarded `std::os::unix` (`identity.rs:26`, `devices.rs:162,190`, `update.rs:794,917,1029`, `main.rs:445`); `geteuid` (`tools.rs:41-47`);
  - `UnixStream` only (`rex.rs:84-91`); discovery via XDG and `:` PATH splitting (`discovery.rs`); HOME and XDG paths (`config.rs:55-98`);
  - launchd and systemd only (`service.rs`); `/proc` liveness (`service.rs:78-83`);
  - the update Place is Mac and Linux only, and `platform_key` returns None on Windows (`update.rs`).
- **The app:**
  - `HelperOffer.decide` refuses non-darwin, non-linux servers (safe today, `HelperSetup.swift:396`);
  - `HelperPlatform` lacks Windows, and `VerifiedRelease` requires every case in `allCases` (`HelperRelease.swift:417-419`); a trap;
  - the setup runs `/bin/sh -c setup.sh` (`HelperSetup.swift:13,38,68-72`).
- **Signing:** none for v1. Downloads via `Invoke-WebRequest` get no Mark-of-the-Web, and a task-started exe isn't run through Explorer, so SmartScreen doesn't fire. The ed25519 `.sig` stays the real check. Authenticode (Azure Artifact Signing, about $10/month) comes later, to cut Defender false positives.

## Design (v1 = Beacon 0.8, after 0.7's ports share)
1. **Port Beacon:**
   - `cfg(unix)` / `cfg(windows)` on every item above. Windows modules: `win/pipe.rs`, `win/paths.rs`, `win/task.rs`, `win/proc.rs`, written with `windows-sys` (or `extern "system"`, as idle.rs does).
   - `Endpoint::Pipe(name)`. The pipe name comes from the current user's SID (`GetTokenInformation(TokenUser)` + `ConvertSidToStringSidW`), plus `REX_SERVER` and `rex server status --json` parsing (verify the format on a real PC; parse both `\\.\pipe\…` and any `pipe:` form).
   - Connect with tokio `named_pipe::ClientOptions`, retrying on ERROR_PIPE_BUSY with backoff.
   - Find `rex.exe`: `std::env::split_paths`, `rex.exe`, `%LOCALAPPDATA%\Microsoft\WinGet\Links`, `%ProgramFiles%\Rex Server`.
   - State: `%LOCALAPPDATA%\Pteron Beacon` (`SHGetKnownFolderPath`), with `OsString` and `PathBuf` throughout (non-ASCII user names).
   - Liveness: `OpenProcess` + `GetExitCodeProcess`. Stop: `tokio::signal::windows::{ctrl_c, ctrl_close}`.
   - Change stamp: size + mtime + creation time instead of the inode.
   - OS name from `RtlGetVersion` or the registry ProductName and DisplayVersion.
   - Desk presence, notices and power: "unknown" or None in v1 (pushes go out as before).
2. **Runs at logon, no admin:**
   - a per-user Scheduled Task (logon trigger) with: battery start and stop disabled, `ExecutionTimeLimit` PT0S, restart on failure, `MultipleInstances IgnoreNew`, and "run only when the user is logged on";
   - if registration is refused, fall back to `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` (as Rex's `install --user` does);
   - **no console window:** a GUI-subsystem exe (`#![windows_subsystem = "windows"]`) that calls `AttachConsole(ATTACH_PARENT_PROCESS)` for CLI commands.
3. **Self-update:**
   - rename the running exe to `.previous`, then rename the new file in;
   - start the finisher detached (DETACHED_PROCESS, CREATE_BREAKAWAY_FROM_JOB where allowed);
   - keep the detached `.sig` check;
   - x64 on ARM checks `IsWow64Process2` and moves to the arm64 asset;
   - clean `.previous` on the next start.
4. **Build and release:**
   - cargo-xwin cross-builds `x86_64-pc-windows-msvc` and `aarch64-pc-windows-msvc` from the Mac (`brew install llvm`); verify that ring builds for aarch64 msvc (fallback: x64 only for v1, running on ARM through emulation, then arm64 when proven);
   - manifest keys `windows-x86_64` and `windows-aarch64`, with `.sig`s over `rex-duo-helper|V|<key>|sha`;
   - fix `release.sh:359`, which derives the key from the file name (strip `.exe`);
   - assets: `rex-duo-helper-windows-<arch>.exe` (+ `.sig`) and `install.ps1` on `helper-latest`;
   - old Beacons and apps ignore the unknown keys (verified: `update.rs:257-270`, `HelperRelease.swift:246-247`); test with fixtures.
5. **`install.ps1`** (ASCII or UTF-8 with BOM, PowerShell 5.1 compatible):
   - Modes: install, uninstall, and the app's bootstrap.
   - **App flow:** the phone already verified the manifest and passes the asset's SHA-256, so the script checks `Get-FileHash`.
   - **Manual flow** (`irm …/install.ps1 | iex`): an embedded pure-PowerShell Ed25519 verify (BigInteger + SHA-512) of the manifest signature against the compiled-in keys, then the hash.
   - **Uninstall:** remove the task and Run value, stop the process, delete the exe, `.previous` and the state folder.
   - No Add/Remove Programs entry in v1 (documented).
6. **The app:**
   - `HelperPlatform` gains `windowsX86_64` and `windowsAarch64`, **optional** in `VerifiedRelease` (Mac and Linux installs must not break when a manifest lacks them);
   - `HelperOffer.decide` accepts `windows_amd64` / `windows_arm64` (verify the real platform string on a PC; accept both `windows_` prefixes and log unknowns);
   - `ServerIdentity.Platform.windows` and the pairing glyph;
   - the setup runner: `["powershell.exe","-NoProfile","-NonInteractive","-ExecutionPolicy","Bypass","-Command",<bootstrap>]`, where the bootstrap (well under 32,767 characters) downloads `install.ps1`, checks its SHA-256 from the signed manifest and runs it with arguments;
   - the remove command and the manual texts for Windows.
7. **CI:** `cargo test` on GitHub's `windows-latest` (and `windows-11-arm` if available) in the `helper` job.
8. **Docs:** docs/helper.md (Windows install and uninstall, SmartScreen notes, WSL: use the Linux Beacon inside WSL), Relay/README.md, docs/release.md (the cross-build).

## Hazards (prevention, then a test)
1. Breaking Mac and Linux: the cfg split; the existing cargo tests on mac and linux plus the new windows CI; the app's `VerifiedRelease` optional cases, with fixture tests of manifests with and without Windows keys.
2. Old Beacons rejecting the new manifest: entries pass the existing validation; a fixture test against the 0.5 and 0.6 parsers.
3. The ARM64 build fails (ring): fall back to x64 only; the manifest omits arm64.
4. Console windows popping up: the GUI subsystem; a test on a PC or VM.
5. The task dies on battery or after 3 days: the explicit task settings; check them on a PC or VM.
6. The update while running: the rename dance; a unit test with a temp dir, plus a VM test.
7. Two Rexes (native and WSL): Beacon talks only to its own SID's pipe. Docs.
8. Firewall prompts: Beacon only dials out; no listener on Windows (the Ports share on Windows dials through Rex or binds only to the tailnet IP; decided in 0.7's design, cfg-gated).
9. Security: the pipe name from our own SID only; the state folder's default ACL (user, SYSTEM, Admins); the script's signature and hash checks are mandatory; no admin rights requested.
10. Unknowns needing the owner's PC: the endpoint format, the platform string, `input_mode.echo` under ConPTY (the app's setup waits for echo off), task registration without admin, job breakaway, Defender. A checklist of owner test steps in docs/helper.md, plus a debug `rex-duo-helper doctor` command that prints each result.

## Performance
- Idle: no polling; the pipe stays open like the socket; the same event-driven loop.
- Memory on par with Mac and Linux (a few MB).
- The exe size target is under 10 MB (stripped, LTO).

## Testing
- Unit tests per cfg; Windows CI.
- A local VM: Windows 11 ARM in UTM on macdesk or this Mac, **only if the owner OKs installing a VM**. Otherwise CI plus the owner's PC.
- The owner's gamedesk (real x64, reachable over the LAN) is the real check; it needs the owner's OK before any SSH or KVM use.

## Split
**Implementer (Fable):** all of it (Rust platform port, the Windows APIs, the update dance, the installer's crypto, the app's setup flow). **Me:** docs, release-pipeline review, the owner test checklist, merging and releasing.

## Owner decision (2026-11-20)
Windows testing happens on gamedesk (real x64): the owner reboots workdesk into gamedesk themselves when ready (workdesk goes offline meanwhile). The probe and the end-to-end tests run there over SSH from this Mac (key id_gamedesk, LAN), only once the owner says it is up. No VM.

## Status (2026-11-20)
Paused after the seam slice: the owner has no access to Rex for Windows yet (tester-only build). gamedesk checked: Windows 11 Pro 26300, x64, PowerShell 5.1, no rex.exe, no rex pipe. Resume with the probe once the owner has Rex for Windows on gamedesk.

---

# Probe results (gamedesk, 2026-12-06; Rex 1.0.2-preview.1, api revision 37)

These facts override the plan where they conflict.

- **CLI:** `%LOCALAPPDATA%\Superlogical\Rex\rex.com` is the console CLI; `rex.exe` is the GUI. `rex version` (no `--version`). Discovery: `rex.com --autostart=false --timeout 3s server status --json` (listeners[].transport `named_pipe`, admission `peer_credentials`).
- **Endpoint:** `REX_SERVER` and the status JSON say `npipe:////./pipe/rex-<SID>`; open `\\.\pipe\rex-<SID>`. `Endpoint::parse` needs an `npipe` variant.
- **Handshake unchanged:** `GET /api/control`, `Sec-WebSocket-Protocol: rex.control.v1`, hello `api_revision:14` all work over the pipe. Welcome has `api_server_revision:37`, `limits.max_message_bytes:1048576`.
- **The pipe must be opened OVERLAPPED** (tokio `named_pipe::ClientOptions`): with a synchronous handle a pending read blocks the hello write and the server drops the connection.
- `server.version`: `"platform":"windows_amd64"`. `server.whoami`: principal `{kind:"windows_peer", transport:"named_pipe", sid, pid}`, `account:"THEABECASTER\\Abraham"`.
- **Events work:** OSC 7501 (ESC\ or BEL terminator) gives `program_status_changed` with the same fields; `updated_at` has a local offset (`-05:00`), not `Z`. `program_status_removed {"ids":[…],"reason":"foreground"}` when the writer exits. Bell → block_event `bell {}`; OSC 9 / 777 → `desktop_notification {title, body}`.
- **`input_mode` is unsupported on Windows:** always `404 not_found … reading the console input mode: unsupported operation`. `process` works (foreground name + pid, `ancestors`, `process_changed` with `generation`). App-flow design: Beacon's exe reads the setup code itself from the console with echo off (`SetConsoleMode` without ENABLE_ECHO_INPUT), and the app types the code only while `process` reports `rex-duo-helper.exe` as the block's foreground program.
- **Command array:** standard Windows command-line quoting (`x"y` → `x\"y`); empty `shell` = no wrapper on Windows; exit arrives as `child_exited {exit_code}`. Pane default shell: Windows PowerShell 5.1.
- **Pipe security:** SD `O:<userSID>G:<user>-513D:P(A;;FA;;;<userSID>)`; `GetNamedPipeServerProcessId` → `rex-server.exe`, the user's SID, Medium, session 1. Start mode in use: Run key `Rex` = `"…\Rex\rex.exe" --tray --start-server`. A service `RexServer-<SID>` (delayed auto, runs as the user) also exists, stopped: the server may run in session 0 as the same SID after a boot. The SID check must accept that.
- **Security state:** Defender real-time + tamper on; Smart App Control off; CurrentUser execution policy RemoteSigned; FullLanguage; FIPS off. Unsigned exes are not blocked by SAC here; Authenticode stays deferred.
- **GitHub assets** served as `application/octet-stream`; `irm` on a text asset returns a String: keep `install.ps1` pure ASCII.
- **Scheduled task without admin works** (from a Medium Rex pane): `Register-ScheduledTask -Xml` and `schtasks /create /xml` both, with PT5M repetition, PT0S limit, IgnoreNew, restart on failure.
- **Jobs (2026-12-06):** a Rex pane's job has limit flags `0x2800` (kill on job close, breakaway allowed), so `CREATE_BREAKAWAY_FROM_JOB` works there. A job without breakaway is left through WMI `Win32_Process.Create` from a Medium process: the child's parent is `WmiPrvSE`, it is in no job, Medium, and it outlives the caller's job.
- **Task security:** a Medium user can't `SetSecurityDescriptor` on their own task (E_ACCESSDENIED), but Task Scheduler honours the task file's ACL under `C:\Windows\System32\Tasks`: a deny of `WD` for the user refuses `schtasks /create /f` and allows delete; a deny of `W` refuses both. An elevated admin still deletes it.
- **Clock:** Windows Time not syncing (Local CMOS Clock), ~1 s behind. Expiry checks need slack and a clear message.
- **Build:** no cargo-xwin/lld-link/clang-cl/zig on this Mac; `cargo-zigbuild` exists. Choose and document the cross-build toolchain in slice A.

## Slice E probe (gamedesk, 2026-12-06; Rex 1.0.2-preview.1, api revision 37)

Own `zz-winE-…` sessions; a block started as `[<absolute powershell.exe>, -NoProfile, -ExecutionPolicy, Bypass, -EncodedCommand, <b64>]` whose script runs `ping.exe` (and `cmd /c ping`) and exits 7.

- **`process` reply** while the script runs: keys `last_exit`, `child`, `foreground`, `ancestors`, `home`. No `generation` in the reply.
  - `child`: the block's own program, `{pid, user_id, user, name, path, invoked_path, argv0, cwd}`; here `powershell.exe` at its full path.
  - `foreground`: the same fields. `name` is the file's real case (`PING.EXE`), `path` its full path in the file's case, `invoked_path`/`argv0` as started (case may differ).
  - `ancestors`: the foreground's parents, nearest first, ending with `child` and never holding the foreground. Ping under PowerShell: `[powershell]`; ping under cmd under PowerShell: `[cmd, powershell]`.
  - `last_exit`: `null` while running; after the exit `{exit_code: 7, error: "exit status 7"}`, and `child`, `foreground` and `ancestors` are gone.
- **`process_changed` event** (block event): `{generation, foreground, ancestors}`; `generation` counts up per change (2, 3, 4, 5 here); `ancestors` is left out when the foreground is the child itself; `foreground: null` after the exit. `child_exited {exit_code, error}` arrives before that last `process_changed`.
- **`shell`:** `"none"`, `""` and no field all start the command with no wrapper on Windows (`child` is the command's program). The schema documents `"none"`: the app keeps it, as on Mac and Linux.
- **Bare `powershell.exe`** resolves (to `System32`) but through the search path; Rex reports no system root (`server.version`, `block_creator.list` have none). The app keeps the absolute `C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe` (Lead decision 2).
- **The gate, fitted:** `foreground.name` is `rex-duo-helper.exe` (no case), `foreground.path` ends with `\Programs\Pteron Beacon\rex-duo-helper.exe` (no case; required, since Rex always sends it), `child.name` is `powershell.exe` and `child.path` ends with `\WindowsPowerShell\v1.0\powershell.exe`, `ancestors` is exactly one entry with `child`'s pid, `foreground.pid != child.pid`, `last_exit` is null. The reply has no generation: the runner takes it from `process_changed` events instead. Two passing reads in a row with the same foreground pid and no `process_changed` between them, and none again before the one write.

---

# Slice E plan (the app's Windows flow, 2026-12-06): installing and removing Beacon on Windows from the app

**Summary:** most of the existing setup machinery works on Windows as it is: the tab, the progress records, `child_exited`, the proof, the seal and the tab closer. Five things must change:
1. The platform decision, plus optional Windows entries in the release list.
2. A Windows command builder that fills in the bootstrap.
3. A code-typing gate based on `process` (Windows has no `input_mode`).
4. Exit codes mapped per platform (21 means "old macOS" on a Mac but "stopped" on Windows).
5. Removal that checks it can run before it takes the secret back.

Today a Windows server already falls into `HelperOffer.installable == false`. Nothing below changes how Mac or Linux behaves, except where marked "all platforms".

## 1. Changes, by file (anchors on main)

**`Pteron/State/HelperRelease.swift`**
- `:35-51` `HelperPlatform`: add `windowsX64 = "windows-x86_64"` (asset `rex-duo-helper-windows-x86_64.exe`) and `windowsX64Run = "windows-x86_64-run"` (asset `rex-duo-helper-windows-x86_64-run.exe`). Both have `hasSignatureFile` true. Add `static let unix: [HelperPlatform] = [.mac, .linuxX64, .linuxArm64]` and `static let windows: [HelperPlatform] = [.windowsX64, .windowsX64Run]`.
- `:60-79` `ReleaseManifest` and `VerifiedRelease` gain `installScript: InstallScript?` (`url`, `sha256`).
- `:232-256` `parse`:
  - Unix entries keep today's strict rule (a bad entry throws).
  - A Windows entry that is malformed, or whose URL is not the one the app builds, is dropped and logged, not thrown. A bad Windows entry can never block a Mac or Linux install.
  - Read the top-level `windows_install_url` and `windows_install_sha256`. Keep them only if the URL equals `base + "helper-v\(version)/install.ps1"` exactly and the hash passes `isHex64`.
- `:402-437` `verified()` becomes `verified(for: ReleaseTarget = .unix)`:
  - `.unix`: today's behaviour unchanged. It requires the three unix entries and fetches the two Linux `.sig`s, and never a Windows URL. `ReleaseCheck.swift:72` keeps the default.
  - `.windows`: requires both Windows entries and `installScript`, and fetches only the two Windows `.sig`s. A missing Windows key fails as a new `ReleaseFault.noBuild`.
  - `.windowsRemoval`: requires `installScript` only, with no `.sig` fetch.

**New file `Pteron/State/WindowsSetup.swift`** (pure logic, no network; add to `project.yml`):
- `SetupTarget { mac, linux, windows }` with `static func decide(platform:) -> Decision`. The decision is `.target(SetupTarget)`, `.windowsOnArm` or `.unknown`. The platform is lowercased; `darwin_`, `linux_` and `windows_amd64` are accepted, and any other `windows_` value is `.windowsOnArm` or unknown.
- `WindowsBootstrap`:
  - `template(_ text: String) -> String?`: the text must be ASCII, at most 8 KiB, and contain `@URL@`, `@SHA256@` and `@ARGS@` exactly once each.
  - `installArgs(release:) -> String?`: `-Version '<v>' -ConsoleSha256 '<hex>' -ConsoleSize '<n>' -RunnerSha256 '<hex>' -RunnerSize '<n>' -Keys '<k1>,<k2>,…'`. Each value is checked with `SetupArgs.isVersion`, `HelperRelease.isHex64`, `isSize` and `isKeyList`. No value can contain `'`.
  - `removeArgs = "-Uninstall"`.
  - `command(template:script:args:) -> [String]?`: returns nil above 30,000 characters.
- `WindowsCodeGate` (section 2).
- `SetupError.init?(exitCode:computer:)`.

**`Pteron/State/HelperSetup.swift`**
- `:394-397` `HelperOffer.installable`: the body becomes `SetupTarget.decide(...)` is `.target`. The name stays, so the callers keep working: `PushRegistrar.swift:292,485,583` and `HelperSetupRunner.swift:124,679`.
- `:413-421` `decide(_ identity:)`: pass the identity's raw platform, below.
- `:131-133` `SetupCode.isRequest` gains `computer:`. On Windows the tokens `code` and `start` both count, because install.ps1 writes `start` immediately after `code`, so a catch-up only ever sees `start`.
- `:462-532` `SetupError`:
  - New cases: `.blocked` (exit 22), `.restricted` (23) and `.windowsOnArm`.
  - `message(name:computer:)` (the default stays `.mac`) words `.write` and `.manual` for Windows.
- `:545` `Computer` gains `.windows`.
- New event `.target(Computer)`, accepted only while the phase is `.preparing`, because `HelperSetupRun.init` (`HelperSetupRunner.swift:78`) guesses the computer before `server.version` answers. Today anything that is not Linux becomes `.mac`.
- `:821` the "click Allow" card and the `linger` step stay Mac-only and Linux-only.

**`Pteron/State/HelperSetupRunner.swift`**
- `run()` `:107-163`: decide the target from `server.version`.
  - `.windowsOnArm` fails with `.windowsOnArm`. `.unknown` fails with `.unsupportedComputer`.
  - Windows calls `fetcher.verified(for: .windows)`. A missing build fails with `.unsupportedComputer`; any other fault fails with `.release`.
  - The command is `WindowsBootstrap.command(...)`. Everything after `openTab` stays the same.
- `Environment.script` `:26` and `:662` become `script(for: SetupTarget)`.
- `receive` `:176-201`: also note `process_changed` for this run's block (its `generation`), for the gate.
- `typeCode` `:216-238`: on Windows, skip `input_mode` (it always returns 404) and use the gate described below.
- `remove(on:)` `:670-697`: split into `prepareRemoval(on:) -> PreparedRemoval?` and `runRemoval(_:)`.
  - The Windows prepare step fetches `.windowsRemoval` and builds the `-Uninstall` command.
  - The Windows timeout is 180 s, since the bootstrap download alone can take up to 120 s.
- `exitCode(of:)` `:701-725` (all platforms): also end on a `child_exited` event for the block, in case `process.last_exit` is absent on Windows.
- `SetupScript` `:788-797`: add `bootstrap()`, which reads the bundled `install-bootstrap.ps1`.

**`Pteron/State/NotificationStatus.swift`**
- `:751-782` `HelperRemoval.Steps` gains `prepare` (all platforms), which runs before `revoke`. If prepare fails, nothing is revoked and the row reads "Couldn't remove". This closes the hole v3 §0 named: a revoked secret with Beacon still running.
- `:731-743`: replace `manualSteps` plus `linuxInstall` with `[ManualStep(text, command?)]` and add:
  - `windowsInstall = "irm https://github.com/theabecaster/pteron/releases/download/helper-latest/install.ps1 | iex"`
  - the step text "Windows: run this command in a Rex tab:"
- `:~452-463`: map `.blocked` to `.failed(.notAllowed)`, `.restricted` to `.manual`, and `.windowsOnArm` to `.failed(.cantRun)`.

**Other files**
- `PushRegistrar.swift:583-600`: pass `prepare`. At `:647`, switching on a `.windowsOnArm` computer records `.windowsOnArm` instead of `.manual`.
- `Features/Settings/NotificationSettings.swift:303-311` and `Features/HelperSetup/HelperSetupSheet.swift:193-197`: show one `CommandChip` per step, and for `.manual` show the chip for the run's computer.
- `Packages/RexKit/Sources/RexKit/ServerIdentity.swift`:
  - `:7` add `.windows`.
  - `:65-70` a `windows` prefix maps to `.windows`.
  - Add `public var platformName: String?` (the raw value), so pairing can still tell arm64 apart.
- `State/Pairing.swift:250-263`: the summary says "Windows" and the glyph is `"pc"`, matching `SidebarRows.swift:47`.
- `project.yml:81-105`: a second copy step for `Relay/install-bootstrap.ps1`, with the same Release-must-have rule. This needs `xcodegen generate`.
- The offer and consent copy (`HelperOfferCard.swift:17-26`) is already neutral ("opens a tab on <name> … Nothing runs as an administrator"). No change.
- Docs: `docs/notifications.md` (the Windows flow), `docs/helper.md` "From the phone" and "On the phone" (Windows too), and the `AGENTS.md` map line.

## 2. The Windows flow, end to end

**Offer.** A computer reporting `windows_amd64` with no Beacon gets the normal offer and the same consent card. `windows_arm64` gets no offer. Turning its switch on shows the row line "Beacon can't run here". If a run starts anyway, the sheet says: "Beacon isn't available for Windows on Arm yet."

**Command.** This follows the docs/helper.md contract, which has no `-NonInteractive` (v3 §2):
```
["C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe",
 "-NoProfile", "-ExecutionPolicy", "Bypass",
 "-EncodedCommand", base64(UTF-16LE(template with @URL@ = windows_install_url,
                                    @SHA256@ = windows_install_sha256, @ARGS@ = installArgs))]
```
- The block options are `shell: "none"` and `command` (see open question 2).
- No element contains a space or a quote, so Rex's Windows quoting cannot change anything.
- The absolute path means a planted `powershell.exe` on the search path is never run.

**Code typing gate (`WindowsCodeGate.allows(process:expected:)`).** The app types the code only when all of these hold:
- `foreground.name` equals `rex-duo-helper.exe`, compared without case and in full (not as a suffix).
- If `foreground.path` is present, it ends with `\Programs\Pteron Beacon\rex-duo-helper.exe`.
- `foreground.pid != child.pid`.
- `child.name` is `powershell.exe`.
- `ancestors` is exactly `[child]`: Beacon's parent is the block's own PowerShell.
- A missing field means no.

How the runner uses it:
- After the request record arrives, the runner polls `process` every 300 ms for up to 15 s. That allows for Defender scanning the new exe on its first start.
- Two reads in a row must pass, with the same pid and the same `generation`.
- Right before the single `terminal.write` of `code + "\r"`, the runner checks that no `process_changed` with a newer generation arrived for the block. If one did, or if the gate never passes, `refuseCode()` closes the tab. This is the existing `.codeRefused` path.

**Exit codes.** These come from `child_exited` or `last_exit`, through `SetupError(exitCode:computer: .windows)`:

| Code | Error | What it means and what the user sees |
|---|---|---|
| 0 | none | Goes on to proof and registration, then the existing Connected text |
| 10 | `.interrupted` | Arguments, or the typed code was garbled. "The install stopped before it finished." [Try Again] |
| 11 | `.unsupportedComputer` | The computer can't run Beacon |
| 13 | `.network` | Download failed |
| 14 | `.verify` | A check failed |
| 15 | `.write` | Windows wording: "<name> couldn't put Beacon in place. Show Details says why." |
| 16 | `.busy` | Another install or removal is running |
| 17 | `.notStarted` | Installed but didn't start. [Repair] |
| 21 | `.interrupted` | The bootstrap fell through, or an unexpected error. Never `.oldMacOS` |
| 22 | `.blocked` | "Windows Security on <name> blocked Beacon. Nothing was installed." [Try Again, Show Details] |
| 23 | `.restricted` | "<name>'s security settings don't let Beacon install from here. Show Details says how to install it by hand." |
| anything else, or −1 | `.interrupted` | Same as 10 |

**Reinstall.** The same run with kind `.reinstall`. install.ps1 stops the old Beacon first, and the new proof replaces the pinned key.

**Remove Beacon.** The order is:
1. The existing confirm.
2. `prepare`: the server is connected, `windows_amd64`, `SetupBlock.supported` passes, `.windowsRemoval` is verified, and the command is built with `-Uninstall`.
3. `revoke`, then `unregister`.
4. Open the tab and wait up to 180 s for the exit.
5. Exit 0 clears what the phone remembers. Any other code shows "Couldn't remove Beacon" and keeps the tab for Show Details.

**Install by hand.** The "How" sheet shows Mac, Linux, and Windows with the `irm … | iex` line.

## 3. Hazards

- **Stale input.** Keys a person typed into the setup tab sit in the console buffer, Beacon reads them in front of the code, and the result is exit 10, then Try Again.
  - Recommended Beacon change (small, outside this slice, owner's call): `read_console_hidden` flushes the console input buffer after switching echo off, then writes an OSC 7501 `code` record to `CONOUT$`. install.ps1 then stops writing `code` itself, and the app types only after that record and the gate.
  - Without the change, the app accepts `code` or `start` as the request, plus the gate.
- **Mis-taps.** Remove keeps its destructive confirm. Stopping a Windows install after the `install` step can leave the old Beacon removed (install.ps1 runs `uninstall` first). The row then shows "Beacon isn't running" with Repair. No extra confirm.
- **Wrong program.** The gate ties the foreground program to the block's own PowerShell by pid and ancestry, with a stable generation and an abort on `process_changed`. There is one write and no retry. The old Beacon's `uninstall` ends before the `code` record is written.
- **Spoofing (another `rex-duo-helper.exe`).** It would have to be the direct child of the block's PowerShell, which only runs the hash-checked install.ps1, and its path must be in the install folder. Anything able to do that already controls the account.
- **Slow network.** Each download is pinned to a version and checked against a hash (`helper-v<version>/install.ps1` and the exes), so a release published mid-run cannot race it. The phone's fetch keeps the `!state.isFinished` check. No timer runs before the code request.
- **The tab closing mid-setup.** Catch-up sees `not_found` and the run ends as `.interrupted`. A failed write leads to `refuseCode`. Rex's job kill-on-close ends PowerShell and Beacon, and the install lock is an abandoned mutex, which install.ps1 accepts.
- **Older servers and older lists.**
  - Older Mac/Linux servers take the same code path as today.
  - A list without Windows keys means a Windows install fails as "isn't available for this computer yet", while Mac and Linux are unaffected.
  - Older apps ignore the new keys (test at `HelperReleaseTests.swift:163`).
  - Windows Beacons are not published yet, so no older Windows reader exists.
- **Mac/Linux regressions.** Code that requires all platforms iterates `HelperPlatform.unix` instead of `allCases`, Windows entries are dropped if bad rather than fatal, and `.unix` makes no Windows fetches. `SetupError(exitCode:)` stays as it is.
- **Windows on Arm.** Refused at the offer, the row, the run and prepare, with clear text.
- **Removal needs the network** on both the phone and the computer. When it can't run, prepare fails before anything is revoked.

## 4. Tests (`PteronTests` run serially; RexKit with `swift test`)

**`HelperReleaseTests`:**
- The `list()` helper builds only the unix entries by default, with an option to add Windows entries and the script fields.
- A list without Windows keys: `.unix` succeeds, `.windows` returns `.noBuild`.
- A list with Windows keys: `.unix` fetches no `windows` URL (the `Web` stub records each URL). `.windows` fetches only the two Windows `.sig`s.
- A malformed Windows entry, a wrong script URL, or a bad script hash: `.unix` still succeeds, `.windows` fails.
- A Windows signature made over the other entry's name (`-run` swapped) is refused.
- `.windowsRemoval` fetches no `.sig`.
- Optional: add `manifest-windows.json` and its `.sig` to `Relay/tests-setup/make-fixtures.sh`, so the app and Beacon read one shared fixture. Rerunning the script replaces every key, so commit all its files together.

**`HelperSetupTests`:**
- `SetupTarget.decide`: `darwin_arm64`, `linux_amd64`, `windows_amd64`, `WINDOWS_AMD64`, `windows_arm64`, `freebsd_amd64`, nil.
- Command builder:
  - The array matches the one above exactly.
  - Decoding the base64 as UTF-16LE gives the filled template, with no `@` placeholders left and ASCII only.
  - Each value is single-quoted; the remove command carries only `-Uninstall`.
  - Bad hex, size, key or version gives nil; an oversized result gives nil.
  - The bundled bootstrap equals `Relay/install-bootstrap.ps1`, mirroring the existing check at `:308-317`.
- Exit-code tables for both platforms: on Windows 21 is `.interrupted` and 22/23 are the new cases; on Mac 21 is still `.oldMacOS`.
- `WindowsCodeGate` cases:
  - Allowed: the expected shape; a name differing only in case.
  - Refused: PowerShell in front; `rex-duo-helper.exe.bak`; foreground equal to child; `ancestors` missing, longer than `[child]`, or with another parent; a path outside the install folder; `child` missing; the pid or generation changing between reads.
- `SetupCode.isRequest` for Windows with `code` and `start`.
- `SetupState` with `.windows`: no Allow card, and the `.target` event is applied only while preparing.

**Other:**
- `NotificationStatusTests`: a Windows row keeps Reinstall and Remove. `HelperRemoval` with a failing `prepare` never calls `revoke`. The manual steps carry the Windows line.
- `ServerIdentityTests.swift:208` changes to `.windows`. `PairingTests`: glyph `pc` and summary "Windows".
- `HelperOffer`: `windows_amd64` gives `.install`; `windows_arm64` gives `.none`.

## 5. Open questions the code can't answer

1. **The shape of `process` on Windows** while install.ps1 runs the exe: is `child` there (pid, name, path)? Is `foreground.path` there? What order are `ancestors` in, and do they include `child`? Is `last_exit` there? One probe capture settles all four. The gate refuses whenever a field is missing.
2. Does Rex for Windows accept `shell: "none"`, or does it want `""` or no field? The probe noted "empty shell = no wrapper".
3. Should the path be absolute `C:\Windows\System32\…\powershell.exe`, or should the app use the default shell path Rex reports, if `block_creator.list` gives one? This only matters where Windows is not installed on `C:`.
4. Owner: the Beacon ready marker and buffer flush from section 3, which also changes install.ps1 (another agent is editing it now).
5. Owner: should the "How" sheet show the `irm` line on Windows on Arm? install.ps1 does install x64 Beacon on Windows 11 on Arm.

### Critical Files for Implementation
- Pteron/State/HelperRelease.swift
- Pteron/State/HelperSetup.swift
- Pteron/State/HelperSetupRunner.swift
- Pteron/State/NotificationStatus.swift
- Relay/install-bootstrap.ps1 (the contract; it gets bundled through project.yml)
## Lead decisions (2026-12-06)

1. `process` shape, `shell` field, powershell path (open questions 1-3): the builder probes them first on gamedesk in its own `zz-…` session (read `process` of its own block while a test program runs; no other session). The gate keeps its intent (the foreground is `rex-duo-helper.exe`, a direct child of this block's own PowerShell, stable pid/generation, abort on `process_changed`) but is fitted to the real field shape. A field Rex never sends is dropped from the gate only if the remaining checks still bind the program to this block; record the captured shape in the plan's Probe results.
2. Absolute `C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe` for v1, unless the probe shows Rex gives the system root or resolves a bare name safely.
3. Ready marker and flush (open question 4): yes. Beacon's `read_console_hidden` flushes console input (`FlushConsoleInputBuffer`) after echo off, then writes the OSC 7501 `code` record itself; install.ps1 stops writing `code`. The app types only after that record plus the gate. This is part of slice E (Rust + install.ps1), after slice D is clean; Codex reviews it with the app diff. Keep the app also accepting `start` only if a catch-up needs it; never type before the gate passes.
4. Windows on Arm (open question 5): no app offer on `windows_arm64` in v1 (clear "can't run here" text). The How sheet's `irm` line is shown on all Windows; install.ps1 itself refuses Windows 10 on Arm.
5. `prepare` before `revoke` applies to all platforms; on Mac/Linux it only checks what the command needs today (connected, supported block), so their removal behaves the same when it can run.
6. Base: rebase `windows-beacon` onto current main before building slice E.

## Review fixes (2026-12-06, after Codex's review of slice E)

- **Rex names a record's writer.** Probe on gamedesk (own `zz-winfix-probe` session, Rex
  1.0.2-preview.1): `program_status` and `program_status_changed` carry `owner: {pid, name}`, the
  program in front when the record arrived (a PowerShell grandchild of the block's program was
  named by its own pid, before Rex's `process_changed` for it). Rex drops fields it doesn't know
  (`pid=`, `owner=` written in the record never reach the app), so a writer can't set it.
- **The gate is bound to the Beacon that asked** (finding 1, high). `WindowsCodeGate.Request`
  takes the `code` record's owner (it must be `rex-duo-helper.exe`) and types only when two
  `process` looks in a row show that pid in front with the fitted shape. Once seen, anything else
  in front, a `process_changed` to another pid or `program_status_removed` of the record ends it
  for good; one request per run, never re-armed. Before it was seen, another program in front
  only waits (Rex may lag), and never gets the code. A refused run leaves the installer 60 s to
  end by itself (`WindowsCodeGate.settle`) before the tab closes, so a rollback after a wrong code
  isn't cut off; it closes at once when the Beacon that asked still waits in front. install.ps1's
  restore path runs `uninstall` and `install` without `--setup-nonce-console` (now tested).
  No Beacon change: Rex's `owner` already gives the pid.
- **Windows removal takes the secret back only after exit 0** (finding 2, medium). Mac and Linux
  revoke first so the confirm's promise ("will stop sending notifications to this phone") holds
  even when the script fails; the script travels in the command there, so the computer can always
  start it. On Windows the bootstrap downloads install.ps1 first and can fail while Beacon runs
  (no GitHub: exit 13; Defender: 22), so `PreparedRemoval.order` is `.revokeAfter`: prepare,
  `unregister_push`, the script, then `clear` (which revokes; `retired` retries a lost delete).
  A failed Windows removal keeps the secret. Mac and Linux are unchanged; their remaining gap is a
  script that fails after the revoke (exit 15 or 16), which leaves Beacon running without this
  phone until Retry.
- **End-to-end on gamedesk** (the app's command array in an own `zz-winfix-e2e` session, files
  from 127.0.0.1, a list signed by a throwaway key, `-DryRun -Session`; a script applied the
  gate's rules to Rex's real replies and events):
  - install: Beacon's `code` record came with `owner {pid, name: rex-duo-helper.exe}` equal to
    the `process` foreground pid in the gate's shape; install.ps1's own `start` and `done` came
    with PowerShell as owner. Two looks, one write, exit 0.
  - reinstall, a person typing a wrong code at the request: the next look already showed
    another `rex-duo-helper.exe` (the put-back's `uninstall`) in front in the full allowed shape,
    which the old count-based gate would have typed into had it stayed for one more look. The bound request
    waited on it, then `program_status_removed {ids: [rexduo-setup], reason: foreground}` ended
    it: nothing typed, exit 10, the earlier Beacon running again.
  - removal with the installer's address unreachable: exit 13, Beacon still installed and
    running (the phone side, nothing revoked, is `aWindowsRemovalTakesTheSecretBackOnlyOnceBeaconIsGone`).
  - removal: exit 0, programs, state, task and Run value gone.

## Residual risks (2026-12-06)

- **Check, then write.** The code gate is a check and then a separate `terminal.write`, and Rex
  (not ours) has no conditional write, so the Beacon that asked can leave in the one round trip
  between the last passing look and the write (a key pressed on the computer ends its read), as
  a Mac or Linux terminal can turn echo back on between `input_mode` and the write. The write
  already follows the second look with nothing between them. A code that lands then waits
  unread: install.ps1 reads no input, Beacon's other commands take no stdin, and the restored
  Beacon starts with no console, so it is neither shown nor run. It is also worth nothing: the
  phone asks for a proof only while the run that made the code goes on, stops the moment the run
  fails or is stopped (`PushReconciler.setupFailed`, which also drops a proof that comes back
  after), and every run (Try Again, Repair, Reinstall) makes a new code; the code never reaches
  the gateway, and a Beacon holding an old one only fails the next run's proof. Accepted: closing
  the window needs a channel bound to the process (not worth a new one), and a leaked code grants
  nothing. Sending the code without its Return was weighed and left out: it needs a Beacon change
  and buys nothing while nothing in the tab reads the console.
