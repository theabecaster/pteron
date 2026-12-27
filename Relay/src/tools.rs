//! Starting other programs. Every program the helper runs is started here, by its full path:
//! a path the caller already has (the notifier inside the app, the `rex` it found), or a
//! system tool looked up by name in the system's own folders. `PATH` is never searched, so
//! what runs does not depend on the environment the helper was started in.

use std::path::{Path, PathBuf};

/// The first of `dirs` that holds a regular file called `name` (a link to one counts).
pub fn find_in(dirs: &[&Path], name: &str) -> Option<PathBuf> {
    if name.is_empty() || name.chars().any(std::path::is_separator) || name == "." || name == ".." {
        return None;
    }
    dirs.iter().map(|d| d.join(name)).find(|p| std::fs::metadata(p).is_ok_and(|m| m.is_file()))
}

/// The full path to run for `program`: itself when it is an absolute path, or the system tool
/// of that name. None for a relative path, and for a tool this system doesn't have.
pub fn program(program: &Path) -> Option<PathBuf> {
    if program.is_absolute() {
        return Some(program.to_path_buf());
    }
    // Where system tools live, in the order they are tried: the system's own list.
    let dirs = crate::platform::tool_dirs();
    find_in(&dirs.iter().map(PathBuf::as_path).collect::<Vec<_>>(), program.to_str()?)
}

/// A command for `program`, to wait for on the calling thread. On Windows a console program
/// started this way gets no window: Beacon's background run has no console of its own, and
/// a child that made one would flash it on the screen (`platform::NO_WINDOW`).
pub fn command(program: impl AsRef<Path>) -> Option<std::process::Command> {
    self::program(program.as_ref()).map(|p| {
        #[allow(unused_mut)] // only Windows sets a flag
        let mut command = std::process::Command::new(p);
        #[cfg(windows)]
        std::os::windows::process::CommandExt::creation_flags(&mut command, crate::platform::NO_WINDOW);
        command
    })
}

/// A command for `program`, to wait for on the runtime. No window on Windows, as `command`.
pub fn async_command(program: impl AsRef<Path>) -> Option<tokio::process::Command> {
    self::program(program.as_ref()).map(|p| {
        #[allow(unused_mut)] // only Windows sets a flag
        let mut command = tokio::process::Command::new(p);
        #[cfg(windows)]
        command.creation_flags(crate::platform::NO_WINDOW);
        command
    })
}

/// Runs `command` and gives what it printed, whatever its exit status. None when it could
/// not be started, took longer than `wait`, or printed more than `limit` bytes: it is
/// stopped then, and nothing of what it printed is used. Its input and its errors go nowhere.
pub async fn printed(mut command: tokio::process::Command, limit: usize, wait: std::time::Duration) -> Option<Vec<u8>> {
    use std::process::Stdio;
    use tokio::io::AsyncReadExt;
    // Dropping the child, on any way out of here, ends it.
    let mut child = command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true).spawn().ok()?;
    let out = child.stdout.take()?;
    let mut bytes = vec![];
    let read = async {
        out.take(limit as u64 + 1).read_to_end(&mut bytes).await.ok()?;
        if bytes.len() > limit {
            return None;
        }
        child.wait().await.ok()
    };
    tokio::time::timeout(wait, read).await.ok()??;
    Some(bytes)
}

/// How a program that ran to its end left (`ran`).
pub struct Ran {
    /// It ended with status 0.
    pub ok: bool,
    /// The first `ERRORS` bytes of what it wrote to its errors.
    pub errors: String,
}

/// How much of a program's errors `ran` keeps. The rest is read and dropped.
const ERRORS: usize = 4096;

/// Why `ran` has no `Ran`.
#[derive(Debug)]
pub enum Fault {
    /// It could not be started.
    Start(std::io::Error),
    /// `take` had enough, `stop` was done, or the program could not be read. It is stopped.
    Stopped,
}

