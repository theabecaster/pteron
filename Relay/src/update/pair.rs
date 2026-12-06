//! Windows's two programs, updated as one pair and put back as one pair, whatever ends the
//! process that does it.
//!
//! The logon task starts `rex-duo-helperw.exe` by its name, and the commands are
//! `rex-duo-helper.exe`. Neither name may be left without a program, nor may the two be of
//! different versions, even when the user logs off or the process is ended half-way.
//!
//! - Before the first file changes, a record in the state folder (`RECORD_FILE`, written
//!   whole and private to this user) names the folder, the version and each program's
//!   SHA-256 before and after the update. It goes once the update is done or undone.
//! - Each installed program is copied to `<name>.previous`, and the copy checked whole,
//!   before anything replaces it. The new program then takes the installed one's name in one
//!   step (`MoveFileExW`, replace): the name holds the old file or the new one at every
//!   moment. Windows does not replace the file of a program that runs, so the background run
//!   is replaced only after it was stopped (`finish`). If it still runs, or the program is
//!   the one doing this, its file is renamed aside first and the new one takes the name at
//!   once: the only moment a name holds no program, which the record covers.
//! - Whatever starts next on Windows, either program and any command, first reads the record
//!   (`recover`): when one is there and no update runs, it decides from what the two names
//!   hold now, by their SHA-256, and makes them a pair. Both new while the update ran: the
//!   new pair stays. Anything else, or a version that did not start (`Phase::PutBack`): the
//!   previous programs come back from their checked copies, the background run's first. Each
//!   step can be done again, so a recovery that is itself ended half-way is finished by the
//!   next one.

use super::{gone, WINDOWS_CONSOLE, WINDOWS_RUNNER};
use crate::brand::BEACON;
use crate::util::sha256_hex;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
// What only `finish` uses, which only Windows runs.
#[cfg(any(windows, test))]
use {
    super::{remove_previous, Place},
    crate::info,
    std::time::{Duration, Instant},
};

/// The record of an update of Windows's programs, in the state folder.
pub(super) const RECORD_FILE: &str = "update_pair.json";

const CONSOLE: usize = 0;
const RUNNER: usize = 1;
/// The two programs' file names, in the order of every pair here.
const NAMES: [&str; 2] = [WINDOWS_CONSOLE, WINDOWS_RUNNER];

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Phase {
    /// The new programs are going in, or are in and not yet confirmed.
    Update,
    /// The new version did not start: the previous programs are going back.
    PutBack,
}

/// What an update of Windows's programs is doing, as the record holds it.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct Record {
    pub phase: Phase,
    pub version: String,
    /// The programs' folder.
    pub dir: PathBuf,
    /// Lowercase SHA-256 of each program before the update: the console program's, then the
    /// background run's.
    pub old: [String; 2],
    /// The same of the new programs.
    pub new: [String; 2],
}

impl Record {
    fn json(&self) -> Option<Vec<u8>> {
        let phase = match self.phase {
            Phase::Update => "update",
            Phase::PutBack => "put_back",
        };
        Some(json!({"phase": phase, "version": self.version, "dir": self.dir.to_str()?, "old": self.old, "new": self.new}).to_string().into_bytes())
    }

    pub(super) fn parse(data: &[u8]) -> Option<Record> {
        let v: Value = serde_json::from_slice(data).ok()?;
        let phase = match v.get("phase")?.as_str()? {
            "update" => Phase::Update,
            "put_back" => Phase::PutBack,
            _ => return None,
        };
        let hex = |x: &Value| x.as_str().filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())).map(str::to_ascii_lowercase);
        let pair = |key: &str| match v.get(key)?.as_array()?.as_slice() {
            [console, runner] => Some([hex(console)?, hex(runner)?]),
            _ => None,
        };
        let dir = PathBuf::from(v.get("dir")?.as_str()?);
        let version = v.get("version")?.as_str()?.to_string();
        dir.is_absolute().then_some(Record { phase, version, dir, old: pair("old")?, new: pair("new")? })
    }

    fn target(&self, i: usize) -> PathBuf {
        self.dir.join(NAMES[i])
    }

    /// The checked copy of the program before the update.
    fn previous(&self, i: usize) -> PathBuf {
        self.dir.join(format!("{}.previous", NAMES[i]))
    }

    /// The new program, checked, until it takes the installed one's name.
    fn staged(&self, i: usize) -> PathBuf {
        self.dir.join(format!("{}.new", NAMES[i]))
    }

    /// A copy of `.previous` on its way back in: the copy is moved, so `.previous` stays
    /// until both programs are back.
    fn restore(&self, i: usize) -> PathBuf {
        self.dir.join(format!("{}.restore", NAMES[i]))
    }

    /// Where a program that runs goes when the one it replaced comes back.
    fn failed(&self, i: usize) -> PathBuf {
        self.dir.join(format!("{}.failed-{}", NAMES[i], std::process::id()))
    }
}

