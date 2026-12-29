//! The hazards of plan 08, section 9, against the real program under systemd. The machine is
//! prepared by `machine/prepare.sh`.

use crate::phone::{group, ids, Call, End, Phone, PAIRING, SUDO};
use crate::app::Write as _;
use crate::probe::{COUNT, READ, STEP};
use pteron_root::format::{Request, Word};
use pteron_root::frame::{frame, Frames, FromRoot, Outbox, Tail, ToRoot};
use pteron_root::phone::FromPhone;
use std::io::{Read, Write};
use std::os::unix::fs::{chown, symlink, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

const SOCKET: &str = "/run/pteron-root.sock";
const SETTINGS: &str = "/opt/pteron-root/apt.conf";
const COUNTS: &str = "/run/pteron-root/counts";
const ENDED: &str = "/run/probe-ended";

pub fn main() {
    let all: [(&str, fn()); 35] = [
        ("shown is what runs", shown_is_what_runs),
        ("a command's end is told as it was", ends),
        ("what the list refuses never reaches the phone", refused_by_the_list),
        ("deny ends it and pauses", deny),
        ("three requests without an approval pause", three_without_an_approval),
        ("wrong signatures change nothing, a right one runs it once", signatures),
        ("an approval doesn't fit another request", old_approval),
        ("the phone gets at most eight answers", eight_answers),
        ("nonsense from Beacon changes nothing", nonsense_from_beacon),
        ("without a phone nothing waits", no_phone),
        ("one at a time", one_at_a_time),
        ("another account is refused", other_account),
        ("without a pairing that is root's own nothing works", pairing_file),
        ("the settings file is checked before the phone is asked", settings_before),
        ("what changes while a request waits ends it", changes_while_waiting),
        ("nothing is looked at in a pause or beside another command", looks_last),
        ("a caller that goes away before the approval cancels", gone_before),
        ("a caller that is gone when its approval is read cancels", gone_right_before),
        ("a caller that goes away with the approval on its way cancels or not, but never both", gone_with_the_approval),
        ("a caller that goes away after the approval changes nothing", gone_after),
        ("results are fetched in any order, by their account only", results),
        ("only two wait for a result", two_wait),
        ("asked for a result, it never says that nothing was run", result_not_known),
        ("no phone, said after an approval, doesn't end the call", no_phone_after_an_approval),
        ("the root program is killed before the approval", killed_before),
        ("the root program is killed while the command runs", killed_after),
        ("SIGTERM before the start ends the request", term_before),
        ("SIGTERM while the command runs lets no second one in", term_after),
        ("output that nobody reads doesn't hold the command up", unread_output),
        ("a full disk refuses a request, and doesn't touch a command", full_disk),
        ("something left running holds nothing up", left_behind),
        ("started by hand it does nothing", by_hand),
        ("broken connections", broken_connections),
        ("no answer in time", no_answer),
        ("an approval that comes after the time, as after sleep", late),
    ];
    run(&all);
}

/// Runs the tests whose names contain `ONLY`, or all, and ends the program.
pub fn run(all: &[(&str, fn())]) {
    let only = std::env::var("ONLY").unwrap_or_default();
    let mut failed = 0;
    for (name, test) in all.iter().filter(|(name, _)| name.contains(&only)) {
        clean();
        let start = Instant::now();
        let well = std::panic::catch_unwind(test).is_ok();
        println!("{} {name} ({:.1} s)", if well { "ok    " } else { "FAILED" }, start.elapsed().as_secs_f32());
        failed += usize::from(!well);
    }
    clean();
    println!("{failed} failed");
    std::process::exit(i32::from(failed > 0));
}

/// Back to a computer on which nothing was asked for yet.
fn clean() {
    for pid in servers() {
        // A killed request of the last test may leave its command.
        signal(pid, libc::SIGKILL);
    }
    let _ = Command::new("pkill").args(["-KILL", "-f", "probe-(slow|stuck|flood)"]).status();
    wait_for("servers to end", || servers().is_empty());
    for file in [COUNT, ENDED] {
        let _ = std::fs::remove_file(file);
    }
    forget();
}

/// The numbers and results go together, as they do when a computer restarts.
fn forget() {
    let _ = std::fs::remove_file(COUNTS);
    for entry in std::fs::read_dir("/run/pteron-root").into_iter().flatten().flatten() {
        if entry.file_name().to_string_lossy().starts_with("result-") {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

pub fn wait_for(what: &str, is: impl Fn() -> bool) {
    wait_within(Duration::from_secs(40), what, is);
}

pub fn wait_within(most: Duration, what: &str, is: impl Fn() -> bool) {
    let end = Instant::now() + most;
    while !is() {
        assert!(Instant::now() < end, "waited too long for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

pub fn signal(pid: i32, signal: i32) {
    // SAFETY: a signal to a process of this test.
    unsafe { libc::kill(pid, signal) };
}

/// The root programs that serve a connection now.
pub fn servers() -> Vec<i32> {
    let all = std::fs::read_dir("/proc").unwrap().flatten().filter_map(|p| p.file_name().to_str()?.parse().ok());
    all.filter(|pid| std::fs::read(format!("/proc/{pid}/cmdline")).is_ok_and(|line| line == b"/opt/pteron-root/bin/pteron-root\0serve\0")).collect()
}

fn server() -> i32 {
    let all = servers();
    assert_eq!(all.len(), 1, "{all:?}");
    all[0]
}

/// A line of the package tool that this machine doesn't have, which is our probe.
fn line(what: &str) -> Vec<String> {
    let front: &[&str] = if Path::new("/usr/bin/dnf5").exists() && !is_probe("/usr/bin/pacman") { &["dnf", "install", "-y"] } else { &["pacman", "-S", "--noconfirm"] };
    front.iter().map(|w| w.to_string()).chain([format!("probe-{what}")]).collect()
}

fn is_probe(path: &str) -> bool {
    std::fs::read(path).ok() == std::fs::read("/proc/self/exe").ok()
}

pub fn call<'a>(phone: &'a Phone, what: &str) -> Call<'a> {
    let line = line(what);
    phone.call(&line.iter().map(String::as_str).collect::<Vec<_>>())
}

/// A request that waits, and has reached the phone.
pub fn waiting<'a>(phone: &'a Phone, what: &str) -> Call<'a> {
    let mut call = call(phone, what);
    assert!(call.rings(), "it never waited: {:?}", call.end());
    call
}

pub fn starts() -> usize {
    std::fs::read_to_string(COUNT).unwrap_or_default().lines().count()
}

/// It ended, nothing ran, and the caller read this.
pub fn not_run(end: &End, why: &str) {
    assert!(end.code == 125 && end.err.contains(why) && end.out.is_empty(), "{end:?} instead of {why:?}");
    assert_eq!(starts(), 0, "something ran");
}

pub fn result(phone: &Phone, number: u32) -> End {
    phone.call(&["--result", &number.to_string()]).end()
}

/// After whatever a test did, a request works as usual.
pub fn still_works(phone: &Phone) {
    forget();
    let end = waiting(phone, "works").approve();
    assert!(end.code == 0 && end.out == "ran\n", "{end:?}");
}

fn shown_is_what_runs() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "show");
    let request = call.start();
    let end = call.end();
    let said = |name: &str| end.out.lines().find_map(|l| l.strip_prefix(name)?.strip_prefix(' ')).unwrap_or_else(|| panic!("{name}: {end:?}")).to_string();
    assert_eq!(request.arguments, line("show"));
    assert_eq!(said("file"), request.file);
    assert_eq!(said("words"), format!("{:?}", request.arguments));
    assert_eq!(said("folder"), "/");
    let env = [
        "APT_CONFIG=/opt/pteron-root/apt.conf", "DEBIAN_FRONTEND=noninteractive", "DPKG_FORCE=security-mac,downgrade,confold", "HOME=/root", "LANG=C.UTF-8",
        "LOGNAME=root", "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "SHELL=/bin/sh", "SYSTEMD_PAGER=", "USER=root",
    ];
    assert_eq!(said("env"), format!("{env:?}"));
    for (name, value) in [("Uid:", "0 0 0 0"), ("Gid:", "0 0 0 0"), ("Umask:", "0022"), ("NoNewPrivs:", "0"), ("Seccomp:", "0")] {
        // A container's own filter is on every process in it.
        let value = if name == "Seccomp:" { of_init(name) } else { value.into() };
        assert_eq!(said(name), value, "{name}");
    }
    assert!(end.out.lines().any(|l| l == "Groups:"), "{end:?}");
    // SIGPIPE, 0x1000, is ignored by every Rust program itself, so it was looked at before that.
    assert_eq!((said("SigBlk:"), said("SigIgn:"), said("SIGPIPE")), ("0000000000000000".into(), "0000000000001000".into(), "default".into()));
    assert_eq!((said("CapEff:"), said("CapBnd:")), (of_init("CapEff:"), of_init("CapBnd:")));
    assert_eq!(said("files"), r#"["0=/dev/null", "1=pipe", "2=pipe"]"#);
    assert_eq!((said("same output"), said("own session"), said("terminal")), ("true".into(), "true".into(), "false".into()));
    assert_eq!(starts(), 1);
}

/// A line about the first process, for what a machine gives to all of them.
fn of_init(name: &str) -> String {
    let status = std::fs::read_to_string("/proc/1/status").unwrap();
    status.lines().find_map(|l| l.strip_prefix(name)).unwrap().split_whitespace().collect::<Vec<_>>().join(" ")
}

fn ends() {
    let phone = Phone::pair("asker");
    for (what, code) in [("exit-0", 0), ("exit-3", 3), ("exit-100", 100), ("signal-9", 137), ("signal-15", 143)] {
        let end = waiting(&phone, what).approve();
        assert_eq!(end.code, code, "{end:?}");
        assert!(end.err.contains("Request ") && end.err.contains("Waiting for approval on the iPhone, 90 seconds at most."), "{end:?}");
    }
    assert_eq!(starts(), 5);
}

fn refused_by_the_list() {
    let phone = Phone::pair("asker");
    for words in [&["docker", "ps"][..], &["sh"], &["systemctl", "start", "debug-shell"], &["systemctl", "edit", "x"], &["systemctl", "restart", "a b"], &["systemctl", "restart", "\u{1b}[2J"], &["--version"], &["-x"]] {
        let mut call = phone.call(words);
        assert!(!call.rings(), "{words:?} reached the phone");
        not_run(&call.end(), "Nothing was asked or run.");
    }
    let long = vec!["x"; 5000];
    let mut call = phone.call(&[&["systemctl", "restart"], &long[..]].concat());
    assert!(!call.rings());
    not_run(&call.end(), "too long");
    assert!(!Path::new(COUNTS).exists(), "a refused line was counted");
}

fn deny() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    let request = call.read();
    assert_eq!(call.say(&FromPhone::Deny(request.identity().unwrap()).encode()), Some(vec![]));
    let number = call.number;
    not_run(&call.end(), "Denied on the iPhone. Nothing was run. Don't ask again; tell the person.");
    let mut again = self::call(&phone, "x");
    assert!(!again.rings(), "it rang in the pause");
    not_run(&again.end(), "Asking is paused for 10 more minutes. Nothing was asked or run.");
    not_run(&result(&phone, number), "was not run");
    still_works(&phone);
}

fn three_without_an_approval() {
    let phone = Phone::pair("asker");
    for _ in 0..3 {
        let mut call = waiting(&phone, "x");
        call.child.kill().unwrap();
        call.end();
        wait_for("the end of a request", || servers().is_empty());
    }
    let mut fourth = call(&phone, "x");
    assert!(!fourth.rings());
    not_run(&fourth.end(), "Asking is paused for 10 more minutes.");
}

fn signatures() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    let request = call.read();
    let about = request.identity().unwrap();
    let good = phone.sign(&request);
    let mut wrong: Vec<Vec<u8>> = Vec::new();
    for bit in [0, 100, 255, 256, 400, 511] {
        let mut signature = good;
        signature[bit / 8] ^= 1 << (bit % 8);
        wrong.push(FromPhone::Approve { about, signature }.encode());
    }
    wrong.push(FromPhone::Approve { about, signature: [0; 64] }.encode());
    let changed = |change: fn(&mut Request)| {
        let mut other = request.clone();
        change(&mut other);
        phone.sign(&other)
    };
    let others = [
        changed(|r| r.arguments[3] = "probe-y".into()),
        changed(|r| r.id[0] ^= 1),
        changed(|r| r.computer[0] ^= 1),
        changed(|r| r.account.uid += 1),
        changed(|r| r.surroundings = 2),
        changed(|r| r.file = "/bin/sh".into()),
    ];
    wrong.extend(others.map(|signature| FromPhone::Approve { about, signature }.encode()));
    let mut other = request.clone();
    other.id = [9; 32];
    wrong.push(phone.approval(&other));
    wrong.push(FromPhone::Deny(other.identity().unwrap()).encode());
    for message in &wrong {
        assert_eq!(call.say(message), Some(vec![]), "{message:?}");
    }
    assert_eq!(starts(), 0);
    let approval = phone.approval(&request);
    // Twice at once: the second one has nothing to act on.
    let _ = call.beacon().write_all(&[frame(3, &approval), frame(3, &approval)].concat());
    assert_eq!(call.word(&request), Some(Word::Started));
    assert_eq!(call.end().code, 0);
    assert_eq!(starts(), 1);
}

