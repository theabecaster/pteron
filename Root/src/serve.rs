//! One connection, from the caller's words to the end of the command (plan 08, 5.2).

use crate::command;
use crate::system::{self, now, Wait};
use pteron_root::approve::{approve, Approved};
use pteron_root::counts::Counts;
use pteron_root::format::{Account, Asked, Identity, Request, Word, SECONDS};
use pteron_root::frame::{Ending, Frames, FromRoot, Outbox, ToRoot};
use pteron_root::list::{self, Listed, Tool};
use pteron_root::pairing::random;
use pteron_root::phone::FromPhone;
use pteron_root::program::{self, on_disk};
use pteron_root::seal;
use pteron_root::sources::Sources;
use pteron_root::state::{Kept, Lock, Record, State};
use pteron_root::stored::Pairing;
use std::fs::File;
use std::io::{ErrorKind, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

pub const PAIRING: &str = "/var/lib/pteron-root/pairing";
pub const STATE: &str = "/run/pteron-root";
/// How often the phone gets the request.
const ANSWERS: usize = 8;
/// What a caller may send for one request. More is no phone and no Beacon.
const MESSAGES: usize = 100;
const NOTHING: &str = "Nothing was asked or run.";

pub fn main() -> i32 {
    let Some((stream, uid)) = system::passed_connection().filter(|_| system::is_root()) else {
        log("only systemd starts this, with one connection");
        return 2;
    };
    let Ok(mut caller) = Caller::new(stream) else { return 1 };
    let last = match serve(&mut caller, uid) {
        Ok(last) => last,
        Err(Stop::Say(why)) => FromRoot::NotRun(why),
        Err(Stop::Gone) => return 0,
    };
    caller.say(&last);
    caller.finish();
    0
}

/// To the system journal, through the service's error output. A journal that is away is no
/// reason to stop.
pub fn log(text: &str) {
    let _ = writeln!(std::io::stderr(), "{text}");
}

/// Why a request ends before anything ran.
enum Stop {
    /// The caller is told so.
    Say(String),
    /// Nobody is there to be told, or what came makes no sense.
    Gone,
}

fn say(text: impl Into<String>) -> Stop {
    Stop::Say(text.into())
}

fn serve(caller: &mut Caller, uid: u32) -> Result<FromRoot, Stop> {
    // Read before anything is checked: whoever asks for the result of an earlier request must
    // never hear that nothing ran only because something is wrong now.
    match caller.receive(now() + Duration::from_secs(5)) {
        Got::Message(ToRoot::Ask(words)) => {
            let (state, pairing, bytes) = allowed(uid).map_err(|why| say(format!("{why} {NOTHING}")))?;
            ask(caller, &state, &words, &pairing, &bytes)
        }
        Got::Message(ToRoot::Result(number)) => match allowed(uid) {
            Ok((state, ..)) => result(caller, &state, number, uid),
            Err(why) => Ok(FromRoot::NotKnown(format!("{why} The result of request {number} can't be read now. It may have run. Don't run it again."))),
        },
        _ => Err(Stop::Gone),
    }
}

/// What a request needs, if this account may ask now. Else why not.
fn allowed(uid: u32) -> Result<(State, Pairing, Vec<u8>), String> {
    let first = pairing_file().and_then(|bytes| Pairing::decode(&bytes).ok().map(|pairing| (bytes, pairing)));
    let Some((bytes, pairing)) = first else {
        return Err("This computer isn't paired with an iPhone.".into());
    };
    if uid != pairing.account.uid {
        return Err("Another account of this computer is paired with the iPhone.".into());
    }
    if !stands(&pairing) {
        return Err(format!("{} isn't an administrator of this computer any more.", pairing.account.name));
    }
    let state = State::open(Path::new(STATE), 0).map_err(|e| no_room(&e))?;
    Ok((state, pairing, bytes))
}

fn cant_keep(e: &std::io::Error) -> Stop {
    say(format!("{} {NOTHING}", no_room(e)))
}

fn no_room(e: &std::io::Error) -> String {
    log(&format!("can't write to {STATE}: {e}"));
    format!("This computer can't keep the result: {e}.")
}

/// The pairing, if only root can have written it and only root can read it.
pub fn pairing_file() -> Option<Vec<u8>> {
    let path = Path::new(PAIRING);
    let private = |path: &Path| on_disk(path).is_ok_and(|entry| entry.mode & 0o077 == 0);
    program::plain(PAIRING, on_disk).ok()?;
    if !private(path) || !private(path.parent()?) {
        return None;
    }
    program::read(path, 4096).ok()
}

/// Whether the paired account still is who it was, and an administrator.
fn stands(pairing: &Pairing) -> bool {
    let read = |path| std::fs::read(path).map(|bytes| String::from_utf8_lossy(&bytes).into_owned());
    matches!((read("/etc/passwd"), read("/etc/group")), (Ok(passwd), Ok(group)) if pairing.stands(&passwd, &group))
}

fn version() -> [u16; 3] {
    let mut parts = env!("CARGO_PKG_VERSION").split('.').map(|part| part.parse().unwrap_or(0));
    std::array::from_fn(|_| parts.next().unwrap_or(0))
}

/// A command: checked, shown to the phone, signed there, and run.
fn ask(caller: &mut Caller, state: &State, words: &[String], pairing: &Pairing, bytes: &[u8]) -> Result<FromRoot, Stop> {
    let here: Vec<Tool> = Tool::ALL.into_iter().filter(|tool| Path::new(tool.path()).exists()).collect();
    let listed = list::check(words, &here).map_err(say)?;
    let line = listed.arguments().join(" ");

    // First, because what follows makes root work, for up to 20 seconds. So that happens once at
    // a time, and not at all in a pause.
    let Some(lock) = state.lock().map_err(|e| cant_keep(&e))? else {
        return Err(say(busy(state)));
    };
    let asked = now();
    lock.name(asked.as_secs(), &line).map_err(|e| cant_keep(&e))?;
    let start = u32::from_be_bytes(random().map_err(|_| say(format!("This computer has no random numbers. {NOTHING}")))?);
    let mut counts = lock.counts(start).map_err(|e| cant_keep(&e))?;
    if let Some(minutes) = counts.paused(asked.as_secs()) {
        let minutes = if minutes == 1 { "1 more minute".into() } else { format!("{minutes} more minutes") };
        return Err(say(format!("Asking is paused for {minutes}. {NOTHING}")));
    }

    let request = Request {
        program_version: version(),
        surroundings: 1,
        computer: pairing.computer,
        account: Account { uid: pairing.account.uid, name: pairing.account.name.clone() },
        id: random().map_err(|_| say(format!("This computer has no random numbers. {NOTHING}")))?,
        file: command::file(&listed).map_err(|why| say(format!("{why} {NOTHING}")))?,
        arguments: listed.arguments().to_vec(),
    };
    let packages = command::packages(&listed).map_err(|why| say(format!("{why} {NOTHING}")))?;
    let identity = request.identity().map_err(|_| say(format!("That command is too long to show. {NOTHING}")))?;
    // The 90 seconds begin here.
    let asked = now();
    let number = counts.ask(asked.as_secs());
    let record = lock
        .keep(&counts)
        .and_then(|()| lock.record(number, pairing.account.uid))
        .map_err(|e| cant_keep(&e))?;
    log(&format!("request {number} of {}: {line}", pairing.account.name));

    let mut wait = Waiting { caller, lock: &lock, counts, pairing, until: asked + Duration::from_secs(SECONDS.into()) };
    wait.caller.say(&FromRoot::Waiting(number));
    let approved = match wait.answer(request, identity) {
        Ok(approved) => approved,
        Err(stop) => return Err(not_run(number, record, stop)),
    };
    let until = wait.until;
    // From here on the phone waits for a word. Both are made before the start, so that nothing
    // can go wrong between the start and saying so.
    let word = |word| seal::word(&pairing.key, &pairing.read_key, approved.request(), word).unwrap_or_default();
    let (started, not) = (word(Word::Started), word(Word::NotRun));
    if let Err(why) = still_right(caller, &listed, &packages, &approved, pairing, bytes, until) {
        caller.say(&FromRoot::ToPhone(not));
        return Err(not_run(number, record, say(format!("{why} Nothing was run."))));
    }
    system::hold();
    let run = record.starts().and_then(|()| system::start(&approved.request().file, &approved.request().arguments, true));
    let (child, output) = match run {
        Ok(run) => run,
        Err(e) => {
            caller.say(&FromRoot::ToPhone(not));
            return Err(not_run(number, record, say(format!("The command didn't start: {e}. Nothing was run."))));
        }
    };
    log(&format!("request {number} approved and started"));
    caller.say(&FromRoot::ToPhone(started));
    caller.say(&FromRoot::Started);
    let ending = command::watch(child, output, record, caller);
    // Before anybody hears of the end, so that the next request finds the way free.
    drop(lock);
    log(&format!("request {number} {}", command::words(ending)));
    Ok(command::last(ending, number))
}

fn not_run(number: u32, record: Record, stop: Stop) -> Stop {
    let why = if let Stop::Say(why) = &stop { why } else { "The caller went away. Nothing was run." };
    log(&format!("request {number}: {why}"));
    if let Err(e) = record.not_run() {
        log(&format!("can't keep that: {e}"));
    }
    stop
}

fn busy(state: &State) -> String {
    let named = state.holder().map_or(String::new(), |(since, command)| {
        let minutes = now().as_secs().saturating_sub(since) / 60;
        let since = match minutes {
            0 => "less than a minute ago".into(),
            1 => "1 minute ago".into(),
            _ => format!("{minutes} minutes ago"),
        };
        format!(" It is: {command}, asked for {since}.")
    });
    format!("Another command is waiting or running. Nothing was asked.{named}")
}

/// Everything that was true when the phone was asked must still be true. The clock and the
/// caller come last, since the others take a moment. Nothing here may take long: Beacon gives the
/// phone's approval 8 seconds, and after that the person hears of no start.
fn still_right(caller: &mut Caller, listed: &Listed, packages: &Option<Sources>, approved: &Approved, pairing: &Pairing, bytes: &[u8], until: Duration) -> Result<(), String> {
    if pairing_file().as_deref() != Some(bytes) {
        return Err("The pairing with the iPhone changed meanwhile.".into());
    }
    if !stands(pairing) {
        return Err(format!("{} isn't an administrator of this computer any more.", pairing.account.name));
    }
    let request = approved.request();
    if command::file(listed)? != request.file || listed.arguments() != request.arguments {
        return Err("The program changed meanwhile.".into());
    }
    command::same_packages(packages)?;
    if now() >= until {
        return Err(late());
    }
    if caller.is_gone() {
        return Err("The caller went away.".into());
    }
    Ok(())
}

fn late() -> String {
    format!("No answer within {SECONDS} seconds.")
}

/// A request that waits for the phone.
struct Waiting<'a> {
    caller: &'a mut Caller,
    lock: &'a Lock<'a>,
    counts: Counts,
    pairing: &'a Pairing,
    until: Duration,
}