/// One step on the disk. A step is done or not; a copy may be cut short, so a copy is
/// checked whole before anything relies on it.
pub(super) enum Op<'a> {
    /// Copies a file, through to the disk.
    Copy(&'a Path, &'a Path),
    /// Gives `from` the name `to` in one step, replacing the file `to` names
    /// (`platform::replace_file`). Windows refuses it for the file of a program that runs.
    Replace(&'a Path, &'a Path),
    /// Gives `from` the name `to` (`platform::move_file`); for the file of a program that
    /// runs, which can be renamed.
    Move(&'a Path, &'a Path),
    /// Writes the record, whole (`platform::write_private`).
    Write(&'a Path, &'a [u8]),
    Remove(&'a Path),
}

/// Does each `Op`: on the disk, or in the tests a stand-in that ends at a chosen step.
pub(super) type Ops<'a> = dyn FnMut(Op) -> std::io::Result<()> + 'a;

pub(super) fn on_disk(op: Op) -> std::io::Result<()> {
    match op {
        Op::Copy(from, to) => {
            std::fs::copy(from, to)?;
            std::fs::OpenOptions::new().write(true).open(to)?.sync_all()
        }
        Op::Replace(from, to) => crate::platform::replace_file(from, to),
        Op::Move(from, to) => crate::platform::move_file(from, to),
        Op::Write(path, data) => crate::platform::write_private(path, data),
        Op::Remove(path) => gone(std::fs::remove_file(path)),
    }
}

/// What a program's file holds, by its SHA-256.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Holds {
    Old,
    New,
    Missing,
    /// Neither version: the programs were installed again since.
    Other,
}

/// What the file `path` holds, as program `i` of `rec`. An error when it can't be read now
/// (a virus scanner may hold it): nothing is decided then.
fn holds(path: &Path, rec: &Record, i: usize) -> std::io::Result<Holds> {
    match std::fs::read(path) {
        Ok(bytes) => {
            let sha = sha256_hex(&bytes);
            Ok(if sha == rec.old[i] {
                Holds::Old
            } else if sha == rec.new[i] {
                Holds::New
            } else {
                Holds::Other
            })
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Holds::Missing),
        Err(e) => Err(e),
    }
}

/// Copies program `i`'s file `from` to `to` and checks that the copy is the program before
/// the update, whole.
fn copy_checked(from: &Path, to: &Path, rec: &Record, i: usize, ops: &mut Ops) -> Result<(), String> {
    ops(Op::Copy(from, to)).map_err(|e| format!("could not copy {} to {}: {e}", from.display(), to.display()))?;
    match holds(to, rec, i) {
        Ok(Holds::Old) => Ok(()),
        _ => Err(format!("the copy {} is not the program it was made from", to.display())),
    }
}

/// Gives `from` the name `target`: in one step when Windows allows it. When `target` is the
/// file of a program that runs, which Windows does not replace, that file is renamed to
/// `aside` and `from` takes the name at once.
fn put(from: &Path, target: &Path, aside: &Path, ops: &mut Ops) -> std::io::Result<()> {
    match ops(Op::Replace(from, target)) {
        Ok(()) => Ok(()),
        Err(e) if !from.exists() || !target.exists() => Err(e),
        Err(_) => {
            ops(Op::Move(target, aside))?;
            ops(Op::Move(from, target))
        }
    }
}

