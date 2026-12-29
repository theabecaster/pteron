//! What the root program keeps and counts, and how it talks to its caller.

use super::*;
use crate::counts::Counts;
use crate::frame::{Ending, Frames, FromRoot, Outbox, Tail, MAX_FRAME};
use crate::program::{settings, Entry, What, SETTINGS, SETTINGS_TEXT};
use crate::seal::ComputerKey;
use crate::sources::Sources;
use crate::state::{Kept, State};
use crate::stored::Pairing;
use std::io;
use std::path::{Path, PathBuf};

pub fn pairing() -> Pairing {
    Pairing {
        random: count(1),
        computer: count(0),
        key: ComputerKey::generate(),
        account: Account { uid: 1000, name: "sam".into() },
        group: "sudo".into(),
        approve_key: phone().1,
        read_key: phone().1,
    }
}

#[test]
fn a_pairing_that_makes_no_sense_is_refused() {
    let good = pairing();
    assert_eq!(Pairing::decode(&good.encode()).unwrap().encode(), good.encode());
    let same = Pairing { read_key: good.approve_key, approve_key: good.approve_key, ..pairing() };
    let root = Pairing { account: Account { uid: 0, name: "root".into() }, ..pairing() };
    let named = Pairing { group: "su do".into(), ..pairing() };
    for bad in [same, root, named] {
        assert!(Pairing::decode(&bad.encode()).is_err());
    }
    assert!(Pairing::decode(&[]).is_err());
}

#[test]
fn an_account_stands_only_as_the_administrator_it_was() {
    let passwd = "root:x:0:0::/root:/bin/sh\nsam:x:1000:1000::/home/sam:/bin/sh\n";
    let stands = |passwd: &str, group: &str| pairing().stands(passwd, group);
    assert!(stands(passwd, "sudo:x:27:abe,sam\n"));
    // It is the account's first group.
    assert!(stands(passwd, "sudo:x:1000:\n"));
    for group in ["sudo:x:27:abe\n", "sudo:x:27:\n", "sudo:x:27:samuel\n", "sudo:x:27:abe, sam\n", "wheel:x:27:sam\n", "xsudo:x:27:sam\n", "sudo:x:27\n", ""] {
        assert!(!stands(passwd, group), "{group}");
    }
    for passwd in ["sam:x:1001:27::/:/bin/sh\n", "abe:x:1000:27::/:/bin/sh\n", "sam:x::27::/:/bin/sh\n", "sam\n", ""] {
        assert!(!stands(passwd, "sudo:x:27:sam\n"), "{passwd}");
    }
}

#[test]
fn three_requests_without_an_approval_or_one_deny_pause_for_ten_minutes() {
    let mut counts = Counts::new(41);
    assert_eq!(counts.paused(100), None);
    assert_eq!(counts.ask(100), 1042);
    counts.unanswered(190);
    assert_eq!(counts.ask(200), 1043);
    counts.unanswered(290);
    assert_eq!((counts.paused(290), counts.ask(300)), (None, 1044));
    // From the moment it is asked, so that being killed counts as well.
    assert_eq!(counts.paused(301), Some(10));
    counts.unanswered(390);
    assert_eq!(counts.paused(390), Some(10));
    assert_eq!((counts.paused(930), counts.paused(989), counts.paused(990)), (Some(1), Some(1), None));

    // An approval clears the count.
    let mut counts = Counts::new(0);
    for time in [100, 200, 300, 400, 500] {
        assert_eq!(counts.paused(time), None);
        counts.ask(time);
        if time == 300 { counts.approved() } else { counts.unanswered(time + 90) }
    }
    assert_eq!(counts.paused(591), None);

    // Three that lie further apart don't pause.
    let mut counts = Counts::new(0);
    for time in [100, 500, 800, 1200, 1500] {
        assert_eq!(counts.paused(time), None);
        counts.ask(time);
        counts.unanswered(time + 1);
    }

    counts.denied(2000);
    assert_eq!((counts.paused(2001), counts.paused(2121), counts.paused(2600)), (Some(10), Some(8), None));
    assert_eq!(Counts::decode(&counts.encode()), Ok(counts));
    assert_eq!(counts.encode().len(), Counts::LENGTH);
}