fn old_approval() {
    let phone = Phone::pair("asker");
    let mut first = waiting(&phone, "x");
    let old = first.start();
    first.end();
    let mut second = waiting(&phone, "x");
    let new = second.read();
    assert_ne!(old.id, new.id);
    assert_eq!(second.say(&phone.approval(&old)), Some(vec![]));
    let moved = FromPhone::Approve { about: new.identity().unwrap(), signature: phone.sign(&old) };
    assert_eq!(second.say(&moved.encode()), Some(vec![]));
    // Another phone, which was never paired, or was before.
    let stranger = Phone::pair("other");
    assert_eq!(second.say(&stranger.approval(&new)), Some(vec![]));
    second.child.kill().unwrap();
    second.end();
    assert_eq!(starts(), 1);
}

fn eight_answers() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    let mut seen = Vec::new();
    for _ in 0..8 {
        let sealed = call.say(&FromPhone::Ask([7; 16]).encode()).unwrap();
        assert!(!sealed.is_empty() && !seen.contains(&sealed));
        seen.push(sealed);
    }
    assert_eq!(call.say(&FromPhone::Ask([7; 16]).encode()), Some(vec![]));
    call.child.kill().unwrap();
    call.end();
}

fn nonsense_from_beacon() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    let request = call.read();
    for message in [&[][..], &[1], &[2, 1], &[1, 99], &[1, 4], &[1, 7], &[0; 200], &[255; 200]] {
        assert_eq!(call.say(message), Some(vec![]), "{message:?}");
    }
    // Too long, and types that don't exist: not even carried.
    let _ = call.beacon().write_all(&[frame(3, &[1; 201]), frame(9, &[1; 10]), frame(1, &[])].concat());
    assert_eq!(starts(), 0);
    call.send(&phone.approval(&request));
    assert_eq!(call.word(&request), Some(Word::Started));
    assert_eq!(call.end().code, 0);
    // A flood ends the request.
    let mut call = waiting(&phone, "x");
    for _ in 0..150 {
        call.send(&[1]);
    }
    let end = call.end();
    assert!(end.err.contains("may have run") && end.code == 124, "{end:?}");
    assert_eq!(starts(), 1);
}

