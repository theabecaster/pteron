//! The calls to Linux that the standard library doesn't have. All `unsafe` code is here.
#![allow(unsafe_code)]

use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

/// The time since the computer started, sleep included. No change of the date moves it.
pub fn now() -> Duration {
    let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `time` is valid for writing. The call can't fail with this clock.
    let failed = unsafe { libc::clock_gettime(libc::CLOCK_BOOTTIME, &mut time) } != 0;
    // Without a clock no request may live on.
    if failed { Duration::MAX } else { Duration::new(time.tv_sec as u64, time.tv_nsec as u32) }
}

pub fn is_root() -> bool {
    // SAFETY: takes nothing and can't fail.
    unsafe { libc::geteuid() == 0 }
}

/// New files and folders are as open as their mode says, whatever the caller's umask is.
pub fn plain_umask() {
    // SAFETY: takes a number and can't fail.
    unsafe { libc::umask(0o022) };
}

/// Throws away what was typed at a terminal and not read yet.
pub fn forget_typed(terminal: &File) {
    // SAFETY: works on a number, and an invalid one is an error.
    unsafe { libc::tcflush(terminal.as_raw_fd(), libc::TCIFLUSH) };
}

/// Lets a program start as this account, with no other group and in a session of its own, so
/// without the terminal.
pub fn become_account(command: &mut Command, uid: u32, gid: u32) {
    // The standard library also gives up all other groups when root starts a program as somebody.
    command.uid(uid).gid(gid);
    // SAFETY: `setsid` is a system call, which is what is allowed between fork and exec.
    unsafe {
        command.pre_exec(|| if libc::setsid() < 0 { Err(io::Error::last_os_error()) } else { Ok(()) });
    }
}

/// Whether one of the programs that this one was started from lets others type into its
/// terminals: Rex, tmux, screen or zellij. sudo gives this program a clean environment, so the
/// ones above it are looked at. It helps against a mistake, not against somebody who hides it.
pub fn typed_into() -> bool {
    let mut pid = std::process::id();
    for _ in 0..64 {
        let Ok(status) = std::fs::read_to_string(format!("/proc/{pid}/status")) else { return false };
        let name = status.lines().find_map(|line| line.strip_prefix("Name:")).unwrap_or("").trim();
        let around = std::fs::read(format!("/proc/{pid}/environ")).unwrap_or_default();
        if pteron_root::program::types_for_others(name, &around) {
            return true;
        }
        pid = match status.lines().find_map(|line| line.strip_prefix("PPid:")).and_then(|pid| pid.trim().parse().ok()) {
            Some(above) if above > 0 => above,
            _ => return false,
        };
    }
    false
}

/// The one connection that systemd passed on as file 3, and the uid of the program at its other
/// end when it connected. Nothing, if anything about it is not as it should be.
pub fn passed_connection() -> Option<(UnixStream, u32)> {
    let number = |name| std::env::var(name).ok()?.parse::<u32>().ok();
    if number("LISTEN_PID") != Some(std::process::id()) || number("LISTEN_FDS") != Some(1) {
        return None;
    }
    let option = |name| -> Option<libc::c_int> {
        let mut value: libc::c_int = 0;
        let mut size = size_of_val(&value) as libc::socklen_t;
        // SAFETY: `value` and `size` are valid for writing, and `size` is the size of `value`.
        let ok = unsafe { libc::getsockopt(3, libc::SOL_SOCKET, name, (&raw mut value).cast(), &mut size) } == 0;
        ok.then_some(value)
    };
    if option(libc::SO_DOMAIN)? != libc::AF_UNIX || option(libc::SO_TYPE)? != libc::SOCK_STREAM || option(libc::SO_ACCEPTCONN)? != 0 {
        return None;
    }
    let mut peer = libc::ucred { pid: 0, uid: u32::MAX, gid: u32::MAX };
    let mut size = size_of_val(&peer) as libc::socklen_t;
    // SAFETY: as above. Then file 3 is an open socket, and nothing else in this program owns it.
    unsafe {
        if libc::getsockopt(3, libc::SOL_SOCKET, libc::SO_PEERCRED, (&raw mut peer).cast(), &mut size) != 0
            || libc::fcntl(3, libc::F_SETFD, libc::FD_CLOEXEC) != 0
        {
            return None;
        }
        Some((UnixStream::from_raw_fd(3), peer.uid))
    }
}

/// A file to wait for: ready for reading if `read`, for writing if `write`.
pub struct Wait<'a> {
    pub file: &'a dyn AsRawFd,
    pub read: bool,
    pub write: bool,
}

/// What a file is ready for. An end or an error counts as `read`, since reading tells which.
#[derive(Clone, Copy, Default)]
pub struct Ready {
    pub read: bool,
    /// Nobody is at the other end any more.
    pub gone: bool,
}