/// Runs `command` to its end and hands what it prints to `take`, piece by piece, until `take`
/// returns false or `stop` is done. `input` is all it can read; without it its input is closed.
/// A program that is stopped has ended when this returns. Dropping this future ends it too, a
/// moment later.
pub async fn ran(mut command: tokio::process::Command, input: Option<&[u8]>, take: &mut (dyn FnMut(&[u8]) -> bool + Send), stop: impl std::future::Future<Output = ()>) -> Result<Ran, Fault> {
    use std::process::Stdio;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let stdin = if input.is_some() { Stdio::piped() } else { Stdio::null() };
    let mut child = command.stdin(stdin).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true).spawn().map_err(Fault::Start)?;
    let (stdin, stdout, stderr) = (child.stdin.take(), child.stdout.take(), child.stderr.take());
    let (Some(mut stdout), Some(mut stderr)) = (stdout, stderr) else { return Err(Fault::Stopped) };
    // All three at once: a program waits when one of its pipes is full.
    let write = async {
        if let (Some(mut to), Some(input)) = (stdin, input) {
            // A program that ends without reading it all says so with its status.
            let _ = to.write_all(input).await;
        }
        Ok(())
    };
    let read = async {
        let mut piece = vec![0; 32 * 1024];
        loop {
            match stdout.read(&mut piece).await {
                Ok(0) => return Ok(()),
                Ok(n) if take(&piece[..n]) => {}
                _ => return Err(Fault::Stopped),
            }
        }
    };
    let complain = async {
        let (mut kept, mut piece) = (vec![], [0; 1024]);
        while let Ok(n @ 1..) = stderr.read(&mut piece).await {
            kept.extend_from_slice(&piece[..n.min(ERRORS - kept.len())]);
        }
        Ok(kept)
    };
    let all = async {
        let ((), (), errors) = tokio::try_join!(write, read, complain)?;
        Ok((errors, child.wait().await.map_err(|_| Fault::Stopped)?))
    };
    let ended = tokio::select! {
        ended = all => ended,
        () = stop => Err(Fault::Stopped),
    };
    let (errors, status) = match ended {
        Ok(ended) => ended,
        Err(fault) => {
            let _ = child.kill().await;
            return Err(fault);
        }
    };
    Ok(Ran { ok: status.success(), errors: String::from_utf8_lossy(&errors).into_owned() })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    fn temp(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("tools-{tag}-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[cfg(unix)]
    #[test]
    fn a_tool_is_the_first_regular_file_of_that_name_in_the_listed_folders() {
        let dir = temp("find");
        let (a, b, c) = (dir.join("a"), dir.join("b"), dir.join("c"));
        for d in [&a, &b, &c] {
            std::fs::create_dir_all(d).unwrap();
        }
        std::fs::write(b.join("systemctl"), "").unwrap();
        std::fs::write(c.join("systemctl"), "").unwrap();
        std::fs::write(c.join("loginctl"), "").unwrap();
        // A folder of that name is not a tool.
        std::fs::create_dir_all(a.join("loginctl")).unwrap();
        std::os::unix::fs::symlink(c.join("loginctl"), b.join("linked")).unwrap();
        std::os::unix::fs::symlink(c.join("nothing"), b.join("dangling")).unwrap();
        let dirs = [a.as_path(), b.as_path(), c.as_path()];
        assert_eq!(find_in(&dirs, "systemctl"), Some(b.join("systemctl")));
        assert_eq!(find_in(&dirs, "loginctl"), Some(c.join("loginctl")));
        assert_eq!(find_in(&dirs, "linked"), Some(b.join("linked")));
        for none in ["dangling", "missing", "", ".", "..", "b/systemctl", "../b/systemctl", "/bin/sh"] {
            assert_eq!(find_in(&dirs, none), None, "{none:?}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn only_a_full_path_or_a_system_tool_is_run() {
        use crate::platform::TOOL_DIRS as DIRS;
        assert_eq!(DIRS, ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/run/current-system/sw/bin"]);
        assert_eq!(program(Path::new("/opt/x/rex")), Some(PathBuf::from("/opt/x/rex")));
        // `sh` is in one of the folders on every system the helper runs on.
        let sh = program(Path::new("sh")).unwrap();
        assert!(sh.is_absolute() && DIRS.iter().any(|d| sh.parent() == Some(Path::new(d))), "{sh:?}");
        for refused in ["", "bin/sh", "./sh", "../bin/sh", "no-such-tool-here"] {
            assert_eq!(program(Path::new(refused)), None, "{refused:?}");
            assert!(command(refused).is_none() && async_command(refused).is_none());
        }
        assert_eq!(command("sh").unwrap().get_program(), sh.as_os_str());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn what_a_program_prints_is_taken_whole_or_not_at_all() {
        use std::time::Duration;
        let sh = |script: &str| {
            let mut c = async_command("sh").unwrap();
            c.args(["-c", script]);
            c
        };
        let long = Duration::from_secs(20);
        assert_eq!(printed(sh("printf hello"), 64, long).await.as_deref(), Some(&b"hello"[..]));
        // Its exit status plays no part, and what it writes to its errors is not read.
        assert_eq!(printed(sh("printf out; printf err >&2; exit 3"), 64, long).await.as_deref(), Some(&b"out"[..]));
        assert_eq!(printed(sh("exit 1"), 64, long).await.as_deref(), Some(&b""[..]));
        // Exactly the limit is taken; one byte more and nothing is.
        assert_eq!(printed(sh("printf 12345678"), 8, long).await.map(|b| b.len()), Some(8));
        assert_eq!(printed(sh("printf 123456789"), 8, long).await, None);
        // A program that never stops printing, and one that never ends, are stopped.
        let began = std::time::Instant::now();
        assert_eq!(printed(sh("while :; do printf xxxxxxxxxxxxxxxx; done"), 4096, long).await, None);
        assert_eq!(printed(sh("sleep 30"), 64, Duration::from_millis(200)).await, None);
        assert!(began.elapsed() < Duration::from_secs(10));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_program_that_ran_gives_its_status_its_errors_and_all_it_printed() {
        use std::future::pending;
        let sh = |script: &str| {
            let mut c = async_command("sh").unwrap();
            c.args(["-c", script]);
            c
        };
        // More than a pipe holds, both ways at once.
        let input = vec![b'x'; 300_000];
        let mut out = 0;
        let r = ran(sh("cat; printf no >&2; exit 3"), Some(&input), &mut |b| { out += b.len(); true }, pending()).await.unwrap();
        assert_eq!((r.ok, r.errors.as_str(), out), (false, "no", input.len()));
        // More errors than are kept don't hold it up, and without input it reads none.
        let r = ran(sh("cat; head -c 200000 /dev/zero >&2"), None, &mut |_| true, pending()).await.unwrap();
        assert_eq!((r.ok, r.errors.len()), (true, ERRORS));
        assert!(matches!(ran(sh("while :; do printf xxxx; done"), None, &mut |_| false, pending()).await, Err(Fault::Stopped)));
        assert!(matches!(ran(async_command("/no/such/program").unwrap(), None, &mut |_| true, pending()).await, Err(Fault::Start(_))));
    }

    /// Reads the crate's own source: `tools.rs` is the one file that makes a command, so no
    /// other file can start a program by a bare name.
    #[test]
    fn commands_are_made_only_here() {
        let needle = ["Command::", "new"].concat();
        let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut seen = 0;
        let files = [src.clone(), src.join("platform"), src.join("update")].map(|dir| std::fs::read_dir(dir).unwrap());
        for entry in files.into_iter().flatten() {
            let path = entry.unwrap().path();
            if path.extension().is_none_or(|e| e != "rs") {
                continue;
            }
            seen += 1;
            let count = std::fs::read_to_string(&path).unwrap().matches(&needle).count();
            let expected = if path.file_name().unwrap() == "tools.rs" { 2 } else { 0 };
            assert_eq!(count, expected, "{}", path.display());
        }
        assert!(seen >= 18, "read {seen} source files");
    }
}