#[test]
fn a_caller_that_does_not_read_gets_a_marked_gap() {
    let mut outbox = Outbox::default();
    let part = [7; Outbox::PART];
    for _ in 0..1000 {
        outbox.output(&part);
        assert!(outbox.len() <= Outbox::MOST + 5 * 100);
    }
    outbox.say(&FromRoot::Ended(Ending::Code(0)));
    let mut frames = Frames::default();
    let (mut bytes, mut gaps, mut last) = (0, 0, None);
    while !outbox.is_empty() {
        let front = outbox.front()[..outbox.front().len().min(1000)].to_vec();
        frames.add(&front);
        outbox.sent(front.len());
        while let Some((kind, body)) = frames.take().unwrap() {
            let message = FromRoot::decode(kind, &body).unwrap();
            match &message {
                FromRoot::Output(b) => bytes += b.len(),
                FromRoot::Gap(count) => gaps += *count as usize,
                _ => {}
            }
            last = Some(message);
        }
    }
    assert!(gaps > 0);
    assert_eq!(bytes + gaps, 1000 * part.len());
    assert_eq!(last, Some(FromRoot::Ended(Ending::Code(0))));
}

#[test]
fn a_length_that_is_not_allowed_is_an_error_before_its_body_comes() {
    for length in [0, MAX_FRAME as u32 + 1, u32::MAX] {
        let mut frames = Frames::default();
        frames.add(&length.to_be_bytes());
        assert!(frames.take().is_err());
    }
}

#[test]
fn only_the_end_of_the_output_is_kept() {
    let mut tail = Tail::default();
    let all: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
    for part in all.chunks(777) {
        tail.add(part);
    }
    assert_eq!((tail.total(), tail.bytes().len()), (200_000, Tail::MOST));
    assert!(tail.bytes() == &all[all.len() - Tail::MOST..]);
    tail.add(&all);
    assert!(tail.bytes() == &all[all.len() - Tail::MOST..]);
}

/// A folder of this test's own, removed at the end.
struct Folder(PathBuf);