/// Waits until one of the files is ready, at most for `time`. A signal ends it early.
pub fn wait<const N: usize>(files: [Wait; N], time: Duration) -> [Ready; N] {
    let mut list = files.map(|f| {
        let events = if f.read { libc::POLLIN } else { 0 } | if f.write { libc::POLLOUT } else { 0 };
        libc::pollfd { fd: f.file.as_raw_fd(), events, revents: 0 }
    });
    let time = time.as_millis().min(60_000) as libc::c_int;
    // SAFETY: `list` is valid for `N` entries.
    if unsafe { libc::poll(list.as_mut_ptr(), N as libc::nfds_t, time) } <= 0 {
        return [Ready::default(); N];
    }
    list.map(|f| Ready {
        read: f.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0,
        gone: f.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0,
    })
}

fn set_nonblocking(file: RawFd) -> io::Result<()> {
    // SAFETY: works on a number, and an invalid one is an error.
    let flags = unsafe { libc::fcntl(file, libc::F_GETFL) };
    // SAFETY: as above.
    if flags < 0 || unsafe { libc::fcntl(file, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// From here on nothing short of SIGKILL ends this program: it has to see the end of what it
/// starts, and keeps the lock until then.
pub fn hold() {
    for signal in [libc::SIGTERM, libc::SIGHUP, libc::SIGINT] {
        // SAFETY: no handler is installed, the signal is only ignored.
        unsafe { libc::signal(signal, libc::SIG_IGN) };
    }
    // SAFETY: as above. An ignored SIGCHLD would lose how a command ended.
    unsafe { libc::signal(libc::SIGCHLD, libc::SIG_DFL) };
    // The journal's end of the error output. A line it can't take now is lost, not waited for.
    let _ = set_nonblocking(2);
}

/// Starts a program in surroundings 1 (plan 08, 5.2, step 8). Everything it is started with is
/// named here, and nothing comes from the caller or from this program's own surroundings.
/// Gives its output, and its error output too if `errors`, as one file that never blocks.
pub fn start(file: &str, arguments: &[String], errors: bool) -> io::Result<(Child, File)> {
    let (name, rest) = arguments.split_first().ok_or(io::ErrorKind::InvalidInput)?;
    let (from, to) = io::pipe()?;
    let from = File::from(std::os::fd::OwnedFd::from(from));
    set_nonblocking(from.as_raw_fd())?;
    let mut command = Command::new(file);
    command.arg0(name).args(rest).current_dir("/").env_clear().envs([
        ("PATH", "/usr/sbin:/usr/bin:/sbin:/bin"),
        ("HOME", "/root"),
        ("USER", "root"),
        ("LOGNAME", "root"),
        ("SHELL", "/bin/sh"),
        ("LANG", "C.UTF-8"),
        ("DEBIAN_FRONTEND", "noninteractive"),
        // The first two are dpkg's defaults, which the variable replaces.
        ("DPKG_FORCE", "security-mac,downgrade,confold"),
        ("SYSTEMD_PAGER", ""),
        ("APT_CONFIG", pteron_root::program::SETTINGS),
    ]);
    command.stdin(Stdio::null());
    command.stderr(if errors { Stdio::from(to.try_clone()?) } else { Stdio::null() }).stdout(to);
    // SAFETY: `settle` makes only system calls, which is what is allowed between fork and exec.
    unsafe { command.pre_exec(settle) };
    Ok((command.spawn()?, from))
}

/// In the new process, right before the program starts. An error ends it and nothing starts.
fn settle() -> io::Result<()> {
    let done = |result: libc::c_long| if result < 0 { Err(io::Error::last_os_error()) } else { Ok(()) };
    // SAFETY: only system calls with numbers, a null pointer that is allowed with a count of 0,
    // and a signal set that is valid for writing. `sigset_t` is plain numbers, so zeros are fine.
    unsafe {
        libc::umask(0o022);
        done(libc::setsid().into())?;
        done(libc::setgroups(0, std::ptr::null()).into())?;
        done(libc::setresgid(0, 0, 0).into())?;
        done(libc::setresuid(0, 0, 0).into())?;
        // Signals that are ignored stay so in a new program. SIGKILL and SIGSTOP can't be, and
        // the C library keeps two for itself: those errors mean nothing.
        for signal in 1..=64 {
            libc::signal(signal, libc::SIG_DFL);
        }
        let mut none: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut none);
        done(libc::sigprocmask(libc::SIG_SETMASK, &none, std::ptr::null_mut()).into())?;
        // Every file but 0, 1 and 2 is closed when the program starts, whatever it is. Not
        // before, since one of them tells this program's other half about an error.
        done(libc::syscall(libc::SYS_close_range, 3u32, u32::MAX, libc::CLOSE_RANGE_CLOEXEC))
    }
}