impl Waiting<'_> {
    /// Gives the phone the request as often as it asks, until it has signed it. Anybody can have
    /// made up what comes here: only the signature, or a Deny that names this request, does
    /// anything.
    fn answer(&mut self, mut request: Request, identity: Identity) -> Result<Approved, Stop> {
        let mut answers = 0;
        for _ in 0..MESSAGES {
            let message = match self.caller.receive(self.until) {
                Got::Message(ToRoot::FromPhone(message)) => message,
                Got::Late => {
                    self.unanswered();
                    return Err(say(format!("{} Nothing was run.", late())));
                }
                _ => break,
            };
            let mut answer = Vec::new();
            match FromPhone::decode(&message) {
                Ok(FromPhone::Ask(question)) if answers < ANSWERS => {
                    answers += 1;
                    let seconds = self.until.saturating_sub(now()).as_secs().min(SECONDS.into()) as u16;
                    let asked = Asked { seconds, request };
                    answer = seal::request(&self.pairing.key, &self.pairing.read_key, &question, &asked).unwrap_or_default();
                    request = asked.request;
                }
                Ok(FromPhone::Approve { about, signature }) if about == identity => {
                    match approve(request, &self.pairing.approve_key, &signature) {
                        Ok(approved) => {
                            self.counts.approved();
                            self.keep();
                            return Ok(approved);
                        }
                        Err(same) => request = same,
                    }
                }
                Ok(FromPhone::Deny(about)) if about == identity => {
                    self.counts.denied(now().as_secs());
                    self.keep();
                    self.caller.say(&FromRoot::ToPhone(answer));
                    return Err(say("Denied on the iPhone. Nothing was run. Don't ask again; tell the person."));
                }
                _ => {}
            }
            // Empty for whatever had no effect: the request still waits, so `NotRun` would be wrong.
            self.caller.say(&FromRoot::ToPhone(answer));
        }
        self.unanswered();
        Err(Stop::Gone)
    }

    fn unanswered(&mut self) {
        self.counts.unanswered(now().as_secs());
        self.keep();
    }

    fn keep(&self) {
        if let Err(e) = self.lock.keep(&self.counts) {
            log(&format!("can't keep the counts: {e}"));
        }
    }
}

