//! What the scripts beside this program read from it: `brand` (Relay/package.sh and
//! Relay/release.sh) and `version --json` (Relay/setup.sh, in every copy that shipped).

use std::process::Command;

fn printed(args: &[&str]) -> (bool, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_rex-duo-helper")).args(args).output().expect("the helper runs");
    (out.status.success(), String::from_utf8(out.stdout).unwrap())
}

/// The `BEACON=` line of setup.sh: the name without its quotes.
fn setup_name() -> String {
    let setup = include_str!("../setup.sh");
    let line = setup.lines().find(|l| l.starts_with("BEACON=")).expect("setup.sh has a BEACON= line");
    line.trim_start_matches("BEACON=").trim_matches('"').to_string()
}

#[test]
fn brand_prints_the_name_on_one_line() {
    let (ok, said) = printed(&["brand"]);
    assert!(ok);
    assert_eq!(said, format!("{}\n", setup_name()));
    assert!(said.trim_end().ends_with(" Beacon"));
    // It takes no arguments: anything more is not this command.
    assert!(!printed(&["brand", "--json"]).0);
}

#[test]
fn version_json_is_one_field_in_one_shape() {
    let version = env!("CARGO_PKG_VERSION");
    assert_eq!(printed(&["version", "--json"]), (true, format!("{{\"version\":\"{version}\"}}\n")));
    assert_eq!(printed(&["version"]), (true, format!("{version}\n")));
    assert_eq!(printed(&["--version"]), (true, format!("{version}\n")));
}