/// Starts an update of the programs in `dir` to `version` from the two checked downloads
/// (the console program's, then the background run's), whose SHA-256 are `new`. Writes the
/// record, keeps a checked copy of each installed program, then puts the new console program
/// in place. The background run's new program waits as `<name>.new` for `finish`, which
/// replaces it once the old one has stopped. On an error the installed programs are as
/// they were, or the record says how to make them so.
pub(super) fn begin(record: &Path, dir: &Path, version: &str, downloaded: [&Path; 2], new: [&str; 2], ops: &mut Ops) -> Result<Record, String> {
    // An earlier update that was not finished is settled first; its record is its own.
    if let Some(earlier) = std::fs::read(record).ok().and_then(|d| Record::parse(&d)) {
        settle(record, &earlier, ops).map_err(|e| format!("an earlier update is not finished: {e}"))?;
    }
    let mut old = [String::new(), String::new()];
    for (i, sha) in old.iter_mut().enumerate() {
        let target = dir.join(NAMES[i]);
        *sha = std::fs::read(&target).map(|b| sha256_hex(&b)).map_err(|e| format!("could not read {}: {e}", target.display()))?;
    }
    let rec = Record { phase: Phase::Update, version: version.into(), dir: dir.to_path_buf(), old, new: new.map(str::to_ascii_lowercase) };
    if rec.old.iter().zip(&rec.new).any(|(old, new)| old == new) {
        return Err("the new programs are the installed ones".into());
    }
    let data = rec.json().ok_or("the programs' folder has a name the update's record can't hold")?;
    for (i, file) in downloaded.iter().enumerate() {
        ops(Op::Move(file, &rec.staged(i))).map_err(|e| format!("could not move {}: {e}", file.display()))?;
    }
    ops(Op::Write(record, &data)).map_err(|e| format!("could not write {}: {e}", record.display()))?;
    let steps = |ops: &mut Ops| {
        copy_checked(&rec.target(CONSOLE), &rec.previous(CONSOLE), &rec, CONSOLE, ops)?;
        copy_checked(&rec.target(RUNNER), &rec.previous(RUNNER), &rec, RUNNER, ops)?;
        put(&rec.staged(CONSOLE), &rec.target(CONSOLE), &rec.previous(CONSOLE), ops).map_err(|e| format!("could not install the new {}: {e}", NAMES[CONSOLE]))
    };
    match steps(ops) {
        Ok(()) => Ok(rec),
        Err(why) => Err(undone(why, record, &rec, ops)),
    }
}

/// `why`, after the previous programs were put back, or with why they could not be yet.
fn undone(why: String, record: &Path, rec: &Record, ops: &mut Ops) -> String {
    match settle(record, &Record { phase: Phase::PutBack, ..rec.clone() }, ops) {
        Ok(_) => why,
        Err(e) => format!("{why}, and the programs that were installed could not be put back yet ({e}); {BEACON} puts them back when it next starts"),
    }
}

/// The outside world `finish` needs, so tests can stand in for Task Scheduler.
#[cfg(any(windows, test))]
pub(super) struct Run<'a> {
    /// Stops the old background run and any other. False when one did not stop.
    pub stop: &'a dyn Fn() -> bool,
    /// Starts the background run as it starts at logon.
    pub start: &'a dyn Fn() -> bool,
    /// The version the running Beacon reports in status.json, if one runs.
    pub running_version: &'a dyn Fn() -> Option<String>,
    /// How long the new version gets to report in.
    pub wait: Duration,
    pub poll: Duration,
}

/// Finishes the update `begin` started: stops the old background run, puts the new one's
/// program in place, starts it and waits for it to report the new version. When it does,
/// the record and the copies go. When it doesn't, the record says so (`Phase::PutBack`)
/// before anything moves back, both previous programs are put back from their copies, and
/// the previous version is started again.
#[cfg(any(windows, test))]
pub(super) fn finish(record: &Path, rec: &Record, run: &Run, ops: &mut Ops) -> Result<(), String> {
    let version = &rec.version;
    if !(run.stop)() {
        info!("update: the previous version did not stop; its program is moved aside instead");
    }
    if let Err(e) = put(&rec.staged(RUNNER), &rec.target(RUNNER), &rec.previous(RUNNER), ops) {
        let why = undone(format!("could not install the new {}: {e}", NAMES[RUNNER]), record, rec, ops);
        (run.start)();
        return Err(format!("Version {version} was not installed: {why}."));
    }
    (run.start)();
    let began = Instant::now();
    loop {
        if (run.running_version)().as_deref() == Some(version.as_str()) {
            // The record goes first: what is left after it is no longer needed.
            if let Err(e) = ops(Op::Remove(record)) {
                info!("update: could not remove {}: {e}; {BEACON} removes it when it next starts", record.display());
            } else if let Err(e) = remove_previous(&Place::WindowsPrograms(rec.target(CONSOLE))) {
                info!("update: could not remove what the previous version left yet: {e}");
            }
            return Ok(());
        }
        if began.elapsed() >= run.wait {
            break;
        }
        std::thread::sleep(run.poll);
    }
    let back = Record { phase: Phase::PutBack, ..rec.clone() };
    // Should this not be written, a recovery finds both new programs in place and keeps them:
    // a pair either way.
    if let Some(Err(e)) = back.json().map(|data| ops(Op::Write(record, &data))) {
        info!("update: could not write {}: {e}", record.display());
    }
    (run.stop)();
    let settled = settle(record, &back, ops);
    (run.start)();
    match settled {
        Ok(_) => Err(format!("Version {version} did not start, so the previous version was put back.")),
        Err(e) => Err(format!("Version {version} did not start, and the previous version could not be put back yet: {e}. {BEACON} puts it back when it next starts.")),
    }
}