/// What became of an earlier request. It runs nothing and asks nobody.
fn result(caller: &mut Caller, state: &State, number: u32, uid: u32) -> Result<FromRoot, Stop> {
    let failed = |e: std::io::Error| FromRoot::NotKnown(format!("The result of request {number} can't be read: {e}."));
    let mut place = None;
    loop {
        match state.kept(number, uid) {
            Ok(Some(Kept::Open)) => {}
            Ok(Some(Kept::NotRun)) => return Err(say(format!("Request {number} was not run."))),
            Ok(Some(Kept::NotKnown)) => {
                return Ok(FromRoot::NotKnown(format!("Request {number} was started, but its end was not seen. It may have run.")));
            }
            Ok(Some(Kept::Ended { ending, total, tail })) => {
                return Ok(kept(caller, ending, total, &tail));
            }
            Ok(None) => {
                return Ok(FromRoot::NotKnown(format!(
                    "There is no request {number} here. Only the last four results are kept, until the computer restarts."
                )));
            }
            Err(e) => return Ok(failed(e)),
        }
        if place.is_none() {
            place = match state.place() {
                Ok(None) => return Ok(FromRoot::NotKnown(format!("Request {number} hasn't ended, and two others wait for a result already. Ask later."))),
                Ok(place) => place,
                Err(e) => return Ok(failed(e)),
            };
        }
        if caller.is_gone() {
            return Err(Stop::Gone);
        }
        caller.wait_beside(None, Duration::from_millis(500));
    }
}