fn no_phone() {
    let phone = Phone::pair("asker");
    let mut call = call(&phone, "x");
    assert!(call.reaches_beacon());
    call.beacon().write_all(&frame(2, &[])).unwrap();
    not_run(&call.end(), "No iPhone can be asked right now. Nothing was asked or run.");
    wait_for("the end", || servers().is_empty());
    let mut call = waiting(&phone, "x");
    call.hang_up();
    not_run(&call.end(), "The connection to the iPhone broke. Nothing was run.");
    forget();
    let socket = "/home/asker/.local/state/rex-duo-helper/root.sock";
    std::fs::rename(socket, format!("{socket}.away")).unwrap();
    let end = self::call(&phone, "x").end();
    std::fs::rename(format!("{socket}.away"), socket).unwrap();
    not_run(&end, "No iPhone can be asked right now. Nothing was asked or run.");
}

fn one_at_a_time() {
    let phone = Phone::pair("asker");
    let mut first = waiting(&phone, "slow-2");
    let busy = |phone: &Phone| {
        let mut second = call(phone, "x");
        assert!(!second.rings(), "a second one waits");
        let end = second.end();
        assert!(end.code == 125, "{end:?}");
        let named = format!("Another command is waiting or running. Nothing was asked. It is: {}, asked for less than a minute ago.\n", line("slow-2").join(" "));
        assert_eq!(end.err, named);
    };
    busy(&phone);
    first.start();
    busy(&phone);
    assert_eq!(first.end().code, 0);
    assert_eq!(starts(), 1);
    // The way is free as soon as the caller has heard of the end.
    assert_eq!(waiting(&phone, "x").approve().code, 0);
}

