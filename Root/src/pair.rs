//! A pairing at the terminal: the messages between the phone and `Attempt`, and the eight digits
//! that the person types. The way to the phone leads through Beacon, which belongs to the
//! account. So a process that has become the account talks to it, and holds nothing of root's.

use crate::caller;
use crate::serve::PAIRING;
use crate::setup::{put, tell, AGAIN, PROGRAM};
use crate::system::{self, now, Wait};
use pteron_root::attempt::Attempt;
use pteron_root::frame::{frame, Frames, MAX_FROM_PHONE};
use pteron_root::stored::{Administrator, Pairing};
use std::fs::{File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::process::{Command, Stdio};
use std::time::Duration;

/// How long the phone has until it signs, and the person to type.
const PHONE: Duration = Duration::from_secs(10 * 60);
const TYPE: Duration = Duration::from_secs(5 * 60);

/// Beacon can put any digits into a notification, so it says where the right ones are.
const DIGITS: &str = "\
Pteron's setup screen on your iPhone shows eight digits. Type only those,
never digits from a notification or another program: ";

/// The terminal of the person who runs this. Not one that other programs can type into: those
/// could work the digits out and type them.
pub fn terminal() -> Result<File, String> {
    let file = OpenOptions::new().read(true).write(true).open("/dev/tty");
    let file = file.map_err(|_| "Run this in a terminal: you have to type digits that the iPhone shows.")?;
    if system::typed_into() {
        return Err("Run this in a plain terminal. Programs can type into this one.".into());
    }
    Ok(file)
}

/// The digits were right. The phone still waits to hear that this is stored.
pub struct Done {
    attempt: Attempt,
    pairing: Pairing,
    phone: Phone,
}

pub fn run(account: &Administrator, terminal: &mut File) -> Result<Done, String> {
    let host = std::fs::read_to_string("/proc/sys/kernel/hostname").unwrap_or_default();
    let mut attempt = Attempt::new(&host, account).map_err(|_| "This computer has no random numbers. Nothing was paired.")?;
    tell(&format!(
        "Your iPhone will be able to approve root commands that programs of {} ask for.\n\
         An approved command gets full control of this computer, whatever sudoers allows.\n\
         On the iPhone: Settings > Notifications > this computer > Approve Root Commands.",
        account.name
    ));
    let broken = |why: &str| format!("{why} Nothing was paired. Run this again: {AGAIN}");
    let mut phone = Phone::reach(account).map_err(|e| broken(&format!("Can't start {PROGRAM}: {e}.")))?;
    let until = now() + PHONE;
    while !attempt.is_confirmed() {
        if now() >= until {
            return Err(broken("The iPhone didn't answer within 10 minutes."));
        }
        phone.wait(None);
        if !phone.carry(&mut attempt) {
            return Err(broken(phone.why()));
        }
    }
    // Whatever was typed before the phone showed the digits isn't them.
    system::forget_typed(terminal);
    let ask = |terminal: &mut File| {
        let _ = terminal.write_all(DIGITS.as_bytes()).and_then(|()| terminal.flush());
    };
    ask(terminal);
    let until = now() + TYPE;
    loop {
        if now() >= until {
            return Err(broken("\nNobody typed the digits within 5 minutes."));
        }
        if phone.wait(Some(terminal)) {
            let mut line = [0; 256];
            let count = match terminal.read(&mut line) {
                Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                Err(_) | Ok(0) => return Err(broken("\nThe terminal was closed.")),
                Ok(count) => count,
            };
            let line = String::from_utf8_lossy(&line[..count]);
            if line.trim().is_empty() {
                ask(terminal);
                continue;
            }
            let pairing = attempt.typed(&line).ok_or("Those are not the digits. Nothing was paired. Run the command again.")?;
            return Ok(Done { attempt, pairing, phone });
        }
        if !phone.carry(&mut attempt) {
            return Err(broken(&format!("\n{}", phone.why())));
        }
    }
}

impl Done {
    /// From here on the phone can approve, and any other can't.
    pub fn store(&mut self) -> Result<(), String> {
        put(PAIRING, &self.pairing.encode(), 0o600).map_err(|why| format!("{why} Nothing was paired."))?;
        self.attempt.is_stored();
        self.phone.answered = false;
        Ok(())
    }

    /// Answers the phone until it has heard of it.
    pub fn say_so(mut self) {
        let until = now() + Duration::from_secs(60);
        while !self.phone.answered && now() < until && self.phone.carry(&mut self.attempt) {
            self.phone.wait(None);
        }
        if !self.phone.answered {
            tell(&format!("If the iPhone doesn't show that it is paired, run this again: {AGAIN}"));
        }
    }
}

/// The way to the phone, through the process that talks to Beacon.
struct Phone {
    stream: UnixStream,
    frames: Frames,
    /// Something came from Beacon.
    heard: bool,
    /// The last message got an answer that says something.
    answered: bool,
    none: bool,
}

impl Phone {
    /// Starts the process: the account's user and group and no others, a session of its own, no
    /// terminal, one connection. It is a new program, so nothing of this one's memory is in it.
    fn reach(account: &Administrator) -> std::io::Result<Phone> {
        let (stream, theirs) = UnixStream::pair()?;
        let mut command = Command::new(PROGRAM);
        command.arg("carry").env_clear().env("HOME", &account.home).current_dir("/");
        command.stdin(Stdio::from(OwnedFd::from(theirs))).stdout(Stdio::null()).stderr(Stdio::null());
        system::become_account(&mut command, account.uid, account.gid);
        command.spawn()?;
        stream.set_nonblocking(true)?;
        Ok(Phone { stream, frames: Frames::default(), heard: false, answered: false, none: false })
    }

    /// Waits a second at most for something from the phone, or for a line at the terminal. True
    /// if there is one.
    fn wait(&self, terminal: Option<&File>) -> bool {
        let phone = Wait { file: &self.stream, read: true, write: false };
        let second = Duration::from_secs(1);
        match terminal {
            Some(file) => system::wait([phone, Wait { file, read: true, write: false }], second)[1].read,
            None => {
                system::wait([phone], second);
                false
            }
        }
    }

    /// Answers what has come. False if the way to the phone is gone.
    fn carry(&mut self, attempt: &mut Attempt) -> bool {
        let mut part = [0; 4096];
        let open = match self.stream.read(&mut part) {
            Ok(0) => false,
            Ok(count) => {
                self.frames.add(&part[..count]);
                true
            }
            Err(e) => matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted),
        };
        loop {
            let (kind, body) = match self.frames.take() {
                Ok(Some(frame)) => frame,
                Ok(None) => return open,
                Err(_) => return false,
            };
            self.heard = true;
            match kind {
                2 => {
                    self.none = true;
                    return false;
                }
                3 if body.len() <= MAX_FROM_PHONE => {
                    let answer = attempt.hear(&body);
                    // One small answer at a time fits into the connection. If not, whoever is at
                    // the other end doesn't read, and is no way to a phone.
                    if self.stream.write_all(&frame(3, &answer)).is_err() {
                        return false;
                    }
                    self.answered = !answer.is_empty();
                }
                _ => {}
            }
        }
    }

    fn why(&self) -> &'static str {
        if self.none {
            "No iPhone can be reached right now."
        } else if self.heard {
            "The connection to the iPhone broke."
        } else {
            "Beacon doesn't answer on this computer. Check that it runs, is up to date and is started without XDG_STATE_HOME."
        }
    }
}

/// The process that has become the account. It copies bytes between root's end, its input, and
/// Beacon, and understands none of them.
pub fn carry() -> i32 {
    let Ok(root) = std::io::stdin().as_fd().try_clone_to_owned().map(UnixStream::from) else { return 1 };
    let Some(mut beacon) = caller::beacon() else { return 1 };
    // A pairing waits. No push for this one: the person has the phone in hand.
    if beacon.write_all(&frame(2, &[])).is_err() {
        return 1;
    }
    let (Ok(mut from), Ok(mut to)) = (beacon.try_clone(), root.try_clone()) else { return 1 };
    std::thread::spawn(move || {
        let _ = std::io::copy(&mut from, &mut to);
        std::process::exit(0);
    });
    let _ = std::io::copy(&mut &root, &mut beacon);
    0
}