/// `run` ends by itself on the two signals a service manager and a terminal send: it says so,
/// removes its status.json and exits with 0. It runs as a dry run that watches a socket nothing
/// listens on, in a home and a state folder of its own.
#[cfg(unix)]
#[test]
fn run_stops_cleanly_on_a_stop_signal() {
    use std::io::Read;
    use std::process::Stdio;
    use std::time::{Duration, Instant};

    struct Running(std::process::Child);
    impl Drop for Running {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    for signal in ["-TERM", "-INT"] {
        let dir = std::env::temp_dir().join(format!("commands-stop{signal}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let state = dir.join("state");
        std::fs::create_dir_all(&state).unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_rex-duo-helper"))
            .args(["run", "--dry-run", "--state-dir"])
            .arg(&state)
            .arg("--server")
            .arg(format!("unix://{}", dir.join("no-rex.sock").display()))
            .env("HOME", &dir)
            .env_remove("REX_SERVER")
            .env_remove("XDG_STATE_HOME")
            .env_remove("XDG_RUNTIME_DIR")
            // Under systemd, as on a CI runner, the helper leaves the time off each line.
            .env_remove("JOURNAL_STREAM")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("the helper runs");
        let mut running = Running(child);
        // status.json is written just before `run` starts to wait for a signal.
        let status = state.join("status.json");
        let asked = Instant::now();
        while !status.exists() {
            assert!(asked.elapsed() < Duration::from_secs(20), "{signal}: no status.json");
            std::thread::sleep(Duration::from_millis(20));
        }
        std::thread::sleep(Duration::from_millis(500));
        assert!(Command::new("/bin/kill").args([signal, &running.0.id().to_string()]).status().unwrap().success());
        let asked = Instant::now();
        let code = loop {
            if let Some(ended) = running.0.try_wait().unwrap() {
                break ended.code();
            }
            assert!(asked.elapsed() < Duration::from_secs(20), "{signal}: still running");
            std::thread::sleep(Duration::from_millis(20));
        };
        let mut said = String::new();
        running.0.stdout.take().unwrap().read_to_string(&mut said).unwrap();
        assert_eq!(code, Some(0), "{signal}: {said}");
        assert!(said.lines().last().is_some_and(|line| line.ends_with(" stopping")), "{signal}: {said}");
        assert!(!status.exists(), "{signal}");
        std::fs::remove_dir_all(&dir).unwrap();
    }
}

/// `allow-agents` takes the app's code out of its private file, which is gone then, and keeps it
/// for the running helper. It never says it.
#[cfg(unix)]
#[test]
fn allow_agents_takes_a_code_from_its_file() {
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
    let dir = std::env::temp_dir().join(format!("commands-allow-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    let (file, state, code) = (dir.join("code"), dir.join("state"), "0123456789abcdef".repeat(4));
    let put = |text: &str| {
        use std::io::Write;
        std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&file).unwrap().write_all(text.as_bytes()).unwrap();
    };
    let run = |args: &[&str]| {
        let out = Command::new(env!("CARGO_BIN_EXE_rex-duo-helper")).arg("allow-agents").args(args).arg("--state-dir").arg(&state).output().expect("the helper runs");
        let said = [out.stdout, out.stderr].concat();
        (out.status.code(), String::from_utf8(said).unwrap())
    };
    let path = file.to_str().unwrap();
    put(&code);
    let (exit, said) = run(&["--setup-nonce-file", path]);
    assert_eq!(exit, Some(0), "{said}");
    assert!(!said.contains(&code) && !file.exists());
    let kept = state.join("agents_code.json");
    assert_eq!(std::fs::metadata(&kept).unwrap().permissions().mode() & 0o777, 0o600);
    assert!(std::fs::read_to_string(&kept).unwrap().contains(&code));
    std::fs::remove_file(&kept).unwrap();
    // No code, or none that can be one.
    put("not-a-code");
    let (exit, said) = run(&["--setup-nonce-file", path]);
    assert!(exit == Some(1) && !said.contains("not-a-code") && !said.contains("installed"), "{exit:?} {said}");
    assert_eq!((run(&[]).0, run(&["--setup-nonce-file", path, "more"]).0), (Some(2), Some(2)));
    assert!(!kept.exists());
    std::fs::remove_dir_all(&dir).unwrap();
}

/// Runs the hook as an agent does. Its output, which has to come within a few seconds, and
/// whether it ended with 0.
fn hook(state: &std::path::Path, input: &str) -> (bool, String) {
    use std::io::Write;
    let mut child = Command::new(env!("CARGO_BIN_EXE_rex-duo-helper"))
        .args(["agent-event", "claude-code", "--state-dir"])
        .arg(state)
        .env("REX_BLOCK", "block:1")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let _ = child.stdin.take().unwrap().write_all(input.as_bytes());
    let out = child.wait_with_output().unwrap();
    (out.status.success() && out.stderr.is_empty(), String::from_utf8(out.stdout).unwrap())
}

/// An agent goes on with its own dialog when nothing is printed and the hook ends with 0.
#[test]
fn a_hook_without_a_beacon_says_nothing() {
    let state = std::env::temp_dir().join(format!("commands-hook-none-{}", std::process::id()));
    for input in ["{}", "", "no json"] {
        assert_eq!(hook(&state, input), (true, String::new()), "{input}");
    }
    assert!(!state.exists());
}

#[cfg(unix)]
#[test]
fn a_hook_prints_what_beacon_answers_and_nothing_else() {
    use std::io::{BufRead, BufReader, Write};
    let state = std::path::PathBuf::from(format!("/tmp/zz-hook-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&state);
    std::fs::create_dir_all(&state).unwrap();
    let listener = std::os::unix::net::UnixListener::bind(state.join("agents.sock")).unwrap();
    let beacon = std::thread::spawn(move || {
        let mut heard = vec![];
        for replies in [&["{\"held\":true}\n", "{\"output\":\"{}\"}\n"][..], &["{\"held\":true}\n"], &[], &["{\"held\":false}\n"]] {
            let (mut io, _) = listener.accept().unwrap();
            let mut lines = BufReader::new(io.try_clone().unwrap()).lines();
            heard.push(lines.next().unwrap().unwrap());
            for reply in replies {
                io.write_all(reply.as_bytes()).unwrap();
            }
            if replies.len() == 2 {
                heard.push(lines.next().unwrap().unwrap());
            }
        }
        heard
    });
    assert_eq!(hook(&state, r#"{"a":1}"#), (true, "{}".into()));
    for _ in 0..3 {
        assert_eq!(hook(&state, "{}"), (true, String::new()));
    }
    let heard = beacon.join().unwrap();
    assert_eq!((heard[0].as_str(), heard[1].as_str()), (r#"{"agent":"claude-code","block":"block:1","input":{"a":1}}"#, r#"{"printed":true}"#));
    std::fs::remove_dir_all(&state).unwrap();
}
