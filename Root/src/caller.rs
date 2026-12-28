//! `pteron-sudo`: runs as the account, asks the root program, and carries what it and the phone
//! say to each other. Beacon has the way to the phone. It decides nothing.

use crate::system::{self, Wait};
use pteron_root::frame::{frame, Ending, Frames, FromRoot, ToRoot, MAX_FRAME, MAX_FROM_PHONE};
use pteron_root::phone::FromPhone;
use std::io::{ErrorKind, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::mpsc;
use std::time::Duration;

const ROOT: &str = "/run/pteron-root.sock";
const NOTHING: &str = "Nothing was asked or run.";

/// What this program ends with when it isn't the command's own number. They are the ones that
/// timeout(1) and env(1) use for themselves.
const NOT_KNOWN: i32 = 124;
const NOT_RUN: i32 = 125;

const HELP: &str = "\
pteron-sudo <command>          asks the person on their iPhone to approve one command as root
pteron-sudo --result <number>  waits for an earlier request and prints the end of its output
It works for apt-get, dnf, pacman and systemctl. Both end with the command's own exit code, with
125 if nothing was run and with 124 if that isn't known.";

pub fn main(words: &[String]) -> i32 {
    let first = match words {
        [] => return not_run(HELP),
        [one] if one == "--help" => {
            print(HELP.as_bytes());
            print(b"\n");
            return 0;
        }
        // Whoever types this wrongly asks about a command that may have run.
        [one, rest @ ..] if one == "--result" => match rest.first().map(|number| number.parse()) {
            Some(Ok(number)) if rest.len() == 1 && rest[0].bytes().all(|b| b.is_ascii_digit()) => ToRoot::Result(number),
            _ => return not_known("Use: pteron-sudo --result <number>"),
        },
        words => ToRoot::Ask(words.to_vec()),
    };
    let earlier = if let ToRoot::Result(number) = first { Some(number) } else { None };
    let first = first.encode();
    if first.len() > 4 + MAX_FRAME {
        return not_run(&format!("That command is too long to show. {NOTHING}"));
    }
    let root = match UnixStream::connect(ROOT) {
        Ok(root) => root,
        Err(e) => {
            if let Some(number) = earlier {
                return unread(number);
            }
            if e.kind() == ErrorKind::PermissionDenied {
                return not_run(&format!("Another account of this computer is paired with the iPhone. {NOTHING}"));
            }
            return not_run(&format!("Root commands aren't set up on this computer. {NOTHING}"));
        }
    };
    let mut call = Call { root, beacon: None, earlier, number: None, approval: false, started: false, waits: false };
    // If it can't be sent, what the root program said last is still there to be read.
    let _ = send(&mut call.root, &first);
    call.carry()
}

fn not_run(why: &str) -> i32 {
    eprintln!("{why}");
    NOT_RUN
}

fn not_known(why: &str) -> i32 {
    eprintln!("{why}");
    NOT_KNOWN
}

/// The answer to `--result` when the root program gives none. It never says that nothing ran.
fn unread(number: u32) -> i32 {
    not_known(&format!("The result of request {number} can't be read now. It may have run. Don't run it again."))
}

/// To the output. If nobody reads it any more, the command and its end still count.
fn print(bytes: &[u8]) {
    let mut out = std::io::stdout().lock();
    let _ = out.write_all(bytes).and_then(|()| out.flush());
}

fn send(stream: &mut UnixStream, bytes: &[u8]) -> std::io::Result<()> {
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    stream.write_all(bytes)
}

struct Call {
    root: UnixStream,
    beacon: Option<UnixStream>,
    /// The earlier request that this call is about, for `--result`.
    earlier: Option<u32>,
    number: Option<u32>,
    /// A message that could be an approval went to the root program, so the command may run.
    approval: bool,
    started: bool,
    /// The person was told to look at the iPhone.
    waits: bool,
}

impl Call {
    /// Carries messages both ways until the root program has said the last one.
    fn carry(&mut self) -> i32 {
        let (mut from_root, mut from_beacon) = (Frames::default(), Frames::default());
        loop {
            let root = Wait { file: &self.root, read: true, write: false };
            let (root, beacon) = match &self.beacon {
                Some(beacon) => {
                    let [root, beacon] = system::wait([root, Wait { file: beacon, read: true, write: false }], Duration::from_secs(60));
                    (root.read, beacon.read)
                }
                None => (system::wait([root], Duration::from_secs(60))[0].read, false),
            };
            // The root program first: what it says about the command counts more than Beacon's end.
            if root {
                let open = fill(&mut self.root, &mut from_root);
                loop {
                    let message = match from_root.take() {
                        Ok(Some((kind, body))) => FromRoot::decode(kind, &body),
                        Ok(None) => break,
                        Err(e) => Err(e),
                    };
                    match message {
                        Ok(message) => {
                            if let Some(code) = self.hear(message) {
                                return code;
                            }
                        }
                        Err(_) => return self.broken(),
                    }
                }
                if !open {
                    return self.broken();
                }
            } else if beacon {
                let open = self.beacon.as_mut().is_some_and(|beacon| fill(beacon, &mut from_beacon));
                while let Ok(Some((kind, body))) = from_beacon.take() {
                    match kind {
                        1 if !self.waits => {
                            self.waits = true;
                            eprintln!("Waiting for approval on the iPhone, 90 seconds at most.");
                        }
                        // After an approval only the root program knows whether the command runs.
                        2 if !self.approval => return self.no_phone(),
                        3 if body.len() <= MAX_FROM_PHONE => {
                            self.approval |= !matches!(FromPhone::decode(&body), Ok(FromPhone::Ask(_) | FromPhone::Deny(_)));
                            let _ = send(&mut self.root, &ToRoot::FromPhone(body).encode());
                        }
                        _ => {}
                    }
                }
                if !open {
                    self.beacon = None;
                    // An approval that is on its way still counts, so the root program has the last word.
                    if !self.approval {
                        return self.no_phone();
                    }
                }
            }
        }
    }

    /// Something the root program said. The code to end with, if it was the last thing.
    fn hear(&mut self, message: FromRoot) -> Option<i32> {
        match message {
            FromRoot::NotRun(why) => return Some(not_run(&why)),
            FromRoot::NotKnown(why) => return Some(not_known(&why)),
            FromRoot::Waiting(number) => {
                self.number = Some(number);
                eprintln!("Request {number}");
                self.beacon = beacon();
                let told = self.beacon.as_mut().is_some_and(|beacon| send(beacon, &frame(1, &number.to_be_bytes())).is_ok());
                if !told {
                    return Some(self.no_phone());
                }
            }
            FromRoot::ToPhone(message) => {
                // If Beacon is gone, the phone says that it couldn't confirm.
                if let Some(beacon) = &mut self.beacon {
                    let _ = send(beacon, &frame(3, &message));
                }
            }
            FromRoot::Started => {
                self.started = true;
                self.beacon = None;
            }
            FromRoot::Output(bytes) => print(&bytes),
            FromRoot::Gap(count) => print(format!("\n[pteron-sudo: {count} bytes of output are missing here]\n").as_bytes()),
            FromRoot::Ended(Ending::Code(code)) => return Some(code),
            FromRoot::Ended(Ending::Signal(signal)) => {
                eprintln!("The command was ended by signal {signal}.");
                return Some(128 + signal);
            }
        }
        None
    }

    fn no_phone(&self) -> i32 {
        if self.waits {
            return not_run("The connection to the iPhone broke. Nothing was run.");
        }
        not_run(&format!("No iPhone can be asked right now. {NOTHING}"))
    }

    /// The root program is gone without a last word.
    fn broken(&self) -> i32 {
        if let Some(number) = self.earlier {
            return unread(number);
        }
        match self.number {
            Some(number) if self.started => {
                not_known(&format!("The connection broke while the command ran. Don't run it again: pteron-sudo --result {number}"))
            }
            Some(number) if self.approval => not_known(&format!(
                "The connection broke after the request was sent. It may have run. Don't run it again: pteron-sudo --result {number}"
            )),
            _ => not_run("The connection broke. Nothing was run."),
        }
    }
}

/// Takes what is there. False at the end.
fn fill(stream: &mut UnixStream, frames: &mut Frames) -> bool {
    let mut part = [0; 1 << 14];
    match stream.read(&mut part) {
        Ok(0) => false,
        Ok(count) => {
            frames.add(&part[..count]);
            true
        }
        Err(e) => e.kind() == ErrorKind::Interrupted,
    }
}

/// Beacon's socket for this. Beacon keeps its state under its first name.
pub fn beacon() -> Option<UnixStream> {
    let folder = std::env::var_os("XDG_STATE_HOME").map(PathBuf::from).filter(|folder| folder.is_absolute());
    let folder = folder.or_else(|| Some(PathBuf::from(std::env::var_os("HOME")?).join(".local/state")))?;
    let path = folder.join("rex-duo-helper/root.sock");
    // A program that listens and never answers would hold up `connect`.
    let (to, from) = mpsc::channel();
    std::thread::spawn(move || to.send(UnixStream::connect(path)));
    from.recv_timeout(Duration::from_secs(5)).ok()?.ok()
}
