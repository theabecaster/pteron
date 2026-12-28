//! `install`, `pair` and `remove`, which an administrator runs in a terminal (plan 08, 5.4 to 7).
//! None of them touches sudo or PAM. Each can be run again after it was stopped anywhere.

use crate::pair;
use crate::serve::{pairing_file, PAIRING, STATE};
use crate::system;
use pteron_root::program::{self, on_disk, SETTINGS, SETTINGS_TEXT};
use pteron_root::state::State;
use pteron_root::stored::{Administrator, Pairing};
use std::fs::{File, OpenOptions};
use std::io::{self, ErrorKind, Write};
use std::os::unix::fs::{fchown, symlink, DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::UnixDatagram;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

pub const PROGRAM: &str = "/opt/pteron-root/bin/pteron-root";
const FOLDER: &str = "/opt/pteron-root";
const LINK: &str = "/usr/local/bin/pteron-sudo";
const SOCKET_UNIT: &str = "/etc/systemd/system/pteron-root.socket";
const SERVICE_UNIT: &str = "/etc/systemd/system/pteron-root@.service";
const SOCKET: &str = "/run/pteron-root.sock";
const SOCKET_TEXT: &str = include_str!("../units/pteron-root.socket");
const SERVICE_TEXT: &str = include_str!("../units/pteron-root@.service");
/// The first systemd that knows everything the units say.
const SYSTEMD: u32 = 255;

pub const AGAIN: &str = "sudo /opt/pteron-root/bin/pteron-root pair";

pub fn main(what: &str) -> i32 {
    if !system::is_root() {
        eprintln!("Only an administrator can do this: sudo {PROGRAM} {what}");
        return 1;
    }
    system::plain_umask();
    let done = match what {
        "install" => install(),
        "pair" => pair(),
        _ => remove(),
    };
    match done {
        Ok(()) => 0,
        Err(why) => {
            eprintln!("{why}");
            1
        }
    }
}

/// To the terminal. If it is gone, the work still counts.
pub fn tell(text: &str) {
    let _ = writeln!(io::stdout(), "{text}");
}

/// To the system journal, from a program that systemd didn't start.
fn journal(text: &str) {
    let line = format!("PRIORITY=5\nSYSLOG_IDENTIFIER=pteron-root\nMESSAGE={text}\n");
    let _ = UnixDatagram::unbound().and_then(|socket| socket.send_to(line.as_bytes(), "/run/systemd/journal/socket"));
}

/// Writes the files and starts the socket, then pairs. Until that is done nothing can be asked.
/// A computer that is paired already keeps its pairing: this is also the update.
fn install() -> Result<(), String> {
    let nothing = |why: String| format!("{why} Nothing was installed.");
    let account = account().map_err(nothing)?;
    systemd().map_err(nothing)?;
    for folder in ["/opt", "/usr/local/bin", "/etc/systemd/system", "/var/lib"] {
        make_folder(folder, None).map_err(nothing)?;
    }
    let linked = match Path::new(LINK).read_link() {
        Ok(to) if to == Path::new(PROGRAM) => true,
        Err(e) if e.kind() == ErrorKind::NotFound => false,
        _ => return Err(nothing(format!("{LINK} is something else already."))),
    };
    let paired = paired().filter(|pairing| administrator(pairing.account.uid).is_ok_and(|a| a.name == pairing.account.name));
    // Said before anything is written, since this line has to be run again somewhere else then.
    let terminal = if paired.is_some() { None } else { Some(pair::terminal().map_err(nothing)?) };
    let program = std::fs::read("/proc/self/exe").map_err(|e| nothing(format!("Can't read this program: {e}.")))?;

    let state = if paired.is_some() { "The new version isn't complete." } else { "Nothing can be asked yet." };
    let halfway = |why: String| format!("{why} {state} Run the same line again.");
    make_folder(FOLDER, Some(0o755)).map_err(halfway)?;
    let _lock = lock()?;
    make_folder("/opt/pteron-root/bin", Some(0o755)).map_err(halfway)?;
    make_folder("/var/lib/pteron-root", Some(0o700)).map_err(halfway)?;
    put(SETTINGS, SETTINGS_TEXT.as_bytes(), 0o644).map_err(halfway)?;
    put(PROGRAM, &program, 0o755).map_err(halfway)?;
    if !linked {
        symlink(PROGRAM, LINK).map_err(|e| halfway(format!("Can't write {LINK}: {e}.")))?;
    }
    label(LINK).map_err(halfway)?;
    listen_for(paired.as_ref().map_or(account.uid, |pairing| pairing.account.uid)).map_err(halfway)?;
    let version = env!("CARGO_PKG_VERSION");
    journal(&format!("version {version} was installed by {}", account.name));

    let (Some(mut terminal), None) = (terminal, &paired) else {
        let name = paired.map_or_else(String::new, |pairing| pairing.account.name);
        tell(&format!(
            "Version {version} is installed. No other iPhone was paired.\n\
             The iPhone that was paired before stays the one that approves, for {name}.\n\
             To pair another iPhone or account, run this: {AGAIN}"
        ));
        return Ok(());
    };
    pair_now(&account, &mut terminal)
}

/// Pairs a phone with a computer that has the program. The old pairing stays until the new one
/// is complete.
fn pair() -> Result<(), String> {
    let nothing = |why: String| format!("{why} Nothing was paired.");
    let account = account().map_err(nothing)?;
    program::plain(PROGRAM, on_disk).map_err(nothing)?;
    let mut terminal = pair::terminal().map_err(nothing)?;
    let _lock = lock()?;
    pair_now(&account, &mut terminal)
}

fn pair_now(account: &Administrator, terminal: &mut File) -> Result<(), String> {
    let mut pairing = pair::run(account, terminal)?;
    pairing.store()?;
    journal(&format!("an iPhone was paired for {}", account.name));
    // Always, since an earlier try may have stopped right here. The program checks the account
    // itself, so nobody gets in as long as the socket is still another one's.
    let theirs = listen_for(account.uid);
    tell("Paired with your iPhone.");
    pairing.say_so();
    theirs.map_err(|why| format!("{why} Run this again: {AGAIN}"))
}

/// Ends all approvals first, then takes everything away. Whatever is in its way, it goes on, and
/// says at the end what is left.
fn remove() -> Result<(), String> {
    let _lock = match Path::new(FOLDER).symlink_metadata() {
        Ok(_) => Some(lock()?),
        Err(_) => None,
    };
    let mut left = Vec::new();
    let mut take = |path: &str| take(path, &mut left);
    take(PAIRING);
    // Each of these fails when it was done before.
    let _ = systemctl(&["disable", "--now", "pteron-root.socket"]);
    // Ends the programs that wait for the phone. One whose command runs ignores this, and only
    // the program itself gets the signal, not the command.
    let _ = systemctl(&["kill", "--kill-whom=main", "--signal=TERM", "pteron-root@*.service"]);
    take("/etc/systemd/system/sockets.target.wants/pteron-root.socket");
    // With what an install that was stopped has left beside them.
    for unit in [SOCKET_UNIT, SERVICE_UNIT] {
        take(unit);
        take(&format!("{unit}.new"));
    }
    take(SOCKET);
    if Path::new(LINK).read_link().is_ok_and(|to| to == Path::new(PROGRAM)) {
        take(LINK);
    }
    take("/var/lib/pteron-root");
    let mut runs = false;
    if Path::new(STATE).exists() {
        // The lock of a command that runs has to stay: after a new install another command could
        // start beside it.
        match State::open(Path::new(STATE), 0) {
            Ok(state) => {
                let free = (0..20).any(|_| {
                    let free = state.lock().is_ok_and(|lock| lock.is_some());
                    if !free {
                        std::thread::sleep(Duration::from_millis(100));
                    }
                    free
                });
                runs = !free;
                if free {
                    take(STATE);
                }
            }
            Err(_) => take(STATE),
        }
    }
    if let Err(why) = systemctl(&["daemon-reload"]) {
        left.push(why);
    }
    // This program itself, last: as long as something is left it has to be there to run again.
    if left.is_empty() {
        self::take(FOLDER, &mut left);
    }
    if runs {
        tell(&format!("An approved command still runs, and goes on to its end. {STATE} stays until the computer restarts."));
    }
    if !left.is_empty() {
        // Without the pairing nothing can be approved, whatever else is left.
        let ended = std::fs::symlink_metadata(PAIRING).is_err_and(|e| e.kind() == ErrorKind::NotFound);
        let state = if ended { "Nothing can be asked any more." } else { "Approvals may still work." };
        return Err(format!("{}\n{state} Run this again to remove the rest.", left.join("\n")));
    }
    journal("removed");
    tell("Root commands are removed from this computer.");
    Ok(())
}

/// Removes a file or a folder, and waits until the disk has it: after a power failure an old
/// pairing must not be back.
fn take(path: &str, left: &mut Vec<String>) {
    let gone = match std::fs::symlink_metadata(path) {
        Ok(found) if found.is_dir() => std::fs::remove_dir_all(path),
        Ok(_) => std::fs::remove_file(path),
        // Also then the folder is written: an earlier try may have got only this far.
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    };
    match gone.and_then(|()| sync_folder(path)) {
        Err(e) if e.kind() != ErrorKind::NotFound => left.push(format!("Can't remove {path}: {e}.")),
        _ => {}
    }
}

/// Writes to the disk which names the folder of this file has.
fn sync_folder(path: &str) -> io::Result<()> {
    Path::new(path).parent().map_or(Ok(()), |folder| File::open(folder)?.sync_all())
}

/// The account that runs this, by its uid: the setup line names it, or sudo does.
fn account() -> Result<Administrator, String> {
    let uid = std::env::var("ACCOUNT").or_else(|_| std::env::var("SUDO_UID"));
    let uid = uid.ok().filter(|uid| uid.bytes().all(|b| b.is_ascii_digit())).and_then(|uid| uid.parse().ok());
    administrator(uid.ok_or("Run this with sudo from the account whose programs will ask.")?)
}

fn administrator(uid: u32) -> Result<Administrator, String> {
    let read = |path: &str| match std::fs::read(path) {
        Ok(bytes) => Ok(String::from_utf8_lossy(&bytes).into_owned()),
        Err(e) => Err(format!("Can't read {path}: {e}.")),
    };
    Administrator::find(uid, &read("/etc/passwd")?, &read("/etc/group")?)
}

fn paired() -> Option<Pairing> {
    pairing_file().and_then(|bytes| Pairing::decode(&bytes).ok())
}

/// One setup at a time. The lock is on our folder, and free again when this program ends.
fn lock() -> Result<File, String> {
    let folder = File::open(FOLDER).map_err(|e| format!("Can't open {FOLDER}: {e}."))?;
    match folder.try_lock() {
        Ok(()) => Ok(folder),
        Err(_) => Err("Another install, pair or remove is under way. End it first, then run this again.".into()),
    }
}

/// Makes a folder that is missing, and checks that only root can change what is in it. One of
/// our own gets the mode it must have.
fn make_folder(path: &str, mode: Option<u32>) -> Result<(), String> {
    let failed = |e: io::Error| format!("Can't make {path}: {e}.");
    let made = match std::fs::DirBuilder::new().mode(mode.unwrap_or(0o755)).create(path) {
        Err(e) if e.kind() == ErrorKind::AlreadyExists => false,
        made => made.map(|()| true).map_err(failed)?,
    };
    program::folder(path, on_disk)?;
    if let Some(mode) = mode {
        std::fs::set_permissions(path, PermissionsExt::from_mode(mode)).map_err(failed)?;
    }
    if made || mode.is_some() { label(path) } else { Ok(()) }
}

/// Writes a file beside the old one, then gives it the name. So the name always leads to a whole
/// file, a program that runs keeps its own, and SELinux's label is right from the first moment:
/// it depends on the folder where a file was made.
pub fn put(path: &str, bytes: &[u8], mode: u32) -> Result<(), String> {
    let new = format!("{path}.new");
    let write = || -> io::Result<()> {
        match std::fs::remove_file(&new) {
            Err(e) if e.kind() != ErrorKind::NotFound => return Err(e),
            _ => {}
        }
        let mut file = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&new)?;
        file.write_all(bytes)?;
        fchown(&file, Some(0), Some(0))?;
        file.set_permissions(PermissionsExt::from_mode(mode))?;
        file.sync_all()
    };
    let failed = |e: io::Error| format!("Can't write {path}: {e}.");
    let done = write().map_err(failed).and_then(|()| label(&new)).and_then(|()| std::fs::rename(&new, path).map_err(failed));
    if done.is_err() {
        let _ = std::fs::remove_file(&new);
    } else {
        let _ = sync_folder(path);
    }
    done
}