fn kept(caller: &mut Caller, ending: Ending, total: u64, tail: &[u8]) -> FromRoot {
    if total > tail.len() as u64 {
        caller.say(&FromRoot::Gap(total - tail.len() as u64));
    }
    caller.output(tail);
    FromRoot::Ended(ending)
}

enum Got {
    Message(ToRoot),
    Late,
    /// The other end is gone, or what it sent makes no sense.
    Gone,
}

/// The caller's side, as the root program sees it. It never blocks.
pub struct Caller {
    stream: UnixStream,
    frames: Frames,
    outbox: Outbox,
    gone: bool,
}

impl Caller {
    fn new(stream: UnixStream) -> std::io::Result<Caller> {
        stream.set_nonblocking(true)?;
        Ok(Caller { stream, frames: Frames::default(), outbox: Outbox::default(), gone: false })
    }

    /// The next message, unless `until` comes first.
    fn receive(&mut self, until: Duration) -> Got {
        let mut late = false;
        loop {
            match self.frames.take() {
                Ok(Some((kind, body))) => return ToRoot::decode(kind, &body).map_or(Got::Gone, Got::Message),
                Ok(None) if late => return Got::Late,
                Ok(None) => {}
                Err(_) => return Got::Gone,
            }
            self.flush();
            if self.gone {
                return Got::Gone;
            }
            let mut part = [0; 4096];
            // Before the read: a whole message that came late is still read, and refused by the
            // clock later. Bytes that come one by one don't hold the end off.
            late = now() >= until;
            match self.stream.read(&mut part) {
                Ok(0) => return Got::Gone,
                Ok(count) => {
                    self.frames.add(&part[..count]);
                    continue;
                }
                Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => {}
                Err(_) => return Got::Gone,
            }
            let left = until.saturating_sub(now());
            if left.is_zero() {
                return Got::Late;
            }
            // The wait doesn't count sleep and the clock does, so it is looked at every second.
            let wait = Wait { file: &self.stream, read: true, write: !self.outbox.is_empty() };
            system::wait([wait], left.min(Duration::from_secs(1)));
        }
    }

    fn say(&mut self, message: &FromRoot) {
        if !self.gone {
            self.outbox.say(message);
            self.flush();
        }
    }

    pub fn output(&mut self, bytes: &[u8]) {
        if !self.gone {
            self.outbox.output(bytes);
        }
    }

    /// Sends what can be sent now.
    pub fn flush(&mut self) {
        while !self.gone && !self.outbox.is_empty() {
            match self.stream.write(self.outbox.front()) {
                Ok(count) => self.outbox.sent(count),
                Err(e) if e.kind() == ErrorKind::WouldBlock => return,
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(_) => self.gone = true,
            }
        }
    }

    fn is_gone(&mut self) -> bool {
        let [ready] = system::wait([Wait { file: &self.stream, read: false, write: false }], Duration::ZERO);
        self.gone |= ready.gone;
        self.gone
    }

    /// Waits for `output`, or until the caller takes more or goes away, at most for `time`.
    pub fn wait_beside(&mut self, output: Option<&File>, time: Duration) {
        // A file that isn't waited for stands in as one that is never ready: asked for nothing,
        // it still reports its end, so it is left out altogether.
        let here = !self.gone;
        let write = !self.outbox.is_empty();
        let caller = Wait { file: &self.stream, read: false, write };
        let gone = match (output, here) {
            (Some(output), true) => system::wait([caller, Wait { file: output, read: true, write: false }], time)[0].gone,
            (Some(output), false) => {
                system::wait([Wait { file: output, read: true, write: false }], time);
                false
            }
            (None, true) => system::wait([caller], time)[0].gone,
            (None, false) => {
                std::thread::sleep(time);
                false
            }
        };
        self.gone |= gone;
    }

    /// Sends the rest, unless the caller takes nothing for ten seconds.
    fn finish(&mut self) {
        let mut until = now() + Duration::from_secs(10);
        let mut left = self.outbox.len();
        while !self.outbox.is_empty() && now() < until {
            self.flush();
            if self.gone {
                return;
            }
            if self.outbox.len() < left {
                left = self.outbox.len();
                until = now() + Duration::from_secs(10);
            }
            self.wait_beside(None, Duration::from_millis(200));
        }
    }
}