fn other_account() {
    let phone = Phone::pair("asker");
    let try_it = || {
        let line = line("x");
        let mut call = phone.call_as("other", &line.iter().map(String::as_str).collect::<Vec<_>>());
        assert!(!call.rings());
        not_run(&call.end(), "Another account of this computer is paired with the iPhone. Nothing was asked or run.");
    };
    try_it();
    // Even if the socket let everybody in.
    std::fs::set_permissions(SOCKET, std::fs::Permissions::from_mode(0o666)).unwrap();
    try_it();
    let as_root = Command::new(SUDO).args(line("x")).output().unwrap();
    std::fs::set_permissions(SOCKET, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert!(as_root.status.code() == Some(125) && String::from_utf8_lossy(&as_root.stderr).contains("Another account"));
}

fn pairing_file() {
    let phone = Phone::pair("asker");
    let whole = std::fs::read(PAIRING).unwrap();
    let refused = |what: &str| {
        let mut call = call(&phone, "x");
        assert!(!call.rings(), "{what}");
        not_run(&call.end(), "This computer isn't paired with an iPhone. Nothing was asked or run.");
    };
    let (uid, _) = ids("asker");
    let mode = |path: &str, mode| std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    mode(PAIRING, 0o640);
    refused("others can read it");
    mode(PAIRING, 0o600);
    mode("/var/lib/pteron-root", 0o755);
    refused("others can look into its folder");
    mode("/var/lib/pteron-root", 0o700);
    chown(PAIRING, Some(uid), None).unwrap();
    refused("it is the account's");
    chown(PAIRING, Some(0), None).unwrap();
    std::fs::write(PAIRING, &whole[..whole.len() - 1]).unwrap();
    refused("it is cut");
    std::fs::remove_file(PAIRING).unwrap();
    refused("it is gone");
    std::fs::write("/var/lib/pteron-root/x", &whole).unwrap();
    mode("/var/lib/pteron-root/x", 0o600);
    symlink("x", PAIRING).unwrap();
    refused("it is a link");
    std::fs::remove_file(PAIRING).unwrap();
    std::fs::rename("/var/lib/pteron-root/x", PAIRING).unwrap();
    still_works(&phone);
}

/// Each way in which the settings file can be wrong, and back again.
fn wrong_settings(each: impl Fn(&str, &dyn Fn())) {
    let whole = std::fs::read(SETTINGS).unwrap();
    let (uid, _) = ids("asker");
    let cases: [(&str, &dyn Fn()); 7] = [
        ("missing", &|| std::fs::remove_file(SETTINGS).unwrap()),
        ("empty", &|| std::fs::write(SETTINGS, "").unwrap()),
        ("other text", &|| std::fs::write(SETTINGS, "Dpkg::Use-Pty \"1\";\n").unwrap()),
        ("one more line", &|| std::fs::write(SETTINGS, [&whole[..], b"DPkg::Pre-Invoke {\"id\";};\n"].concat()).unwrap()),
        ("the account's", &|| chown(SETTINGS, Some(uid), None).unwrap()),
        ("open to others", &|| std::fs::set_permissions(SETTINGS, std::fs::Permissions::from_mode(0o666)).unwrap()),
        ("a link", &|| {
            std::fs::rename(SETTINGS, format!("{SETTINGS}.x")).unwrap();
            symlink(format!("{SETTINGS}.x"), SETTINGS).unwrap();
        }),
    ];
    for (name, break_it) in cases {
        each(name, break_it);
        let _ = std::fs::remove_file(SETTINGS);
        let _ = std::fs::remove_file(format!("{SETTINGS}.x"));
        std::fs::write(SETTINGS, &whole).unwrap();
        std::fs::set_permissions(SETTINGS, std::fs::Permissions::from_mode(0o644)).unwrap();
    }
}

fn settings_before() {
    let phone = Phone::pair("asker");
    wrong_settings(|name, break_it| {
        break_it();
        let mut call = call(&phone, "x");
        assert!(!call.rings(), "asked although the file is {name}");
        not_run(&call.end(), SETTINGS);
    });
    // As long as others can change a folder above ours, nothing is asked either.
    let mode = |mode| std::fs::set_permissions("/opt", std::fs::Permissions::from_mode(mode)).unwrap();
    mode(0o777);
    let mut call = call(&phone, "x");
    let rings = call.rings();
    mode(0o755);
    assert!(!rings);
    not_run(&call.end(), "/opt can be changed by others than root. Nothing was asked or run.");
    still_works(&phone);
}

/// The lock and the pause come before the checks that make root work, `apt-cache` among them. The
/// first of those checks is made to fail, so the answer tells which came first.
fn looks_last() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "slow-2");
    call.start();
    let whole = std::fs::read(SETTINGS).unwrap();
    std::fs::write(SETTINGS, "").unwrap();
    let busy = self::call(&phone, "x").end();
    let ended = call.end();
    let checked = self::call(&phone, "x").end();
    std::fs::write(SETTINGS, &whole).unwrap();
    let mut call = waiting(&phone, "x");
    let request = call.read();
    call.say(&FromPhone::Deny(request.identity().unwrap()).encode());
    call.end();
    std::fs::write(SETTINGS, "").unwrap();
    let paused = self::call(&phone, "x").end();
    std::fs::write(SETTINGS, &whole).unwrap();
    assert!(busy.code == 125 && busy.err.contains("Another command is waiting or running. Nothing was asked."), "{busy:?}");
    assert!(ended.code == 0 && checked.code == 125 && checked.err.contains(SETTINGS), "{ended:?} {checked:?}");
    assert!(paused.code == 125 && paused.err.contains("Asking is paused"), "{paused:?}");
}