/// Gives a file the SELinux label of its place, on a computer that has SELinux.
fn label(path: &str) -> Result<(), String> {
    if !Path::new("/sys/fs/selinux/enforce").exists() {
        return Ok(());
    }
    run("/usr/sbin/restorecon", &[path]).map(|_| ())
}

/// Writes the units, and lets this account reach the socket and nobody else.
fn listen_for(uid: u32) -> Result<(), String> {
    put(SERVICE_UNIT, SERVICE_TEXT.as_bytes(), 0o644)?;
    put(SOCKET_UNIT, SOCKET_TEXT.replace("=ACCOUNT\n", &format!("={uid}\n")).as_bytes(), 0o644)?;
    systemctl(&["daemon-reload"])?;
    systemctl(&["enable", "pteron-root.socket"])?;
    systemctl(&["restart", "pteron-root.socket"])
}

fn systemd() -> Result<(), String> {
    if !Path::new("/run/systemd/system").exists() {
        return Err("This computer doesn't run systemd.".into());
    }
    let said = run("/usr/bin/systemctl", &["--version"])?;
    match said.split_whitespace().nth(1).and_then(|version| version.parse::<u32>().ok()) {
        Some(version) if version >= SYSTEMD => Ok(()),
        version => {
            let version = version.map_or("unknown".into(), |version| version.to_string());
            Err(format!("This needs systemd {SYSTEMD} or newer. This computer's version is {version}."))
        }
    }
}

fn systemctl(words: &[&str]) -> Result<(), String> {
    run("/usr/bin/systemctl", words).map(|_| ())
}

/// Runs a program of the system to its end. Gives what it said, or an error with that.
fn run(program: &str, words: &[&str]) -> Result<String, String> {
    let mut command = Command::new(program);
    command.args(words).env_clear().env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin").env("LANG", "C.UTF-8").current_dir("/").stdin(Stdio::null());
    let name = || format!("{} {}", program.rsplit('/').next().unwrap_or(program), words.join(" "));
    let end = command.output().map_err(|e| format!("Can't run {}: {e}.", name()))?;
    if end.status.success() {
        return Ok(String::from_utf8_lossy(&end.stdout).into_owned());
    }
    Err(format!("{} failed: {}", name(), String::from_utf8_lossy(&end.stderr).trim()))
}