impl Folder {
    fn new(name: &str) -> Folder {
        let folder = std::env::temp_dir().join(format!("pteron-root-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        Folder(folder)
    }

    fn state(&self) -> io::Result<State> {
        use std::os::unix::fs::MetadataExt;
        let me = std::fs::metadata(std::env::current_exe()?)?.uid();
        State::open(&self.0, me)
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn results_are_kept_for_their_account_and_only_the_last_ones() {
    let folder = Folder::new("results");
    let state = folder.state().unwrap();
    let lock = state.lock().unwrap().unwrap();
    assert!(state.lock().unwrap().is_none(), "the lock was given twice");
    lock.name(12, "apt-get update").unwrap();
    assert_eq!(state.holder(), Some((12, "apt-get update".into())));

    let mut counts = lock.counts(5).unwrap();
    let first = counts.ask(1);
    lock.keep(&counts).unwrap();
    assert_eq!(lock.counts(99).unwrap(), counts);

    let record = lock.record(first, 1000).unwrap();
    assert_eq!(state.kept(first, 1000).unwrap(), Some(Kept::Open));
    record.starts().unwrap();
    assert_eq!(state.kept(first, 1000).unwrap(), Some(Kept::Open));
    let mut tail = Tail::default();
    tail.add(b"done\n");
    record.ended(Ending::Code(3), tail).unwrap();
    let ended = || Some(Kept::Ended { ending: Ending::Code(3), total: 5, tail: b"done\n".to_vec() });
    assert_eq!(state.kept(first, 1000).unwrap(), ended());
    // Twice, and never for somebody else.
    assert_eq!(state.kept(first, 1000).unwrap(), ended());
    assert_eq!(state.kept(first, 1001).unwrap(), None);
    assert_eq!(state.kept(first + 1, 1000).unwrap(), None);

    // The program was killed: before the start nothing ran, after it nobody knows.
    drop(lock.record(first + 1, 1000).unwrap());
    assert_eq!(state.kept(first + 1, 1000).unwrap(), Some(Kept::NotRun));
    let record = lock.record(first + 2, 1000).unwrap();
    record.starts().unwrap();
    drop(record);
    assert_eq!(state.kept(first + 2, 1000).unwrap(), Some(Kept::NotKnown));

    // Requests that didn't run don't push out results.
    for number in first + 3..first + 20 {
        lock.record(number, 1000).unwrap().not_run().unwrap();
    }
    assert_eq!(state.kept(first, 1000).unwrap(), ended());
    assert_eq!(state.kept(first + 19, 1000).unwrap(), Some(Kept::NotRun));
    assert_eq!(state.kept(first + 5, 1000).unwrap(), None);
    for number in first + 20..first + 25 {
        lock.record(number, 1000).unwrap().ended(Ending::Signal(9), Tail::default()).unwrap();
    }
    assert_eq!(state.kept(first, 1000).unwrap(), None);
    for number in first + 21..first + 25 {
        assert_eq!(state.kept(number, 1000).unwrap(), Some(Kept::Ended { ending: Ending::Signal(9), total: 0, tail: vec![] }));
    }

    let places = [state.place().unwrap(), state.place().unwrap()];
    assert!(places.iter().all(Option::is_some));
    assert!(state.place().unwrap().is_none(), "a third place");
    drop(places);
    assert!(state.place().unwrap().is_some());
    drop(lock);
    assert!(state.lock().unwrap().is_some());
}

#[test]
fn a_state_folder_that_others_can_look_into_is_refused() {
    use std::os::unix::fs::PermissionsExt;
    let folder = Folder::new("open");
    folder.state().unwrap();
    folder.state().unwrap();
    std::fs::set_permissions(&folder.0, std::fs::Permissions::from_mode(0o750)).unwrap();
    assert!(folder.state().is_err());
    let link = Folder::new("link");
    std::fs::set_permissions(&folder.0, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::os::unix::fs::symlink(&folder.0, &link.0).unwrap();
    assert!(link.state().is_err());
    std::fs::remove_file(&link.0).unwrap();
}

#[test]
fn only_our_own_settings_file_is_taken() {
    let good = || Entry { uid: 0, mode: 0o100644, what: What::File };
    let folder = || Entry { uid: 0, mode: 0o040755, what: What::Folder };
    let check = |file: Option<Entry>, above: Entry, text: &[u8]| {
        let look = |path: &Path| match path.to_str().unwrap() {
            SETTINGS => file.clone().ok_or_else(|| io::ErrorKind::NotFound.into()),
            "/opt/pteron-root" => Ok(above.clone()),
            _ => Ok(folder()),
        };
        settings(look, |_| Ok(text.to_vec()))
    };
    let text = SETTINGS_TEXT.as_bytes();
    assert_eq!(check(Some(good()), folder(), text), Ok(()));
    let bad = [
        (None, folder(), text),
        (Some(Entry { uid: 1000, ..good() }), folder(), text),
        (Some(Entry { mode: 0o100664, ..good() }), folder(), text),
        (Some(Entry { mode: 0o100646, ..good() }), folder(), text),
        (Some(Entry { what: What::Link("/etc/apt/apt.conf".into()), ..good() }), folder(), text),
        (Some(Entry { what: What::Folder, ..good() }), folder(), text),
        (Some(good()), Entry { uid: 1000, ..folder() }, text),
        (Some(good()), Entry { mode: 0o040777, ..folder() }, text),
        (Some(good()), folder(), &text[..text.len() - 1]),
        (Some(good()), folder(), b""),
        (Some(good()), folder(), b"Dpkg::Use-Pty \"1\";\n"),
        (Some(good()), folder(), b"Dpkg::Use-Pty \"0\";\n"),
        (Some(good()), folder(), &[text, b"D"].concat()),
    ];
    for (i, (file, above, text)) in bad.into_iter().enumerate() {
        assert!(check(file, above, text).is_err(), "case {i}");
    }
}

#[test]
fn a_folder_counts_only_if_nobody_else_can_change_what_is_in_it() {
    let look = |path: &Path| -> io::Result<Entry> {
        let folder = |uid, mode| Ok(Entry { uid, mode, what: What::Folder });
        match path.to_str().unwrap() {
            "/" | "/opt" | "/var" | "/var/opt" => folder(0, 0o040755),
            "/linked" => Ok(Entry { uid: 0, mode: 0o120777, what: What::Link("var/opt".into()) }),
            "/open" => folder(0, 0o040777),
            "/group" => folder(0, 0o042775),
            "/sams" | "/open/x" => folder(1000, 0o040755),
            "/file" => Ok(Entry { uid: 0, mode: 0o100644, what: What::File }),
            _ => Err(io::ErrorKind::NotFound.into()),
        }
    };
    for good in ["/opt", "/linked", "/"] {
        assert_eq!(crate::program::folder(good, look), Ok(()), "{good}");
    }
    for bad in ["/open", "/open/x", "/group", "/sams", "/file", "/file/x", "/none"] {
        assert!(crate::program::folder(bad, look).is_err(), "{bad}");
    }
}

#[test]
fn terminals_that_programs_type_into_are_known() {
    let types = crate::program::types_for_others;
    for (name, around) in [("tmux: server", ""), ("screen", ""), ("zellij", ""), ("rex", ""), ("bash", "A=1\0TMUX=/tmp/x,1,0\0"), ("bash", "STY=1.x"), ("zsh", "ZELLIJ=0\0"), ("sh", "REX_SERVER=/x\0B=2\0")] {
        assert!(types(name, around.as_bytes()), "{name} {around}");
    }
    for (name, around) in [("bash", ""), ("sshd", "HOME=/\0"), ("sudo", "XTMUX=1\0A=TMUX=1\0"), ("gnome-terminal-", "TERM=xterm\0")] {
        assert!(!types(name, around.as_bytes()), "{name} {around}");
    }
}

/// `install` puts the account's number there. Anything else in the units stays as it is.
#[test]
fn the_socket_unit_names_the_account_once() {
    let unit = include_str!("../../units/pteron-root.socket");
    assert_eq!((unit.matches("=ACCOUNT\n").count(), unit.contains("\nSocketMode=0600\n")), (1, true));
}

#[test]
fn the_app_takes_requests_of_this_version() {
    let version: Vec<u16> = env!("CARGO_PKG_VERSION").split('.').map(|part| part.parse().unwrap()).collect();
    assert!(version[..] >= app::OLDEST[..], "{version:?}");
}

#[test]
fn a_change_of_a_file_that_the_package_list_is_made_from_is_seen() {
    let folder = Folder::new("sources");
    let at = |name: &str| folder.0.join(name);
    std::fs::create_dir_all(at("lists/partial")).unwrap();
    std::fs::create_dir(at("elsewhere")).unwrap();
    for name in ["lists/a", "lists/b", "elsewhere/c", "aside"] {
        std::fs::write(at(name), "Package: g++\n").unwrap();
    }
    std::os::unix::fs::symlink(at("elsewhere"), at("lists/link")).unwrap();
    let (lists, arch) = (at("lists"), at("arch"));
    let look = || Sources::look(&[lists.to_str().unwrap(), arch.to_str().unwrap()]).unwrap();
    // The clock of the file system moves in steps of some milliseconds.
    let step = || std::thread::sleep(std::time::Duration::from_millis(30));
    let same_size_and_date = |name: &str| {
        let date = std::fs::metadata(at(name)).unwrap().modified().unwrap();
        std::fs::write(at(name), "Package: awk\n").unwrap();
        std::fs::File::options().write(true).open(at(name)).unwrap().set_modified(date).unwrap();
    };
    let changes: [(&str, &dyn Fn()); 7] = [
        ("one more file", &|| std::fs::write(at("lists/partial/d"), "").unwrap()),
        ("one file less", &|| std::fs::remove_file(at("lists/partial/d")).unwrap()),
        ("other text of the same size and date", &|| same_size_and_date("lists/a")),
        ("the same behind a link", &|| same_size_and_date("elsewhere/c")),
        ("another file under the name", &|| std::fs::rename(at("aside"), at("lists/b")).unwrap()),
        ("a file that wasn't there", &|| std::fs::write(&arch, "").unwrap()),
        ("the folder is gone", &|| std::fs::remove_dir_all(&lists).unwrap()),
    ];
    for (name, change) in changes {
        step();
        let before = look();
        assert!(before == look(), "{name}: nothing changed yet");
        change();
        assert!(before != look(), "{name}");
    }
    // A link to the folder that it is in never ends, and is no list.
    std::fs::create_dir(&lists).unwrap();
    std::os::unix::fs::symlink(&lists, at("lists/round")).unwrap();
    assert!(Sources::look(&[lists.to_str().unwrap()]).is_err());
}

#[test]
fn a_long_command_comes_with_the_way_to_end_it() {
    let said = |minutes: u64| crate::state::busy(Some((1000, "apt-get upgrade -y".into())), 1000 + minutes * 60);
    assert_eq!(said(9), "Another command is waiting or running. Nothing was asked. It is: apt-get upgrade -y, asked for 9 minutes ago.");
    assert_eq!(said(10), "Another command is waiting or running. Nothing was asked. It is: apt-get upgrade -y, asked for 10 minutes ago. \
        If it hangs, the person can end it: sudo systemctl kill -s KILL 'pteron-root@*.service'");
    assert_eq!(crate::state::busy(None, 1000), "Another command is waiting or running. Nothing was asked.");
}