fn changes_while_waiting() {
    // A valid approval by the phone that was asked, after `change`: nothing runs.
    let refused = |phone: &Phone, name: &str, why: &str, change: &dyn Fn()| {
        forget();
        let mut call = waiting(phone, "x");
        let request = call.read();
        change();
        call.send(&phone.approval(&request));
        assert_eq!(call.word(&request), Some(Word::NotRun), "{name}");
        let number = call.number;
        let end = call.end();
        not_run(&end, why);
        assert!(end.err.contains("Nothing was run."), "{end:?}");
        number
    };
    let phone = Phone::pair("asker");
    wrong_settings(|name, break_it| {
        refused(&phone, name, SETTINGS, break_it);
    });

    let program = if line("x")[0] == "dnf" { "/usr/bin/dnf5" } else { "/usr/bin/pacman" };
    let whole = std::fs::read(program).unwrap();
    let (uid, _) = ids("asker");
    let put_back = || {
        let _ = std::fs::remove_file(program);
        std::fs::write(program, &whole).unwrap();
        std::fs::set_permissions(program, std::fs::Permissions::from_mode(0o755)).unwrap();
    };
    refused(&phone, "program gone", "Can't look at", &|| std::fs::remove_file(program).unwrap());
    put_back();
    refused(&phone, "program not root's", "can be changed by others", &|| chown(program, Some(uid), None).unwrap());
    put_back();
    if program == "/usr/bin/pacman" {
        refused(&phone, "another program", "The program changed meanwhile.", &|| {
            std::fs::rename(program, "/usr/bin/probe-other").unwrap();
            symlink("probe-other", program).unwrap();
        });
        std::fs::remove_file("/usr/bin/probe-other").unwrap();
        put_back();
    }

    let groups = std::fs::read_to_string("/etc/group").unwrap();
    refused(&phone, "administrator", "isn't an administrator of this computer any more", &|| {
        let without: String = groups.lines().map(|l| if l.starts_with(&format!("{}:", group())) { l.replace("asker", "") } else { l.into() } + "\n").collect();
        std::fs::write("/etc/group", without).unwrap();
    });
    let end = call(&phone, "x").end();
    std::fs::write("/etc/group", &groups).unwrap();
    not_run(&end, "isn't an administrator of this computer any more. Nothing was asked or run.");

    refused(&phone, "remove", "The pairing with the iPhone changed meanwhile.", &|| std::fs::remove_file(PAIRING).unwrap());
    drop(phone);
    let phone = Phone::pair("asker");
    // The same keys and the same account, but a pairing of its own.
    refused(&phone, "a new pairing", "The pairing with the iPhone changed meanwhile.", &|| {
        let mut bytes = std::fs::read(PAIRING).unwrap();
        bytes[1] ^= 1;
        std::fs::write(PAIRING, bytes).unwrap();
    });
    still_works(&Phone::pair("asker"));
}

fn gone_before() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    let request = call.read();
    let number = call.number;
    call.child.kill().unwrap();
    call.child.wait().unwrap();
    call.send(&phone.approval(&request));
    wait_for("the end", || servers().is_empty());
    not_run(&result(&phone, number), "was not run");
    still_works(&phone);
}

/// As a program of the account that speaks to the root program itself.
fn connect(account: &str) -> UnixStream {
    let (uid, _) = ids(account);
    // SAFETY: only this thread runs. The kernel notes the uid at `connect`.
    unsafe { assert_eq!(libc::seteuid(uid), 0) };
    let stream = UnixStream::connect(SOCKET);
    // SAFETY: as above, back to root.
    unsafe { assert_eq!(libc::seteuid(0), 0) };
    let stream = stream.unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
    stream
}

fn next(stream: &mut UnixStream, frames: &mut Frames) -> Option<FromRoot> {
    let mut part = [0; 4096];
    loop {
        if let Some((kind, body)) = frames.take().unwrap() {
            return Some(FromRoot::decode(kind, &body).unwrap());
        }
        match stream.read(&mut part) {
            Ok(0) | Err(_) => return None,
            Ok(count) => frames.add(&part[..count]),
        }
    }
}

/// The approval is there and the caller isn't any more when the root program comes to read both.
fn gone_right_before() {
    let phone = Phone::pair("asker");
    let mut stream = connect("asker");
    let mut frames = Frames::default();
    stream.write_all(&ToRoot::Ask(line("x")).encode()).unwrap();
    let Some(FromRoot::Waiting(number)) = next(&mut stream, &mut frames) else { panic!("it doesn't wait") };
    stream.write_all(&ToRoot::FromPhone(FromPhone::Ask([1; 16]).encode()).encode()).unwrap();
    let Some(FromRoot::ToPhone(sealed)) = next(&mut stream, &mut frames) else { panic!("no answer") };
    let request = phone.open_request(&[1; 16], &sealed);
    let server = server();
    signal(server, libc::SIGSTOP);
    stream.write_all(&ToRoot::FromPhone(phone.approval(&request)).encode()).unwrap();
    drop(stream);
    signal(server, libc::SIGCONT);
    wait_for("the end", || servers().is_empty());
    assert_eq!(starts(), 0, "it ran for nobody");
    not_run(&result(&phone, number), "was not run");
}

