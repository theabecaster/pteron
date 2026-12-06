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
