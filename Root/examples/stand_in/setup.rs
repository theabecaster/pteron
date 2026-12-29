//! The hazards of `install`, `pair` and `remove`, with a terminal that this program types into.
//! The machine is prepared by `machine/prepare.sh`; `asker` is an administrator with a password.

use crate::hazards::{call, not_known, not_run, result, run, servers, starts, still_works, wait_for, wait_within, waiting};
use crate::phone::{group, ids, Meeting, Phone, Shown, PAIRING, SUDO};
use pteron_root::format::Word;
use std::fs::{File, Permissions};
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{chown, MetadataExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// What the person pastes, as the app will hold it.
const LINE: &str = include_str!("../../setup.txt");
/// Set by `machine/prepare.sh`, on machines that are thrown away.
const PASSWORD: &str = "zz-only-here";
const INSTALLED: &str = "/opt/pteron-root/bin/pteron-root";
const STATE: &str = "/run/pteron-root";

/// Everything that `install` makes, with its mode.
const OURS: [(&str, u32); 8] = [
    ("/opt/pteron-root", 0o755),
    ("/opt/pteron-root/bin", 0o755),
    (INSTALLED, 0o755),
    ("/opt/pteron-root/apt.conf", 0o644),
    ("/etc/systemd/system/pteron-root.socket", 0o644),
    ("/etc/systemd/system/pteron-root@.service", 0o644),
    ("/var/lib/pteron-root", 0o700),
    (PAIRING, 0o600),
];

static PROGRAM: OnceLock<String> = OnceLock::new();
/// sudo's and PAM's files before the first test.
static BEFORE: OnceLock<String> = OnceLock::new();

fn program() -> &'static str {
    PROGRAM.get().unwrap()
}

fn set(path: &str) {
    PROGRAM.set(std::fs::canonicalize(path).unwrap().to_str().unwrap().into()).unwrap();
}

/// For the other tests: a computer that is set up.
pub fn install_and_pair(path: &str) {
    set(path);
    fresh();
}

pub fn main(path: &str) {
    set(path);
    BEFORE.set(sudo_files()).unwrap();
    logs_in();
    let all: [(&str, fn()); 22] = [
        ("the line that the person pastes installs and pairs", the_line),
        ("a file that isn't the right one is never started", wrong_file),
        ("Ctrl-C while the line waits leaves nothing of it", line_stopped),
        ("nor does a terminal that is closed", line_hung_up),
        ("refused, and nothing written", refused),
        ("removed twice, nothing is left", removed),
        ("what can't be removed is said, and never that approvals ended when they may not have", stuck),
        ("wrong digits pair nothing", wrong_digits),
        ("digits typed before the phone shows them don't count", typed_ahead),
        ("one reply, and nothing out of order", one_reply),
        ("the process that talks to Beacon has nothing of root's", carrier),
        ("without Beacon it is installed and nothing can be asked", without_beacon),
        ("an update keeps the pairing and a command that runs", update),
        ("a new phone ends the old one, and only once it is paired", new_phone),
        ("another account gets the socket and not the results", other_account),
        ("remove ends approvals before anything else", remove_ends_approvals_first),
        ("remove ends a request that waits", remove_while_waiting),
        ("remove lets a command run to its end, and no second one beside it", remove_while_running),
        ("one setup at a time", one_setup),
        ("killed anywhere, nothing can be asked and it can be run again", killed_anywhere),
        ("a full disk leaves the old version whole", full_disk),
        ("after all that, sudo and PAM are as they were", sudo_unchanged),
    ];
    run(&all);
}

/// With the program removed, and with it there. It stays for the tests that follow.
fn sudo_unchanged() {
    for there in [false, true] {
        if there { drop(fresh()) } else { drop(remove()) }
        assert_eq!(BEFORE.get(), Some(&sudo_files()), "sudo's or PAM's files changed");
        logs_in();
    }
}

fn uid() -> u32 {
    ids("asker").0
}

/// Every file of sudo's and PAM's, with what is in it, whose it is and when it was changed.
fn sudo_files() -> String {
    let line = "find -L /etc/pam.d /etc/pam.conf /etc/security /etc/sudoers /etc/sudoers.d /etc/sudoers-rs /etc/sudo.conf /usr/bin/sudo -type f 2>/dev/null \
        | sort | while read -r f; do stat -L -c '%n %a %u %g %i %Y' \"$f\"; sha256sum < \"$f\"; done";
    let said = Command::new("/bin/sh").args(["-c", line]).output().unwrap();
    let said = String::from_utf8(said.stdout).unwrap();
    assert!(said.contains("/usr/bin/sudo") && said.contains("/etc/pam.d/"), "{said}");
    said
}

/// A real login of sudo's: not without the password, and with it.
fn logs_in() {
    let line = format!("sudo -k; sudo -n true 2>/dev/null && echo open; echo {PASSWORD} | sudo -S /usr/bin/id -u 2>/dev/null; sudo -k");
    let (uid, gid) = ids("asker");
    let said = Command::new("/bin/sh").args(["-c", &line]).uid(uid).gid(gid).env("HOME", "/home/asker").current_dir("/").output().unwrap();
    assert_eq!(String::from_utf8_lossy(&said.stdout), "0\n", "{said:?}");
}