fn gone_with_the_approval() {
    let phone = Phone::pair("asker");
    let mut ran = 0;
    for wait in (0..30).map(|i| Duration::from_micros(i * 700)) {
        forget();
        let mut stream = connect("asker");
        let mut frames = Frames::default();
        stream.write_all(&ToRoot::Ask(line("x")).encode()).unwrap();
        let Some(FromRoot::Waiting(number)) = next(&mut stream, &mut frames) else { panic!("it doesn't wait") };
        stream.write_all(&ToRoot::FromPhone(FromPhone::Ask([1; 16]).encode()).encode()).unwrap();
        let Some(FromRoot::ToPhone(sealed)) = next(&mut stream, &mut frames) else { panic!("no answer") };
        let request = phone.open_request(&[1; 16], &sealed);
        stream.write_all(&ToRoot::FromPhone(phone.approval(&request)).encode()).unwrap();
        std::thread::sleep(wait);
        drop(stream);
        wait_for("the end", || servers().is_empty());
        // Whichever it was, the result says the same.
        let end = result(&phone, number);
        let now = starts();
        if now > ran {
            assert_eq!((now, end.code, end.out.as_str()), (ran + 1, 0, "ran\n"));
        } else {
            assert!(end.code == 125 && end.err.contains("was not run"), "{end:?}");
        }
        ran = now;
    }
    println!("       ran {ran} of 30");
}

fn gone_after() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "slow-2");
    call.start();
    let number = call.number;
    call.child.kill().unwrap();
    call.child.wait().unwrap();
    // It waits for the end, and then says what the caller would have read.
    let end = result(&phone, number);
    assert!(end.code == 0 && end.out == "begins\nends\n" && Path::new(ENDED).exists(), "{end:?}");
}

fn results() {
    let phone = Phone::pair("asker");
    let numbers: Vec<u32> = [11, 12, 13].iter().map(|code| {
        let mut call = waiting(&phone, &format!("exit-{code}"));
        call.start();
        let number = call.number;
        assert_eq!(call.end().code, *code);
        number
    }).collect();
    assert_eq!((numbers[1], numbers[2]), (numbers[0] + 1, numbers[0] + 2));
    for (number, code) in numbers.iter().zip([11, 12, 13]).rev() {
        assert_eq!(result(&phone, *number).code, code);
    }
    let unknown = result(&phone, numbers[2] + 1);
    assert!(unknown.code == 124 && unknown.err.contains("There is no request"), "{unknown:?}");
    for bad in [&[""][..], &["x"], &["-1"], &["+5"], &["4294967296"], &["1 "], &[], &["1", "2"]] {
        not_known(&phone.call(&[&["--result"], bad].concat()).end(), "Use: pteron-sudo --result <number>");
    }
    // Paired for another account, it doesn't get them.
    drop(phone);
    let other = Phone::pair("other");
    let mode = |mode| std::fs::set_permissions(SOCKET, std::fs::Permissions::from_mode(mode)).unwrap();
    mode(0o666);
    let groups = std::fs::read_to_string("/etc/group").unwrap();
    std::fs::write("/etc/group", groups.replace("asker\n", "asker,other\n")).unwrap();
    let end = result(&other, numbers[0]);
    std::fs::write("/etc/group", groups).unwrap();
    mode(0o600);
    assert!(end.code == 124 && end.err.contains("There is no request"), "{end:?}");
}

fn two_wait() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "slow-3");
    call.start();
    let number = call.number.to_string();
    let first = [phone.call(&["--result", &number]), phone.call(&["--result", &number])];
    std::thread::sleep(Duration::from_millis(1000));
    let third = phone.call(&["--result", &number]).end();
    assert!(third.code == 124 && third.err.contains("two others wait"), "{third:?}");
    for waiting in first {
        let end = waiting.end();
        assert!(end.code == 0 && end.out == "begins\nends\n", "{end:?}");
    }
    assert_eq!(call.end().code, 0);
}

/// It ended, and the caller read that nobody can say whether anything ran.
pub fn not_known(end: &End, why: &str) {
    assert!(end.code == 124 && end.err.contains(why) && !end.err.contains("Nothing was"), "{end:?} instead of {why:?}");
}

pub fn systemctl(words: &[&str]) {
    assert!(Command::new("systemctl").args(words).status().unwrap().success(), "{words:?}");
}

/// The command ran. Whatever is wrong when its result is asked for, the answer isn't "nothing".
fn result_not_known() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "slow-4");
    call.start();
    let number = call.number;
    let unread = format!("The result of request {number} can't be read now. It may have run. Don't run it again.");

    // The root program is killed while the call waits for the result.
    let first = servers();
    let asks = phone.call(&["--result", &number.to_string()]);
    wait_for("the second server", || servers().len() == 2);
    std::thread::sleep(Duration::from_millis(300));
    signal(*servers().iter().find(|pid| !first.contains(pid)).unwrap(), libc::SIGKILL);
    not_known(&asks.end(), &unread);

    // More connections than systemd takes.
    let silent: Vec<UnixStream> = (0..3).map(|_| connect("asker")).collect();
    not_known(&result(&phone, number), &unread);
    drop(silent);
    assert_eq!(call.end().code, 0);
    wait_for("the end", || servers().is_empty());

    systemctl(&["stop", "pteron-root.socket"]);
    let stopped = result(&phone, number);
    let _ = std::fs::remove_file(SOCKET);
    let gone = result(&phone, number);
    systemctl(&["start", "pteron-root.socket"]);
    not_known(&stopped, &unread);
    not_known(&gone, &unread);
    not_known(&phone.call_as("other", &["--result", &number.to_string()]).end(), &unread);

    let away = format!("{PAIRING}.away");
    std::fs::rename(PAIRING, &away).unwrap();
    let end = result(&phone, number);
    std::fs::rename(&away, PAIRING).unwrap();
    not_known(&end, "This computer isn't paired with an iPhone.");
    not_known(&end, &unread);

    let groups = std::fs::read_to_string("/etc/group").unwrap();
    std::fs::write("/etc/group", groups.replace("asker", "nobody-else")).unwrap();
    let end = result(&phone, number);
    std::fs::write("/etc/group", groups).unwrap();
    not_known(&end, "isn't an administrator of this computer any more.");
    not_known(&end, &unread);

    let mode = |mode| std::fs::set_permissions("/run/pteron-root", std::fs::Permissions::from_mode(mode)).unwrap();
    mode(0o755);
    let end = result(&phone, number);
    mode(0o700);
    not_known(&end, &unread);

    // All is well again, and so is the result.
    let end = result(&phone, number);
    assert!(end.code == 0 && end.out == "begins\nends\n", "{end:?}");
}