/// What `settle` made of the programs.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Settled {
    /// Both new programs were in place while the update ran: they stay.
    KeptNew,
    /// The previous programs are in place; these names were put back.
    PutBack(Vec<&'static str>),
    /// A name holds neither version: the programs were installed again, and the record is
    /// no longer theirs. Nothing was moved.
    Dropped,
}

/// Makes the two names a pair, by what they hold now, and removes the record once they are.
/// Both new in an update: they stay. Otherwise the previous programs come back from their
/// checked copies, the background run's first: the logon task starts it, and the console
/// program, which the user can run, finishes what is left. Each step can be done again: a
/// settle that is ended half-way is finished by the next. The copies stay until both
/// programs are back. On an error the record stays.
pub(super) fn settle(record: &Path, rec: &Record, ops: &mut Ops) -> Result<Settled, String> {
    let read = |i: usize| holds(&rec.target(i), rec, i).map_err(|e| format!("could not read {}: {e}", rec.target(i).display()));
    let now = [read(CONSOLE)?, read(RUNNER)?];
    let done = |ops: &mut Ops, settled: Settled| ops(Op::Remove(record)).map(|()| settled).map_err(|e| format!("could not remove {}: {e}", record.display()));
    if now.contains(&Holds::Other) {
        return done(ops, Settled::Dropped);
    }
    if rec.phase == Phase::Update && now == [Holds::New, Holds::New] {
        return done(ops, Settled::KeptNew);
    }
    let mut back = vec![];
    for i in [RUNNER, CONSOLE] {
        if now[i] == Holds::Old {
            continue;
        }
        let previous = rec.previous(i);
        if holds(&previous, rec, i).ok() != Some(Holds::Old) {
            return Err(format!("{} is not the previous {}", previous.display(), NAMES[i]));
        }
        copy_checked(&previous, &rec.restore(i), rec, i, ops)?;
        put(&rec.restore(i), &rec.target(i), &rec.failed(i), ops).map_err(|e| format!("could not put back {}: {e}", rec.target(i).display()))?;
        back.push(NAMES[i]);
    }
    done(ops, Settled::PutBack(back))
}

/// What `recover` did.
#[cfg(any(windows, test))]
#[derive(Debug, PartialEq)]
pub struct Recovered {
    /// One line for the log.
    pub message: String,
    /// The background run's program was put back: a background run that recovered must not
    /// go on as a program that is no longer installed. It starts this one and ends.
    pub runner: Option<PathBuf>,
}