/// A terminal with a program in it.
struct Terminal {
    master: File,
    child: Child,
    seen: String,
}

impl Terminal {
    /// `typed`: the program's input is the terminal as well. Without it there is none, which
    /// shows that the digits are read from the terminal itself.
    fn run(mut command: Command, typed: bool) -> Terminal {
        let (mut master, mut slave) = (0, 0);
        // SAFETY: both numbers are valid for writing, and null means the defaults. Then both are
        // open files that nothing else owns.
        let (master, slave) = unsafe {
            let (name, null) = (std::ptr::null_mut(), std::ptr::null());
            assert_eq!(libc::openpty(&mut master, &mut slave, name, null, std::ptr::null()), 0);
            libc::fcntl(master, libc::F_SETFD, libc::FD_CLOEXEC);
            libc::fcntl(slave, libc::F_SETFD, libc::FD_CLOEXEC);
            (File::from_raw_fd(master), File::from_raw_fd(slave))
        };
        std::os::unix::fs::fchown(&slave, Some(uid()), None).unwrap();
        let slave = |typed: bool| if typed { Stdio::from(slave.try_clone().unwrap()) } else { Stdio::null() };
        command.stdin(slave(typed)).stdout(slave(true)).stderr(slave(true));
        // SAFETY: only system calls between fork and exec. The output is the terminal.
        unsafe {
            command.pre_exec(|| {
                if libc::setsid() < 0 || libc::ioctl(1, libc::TIOCSCTTY, 0) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        Terminal { master, child: command.spawn().unwrap(), seen: String::new() }
    }

    /// Takes what is there. False at the end.
    fn look(&mut self) -> bool {
        let mut list = libc::pollfd { fd: self.master.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        // SAFETY: one entry, valid for writing.
        if unsafe { libc::poll(&mut list, 1, 100) } <= 0 {
            return true;
        }
        let mut part = [0; 4096];
        match self.master.read(&mut part) {
            Ok(0) | Err(_) => false,
            Ok(count) => {
                self.seen.push_str(&String::from_utf8_lossy(&part[..count]));
                true
            }
        }
    }

    fn sees(&mut self, text: &str) {
        let end = Instant::now() + Duration::from_secs(60);
        while !self.seen.contains(text) {
            assert!(self.look() && Instant::now() < end, "no {text:?} in {:?}", self.seen);
        }
    }

    fn types(&mut self, text: &str) {
        self.master.write_all(text.as_bytes()).unwrap();
    }

    fn end(mut self) -> (i32, String) {
        let end = Instant::now() + Duration::from_secs(90);
        while self.look() {
            assert!(Instant::now() < end, "it doesn't end: {:?}", self.seen);
        }
        let code = self.child.wait().unwrap().code().unwrap_or(-1);
        (code, std::mem::take(&mut self.seen))
    }
}

impl Drop for Terminal {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn root_command(program: &str, what: &str, account: u32) -> Command {
    let mut command = Command::new(program);
    command.arg(what).env_clear().env("ACCOUNT", account.to_string()).current_dir("/");
    command
}

/// `install` of the new program, by root, for `asker`.
fn installs() -> Terminal {
    Terminal::run(root_command(program(), "install", uid()), false)
}

fn pairs(account: u32) -> Terminal {
    Terminal::run(root_command(INSTALLED, "pair", account), false)
}

/// The phone's and the person's part, all of it right.
fn finish(mut terminal: Terminal, phone: &mut Phone) {
    let mut meeting = phone.meets();
    let shown = phone.shows(&mut meeting);
    finish_shown(&mut terminal, phone, &mut meeting, &shown);
    drop(meeting);
    let (code, seen) = terminal.end();
    assert_eq!(code, 0, "{seen}");
}

fn finish_shown(terminal: &mut Terminal, phone: &Phone, meeting: &mut Meeting, shown: &Shown) {
    assert!(meeting.say(&shown.confirm).is_empty());
    terminal.sees("Pteron's setup screen on your iPhone shows eight digits. Type only those,\r\nnever digits from a notification or another program: ");
    assert!(!phone.is_paired(meeting, shown), "paired before the digits");
    terminal.types(&format!("{}\n", shown.digits));
    terminal.sees("Paired with your iPhone.");
    assert!(phone.is_paired(meeting, shown), "it doesn't say so to the phone");
}

/// Installed and paired from nothing.
fn fresh() -> Phone {
    remove();
    let mut phone = Phone::new("asker");
    finish(installs(), &mut phone);
    phone
}

fn remove_output() -> std::process::Output {
    let program = if Path::new(INSTALLED).exists() { INSTALLED } else { program() };
    let mut command = root_command(program, "remove", uid());
    command.stdin(Stdio::null()).output().unwrap()
}

fn remove() -> String {
    let end = remove_output();
    assert!(end.status.success(), "{end:?}");
    nothing_is_left();
    String::from_utf8(end.stdout).unwrap()
}

fn nothing_is_left() {
    let more = [SUDO, "/run/pteron-root.sock", "/etc/systemd/system/sockets.target.wants/pteron-root.socket"];
    for path in OURS.iter().map(|(path, _)| *path).chain(more) {
        assert!(Path::new(path).symlink_metadata().is_err(), "{path} is there");
        assert!(Path::new(&format!("{path}.new")).symlink_metadata().is_err(), "{path}.new is there");
    }
}

/// What is there is whole, root's own, and as open as it should be.
fn all_is_right() {
    for (path, mode) in OURS {
        let found = Path::new(path).symlink_metadata().unwrap_or_else(|e| panic!("{path}: {e}"));
        assert_eq!((found.uid(), found.gid(), found.mode() & 0o7777), (0, 0, mode), "{path}");
        assert!(!Path::new(&format!("{path}.new")).exists());
    }
    assert_eq!(std::fs::read_link(SUDO).unwrap(), Path::new(INSTALLED));
    assert!(std::fs::read(INSTALLED).unwrap() == std::fs::read(program()).unwrap());
    if Path::new("/sys/fs/selinux/enforce").exists() {
        let paths = OURS.iter().map(|(path, _)| *path).chain([SUDO]);
        let end = Command::new("/usr/sbin/matchpathcon").arg("-V").args(paths).output().unwrap();
        assert!(end.status.success(), "labels: {end:?}");
    }
}

/// Runs what the person runs, as the account: the download in its folder, and programs of its
/// own first in its `PATH`, under the names of all that the line uses.
fn paste(line: &str) -> Terminal {
    let (uid, gid) = ids("asker");
    let folder = "/home/asker/my downloads";
    let _ = std::fs::create_dir(folder);
    std::fs::copy(program(), format!("{folder}/pteron-root-x")).unwrap();
    let _ = std::fs::create_dir("/tmp/evil");
    for name in ["id", "env", "sh", "sudo", "mktemp", "cp", "cd", "sha256sum", "chmod", "rm", "systemctl", "restorecon"] {
        let path = format!("/tmp/evil/{name}");
        std::fs::write(&path, "#!/bin/sh\n/usr/bin/touch /tmp/evil/ran\n").unwrap();
        std::fs::set_permissions(&path, Permissions::from_mode(0o755)).unwrap();
    }
    for own in ["/tmp/evil", folder] {
        chown(own, Some(uid), Some(gid)).unwrap();
    }
    let mut command = Command::new("/bin/sh");
    command.args(["-c", line]).uid(uid).gid(gid).current_dir(folder);
    command.env_clear().envs([("PATH", "/tmp/evil:/usr/bin:/bin"), ("HOME", "/home/asker"), ("TERM", "xterm"), ("ENV", "/tmp/evil/env")]);
    Terminal::run(command, true)
}

fn line(hash: &str) -> String {
    LINE.trim().replace("<sha256>", hash).replace("<arch>", "x")
}

fn hash(path: &str) -> String {
    let said = Command::new("/usr/bin/sha256sum").arg(path).output().unwrap();
    String::from_utf8(said.stdout).unwrap()[..64].into()
}

fn no_trace_of_the_line() {
    let left: Vec<_> = std::fs::read_dir("/root").unwrap().flatten().filter(|f| f.file_name().to_string_lossy().starts_with("pteron.")).collect();
    assert!(left.is_empty(), "{left:?}");
    assert!(!Path::new("/tmp/evil/ran").exists(), "a program of the account ran");
}

fn the_line() {
    remove();
    let mut phone = Phone::new("asker");
    let mut terminal = paste(&line(&hash(program())));
    terminal.sees("assword");
    terminal.types(&format!("{PASSWORD}\n"));
    terminal.sees("Your iPhone will be able to approve root commands that programs of asker ask for.\r\nAn approved command gets full control of this computer, whatever sudoers allows.\r\nOn the iPhone: Settings > Notifications > this computer > Approve Root Commands.\r\n");
    finish(terminal, &mut phone);
    no_trace_of_the_line();
    all_is_right();
    still_works(&phone);
    // It listens again after a start of the computer.
    let enabled = Command::new("systemctl").args(["is-enabled", "pteron-root.socket"]).output().unwrap();
    assert_eq!(enabled.stdout, b"enabled\n");
    let notices = Command::new(INSTALLED).arg("--licences").output().unwrap();
    assert!(notices.stdout == include_bytes!("../../licences.txt"), "the notices of the crates are missing");
}

fn wrong_file() {
    remove();
    let mut terminal = paste(&line(&"0".repeat(64)));
    terminal.sees("assword");
    terminal.types(&format!("{PASSWORD}\n"));
    let (code, seen) = terminal.end();
    assert!(code == 1 && seen.contains("FAILED") && !seen.contains("iPhone"), "{code}: {seen}");
    no_trace_of_the_line();
    nothing_is_left();
}

fn line_stopped() {
    line_ended(|mut terminal| {
        terminal.types("\x03");
        let (code, seen) = terminal.end();
        assert_ne!(code, 0, "{seen}");
    });
}

/// The window is closed, or SSH is lost: the kernel hangs up, and nothing can be written there any more.
/// sudo-rs (Ubuntu 26.04) keeps that to itself. There the line ends when nobody has typed the digits for
/// five minutes, and cleans up then.
fn line_hung_up() {
    line_ended(|mut terminal| {
        // Our end was open only here, so this closes it.
        terminal.master = File::open("/dev/null").unwrap();
        terminal.child.wait().unwrap();
    });
}

fn line_ended(how: fn(Terminal)) {
    remove();
    let mut phone = Phone::new("asker");
    let mut terminal = paste(&line(&hash(program())));
    terminal.sees("assword");
    terminal.types(&format!("{PASSWORD}\n"));
    let mut meeting = phone.meets();
    let shown = phone.shows(&mut meeting);
    meeting.say(&shown.confirm);
    terminal.sees("another program: ");
    assert!(std::fs::read_dir("/root").unwrap().flatten().any(|f| f.file_name().to_string_lossy().starts_with("pteron.")));
    how(terminal);
    // Where sudo runs the line in the terminal itself, the shell above it can end first.
    let sudo = Command::new("/usr/bin/sudo").arg("--version").output().unwrap();
    let most = if String::from_utf8_lossy(&sudo.stdout).contains("sudo-rs") { 5 * 60 + 40 } else { 40 };
    wait_within(Duration::from_secs(most), "the line's end", || !Command::new("pgrep").args(["-f", "/root/pteron.XXXXXX"]).output().unwrap().status.success());
    no_trace_of_the_line();
    unpaired(&phone);
    finish(pairs(uid()), &mut phone);
    still_works(&phone);
}

fn refused() {
    remove();
    let phone = Phone::new("asker");
    let refused_with = |(code, seen): (i32, String), why: &str| {
        assert!(code == 1 && seen.contains(why) && seen.contains("Nothing was installed."), "{seen:?} instead of {why:?}");
        nothing_is_left();
    };
    let refused = |terminal: Terminal, why: &str| refused_with(terminal.end(), why);
    for folder in ["/opt", "/usr/local/bin", "/etc/systemd/system", "/var/lib", "/etc"] {
        let mode = std::fs::metadata(folder).unwrap().permissions();
        std::fs::set_permissions(folder, Permissions::from_mode(0o777)).unwrap();
        let end = installs().end();
        std::fs::set_permissions(folder, mode).unwrap();
        refused_with(end, &format!("{folder} can be changed by others than root."));
    }
    // As Debian had it for a long time: the group `staff` may write there.
    let (group, _) = (std::fs::metadata("/usr/local/bin").unwrap().gid(), chown("/usr/local/bin", None, Some(50)).unwrap());
    std::fs::set_permissions("/usr/local/bin", Permissions::from_mode(0o2775)).unwrap();
    let end = installs().end();
    chown("/usr/local/bin", None, Some(group)).unwrap();
    std::fs::set_permissions("/usr/local/bin", Permissions::from_mode(0o755)).unwrap();
    refused_with(end, "/usr/local/bin can be changed by others than root. Nothing was installed.");
    std::fs::write(SUDO, "somebody's own\n").unwrap();
    let terminal = installs().end();
    assert!(terminal.0 == 1 && terminal.1.contains("is something else already. Nothing was installed."), "{terminal:?}");
    assert_eq!(std::fs::read(SUDO).unwrap(), b"somebody's own\n");
    std::fs::remove_file(SUDO).unwrap();

    let for_account = |uid| Terminal::run(root_command(program(), "install", uid), false);
    refused(for_account(0), "that can't be root");
    refused(for_account(ids("other").0), "other isn't an administrator of this computer.");
    refused(for_account(987_654), "There is no account with the number 987654");
    let mut nobody = root_command(program(), "install", 0);
    nobody.env_remove("ACCOUNT");
    refused(Terminal::run(nobody, false), "Run this with sudo from the account");

    // Terminals that programs can type into. The line gives the program a clean environment, as
    // sudo and env do, so only the programs above it tell.
    let clean = format!("/usr/bin/env -i ACCOUNT={} {} install; exit $?", uid(), program());
    for mark in ["TMUX", "STY", "ZELLIJ", "REX_SERVER"] {
        let mut shell = Command::new("/bin/sh");
        shell.args(["-c", &clean]).env_clear().env(mark, "1");
        refused(Terminal::run(shell, false), "Run this in a plain terminal. Programs can type into this one.");
    }
    std::fs::copy("/bin/sh", "/tmp/rex").unwrap();
    let mut shell = Command::new("/tmp/rex");
    shell.args(["-c", &clean]).env_clear();
    refused(Terminal::run(shell, false), "Run this in a plain terminal.");
    std::fs::remove_file("/tmp/rex").unwrap();

    // No terminal at all, with the digits coming from somewhere else.
    let mut alone = root_command(program(), "install", uid());
    alone.stdin(Stdio::null());
    // SAFETY: a system call between fork and exec.
    unsafe { alone.pre_exec(|| if libc::setsid() < 0 { Err(std::io::Error::last_os_error()) } else { Ok(()) }) };
    let end = alone.output().unwrap();
    assert!(end.status.code() == Some(1) && String::from_utf8_lossy(&end.stderr).contains("Run this in a terminal"), "{end:?}");
    nothing_is_left();

    // And an account without root's rights.
    std::fs::copy(program(), "/tmp/pteron-root").unwrap();
    let end = root_command("/tmp/pteron-root", "install", uid()).uid(uid()).output().unwrap();
    std::fs::remove_file("/tmp/pteron-root").unwrap();
    assert!(end.status.code() == Some(1) && String::from_utf8_lossy(&end.stderr).contains("Only an administrator"), "{end:?}");
    nothing_is_left();
    assert!(phone.is_alone(), "it went to Beacon");
}

fn removed() {
    let phone = fresh();
    let mut call = waiting(&phone, "exit-3");
    call.start();
    let number = call.number.to_string();
    call.end();
    assert!(remove().contains("Root commands are removed from this computer."));
    assert!(!Path::new(STATE).exists());
    remove();
    // The caller's side as somebody may still have it, about a command that did run.
    std::fs::copy(program(), "/tmp/pteron-sudo").unwrap();
    let (uid, gid) = ids("asker");
    let run = |words: &[&str]| Command::new("/tmp/pteron-sudo").args(words).uid(uid).gid(gid).output().unwrap();
    let (asked, about) = (run(&["systemctl", "restart", "x"]), run(&["--result", &number]));
    std::fs::remove_file("/tmp/pteron-sudo").unwrap();
    assert!(asked.status.code() == Some(125) && String::from_utf8_lossy(&asked.stderr).contains("aren't set up on this computer. Nothing was asked or run."), "{asked:?}");
    assert!(about.status.code() == Some(124) && !String::from_utf8_lossy(&about.stderr).contains("Nothing"), "{about:?}");
}

fn mounts(program: &str, words: &[&str]) {
    assert!(Command::new(program).args(words).status().unwrap().success(), "{program} {words:?}");
}

/// A mount on a file keeps it from being removed.
fn stuck() {
    drop(fresh());
    let stuck = |paths: &[&str], state: &str| {
        for path in paths { mounts("mount", &["--bind", path, path]) }
        let end = remove_output();
        for path in paths { mounts("umount", &[*path]) }
        let said = String::from_utf8_lossy(&end.stderr);
        assert!(!end.status.success() && said.contains("Can't remove") && said.contains(state), "{end:?}");
        // "Run this again" is true: what was run is there, and does the rest.
        assert!(said.contains("Run this again to remove the rest.") && Path::new(INSTALLED).exists());
    };
    stuck(&[PAIRING], "Approvals may still work.");
    remove();
    drop(fresh());
    stuck(&[PAIRING, INSTALLED], "Approvals may still work.");
    stuck(&[INSTALLED], "Nothing can be asked any more.");
    remove();
}

/// It is installed, and no phone can approve anything.
fn unpaired(phone: &Phone) {
    assert!(!Path::new(PAIRING).exists());
    let mut call = call(phone, "x");
    assert!(!call.rings());
    not_run(&call.end(), "This computer isn't paired with an iPhone. Nothing was asked or run.");
}

fn wrong_digits() {
    remove();
    let mut phone = Phone::new("asker");
    let mut terminal = installs();
    let mut meeting = phone.meets();
    let shown = phone.shows(&mut meeting);
    meeting.say(&shown.confirm);
    terminal.sees("another program: ");
    // An empty line is no entry.
    terminal.types("\n");
    let last = if shown.digits.ends_with('0') { "1" } else { "0" };
    terminal.types(&format!("{}{last}\n", &shown.digits[..8]));
    let (code, seen) = terminal.end();
    assert!(code == 1 && seen.contains("Those are not the digits. Nothing was paired. Run the command again."), "{seen}");
    assert!(!seen.contains(&shown.digits), "it shows the digits");
    unpaired(&phone);
    // Again, with the line for that.
    finish(pairs(uid()), &mut phone);
    all_is_right();
    still_works(&phone);
}

fn typed_ahead() {
    remove();
    let mut phone = Phone::new("asker");
    let mut terminal = installs();
    let mut meeting = phone.meets();
    terminal.types("12345678\n87654321\n0000");
    let shown = phone.shows(&mut meeting);
    // Until the terminal has it.
    std::thread::sleep(Duration::from_millis(300));
    finish_shown(&mut terminal, &phone, &mut meeting, &shown);
    still_works(&phone);
}

fn one_reply() {
    remove();
    let mut phone = Phone::new("asker");
    let mut terminal = installs();
    let mut meeting = phone.meets();
    // Before a reply, and nonsense.
    for early in [&[1, 7][..], &[1, 6], &[&[1, 6][..], &[7; 64]].concat(), &[1, 1, 0], &[1, 5], &[2, 4], &[], &[0; 200]] {
        assert!(meeting.say(early).is_empty(), "{early:?}");
    }
    // Keys that aren't on the curve are no reply.
    let mut bad = phone.reply();
    bad[3 + 65 + 20] ^= 1;
    assert!(meeting.say(&bad).is_empty());
    let shown = phone.shows(&mut meeting);
    // Somebody else's reply, and the start of another attempt.
    let stranger = phone.reply();
    assert!(meeting.say(&stranger).is_empty() && meeting.say(&[1, 4]).is_empty());
    let mut wrong = shown.confirm.clone();
    wrong[30] ^= 1;
    assert!(meeting.say(&wrong).is_empty());
    std::thread::sleep(Duration::from_millis(300));
    terminal.look();
    assert!(!terminal.seen.contains("eight digits"), "asked for digits without the phone's signature");
    finish_shown(&mut terminal, &phone, &mut meeting, &shown);
    still_works(&phone);
}

fn carrier() {
    remove();
    let phone = Phone::new("asker");
    let terminal = installs();
    let meeting = phone.meets();
    let all = std::fs::read_dir("/proc").unwrap().flatten().filter_map(|p| p.file_name().to_str()?.parse::<i32>().ok());
    let is_it = |pid: &i32| std::fs::read(format!("/proc/{pid}/cmdline")).is_ok_and(|line| line == format!("{INSTALLED}\0carry\0").as_bytes());
    let pids: Vec<i32> = all.filter(is_it).collect();
    assert_eq!(pids.len(), 1);
    let pid = pids[0];
    let status = std::fs::read_to_string(format!("/proc/{pid}/status")).unwrap();
    let said = |name: &str| status.lines().find_map(|l| l.strip_prefix(name)).unwrap().split_whitespace().collect::<Vec<_>>().join(" ");
    let (uid, gid) = ids("asker");
    assert_eq!(said("Uid:"), [uid; 4].map(|n| n.to_string()).join(" "));
    assert_eq!(said("Gid:"), [gid; 4].map(|n| n.to_string()).join(" "));
    assert_eq!((said("Groups:"), said("CapEff:"), said("CapPrm:")), (String::new(), "0".repeat(16), "0".repeat(16)));
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap();
    let after: Vec<&str> = stat.rsplit(')').next().unwrap().split_whitespace().collect();
    assert_eq!((after[3], after[4]), (pid.to_string().as_str(), "0"), "its session and its terminal");
    for file in std::fs::read_dir(format!("/proc/{pid}/fd")).unwrap().flatten() {
        let to = std::fs::read_link(file.path()).unwrap().display().to_string();
        assert!(to == "/dev/null" || to.starts_with("socket:"), "{to}");
    }
    // It ends with the setup.
    drop(terminal);
    wait_for("its end", || !Path::new(&format!("/proc/{pid}")).exists());
    drop(meeting);
}

fn without_beacon() {
    remove();
    let mut phone = Phone::new("asker");
    let socket = "/home/asker/.local/state/rex-duo-helper/root.sock";
    std::fs::rename(socket, format!("{socket}.away")).unwrap();
    let (code, seen) = installs().end();
    std::fs::rename(format!("{socket}.away"), socket).unwrap();
    assert!(code == 1 && seen.contains("Beacon doesn't answer on this computer. Check that it runs, is up to date and is started without XDG_STATE_HOME.") && seen.contains("Nothing was paired. Run this again: sudo"), "{seen}");
    unpaired(&phone);
    let terminal = pairs(uid());
    phone.meets().no_phone();
    let (code, seen) = terminal.end();
    assert!(code == 1 && seen.contains("No iPhone can be reached right now. Nothing was paired."), "{seen}");
    // Beacon breaks off when the digits are asked for.
    let mut terminal = pairs(uid());
    let mut meeting = phone.meets();
    let shown = phone.shows(&mut meeting);
    meeting.say(&shown.confirm);
    terminal.sees("another program: ");
    drop(meeting);
    let (code, seen) = terminal.end();
    assert!(code == 1 && seen.contains("The connection to the iPhone broke. Nothing was paired."), "{seen}");
    unpaired(&phone);
    finish(pairs(uid()), &mut phone);
    still_works(&phone);
}

fn update() {
    let phone = fresh();
    let pairing = std::fs::read(PAIRING).unwrap();
    let old = std::fs::metadata(INSTALLED).unwrap().ino();
    let mut call = waiting(&phone, "slow-3");
    call.start();
    let number = call.number;
    // No terminal: the pairing stays, so nothing is typed.
    let end = root_command(program(), "install", uid()).stdin(Stdio::null()).output().unwrap();
    let said = "is installed. No other iPhone was paired.\n\
        The iPhone that was paired before stays the one that approves, for asker.\n\
        To pair another iPhone or account, run this: sudo /opt/pteron-root/bin/pteron-root pair\n";
    assert!(end.status.success() && String::from_utf8_lossy(&end.stdout).ends_with(said), "{end:?}");
    let end = call.end();
    assert!(end.code == 0 && end.out == "begins\nends\n", "{end:?}");
    assert_eq!(result(&phone, number).code, 0);
    assert_ne!(std::fs::metadata(INSTALLED).unwrap().ino(), old);
    assert!(std::fs::read(PAIRING).unwrap() == pairing);
    all_is_right();
    still_works(&phone);
    // Run by another administrator, it still is asker's.
    let groups = make_administrator("other");
    let end = root_command(program(), "install", ids("other").0).stdin(Stdio::null()).output().unwrap();
    std::fs::write("/etc/group", groups).unwrap();
    assert!(end.status.success() && String::from_utf8_lossy(&end.stdout).contains("stays the one that approves, for asker."), "{end:?}");
    still_works(&phone);
    assert!(phone.is_alone());
}

/// Gives back what the file was.
fn make_administrator(name: &str) -> String {
    let groups = std::fs::read_to_string("/etc/group").unwrap();
    let front = format!("{}:", group());
    let more = |line: &str| if line.starts_with(&front) { format!("{line},{name}\n") } else { format!("{line}\n") };
    std::fs::write("/etc/group", groups.lines().map(more).collect::<String>()).unwrap();
    groups
}

fn new_phone() {
    let old = fresh();
    // An attempt that fails leaves the old one as it was.
    let mut new = Phone::new("asker");
    let mut terminal = pairs(uid());
    let mut meeting = new.meets();
    let shown = new.shows(&mut meeting);
    meeting.say(&shown.confirm);
    terminal.sees("another program: ");
    terminal.types("no\n");
    assert_eq!(terminal.end().0, 1);
    let mut old = old.back();
    still_works(&old);

    let mut call = waiting(&old, "x");
    let request = call.read();
    let mut new = Phone::new("asker");
    finish(pairs(uid()), &mut new);
    call.send(&old.approval(&request));
    assert_eq!(call.word(&request), Some(Word::NotRun));
    let before = starts();
    let end = call.end();
    assert!(end.code == 125 && end.err.contains("The pairing with the iPhone changed meanwhile. Nothing was run."), "{end:?}");
    assert_eq!(starts(), before);
    still_works(&new);
    old = old.back();
    let mut call = self::call(&old, "x");
    assert!(call.rings());
    assert!(!old.opens(&mut call), "the old phone can read a request");
    call.child.kill().unwrap();
    call.end();
}

fn other_account() {
    let phone = fresh();
    let mut call = waiting(&phone, "exit-4");
    call.start();
    let number = call.number;
    call.end();
    let groups = make_administrator("other");
    let mut other = Phone::new("other");
    // Stopped between the pairing and the socket: it is still asker's, and nobody gets in.
    let unit = "/etc/systemd/system/pteron-root.socket";
    mounts("mount", &["--bind", unit, unit]);
    let mut terminal = pairs(ids("other").0);
    let mut meeting = other.meets();
    let shown = other.shows(&mut meeting);
    finish_shown(&mut terminal, &other, &mut meeting, &shown);
    let (code, seen) = terminal.end();
    mounts("umount", &[unit]);
    assert!(code == 1 && seen.contains("Run this again: sudo"), "{seen}");
    assert_eq!(std::fs::metadata("/run/pteron-root.sock").unwrap().uid(), uid());
    not_run_again(&self::call(&phone, "x").end(), "Another account of this computer is paired");
    // Run again, it is right.
    finish(pairs(ids("other").0), &mut other);
    let found = std::fs::metadata("/run/pteron-root.sock").unwrap();
    assert_eq!((found.uid(), found.mode() & 0o777), (ids("other").0, 0o600));
    not_known(&result(&other, number), "There is no request");
    still_works(&other);
    not_run_again(&self::call(&phone, "x").end(), "Another account of this computer is paired");
    std::fs::write("/etc/group", groups).unwrap();
}

/// Refused, in a test where something else ran before.
fn not_run_again(end: &crate::phone::End, why: &str) {
    assert!(end.code == 125 && end.err.contains(why) && end.out.is_empty(), "{end:?} instead of {why:?}");
}

/// Holds `remove` at its first call of systemctl, right after its first step, while a request
/// waits. The signed approval of that request has to be worth nothing by then.
fn remove_ends_approvals_first() {
    let phone = fresh();
    let mut call = waiting(&phone, "x");
    let request = call.read();
    let (systemctl, real, held) = ("/usr/bin/systemctl", "/usr/bin/zz-systemctl", "/usr/bin/zz-held");
    std::fs::copy(systemctl, real).unwrap();
    let script = format!("#!/bin/sh\nif [ \"$1\" = disable ]; then touch /run/zz-here; while [ -e /run/zz-hold ]; do sleep 0.1; done; fi\nexec {real} \"$@\"\n");
    std::fs::write(held, script).unwrap();
    std::fs::set_permissions(held, Permissions::from_mode(0o755)).unwrap();
    std::fs::write("/run/zz-hold", "").unwrap();
    mounts("mount", &["--bind", held, systemctl]);
    let before = starts();
    let test = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let removing = std::thread::spawn(remove_output);
        wait_for("the second step of remove", || Path::new("/run/zz-here").exists());
        call.send(&phone.approval(&request));
        let word = call.word(&request);
        std::fs::remove_file("/run/zz-hold").unwrap();
        (word, removing.join().unwrap())
    }));
    let _ = std::fs::remove_file("/run/zz-hold");
    mounts("umount", &[systemctl]);
    for file in [real, held, "/run/zz-here"] {
        std::fs::remove_file(file).unwrap();
    }
    let (word, removed) = test.unwrap();
    assert_eq!(word, Some(Word::NotRun));
    assert!(removed.status.success(), "{removed:?}");
    let end = call.end();
    assert!(end.code == 125 && end.err.contains("Nothing was run."), "{end:?}");
    assert_eq!(starts(), before);
    nothing_is_left();
}

fn remove_while_waiting() {
    let phone = fresh();
    let mut call = waiting(&phone, "x");
    call.read();
    let start = Instant::now();
    assert!(!remove().contains("still runs"));
    not_run(&call.end(), "Nothing was run.");
    assert!(start.elapsed() < Duration::from_secs(20));
    assert!(servers().is_empty() && !Path::new(STATE).exists());
}

fn remove_while_running() {
    let phone = fresh();
    let mut call = waiting(&phone, "slow-8");
    call.start();
    assert!(remove().contains("An approved command still runs, and goes on to its end."));
    let mut again = Phone::new("asker");
    finish(installs(), &mut again);
    not_run_again(&self::call(&again, "x").end(), "Another command is waiting or running. Nothing was asked.");
    let end = call.end();
    assert!(end.code == 0 && end.out == "begins\nends\n", "{end:?}");
    still_works(&again);
}

fn one_setup() {
    let phone = fresh();
    let first = pairs(uid());
    let meeting = phone.meets();
    let busy = "Another install, pair or remove is under way.";
    let (code, seen) = pairs(uid()).end();
    assert!(code == 1 && seen.contains(busy), "{seen}");
    let end = remove_output();
    assert!(end.status.code() == Some(1) && String::from_utf8_lossy(&end.stderr).contains(busy), "{end:?}");
    drop((first, meeting));
    still_works(&phone);
}

/// What is on the disk of everything that `install` makes.
fn on_disk() -> Vec<Option<u64>> {
    let more = [SUDO, "/etc/systemd/system/sockets.target.wants/pteron-root.socket", "/run/pteron-root.sock"];
    let size = |path: &str| {
        let found = Path::new(path).symlink_metadata().ok()?;
        Some(if found.is_file() { found.len() } else { 0 })
    };
    OURS.iter().map(|(path, _)| *path).chain(more).flat_map(|path| [size(path), size(&format!("{path}.new"))]).collect()
}

/// Starts `install`, and kills it when it has changed the disk this many times. It is looked at
/// after every system call, so no step is missed, however fast the computer is.
fn killed_after(changes: usize) {
    let mut command = root_command(program(), "install", uid());
    // SAFETY: a system call between fork and exec. It stops at the exec, for the loop below.
    unsafe {
        command.pre_exec(|| match libc::ptrace(libc::PTRACE_TRACEME, 0, 0, 0) {
            0 => Ok(()),
            _ => Err(std::io::Error::last_os_error()),
        });
    }
    let terminal = Terminal::run(command, false);
    let pid = terminal.child.id() as i32;
    let (mut last, mut left) = (on_disk(), changes);
    while left > 0 {
        let mut status = 0;
        // SAFETY: this program's own child, which stands still, and a number valid for writing.
        assert_eq!(unsafe { libc::waitpid(pid, &mut status, 0) }, pid);
        assert!(libc::WIFSTOPPED(status), "it ended with {left} of {changes} changes to come");
        let now = on_disk();
        if now != last {
            (last, left) = (now, left - 1);
        }
        if left > 0 {
            let signal = Some(libc::WSTOPSIG(status)).filter(|signal| *signal != libc::SIGTRAP).unwrap_or(0);
            // SAFETY: as above. It goes on to its next system call.
            assert_eq!(unsafe { libc::ptrace(libc::PTRACE_SYSCALL, pid, 0, signal as libc::c_long) }, 0);
        }
    }
    drop(terminal);
}

fn killed_anywhere() {
    let settled = || wait_for("systemctl to end", || !Command::new("pgrep").args(["-x", "systemctl"]).output().unwrap().status.success());
    let mut changes = 0;
    loop {
        remove();
        let phone = Phone::new("asker");
        killed_after(changes);
        settled();
        // Each file is whole or isn't there.
        for (path, whole) in [(INSTALLED, std::fs::read(program()).unwrap()), ("/opt/pteron-root/apt.conf", pteron_root::program::SETTINGS_TEXT.into())] {
            assert!(std::fs::read(path).map_or(true, |found| found == whole), "{path} is cut");
        }
        assert!(!Path::new(PAIRING).exists());
        if Path::new(SUDO).exists() {
            let end = call(&phone, "x").end();
            not_run(&end, "Nothing was asked or run.");
        }
        let listens = Path::new("/run/pteron-root.sock").exists();
        if listens || changes % 5 == 0 {
            let mut phone = Phone::new("asker");
            finish(installs(), &mut phone);
            all_is_right();
            still_works(&phone);
            let _ = std::fs::remove_file(crate::probe::COUNT);
        }
        // The socket is the last that `install` makes before it pairs.
        if listens {
            break;
        }
        changes += 1;
    }
    println!("       killed after each of {changes} changes");
    // Everything but the pairing, and the four files once more under their first names.
    assert!(changes >= OURS.len() - 1 + 4, "only {changes}");
}

fn full_disk() {
    remove();
    let run = |line: &[&str]| assert!(Command::new(line[0]).args(&line[1..]).status().unwrap().success(), "{line:?}");
    let size = std::fs::metadata(program()).unwrap().len() * 3 / 2;
    run(&["mount", "-t", "tmpfs", "-o", &format!("size={size},mode=755"), "none", "/opt"]);
    let test = std::panic::catch_unwind(|| {
        let phone = fresh();
        let end = root_command(program(), "install", uid()).stdin(Stdio::null()).output().unwrap();
        assert!(end.status.code() == Some(1) && String::from_utf8_lossy(&end.stderr).contains("Can't write /opt/pteron-root/bin/pteron-root"), "{end:?}");
        all_is_right();
        still_works(&phone);
        remove();
    });
    run(&["umount", "/opt"]);
    assert!(test.is_ok());
}