/// Beacon passes the approval on and then says that no phone can be asked. The root program is
/// held up, so that this is the first thing the caller hears.
fn no_phone_after_an_approval() {
    let phone = Phone::pair("asker");
    for together in [true, false] {
        let mut call = waiting(&phone, "exit-7");
        let request = call.read();
        let server = server();
        signal(server, libc::SIGSTOP);
        let (approval, none) = (frame(3, &phone.approval(&request)), frame(2, &[]));
        if together {
            call.beacon().write_all(&[approval, none].concat()).unwrap();
        } else {
            call.beacon().write_all(&approval).unwrap();
            std::thread::sleep(Duration::from_millis(200));
            call.beacon().write_all(&none).unwrap();
        }
        std::thread::sleep(Duration::from_millis(500));
        signal(server, libc::SIGCONT);
        let end = call.end();
        assert!(end.code == 7 && !end.err.contains("Nothing was"), "together {together}: {end:?}");
    }
    assert_eq!(starts(), 2);
    // Killed at that point, nobody knows.
    let mut call = waiting(&phone, "x");
    let request = call.read();
    let server = server();
    signal(server, libc::SIGSTOP);
    call.beacon().write_all(&[frame(3, &phone.approval(&request)), frame(2, &[])].concat()).unwrap();
    std::thread::sleep(Duration::from_millis(500));
    signal(server, libc::SIGKILL);
    not_known(&call.end(), "It may have run.");
}

fn killed_before() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    call.read();
    let number = call.number;
    signal(server(), libc::SIGKILL);
    not_run(&call.end(), "The connection broke. Nothing was run.");
    not_run(&result(&phone, number), "was not run");
    still_works(&phone);
}

fn killed_after() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "slow-2");
    call.start();
    let number = call.number;
    signal(server(), libc::SIGKILL);
    let end = call.end();
    assert!(end.code == 124 && end.err.contains(&format!("Don't run it again: pteron-sudo --result {number}")), "{end:?}");
    let end = result(&phone, number);
    assert!(end.code == 124 && end.err.contains("It may have run."), "{end:?}");
}

fn term_before() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    let request = call.read();
    signal(server(), libc::SIGTERM);
    call.send(&phone.approval(&request));
    let end = call.end();
    assert!(end.err.contains("Nothing was run.") || end.err.contains("It may have run."), "{end:?}");
    wait_for("the end", || servers().is_empty());
    assert_eq!(starts(), 0);
}

fn term_after() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "stuck-3");
    call.start();
    let status = Command::new("systemctl").args(["kill", "pteron-root@*.service"]).status().unwrap();
    assert!(status.success());
    std::thread::sleep(Duration::from_millis(500));
    let mut second = self::call(&phone, "x");
    assert!(!second.rings(), "a second command got in");
    assert!(second.end().err.contains("Another command is waiting or running."));
    let end = call.end();
    assert!(end.code == 0 && end.out == "begins\nends\n", "{end:?}");
    // The documented way to end a stuck one.
    let mut call = waiting(&phone, "stuck-1000");
    call.start();
    let status = Command::new("systemctl").args(["kill", "-s", "KILL", "pteron-root@*.service"]).status().unwrap();
    assert!(status.success());
    assert_eq!(call.end().code, 124);
    wait_for("the command to end", || !Command::new("pgrep").args(["-f", "probe-stuck-1000"]).output().unwrap().status.success());
    still_works(&phone);
}

fn unread_output() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "flood-20");
    call.start();
    let number = call.number;
    wait_for("the end of a command whose output nobody reads", || Path::new(ENDED).exists());
    let kept = result(&phone, number);
    let last = format!("{:0>1023}\n", 20 * 1024 - 1);
    assert!(kept.code == 0 && kept.out.ends_with(&last) && kept.out.len() < Tail::MOST + 200, "{} bytes", kept.out.len());
    assert!(kept.out.contains(&format!("{} bytes of output are missing here", 20 * 1024 * 1024 - Tail::MOST)));
    let end = call.end();
    assert!(end.out.contains("bytes of output are missing here"), "no gap in {} bytes", end.out.len());
    // Somebody who reads gets all of it, here four times what the program holds back at most. The
    // command goes on only when a part was read, so it doesn't matter how fast the computer is.
    let _ = std::fs::remove_file(READ);
    let steps = 4 * Outbox::MOST as u64 / STEP;
    let mut call = waiting(&phone, &format!("steps-{steps}"));
    call.start();
    for step in 0..steps {
        let mut part = vec![0; STEP as usize];
        call.child.stdout.as_mut().unwrap().read_exact(&mut part).unwrap();
        assert!(part.starts_with(format!("{:0>1023}\n", step * STEP).as_bytes()), "step {step}");
        std::fs::write(READ, (step + 1).to_string()).unwrap();
    }
    let end = call.end();
    assert!(end.code == 0 && end.out.is_empty(), "{end:?}");
}