/// Run first by every Beacon on Windows, either program and any command but the update's own
/// finisher: when an update's record is in `state_dir` and no update runs (`update.lock`),
/// that update ended half-way, and its programs are made a pair (`settle`). Only a look at
/// the folder when there is no record.
#[cfg(any(windows, test))]
pub fn recover(state_dir: &Path) -> Option<Recovered> {
    let path = state_dir.join(RECORD_FILE);
    if !path.exists() {
        return None;
    }
    let _lock = super::UpdateLock::acquire(state_dir, crate::platform::process_alive).ok()?;
    let data = std::fs::read(&path).ok()?;
    let Some(rec) = Record::parse(&data) else {
        let removed = gone(std::fs::remove_file(&path)).is_ok();
        let message = format!("update: removed a record of an update that it could not read{}", if removed { "" } else { ", or tried to" });
        return Some(Recovered { message, runner: None });
    };
    let (message, runner) = match settle(&path, &rec, &mut on_disk) {
        Ok(Settled::KeptNew) => (format!("update: finished the update to {} that was ended before it was confirmed", rec.version), None),
        Ok(Settled::PutBack(names)) if names.is_empty() => (format!("update: the update to {} was ended before it changed the programs", rec.version), None),
        Ok(Settled::PutBack(names)) => {
            let runner = names.contains(&WINDOWS_RUNNER).then(|| rec.target(RUNNER));
            (format!("update: the update to {} was ended half-way; put the previous {} back", rec.version, names.join(" and ")), runner)
        }
        Ok(Settled::Dropped) => (format!("update: the programs were installed again after the update to {} was ended; its record was removed", rec.version), None),
        Err(e) => (format!("update: the update to {} was ended half-way, and its programs could not be made a pair yet: {e}", rec.version), None),
    };
    Some(Recovered { message, runner })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::update::UpdateLock;
    use std::cell::{Cell, RefCell};

    const OLD: (&str, &str) = ("old console", "old runner");
    const NEW: (&str, &str) = ("new console", "new runner");

    fn sha(s: &str) -> String {
        sha256_hex(s.as_bytes())
    }

    fn temp(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("pair-{tag}-{}-{}", std::process::id(), crate::util::now()));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(p.join("programs")).unwrap();
        std::fs::create_dir_all(p.join("state")).unwrap();
        p
    }

    fn read(p: &Path) -> String {
        std::fs::read_to_string(p).unwrap_or_else(|_| "(missing)".into())
    }

    /// The two names' contents.
    fn pair(programs: &Path) -> (String, String) {
        (read(&programs.join(WINDOWS_CONSOLE)), read(&programs.join(WINDOWS_RUNNER)))
    }

    fn owned(p: (&str, &str)) -> (String, String) {
        (p.0.into(), p.1.into())
    }

    /// The disk as Windows treats it, ending at the `crash_at`th step: that step and every
    /// one after fail, as for a process that was ended there. The file of a program in
    /// `running` can't be replaced, written or removed, only renamed, and the program runs
    /// on under the new name. `stuck` refuses every step that touches it, without ending.
    struct Sim {
        calls: Cell<usize>,
        crash_at: usize,
        running: RefCell<Vec<PathBuf>>,
        stuck: RefCell<Option<PathBuf>>,
    }

    impl Sim {
        fn new(crash_at: usize, running: &[PathBuf]) -> Sim {
            Sim { calls: Cell::new(0), crash_at, running: RefCell::new(running.to_vec()), stuck: RefCell::new(None) }
        }

        fn ended(&self) -> bool {
            self.calls.get() >= self.crash_at
        }

        fn runs(&self, p: &Path) -> bool {
            self.running.borrow().iter().any(|r| r == p)
        }

        fn ops(&self) -> impl FnMut(Op) -> std::io::Result<()> + '_ {
            move |op| {
                self.calls.set(self.calls.get() + 1);
                if self.ended() {
                    return Err(std::io::Error::other("the process was ended here"));
                }
                let (from, to) = match &op {
                    Op::Copy(a, b) | Op::Replace(a, b) | Op::Move(a, b) => (Some(*a), *b),
                    Op::Write(p, _) | Op::Remove(p) => (None, *p),
                };
                if let Some(stuck) = self.stuck.borrow().as_deref() {
                    if from == Some(stuck) || to == stuck {
                        return Err(std::io::Error::other("held for the test"));
                    }
                }
                let refused = match &op {
                    Op::Move(..) => self.runs(to) && to.exists(),
                    _ => self.runs(to),
                };
                if refused {
                    return Err(std::io::Error::from(std::io::ErrorKind::PermissionDenied));
                }
                let moved = matches!(op, Op::Replace(..) | Op::Move(..)).then_some(from).flatten().filter(|f| self.runs(f)).map(Path::to_path_buf);
                on_disk(op)?;
                if let Some(from) = moved {
                    self.running.borrow_mut().iter_mut().filter(|r| **r == from).for_each(|r| *r = to.to_path_buf());
                }
                Ok(())
            }
        }

        /// Stops every background run, under any name.
        fn stop(&self) -> bool {
            if !self.ended() {
                self.running.borrow_mut().retain(|r| !r.file_name().and_then(|n| n.to_str()).is_some_and(crate::logon::runner_file));
            }
            true
        }
    }

    /// The programs' folder with the old pair, and the new pair downloaded beside it.
    fn setup(dir: &Path) -> (PathBuf, [PathBuf; 2]) {
        let programs = dir.join("programs");
        std::fs::write(programs.join(WINDOWS_CONSOLE), OLD.0).unwrap();
        std::fs::write(programs.join(WINDOWS_RUNNER), OLD.1).unwrap();
        let downloads = [programs.join(".rex-duo-helper.exe.download-1"), programs.join(".rex-duo-helperw.exe.download-1")];
        std::fs::write(&downloads[0], NEW.0).unwrap();
        std::fs::write(&downloads[1], NEW.1).unwrap();
        (programs, downloads)
    }

    /// How an update ends when nothing ends it early.
    #[derive(Clone, Copy, Debug)]
    enum Flow {
        /// The background run updates: it runs, and its finisher is the new console program.
        Background { starts: bool },
        /// `rex-duo-helper update`: the console program runs too, from its installed name.
        CommandLine { starts: bool },
    }

    /// Runs an update in `dir` that the `crash_at`th step on the disk ends. Gives back the
    /// number of steps it took and the simulated disk, for what runs next.
    fn update(dir: &Path, crash_at: usize, flow: Flow) -> (usize, Sim) {
        let (programs, downloads) = setup(dir);
        let record = dir.join("state").join(RECORD_FILE);
        let (console, runner) = (programs.join(WINDOWS_CONSOLE), programs.join(WINDOWS_RUNNER));
        let (running, starts) = match flow {
            Flow::Background { starts } => (vec![runner.clone()], starts),
            Flow::CommandLine { starts } => (vec![console.clone(), runner.clone()], starts),
        };
        let sim = Sim::new(crash_at, &running);
        let mut ops = sim.ops();
        let began = begin(&record, &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha(NEW.0), &sha(NEW.1)], &mut ops);
        if let Ok(rec) = began {
            let start = || {
                if !sim.ended() && !sim.runs(&runner) {
                    sim.running.borrow_mut().push(runner.clone());
                }
                true
            };
            let version = || (starts && !sim.ended() && read(&runner) == NEW.1).then(|| "0.8.1".to_string());
            let run = Run { stop: &|| sim.stop(), start: &start, running_version: &version, wait: Duration::from_millis(20), poll: Duration::from_millis(2) };
            let _ = finish(&record, &rec, &run, &mut ops);
        }
        drop(ops);
        (sim.calls.get(), sim)
    }

    /// Ends an update at each of its steps in turn, then lets the next Beacon recover, as it
    /// does at logon: the two names hold a pair every time, of the old version or the new.
    fn every_step_ends_in_a_pair(flow: Flow, done: (&str, &str)) {
        let dir = temp("steps");
        let (steps, _) = update(&dir, usize::MAX, flow);
        assert_eq!(pair(&dir.join("programs")), owned(done), "{flow:?} with nothing ended");
        assert!(!dir.join("state").join(RECORD_FILE).exists());
        assert!(steps >= 8, "{flow:?}: {steps}");
        std::fs::remove_dir_all(&dir).unwrap();
        for k in 1..=steps {
            let dir = temp("step");
            let programs = dir.join("programs");
            update(&dir, k, flow);
            // Everything ended (a logoff), then the next Beacon starts.
            let recovered = recover(&dir.join("state"));
            let now = pair(&programs);
            assert!(now == owned(OLD) || now == owned(NEW), "{flow:?}, ended at step {k}: {now:?} ({recovered:?})");
            assert!(!dir.join("state").join(RECORD_FILE).exists(), "{flow:?}, ended at step {k}: {recovered:?}");
            assert!(!dir.join("state").join("update.lock").exists());
            // The background run's program goes back only while the update had it.
            if let Some(Recovered { runner: Some(runner), .. }) = recovered {
                assert_eq!(runner, programs.join(WINDOWS_RUNNER));
                assert_eq!(now, owned(OLD));
            }
            std::fs::remove_dir_all(&dir).unwrap();
        }
    }

    #[test]
    fn an_update_of_the_background_run_ended_at_any_step_leaves_a_pair() {
        every_step_ends_in_a_pair(Flow::Background { starts: true }, NEW);
    }

    #[test]
    fn an_update_whose_version_does_not_start_ended_at_any_step_leaves_a_pair() {
        every_step_ends_in_a_pair(Flow::Background { starts: false }, OLD);
    }

    #[test]
    fn an_update_from_the_command_line_ended_at_any_step_leaves_a_pair() {
        every_step_ends_in_a_pair(Flow::CommandLine { starts: true }, NEW);
        every_step_ends_in_a_pair(Flow::CommandLine { starts: false }, OLD);
    }

    #[test]
    fn a_name_is_empty_only_while_a_program_that_runs_is_renamed_aside() {
        // Ends the background run's update at each step, and looks at the names then, before
        // anything recovers: the logon task's program is never missing in the background
        // run's own update, which stops the old run before replacing its program.
        let dir = temp("names");
        let (steps, _) = update(&dir, usize::MAX, Flow::Background { starts: true });
        std::fs::remove_dir_all(&dir).unwrap();
        for k in 1..=steps {
            let dir = temp("name");
            update(&dir, k, Flow::Background { starts: true });
            let (console, runner) = pair(&dir.join("programs"));
            assert!(console != "(missing)" && runner != "(missing)", "step {k}: {console}, {runner}");
            std::fs::remove_dir_all(&dir).unwrap();
        }
        // A background run that did not stop is renamed aside, and the new program takes its
        // name at once: the only moment a name is empty, and the record covers it.
        let dir = temp("aside");
        let (programs, downloads) = setup(&dir);
        let record = dir.join("state").join(RECORD_FILE);
        let runner = programs.join(WINDOWS_RUNNER);
        let sim = Sim::new(usize::MAX, std::slice::from_ref(&runner));
        let mut ops = sim.ops();
        let rec = begin(&record, &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha(NEW.0), &sha(NEW.1)], &mut ops).unwrap();
        let run = Run { stop: &|| false, start: &|| true, running_version: &|| Some("0.8.1".into()), wait: Duration::ZERO, poll: Duration::ZERO };
        finish(&record, &rec, &run, &mut ops).unwrap();
        drop(ops);
        assert_eq!(pair(&programs), owned(NEW));
        assert_eq!(*sim.running.borrow(), [programs.join("rex-duo-helperw.exe.previous")], "the old run goes on from its new name");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_put_back_that_fails_half_way_keeps_its_copies_and_is_finished_at_the_next_start() {
        let dir = temp("putback");
        let (programs, downloads) = setup(&dir);
        let state = dir.join("state");
        let record = state.join(RECORD_FILE);
        // The background run updates; its finisher is the new console program, which runs.
        let console = programs.join(WINDOWS_CONSOLE);
        let sim = Sim::new(usize::MAX, &[programs.join(WINDOWS_RUNNER)]);
        let mut ops = sim.ops();
        let rec = begin(&record, &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha(NEW.0), &sha(NEW.1)], &mut ops).unwrap();
        sim.running.borrow_mut().push(console.clone());
        // The finisher's own file can't be moved while the version is put back.
        let run = Run {
            stop: &|| sim.stop(),
            start: &|| true,
            running_version: &|| {
                *sim.stuck.borrow_mut() = Some(console.clone());
                None
            },
            wait: Duration::ZERO,
            poll: Duration::ZERO,
        };
        let e = finish(&record, &rec, &run, &mut ops).unwrap_err();
        drop(ops);
        assert!(e.contains("could not be put back yet") && e.contains("when it next starts"), "{e}");
        // The background run's program, which the logon task starts, is back; the record says
        // what is left, and both copies are kept until both programs are back.
        assert_eq!(pair(&programs), (NEW.0.into(), OLD.1.into()));
        assert_eq!(Record::parse(&std::fs::read(&record).unwrap()).map(|r| r.phase), Some(Phase::PutBack));
        assert_eq!((read(&rec.previous(CONSOLE)), read(&rec.previous(RUNNER))), owned(OLD));
        // While an update still holds the lock nothing is touched.
        let lock = UpdateLock::acquire(&state, |_| true).unwrap();
        assert_eq!(recover(&state), None);
        drop(lock);
        // The next start finishes it: a pair, the record gone, and the program that runs
        // (the console program) is not the background run, so nothing restarts.
        let recovered = recover(&state).unwrap();
        assert_eq!(recovered.runner, None);
        assert!(recovered.message.contains("rex-duo-helper.exe"), "{}", recovered.message);
        assert_eq!(pair(&programs), owned(OLD));
        assert!(!record.exists());
        assert_eq!(recover(&state), None, "once is enough");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_recovery_ended_at_any_step_is_finished_by_the_next() {
        // An update whose version did not start, ended just after its record said so.
        let dir = temp("rec");
        let (steps, _) = update(&dir, usize::MAX, Flow::Background { starts: false });
        std::fs::remove_dir_all(&dir).unwrap();
        let mut checked = 0;
        for end in 1..=steps {
            let dir = temp("recs");
            let state = dir.join("state");
            update(&dir, end, Flow::Background { starts: false });
            let Some(rec) = std::fs::read(state.join(RECORD_FILE)).ok().and_then(|d| Record::parse(&d)) else {
                std::fs::remove_dir_all(&dir).unwrap();
                continue;
            };
            // The recovery itself is ended at each of its steps, then the next one runs, with
            // the console program running from its name (the user ran a command).
            let mut k = 1;
            loop {
                let sim = Sim::new(k, &[rec.target(CONSOLE)]);
                let finished = settle(&state.join(RECORD_FILE), &rec, &mut sim.ops()).is_ok();
                let now = recover(&state);
                let names = pair(&rec.dir);
                assert!(names == owned(OLD) || names == owned(NEW), "update ended at {end}, recovery at {k}: {names:?} {now:?}");
                assert!(!state.join(RECORD_FILE).exists());
                checked += 1;
                if finished {
                    break;
                }
                // Back to where the update was ended, for the next step.
                std::fs::remove_dir_all(&dir).unwrap();
                std::fs::create_dir_all(dir.join("programs")).unwrap();
                std::fs::create_dir_all(&state).unwrap();
                update(&dir, end, Flow::Background { starts: false });
                k += 1;
            }
            std::fs::remove_dir_all(&dir).unwrap();
        }
        assert!(checked > steps, "{checked}");
    }

    #[test]
    fn programs_installed_again_are_left_as_they_are() {
        let dir = temp("again");
        let (programs, downloads) = setup(&dir);
        let state = dir.join("state");
        let record = state.join(RECORD_FILE);
        let rec = begin(&record, &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha(NEW.0), &sha(NEW.1)], &mut on_disk).unwrap();
        std::fs::write(rec.target(RUNNER), "installed by hand").unwrap();
        assert_eq!(settle(&record, &rec, &mut on_disk), Ok(Settled::Dropped));
        assert_eq!(pair(&programs), (NEW.0.into(), "installed by hand".into()));
        assert!(!record.exists());
        // A record that can't be read is removed, and nothing else is touched.
        std::fs::write(&record, "{").unwrap();
        assert!(recover(&state).unwrap().message.contains("could not read"));
        assert!(!record.exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn an_update_refuses_what_it_could_not_undo() {
        let dir = temp("refuse");
        let (programs, downloads) = setup(&dir);
        let record = dir.join("state").join(RECORD_FILE);
        // The same program again would leave nothing to tell the two versions apart.
        let e = begin(&record, &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha(OLD.0), &sha(NEW.1)], &mut on_disk).unwrap_err();
        assert!(e.contains("installed ones"), "{e}");
        // A copy that is not whole: nothing installed changes.
        let mut short = |op: Op| match op {
            Op::Copy(from, to) => std::fs::write(to, &std::fs::read(from)?[..3]),
            other => on_disk(other),
        };
        let e = begin(&record, &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha(NEW.0), &sha(NEW.1)], &mut short).unwrap_err();
        assert!(e.contains("is not the program"), "{e}");
        assert_eq!(pair(&programs), owned(OLD));
        assert!(!record.exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn the_record_reads_back_as_written() {
        let rec = Record { phase: Phase::PutBack, version: "0.8.1".into(), dir: std::env::temp_dir().join("Zoë A"), old: [sha("a"), sha("b")], new: [sha("c"), sha("d")] };
        assert_eq!(Record::parse(&rec.json().unwrap()), Some(rec.clone()));
        let mut v: Value = serde_json::from_slice(&rec.json().unwrap()).unwrap();
        v["dir"] = json!("relative");
        assert_eq!(Record::parse(v.to_string().as_bytes()), None);
        for (key, bad) in [("phase", json!("other")), ("old", json!(["ab"])), ("new", json!([sha("c"), "x".repeat(64)]))] {
            let mut w: Value = serde_json::from_slice(&rec.json().unwrap()).unwrap();
            w[key] = bad;
            assert_eq!(Record::parse(w.to_string().as_bytes()), None, "{key}");
        }
    }
}