fn full_disk() {
    let phone = Phone::pair("asker");
    still_works(&phone);
    let folder = "/run/pteron-root";
    let run = |line: &[&str]| assert!(Command::new(line[0]).args(&line[1..]).status().unwrap().success(), "{line:?}");
    run(&["mount", "-t", "tmpfs", "-o", "size=256k,mode=700", "none", folder]);
    let test = std::panic::catch_unwind(|| {
        let fill = || {
            let mut file = std::fs::File::create(format!("{folder}/fill")).unwrap();
            while file.write_all(&[0; 512]).is_ok() {}
        };
        let mut call = waiting(&phone, "slow-2");
        call.start();
        let number = call.number;
        fill();
        assert_eq!(call.end().code, 0);
        let kept = result(&phone, number);
        assert!(kept.code == 0 && kept.out == "begins\nends\n", "{kept:?}");
        let mut call = self::call(&phone, "x");
        assert!(!call.rings(), "asked without room for the result");
        let end = call.end();
        assert!(end.code == 125 && end.err.contains("can't keep the result") && end.err.contains("Nothing was asked or run."), "{end:?}");
        assert_eq!(starts(), 2);
    });
    run(&["umount", folder]);
    assert!(test.is_ok());
    still_works(&phone);
}

fn left_behind() {
    let phone = Phone::pair("asker");
    for _ in 0..6 {
        let start = Instant::now();
        let end = waiting(&phone, "left-7011").approve();
        assert!(end.code == 0 && end.out == "left one\n" && start.elapsed() < Duration::from_secs(5), "{end:?}");
    }
    let left = Command::new("pgrep").args(["-fc", "sleep 7011"]).output().unwrap();
    let count = String::from_utf8_lossy(&left.stdout).trim().to_string();
    let _ = Command::new("pkill").args(["-f", "sleep 7011"]).status();
    assert_eq!(count, "6", "they were ended with the program");
}

fn by_hand() {
    let _phone = Phone::pair("asker");
    let program = "/opt/pteron-root/bin/pteron-root";
    let run = |envs: &[(&str, &str)]| Command::new(program).arg("serve").envs(envs.iter().copied()).output().unwrap().status.code();
    assert_eq!(run(&[]), Some(2));
    assert_eq!(run(&[("LISTEN_FDS", "1"), ("LISTEN_PID", "1")]), Some(2));
    // With the right number, but a file that isn't a connection.
    for file in ["/dev/null", "/dev/zero"] {
        let line = format!("export LISTEN_FDS=1 LISTEN_PID=$$; exec {program} serve 3<{file}");
        assert_eq!(Command::new("/bin/sh").args(["-c", &line]).status().unwrap().code(), Some(2));
    }
    for words in [&[][..], &["x"], &["serve", "x"]] {
        assert_eq!(Command::new(program).args(words).output().unwrap().status.code(), Some(2));
    }
    assert_eq!(starts(), 0);
}

fn broken_connections() {
    let phone = Phone::pair("asker");
    let ask = ToRoot::Ask(line("x")).encode();
    // One that says nothing is closed, and so is one that sends a byte now and then.
    for drip in [false, true] {
        let mut stream = connect("asker");
        let start = Instant::now();
        while drip && stream.write_all(&[0]).is_ok() && start.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_millis(500));
        }
        assert!(matches!(stream.read(&mut [0; 9]), Ok(0) | Err(_)));
        assert!(start.elapsed() < Duration::from_secs(8), "{:?}", start.elapsed());
    }
    let start = Instant::now();
    for i in 0..1000 {
        let mut stream = connect("asker");
        let _ = match i % 5 {
            0 => Ok(()),
            1 => stream.write_all(&ask[..i % ask.len()]),
            2 => stream.write_all(&u32::MAX.to_be_bytes()),
            3 => stream.write_all(&vec![i as u8; i]),
            _ => stream.write_all(&frame((i % 256) as u8, &[1; 40])),
        };
    }
    println!("       1000 in {:.1} s", start.elapsed().as_secs_f32());
    assert_eq!(starts(), 0);
    let start = Instant::now();
    loop {
        let mut call = call(&phone, "works");
        if call.rings() {
            assert_eq!(call.approve().code, 0);
            break;
        }
        // Too many at once: systemd closes the connection.
        let end = call.end();
        assert!(end.err.contains("Nothing was run.") && start.elapsed() < Duration::from_secs(60), "{end:?}");
        std::thread::sleep(Duration::from_millis(200));
    }
    println!("       the next request after {:.1} s", start.elapsed().as_secs_f32());
}

fn no_answer() {
    let phone = Phone::pair("asker");
    let start = Instant::now();
    let mut call = waiting(&phone, "x");
    let request = call.read();
    let number = call.number;
    not_run(&call.end(), "No answer within 90 seconds. Nothing was run.");
    let time = start.elapsed().as_secs();
    assert!((89..=95).contains(&time), "{time} s");
    not_run(&result(&phone, number), "was not run");
    // The approval comes when another request waits.
    let mut call = waiting(&phone, "x");
    assert_eq!(call.say(&phone.approval(&request)), Some(vec![]));
    call.child.kill().unwrap();
    call.end();
    assert_eq!(starts(), 0);
}

fn late() {
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    let request = call.read();
    let server = server();
    signal(server, libc::SIGSTOP);
    call.send(&phone.approval(&request));
    std::thread::sleep(Duration::from_secs(91));
    signal(server, libc::SIGCONT);
    assert_eq!(call.word(&request), Some(Word::NotRun));
    not_run(&call.end(), "No answer within 90 seconds. Nothing was run.");
}

/// The machine sleeps for more than 90 seconds while a request waits, and is woken from outside.
/// Then the right approval comes.
pub fn sleep() {
    clean();
    let phone = Phone::pair("asker");
    let mut call = waiting(&phone, "x");
    let request = call.read();
    let awake = Instant::now();
    let since = std::time::SystemTime::now();
    while since.elapsed().unwrap_or_default() < Duration::from_secs(91) {
        std::thread::sleep(Duration::from_millis(1));
    }
    call.send(&phone.approval(&request));
    not_run(&call.end(), "No answer within 90 seconds. Nothing was run.");
    let awake = awake.elapsed().as_secs();
    assert!(awake < 80, "it didn't sleep: awake for {awake} s");
    println!("ok     an approval after the computer slept (awake for {awake} s of more than 91)");
}
