//! Windows's two programs, updated as one pair and put back as one pair, whatever ends the
//! process that does it.
//!
//! The logon task starts `rex-duo-helperw.exe` by its name, and the commands are
//! `rex-duo-helper.exe`. Neither name may be left without a program, nor may the two be of
//! different versions, even when the user logs off or the process is ended half-way.
//!
//! - Before the first file changes, a record in the state folder (`RECORD_FILE`, written
//!   whole and private to this user) names the folder, the version, each program's SHA-256
//!   before and after the update, and where the update is (`Phase`). It goes once the update
//!   is confirmed or undone. Both sets of SHA-256 are this code's own: the installed programs
//!   hashed as they were, and the downloads hashed after they passed their signed checks.
//! - The record is read only through `platform::read_secret`, after the state folder was
//!   checked (`platform::create_state_dir`): on Windows a link, another reparse point or a
//!   file of another user's is refused and left as it is. Its folder has to be the one the
//!   program that reads it runs from: a record that names any other is not acted on, so a
//!   record can only ever move this installation's own files.
//! - Each installed program is copied to `<name>.previous`, and the copy checked whole,
//!   before anything replaces it. The new program then takes the installed one's name in one
//!   step (`MoveFileExW`, replace): the name holds the old file or the new one at every
//!   moment. Windows does not replace the file of a program that runs, so the background run
//!   is replaced only after it was stopped (`finish`). If it still runs, or the program is
//!   the one doing this, its file is renamed aside first and the new one takes the name at
//!   once: the only moment a name holds no program, which the record covers.
//! - Only the finisher confirms an update: once the new version reports in, the record says
//!   so (`Phase::Confirmed`) and goes, and only then may what the update left be removed.
//!   When it does not report in, `update_result.json` says that version failed and the record
//!   says so (`Phase::DidNotStart`) before anything moves back, so a put back that is ended
//!   half-way still counts as a failure and the timer does not try that version again.
//! - Whatever starts next on Windows, either program and any command but the finisher's,
//!   first reads the record (`recover_at`): when one is there and no update runs, it decides
//!   from what the two names hold now, by their SHA-256. Both new and not confirmed: the
//!   background run starts a new finisher, which confirms them or puts them back, and a
//!   command leaves them to it. Anything else: the previous programs come back from their
//!   checked copies, the background run's first, and a background run whose own program was
//!   put back does not go on as a program that is no longer installed. Each step can be done
//!   again, so a recovery that is itself ended half-way is finished by the next one.

use super::{gone, WINDOWS_CONSOLE, WINDOWS_RUNNER};
use crate::brand::BEACON;
use crate::util::sha256_hex;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
// What only `finish` and `recover_at` use, which only Windows runs.
#[cfg(any(windows, test))]
use {
    super::{remove_previous, Place},
    crate::info,
    std::time::{Duration, Instant},
};

/// The record of an update of Windows's programs, in the state folder.
pub(super) const RECORD_FILE: &str = "update_pair.json";

/// How many times the background run starts a new finisher for an update that was not
/// confirmed before it puts the previous version back: a finisher that keeps being ended, or
/// a new console program that does not start, can't keep the update unconfirmed for good.
#[cfg(any(windows, test))]
const MAX_TRIES: u32 = 3;

const CONSOLE: usize = 0;
const RUNNER: usize = 1;
/// The two programs' file names, in the order of every pair here.
const NAMES: [&str; 2] = [WINDOWS_CONSOLE, WINDOWS_RUNNER];

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Phase {
    /// The new programs are going in, or are in and not yet confirmed.
    Update,
    /// The finisher saw the new version report in: the new programs stay.
    Confirmed,
    /// The update did not go on before the new version was started: the previous programs
    /// are going back.
    PutBack,
    /// The new version did not report in: it counts as failed (`update_result.json`), and
    /// the previous programs are going back.
    DidNotStart,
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
    /// How many finishers the background run started to confirm the update after the first
    /// one was ended (`MAX_TRIES`).
    pub tries: u32,
}

impl Record {
    fn json(&self) -> Option<Vec<u8>> {
        let phase = match self.phase {
            Phase::Update => "update",
            Phase::Confirmed => "confirmed",
            Phase::PutBack => "put_back",
            Phase::DidNotStart => "did_not_start",
        };
        Some(json!({"phase": phase, "version": self.version, "dir": self.dir.to_str()?, "old": self.old, "new": self.new, "tries": self.tries}).to_string().into_bytes())
    }

    pub(super) fn parse(data: &[u8]) -> Option<Record> {
        let v: Value = serde_json::from_slice(data).ok()?;
        let phase = match v.get("phase")?.as_str()? {
            "update" => Phase::Update,
            "confirmed" => Phase::Confirmed,
            "put_back" => Phase::PutBack,
            "did_not_start" => Phase::DidNotStart,
            _ => return None,
        };
        let hex = |x: &Value| x.as_str().filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())).map(str::to_ascii_lowercase);
        let pair = |key: &str| match v.get(key)?.as_array()?.as_slice() {
            [console, runner] => Some([hex(console)?, hex(runner)?]),
            _ => None,
        };
        let dir = PathBuf::from(v.get("dir")?.as_str()?);
        let version = v.get("version")?.as_str()?.to_string();
        let tries = match v.get("tries") {
            None => 0,
            Some(n) => u32::try_from(n.as_u64()?).ok()?,
        };
        dir.is_absolute().then_some(Record { phase, version, dir, old: pair("old")?, new: pair("new")?, tries })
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

    fn with_phase(&self, phase: Phase) -> Record {
        Record { phase, ..self.clone() }
    }
}

/// Why a record is not acted on.
#[derive(Debug, PartialEq)]
pub(super) enum Refused {
    /// It is not a record: whoever holds update.lock removes it.
    Unreadable,
    /// `platform::read_secret` refused it (on Windows a link or another reparse point, or a
    /// file of another user's) or could not open it. It is left as it is.
    NotOpened(String),
    /// It names another folder than the one the program that reads it runs from. It is left
    /// as it is.
    Elsewhere(PathBuf),
}

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Refused::Unreadable => write!(f, "it is not the record of an update"),
            Refused::NotOpened(why) => write!(f, "{why}"),
            Refused::Elsewhere(dir) => write!(f, "it is the record of the programs in {}", dir.display()),
        }
    }
}

/// The record at `record`, read only through `platform::read_secret`, and only when it is
/// the record of the programs in `programs`: the folder of the program that runs. The folder
/// the record names is never used for anything but that comparison, so a record put there by
/// anyone else can name no other files. None when there is no record.
pub(super) fn load(record: &Path, programs: &Path) -> Result<Option<Record>, Refused> {
    let data = match crate::platform::read_secret(record) {
        Ok(data) => data,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(Refused::NotOpened(e.to_string())),
    };
    let mut rec = Record::parse(&data).ok_or(Refused::Unreadable)?;
    let canonical = |p: &Path| std::fs::canonicalize(p).ok().map(crate::platform::strip_verbatim);
    match (canonical(&rec.dir), canonical(programs)) {
        (Some(named), Some(own)) if named == own => rec.dir = own,
        _ => return Err(Refused::Elsewhere(rec.dir)),
    }
    Ok(Some(rec))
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
    /// Writes a file in the state folder, whole (`platform::write_private`): the record, or
    /// the failed version's mark.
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

/// Why `put` did not give `from` the name.
#[derive(Debug)]
enum NotPut {
    /// The name holds what it held before.
    Kept(std::io::Error),
    /// The name holds no program: its file was renamed aside, and neither `from` nor that
    /// file could take the name after it. The record covers it, as it covers the rename.
    Emptied(String),
}

impl std::fmt::Display for NotPut {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            NotPut::Kept(e) => write!(f, "{e}"),
            NotPut::Emptied(why) => write!(f, "{why}"),
        }
    }
}

/// Gives `from` the name `target`: in one step when Windows allows it. When `target` is the
/// file of a program that runs, which Windows does not replace, that file is renamed to
/// `aside` and `from` takes the name at once. When `from` can't take it (a virus scanner
/// holds it), the file at `aside` takes its name back, so the name is left empty only when
/// that fails too (`NotPut::Emptied`).
fn put(from: &Path, target: &Path, aside: &Path, ops: &mut Ops) -> Result<(), NotPut> {
    match ops(Op::Replace(from, target)) {
        Ok(()) => Ok(()),
        Err(e) if !from.exists() || !target.exists() => Err(NotPut::Kept(e)),
        Err(_) => {
            ops(Op::Move(target, aside)).map_err(NotPut::Kept)?;
            let e = match ops(Op::Move(from, target)) {
                Ok(()) => return Ok(()),
                Err(e) => e,
            };
            match ops(Op::Move(aside, target)) {
                Ok(()) => Err(NotPut::Kept(e)),
                Err(back) => Err(NotPut::Emptied(format!("{e}, and {} could not take its name back from {} ({back})", target.display(), aside.display()))),
            }
        }
    }
}

/// Starts an update of the programs in `dir` to `version` from the two downloads (the console
/// program's, then the background run's), which passed their checks against the signed
/// release list as files with the SHA-256 `checked`. Each download is hashed again here, and
/// the record holds those hashes and the installed programs' own, never a hash from
/// elsewhere. Writes the record, keeps a checked copy of each installed program, then puts
/// the new console program in place. The background run's new program waits as
/// `<name>.new` for `finish`, which replaces it once the old one has stopped. On an error the
/// installed programs are as they were, or the record says how to make them so.
pub(super) fn begin(record: &Path, dir: &Path, version: &str, downloaded: [&Path; 2], checked: [&str; 2], ops: &mut Ops) -> Result<Record, String> {
    // An earlier update that was not finished is settled first; its record is its own. One
    // that is not a record, or is another folder's, is replaced by this one's; one that can't
    // be opened is left, and so is an update that waits for its confirmation.
    match load(record, dir) {
        Ok(Some(earlier)) => match settle(record, &earlier, ops) {
            Ok(Settled::Unconfirmed) => return Err(format!("the update to {} is not confirmed yet: {BEACON}'s background run confirms it when it next starts", earlier.version)),
            Ok(_) => {}
            Err(stuck) => return Err(format!("an earlier update is not finished: {}", stuck.why)),
        },
        Ok(None) | Err(Refused::Unreadable | Refused::Elsewhere(_)) => {}
        Err(Refused::NotOpened(why)) => return Err(format!("{} can't be used: {why}", record.display())),
    }
    let hash = |path: &Path| std::fs::read(path).map(|b| sha256_hex(&b)).map_err(|e| format!("could not read {}: {e}", path.display()));
    let mut old = [String::new(), String::new()];
    let mut new = [String::new(), String::new()];
    for i in [CONSOLE, RUNNER] {
        old[i] = hash(&dir.join(NAMES[i]))?;
        new[i] = hash(downloaded[i])?;
        if !new[i].eq_ignore_ascii_case(checked[i]) {
            return Err(format!("{} is not the file that was checked", downloaded[i].display()));
        }
    }
    let rec = Record { phase: Phase::Update, version: version.into(), dir: dir.to_path_buf(), old, new, tries: 0 };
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
    match settle(record, &rec.with_phase(Phase::PutBack), ops) {
        Ok(_) => why,
        Err(e) => format!("{why}, and the programs that were installed could not be put back yet ({}); {BEACON} puts them back when it next starts", e.why),
    }
}

/// Writes `update_result.json`, beside the record, to say that `version` did not start: the
/// timer does not try that version again (`failed_update`). It is written before anything
/// goes back, by the finisher and by a recovery alike, so a put back that is ended half-way
/// still counts.
#[cfg(any(windows, test))]
fn mark_failed(record: &Path, version: &str, ops: &mut Ops) {
    let Some(state_dir) = record.parent() else { return };
    let path = state_dir.join(super::RESULT_FILE);
    let data = super::result_json(version, &Err(format!("Version {version} did not start.")));
    if let Err(e) = ops(Op::Write(&path, &data)) {
        info!("update: could not write {}: {e}", path.display());
    }
}

/// Writes `rec` as the record, or says in the log why it could not.
#[cfg(any(windows, test))]
fn write(record: &Path, rec: &Record, ops: &mut Ops) -> bool {
    match rec.json().map(|data| ops(Op::Write(record, &data))) {
        Some(Ok(())) => true,
        Some(Err(e)) => {
            info!("update: could not write {}: {e}", record.display());
            false
        }
        None => false,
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
/// program in place, starts it and waits for it to report the new version. A finisher that
/// a recovery started for an update that was not confirmed finds the new program in place
/// already, and goes on from there. When the new version reports in, the record says so
/// (`Phase::Confirmed`) and goes, and the copies with it. When it doesn't, the version is
/// marked failed and the record says so (`Phase::DidNotStart`) before anything moves back,
/// both previous programs are put back from their copies, and the previous version is
/// started again.
#[cfg(any(windows, test))]
pub(super) fn finish(record: &Path, rec: &Record, run: &Run, ops: &mut Ops) -> Result<(), String> {
    let version = &rec.version;
    if !(run.stop)() {
        info!("update: the previous version did not stop; its program is moved aside instead");
    }
    let placed = holds(&rec.target(RUNNER), rec, RUNNER).map_err(|e| format!("Version {version} was not installed: could not read {}: {e}.", rec.target(RUNNER).display()))?;
    if placed != Holds::New {
        if let Err(e) = put(&rec.staged(RUNNER), &rec.target(RUNNER), &rec.previous(RUNNER), ops) {
            let why = undone(format!("could not install the new {}: {e}", NAMES[RUNNER]), record, rec, ops);
            (run.start)();
            return Err(format!("Version {version} was not installed: {why}."));
        }
    }
    (run.start)();
    let began = Instant::now();
    loop {
        if (run.running_version)().as_deref() == Some(version.as_str()) {
            // Said first: should the record not go now, the next start keeps the new pair.
            write(record, &rec.with_phase(Phase::Confirmed), ops);
            // The record goes before the copies: what is left after it is no longer needed.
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
    let back = rec.with_phase(Phase::DidNotStart);
    // Should this not be written, a recovery finds both new programs not confirmed and starts
    // another finisher, which puts them back in turn.
    write(record, &back, ops);
    mark_failed(record, version, ops);
    (run.stop)();
    let settled = settle(record, &back, ops);
    (run.start)();
    match settled {
        Ok(_) => Err(format!("Version {version} did not start, so the previous version was put back.")),
        Err(e) => Err(format!("Version {version} did not start, and the previous version could not be put back yet: {}. {BEACON} puts it back when it next starts.", e.why)),
    }
}

/// What `settle` made of the programs.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Settled {
    /// The finisher confirmed the new programs: they stay, and the record went.
    Confirmed,
    /// Both new programs are in place and not confirmed: nothing was changed and the record
    /// stays. Only a finisher confirms them or puts them back.
    Unconfirmed,
    /// The previous programs are in place; these names were put back.
    PutBack(Vec<&'static str>),
    /// A name holds neither version: the programs were installed again, and the record is
    /// no longer theirs. Nothing was moved.
    Dropped,
}

/// A `settle` that could not finish: why, whether the background run's program was put
/// back before it stopped (a background run that recovers is then no longer the installed
/// program), and whether its name was left with no program (`NotPut::Emptied`: a background
/// run that recovers then runs on under its file's other name, from which it can't recover
/// again). The record stays, and says what is left.
#[derive(Debug, PartialEq)]
pub(super) struct Stuck {
    pub why: String,
    pub runner_back: bool,
    pub runner_gone: bool,
}

/// Makes the two names a pair, by what they hold now, and removes the record once they are.
/// Both new: they stay once confirmed, and wait for a finisher while not. Otherwise the
/// previous programs come back from their checked copies, the background run's first: the
/// logon task starts it, and the console program, which the user can run, finishes what is
/// left. Each step can be done again: a settle that is ended half-way is finished by the
/// next. The copies stay until both programs are back. On an error the record stays.
pub(super) fn settle(record: &Path, rec: &Record, ops: &mut Ops) -> Result<Settled, Stuck> {
    let read = |i: usize| holds(&rec.target(i), rec, i).map_err(|e| Stuck { why: format!("could not read {}: {e}", rec.target(i).display()), runner_back: false, runner_gone: false });
    let now = [read(CONSOLE)?, read(RUNNER)?];
    let done = |ops: &mut Ops, settled: Settled, runner_back: bool| ops(Op::Remove(record)).map(|()| settled).map_err(|e| Stuck { why: format!("could not remove {}: {e}", record.display()), runner_back, runner_gone: false });
    if now.contains(&Holds::Other) {
        return done(ops, Settled::Dropped, false);
    }
    if now == [Holds::New, Holds::New] {
        match rec.phase {
            Phase::Update => return Ok(Settled::Unconfirmed),
            Phase::Confirmed => return done(ops, Settled::Confirmed, false),
            Phase::PutBack | Phase::DidNotStart => {}
        }
    }
    let mut back = vec![];
    for i in [RUNNER, CONSOLE] {
        if now[i] == Holds::Old {
            continue;
        }
        let runner_back = back.contains(&NAMES[RUNNER]);
        let stuck = |why: String| Stuck { why, runner_back, runner_gone: false };
        let previous = rec.previous(i);
        if holds(&previous, rec, i).ok() != Some(Holds::Old) {
            return Err(stuck(format!("{} is not the previous {}", previous.display(), NAMES[i])));
        }
        copy_checked(&previous, &rec.restore(i), rec, i, ops).map_err(stuck)?;
        if let Err(e) = put(&rec.restore(i), &rec.target(i), &rec.failed(i), ops) {
            let runner_gone = i == RUNNER && matches!(e, NotPut::Emptied(_));
            return Err(Stuck { runner_gone, ..stuck(format!("could not put back {}: {e}", rec.target(i).display())) });
        }
        back.push(NAMES[i]);
    }
    let runner_back = back.contains(&NAMES[RUNNER]);
    done(ops, Settled::PutBack(back), runner_back)
}

/// Who recovers, and what it may do.
#[cfg(any(windows, test))]
pub enum Role<'a> {
    /// A command of the console program. It reports an update that is not confirmed, and one
    /// that is, and leaves it as it is. It puts the previous programs back only while no
    /// background run runs (`runner_runs`) or when the background run's program stays as it
    /// is: a background run whose program another process put back would go on as a program
    /// that is no longer installed. The background run, as it starts or while it runs, does
    /// what is left.
    Console { runner_runs: &'a dyn Fn() -> bool },
    /// The background run, as it starts or while it runs. It starts a new finisher
    /// (`finisher`, given the version) for an update that is not confirmed, up to `MAX_TRIES`
    /// times, and puts the previous programs back otherwise, or when that finisher can't be
    /// started.
    Runner { finisher: &'a dyn Fn(&str) -> Result<(), String> },
}

/// What the process that recovered does next.
#[cfg(any(windows, test))]
#[derive(Debug, PartialEq)]
pub enum Next {
    /// It goes on.
    Go,
    /// A new finisher confirms the update or puts it back; it stops the background run first.
    /// A background run that is starting ends here, and the finisher starts it again.
    Resumed,
    /// The background run's program was put back, and this background run, which ran from
    /// it, is no longer the installed program: it starts this one, with its own arguments,
    /// and ends; when that can't be started it ends with an error, so that Task Scheduler
    /// starts the installed one. What could not be put back yet is put back by that one.
    Restart(PathBuf),
    /// This background run's program was renamed aside to put the previous one back, and
    /// neither could take the name after it: the name holds no program, and this background
    /// run runs on from a file whose name no recovery acts from. It does not go on: it ends
    /// with an error, so that the logon task tries again, and the next start of either
    /// program, or any command of the console program, puts the previous one back from its
    /// copy.
    Displaced,
}

/// What `recover_at` did.
#[cfg(any(windows, test))]
#[derive(Debug, PartialEq)]
pub struct Recovered {
    /// One line for the log.
    pub message: String,
    pub next: Next,
}

/// Run first by every Beacon on Windows, either program and any command but the update's own
/// finisher, and again by the background run while it runs (`Updater::clear_leftovers`):
/// when an update's record is in `state_dir` and no update runs (`update.lock`), that update
/// was ended half-way, and its programs are made a pair. `programs` is the folder of the
/// program that runs: the record has to name it (`load`). The state folder is checked
/// (`platform::create_state_dir`) before anything in it is read. Only a look at the folder
/// when there is no record.
#[cfg(any(windows, test))]
pub fn recover_at(state_dir: &Path, programs: &Path, role: Role, ops: &mut Ops) -> Option<Recovered> {
    let path = state_dir.join(RECORD_FILE);
    std::fs::symlink_metadata(&path).ok()?;
    let say = |message: String| Some(Recovered { message, next: Next::Go });
    if let Err(e) = crate::platform::create_state_dir(state_dir) {
        return say(format!("update: did not look at {}: the state folder can't be used: {e}", path.display()));
    }
    let lock = super::UpdateLock::acquire(state_dir, crate::platform::process_alive).ok()?;
    let rec = match load(&path, programs) {
        Ok(Some(rec)) => rec,
        Ok(None) => return None,
        Err(Refused::Unreadable) => {
            let removed = gone(std::fs::remove_file(&path)).is_ok();
            return say(format!("update: removed a record of an update that it could not read{}", if removed { "" } else { ", or tried to" }));
        }
        Err(Refused::NotOpened(why)) => return say(format!("update: did not use {}, and changed nothing: {why}", path.display())),
        Err(Refused::Elsewhere(dir)) => {
            return say(format!("update: did not use {}, and changed nothing: it is the record of the programs in {}, not of these in {}", path.display(), dir.display(), programs.display()));
        }
    };
    let version = rec.version.clone();
    let read = |i: usize| holds(&rec.target(i), &rec, i);
    let now = match (read(CONSOLE), read(RUNNER)) {
        (Ok(console), Ok(runner)) => [console, runner],
        (Err(e), _) | (_, Err(e)) => return say(format!("update: could not look at the programs of the update to {version} yet: {e}")),
    };
    let both_new = now == [Holds::New, Holds::New];
    let unconfirmed = both_new && rec.phase == Phase::Update;
    let confirmed = both_new && rec.phase == Phase::Confirmed;
    match role {
        Role::Console { runner_runs } => {
            if unconfirmed {
                return say(format!("update: the update to {version} is not confirmed yet; {BEACON}'s background run confirms it when it next starts"));
            }
            if confirmed {
                return say(format!("update: the update to {version} was confirmed; {BEACON}'s background run removes what it left"));
            }
            let runner_changes = !now.contains(&Holds::Other) && now[RUNNER] != Holds::Old;
            if runner_changes && runner_runs() {
                return say(format!("update: the update to {version} was ended half-way; {BEACON}'s background run, which runs, puts the previous version back"));
            }
            Some(put_back_now(&path, rec, false, ops))
        }
        Role::Runner { finisher } => {
            if !unconfirmed {
                return Some(put_back_now(&path, rec, true, ops));
            }
            let why = if rec.tries < MAX_TRIES {
                let tried = Record { tries: rec.tries + 1, ..rec.clone() };
                write(&path, &tried, ops);
                match finisher(&version) {
                    Ok(()) => {
                        // The lock is the finisher's from here (`UpdateLock::adopt`), and it may
                        // have taken it over already: it is left for it, as an update leaves
                        // it, never removed under it.
                        lock.hand_over();
                        let message = format!("update: the update to {version} was not confirmed; started a finisher to confirm it or put it back (try {} of {MAX_TRIES})", tried.tries);
                        return Some(Recovered { message, next: Next::Resumed });
                    }
                    Err(e) => e,
                }
            } else {
                format!("{MAX_TRIES} finishers did not confirm it")
            };
            let failed = rec.with_phase(Phase::DidNotStart);
            write(&path, &failed, ops);
            let mut recovered = put_back_now(&path, failed, true, ops);
            recovered.message = format!("{} ({why})", recovered.message);
            Some(recovered)
        }
    }
}

/// How the background run recovers as it starts (`recover`, the background run's
/// `recover_at`), before it runs. When that started a finisher (`Next::Resumed`), the
/// background run ends only once the finisher has taken update.lock over, waiting up to
/// `wait` (`UpdateLock::taken_over_within`): a finisher that ended before it did, or never
/// ran, would otherwise leave no Beacon running until something starts the background run
/// again, the next logon when it starts from the Run entry. Its lock is taken back, `note`
/// says so, and the background run recovers again: the record counts the finishers, so after
/// `MAX_TRIES` of them the previous programs are put back. Should the record not count them
/// (it can't be written), the background run goes on after as many rounds (`Next::Go`).
#[cfg(any(windows, test))]
pub fn recover_starting(state_dir: &Path, recover: &mut dyn FnMut() -> Option<Recovered>, note: &dyn Fn(String), wait: Duration, poll: Duration) -> Option<Next> {
    for _ in 0..=MAX_TRIES {
        let next = recover()?.next;
        if next != Next::Resumed || super::UpdateLock::taken_over_within(state_dir, wait, poll) {
            return Some(next);
        }
        note(format!("update: the finisher did not take the update over within {} s; took update.lock back", wait.as_secs()));
    }
    note("update: no finisher took the update over; this background run goes on, and tries again later".into());
    Some(Next::Go)
}

/// Settles `rec` now, under update.lock, after the record says what goes on: a put back
/// starts with its phase in the record, and a version that did not start is marked failed
/// first (`mark_failed`). `runner` when the background run recovers: `Next::Restart` once
/// its own program was put back, even when the rest could not be.
#[cfg(any(windows, test))]
fn put_back_now(path: &Path, rec: Record, runner: bool, ops: &mut Ops) -> Recovered {
    let version = rec.version.clone();
    // Programs installed again since: the record is no longer theirs, and says nothing.
    let theirs = [CONSOLE, RUNNER].iter().all(|&i| holds(&rec.target(i), &rec, i).is_ok_and(|h| h != Holds::Other));
    let rec = if rec.phase == Phase::Update && theirs {
        let back = rec.with_phase(Phase::PutBack);
        write(path, &back, ops);
        back
    } else {
        rec
    };
    if rec.phase == Phase::DidNotStart && theirs {
        mark_failed(path, &version, ops);
    }
    let restart = |runner_back: bool| if runner && runner_back { Next::Restart(rec.target(RUNNER)) } else { Next::Go };
    let (message, next) = match settle(path, &rec, ops) {
        Ok(Settled::Confirmed) => (format!("update: finished the update to {version}, which its finisher had confirmed"), Next::Go),
        // Not reached: an update that is not confirmed is a finisher's.
        Ok(Settled::Unconfirmed) => (format!("update: the update to {version} is not confirmed yet"), Next::Go),
        Ok(Settled::PutBack(names)) if names.is_empty() => (format!("update: the update to {version} was ended before it changed the programs"), Next::Go),
        Ok(Settled::PutBack(names)) => {
            let next = restart(names.contains(&WINDOWS_RUNNER));
            (format!("update: the update to {version} was ended half-way; put the previous {} back", names.join(" and ")), next)
        }
        Ok(Settled::Dropped) => (format!("update: the programs were installed again after the update to {version} was ended; its record was removed"), Next::Go),
        Err(stuck) if runner && stuck.runner_gone => {
            (format!("update: the update to {version} was ended half-way, and its programs could not be made a pair yet: {}; this background run ends, and the next start puts the previous {WINDOWS_RUNNER} back", stuck.why), Next::Displaced)
        }
        Err(stuck) => {
            let next = restart(stuck.runner_back);
            (format!("update: the update to {version} was ended half-way, and its programs could not be made a pair yet: {}; tried again later", stuck.why), next)
        }
    };
    Recovered { message, next }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::update::{failed_update, UpdateLock};
    use std::cell::{Cell, RefCell};

    const OLD: (&str, &str) = ("old console", "old runner");
    const NEW: (&str, &str) = ("new console", "new runner");

    fn sha(s: &str) -> String {
        sha256_hex(s.as_bytes())
    }

    fn ms(n: u64) -> Duration {
        Duration::from_millis(n)
    }

    /// A folder with `programs` and `state` in it, by its canonical path: the record's folder
    /// is compared with the programs' as the system names them.
    fn temp(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("pair-{tag}-{}-{}", std::process::id(), crate::util::now()));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(p.join("programs")).unwrap();
        std::fs::create_dir_all(p.join("state")).unwrap();
        crate::platform::strip_verbatim(std::fs::canonicalize(p).unwrap())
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

    fn record_in(dir: &Path) -> Option<Record> {
        load(&dir.join("state").join(RECORD_FILE), &dir.join("programs")).ok().flatten()
    }

    /// A console command, while no background run runs.
    fn command(dir: &Path) -> Option<Recovered> {
        recover_at(&dir.join("state"), &dir.join("programs"), Role::Console { runner_runs: &|| false }, &mut on_disk)
    }

    /// The background run as it starts. When it starts a finisher, that finisher runs next,
    /// with a new version that reports in when `starts`.
    fn next_start(dir: &Path, starts: bool) -> Option<Recovered> {
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let asked = RefCell::new(None);
        let finisher = |version: &str| {
            *asked.borrow_mut() = Some(version.to_string());
            Ok(())
        };
        let recovered = recover_at(&state, &programs, Role::Runner { finisher: &finisher }, &mut on_disk);
        if let Some(version) = asked.take() {
            assert_eq!(recovered.as_ref().map(|r| &r.next), Some(&Next::Resumed));
            let record = state.join(RECORD_FILE);
            let rec = load(&record, &programs).unwrap().unwrap();
            assert_eq!(rec.version, version);
            let runner = programs.join(WINDOWS_RUNNER);
            let reports = || (starts && read(&runner) == NEW.1).then(|| version.clone());
            let run = Run { stop: &|| true, start: &|| true, running_version: &reports, wait: ms(20), poll: ms(2) };
            // The finisher takes the lock over, and lets go of it when it is done.
            let lock = UpdateLock::adopt(&state);
            let _ = finish(&record, &rec, &run, &mut on_disk);
            drop(lock);
        }
        recovered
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

    /// `begin` on the disk itself, from the old pair to the new.
    fn begun(dir: &Path) -> Record {
        let (programs, downloads) = setup(dir);
        begin(&dir.join("state").join(RECORD_FILE), &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha(NEW.0), &sha(NEW.1)], &mut on_disk).unwrap()
    }

    /// A finisher that put the new background run in place and started it, and was ended
    /// before the new version reported in: both new programs are in place, not confirmed.
    fn unconfirmed(dir: &Path) -> Record {
        let rec = begun(dir);
        on_disk(Op::Replace(&rec.staged(RUNNER), &rec.target(RUNNER))).unwrap();
        assert_eq!(pair(&dir.join("programs")), owned(NEW));
        rec
    }

    /// How an update ends when nothing ends it early.
    #[derive(Clone, Copy, Debug)]
    enum Flow {
        /// The background run updates: it runs, and its finisher is the new console program.
        Background { starts: bool },
        /// `rex-duo-helper update`: the console program runs too, from its installed name.
        CommandLine { starts: bool },
    }

    impl Flow {
        fn starts(self) -> bool {
            match self {
                Flow::Background { starts } | Flow::CommandLine { starts } => starts,
            }
        }
    }

    /// Runs an update in `dir` that the `crash_at`th step on the disk ends. Gives back the
    /// number of steps it took and the simulated disk, for what runs next.
    fn update(dir: &Path, crash_at: usize, flow: Flow) -> (usize, Sim) {
        let (programs, downloads) = setup(dir);
        let record = dir.join("state").join(RECORD_FILE);
        let (console, runner) = (programs.join(WINDOWS_CONSOLE), programs.join(WINDOWS_RUNNER));
        let running = match flow {
            Flow::Background { .. } => vec![runner.clone()],
            Flow::CommandLine { .. } => vec![console.clone(), runner.clone()],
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
            let version = || (flow.starts() && !sim.ended() && read(&runner) == NEW.1).then(|| "0.8.1".to_string());
            let run = Run { stop: &|| sim.stop(), start: &start, running_version: &version, wait: ms(20), poll: ms(2) };
            let _ = finish(&record, &rec, &run, &mut ops);
        }
        drop(ops);
        (sim.calls.get(), sim)
    }

    /// Ends an update at each of its steps in turn, then lets the next background run start,
    /// as it does at logon, and the finisher it may start run: the two names hold a pair every
    /// time, of the old version or the new, and the record is gone.
    fn every_step_ends_in_a_pair(flow: Flow, done: (&str, &str)) {
        let dir = temp("steps");
        let (steps, _) = update(&dir, usize::MAX, flow);
        assert_eq!(pair(&dir.join("programs")), owned(done), "{flow:?} with nothing ended");
        assert!(!dir.join("state").join(RECORD_FILE).exists());
        assert!(steps >= 8, "{flow:?}: {steps}");
        std::fs::remove_dir_all(&dir).unwrap();
        let mut resumed = 0;
        for k in 1..=steps {
            let dir = temp("step");
            let programs = dir.join("programs");
            update(&dir, k, flow);
            // Everything ended (a logoff), then the next background run starts.
            let recovered = next_start(&dir, flow.starts());
            let now = pair(&programs);
            assert!(now == owned(OLD) || now == owned(NEW), "{flow:?}, ended at step {k}: {now:?} ({recovered:?})");
            assert!(!dir.join("state").join(RECORD_FILE).exists(), "{flow:?}, ended at step {k}: {recovered:?}");
            assert!(!dir.join("state").join("update.lock").exists());
            match recovered.map(|r| r.next) {
                // The background run's program went back while it ran from it: it starts the
                // installed one.
                Some(Next::Restart(runner)) => {
                    assert_eq!(runner, programs.join(WINDOWS_RUNNER));
                    assert_eq!(now, owned(OLD));
                }
                // Both new were in place, not confirmed: the new finisher decided.
                Some(Next::Resumed) => {
                    resumed += 1;
                    assert_eq!(now, if flow.starts() { owned(NEW) } else { owned(OLD) }, "{flow:?}, ended at step {k}");
                }
                _ => {}
            }
            std::fs::remove_dir_all(&dir).unwrap();
        }
        assert!(resumed > 0, "{flow:?}: some step leaves the update not confirmed");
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
        // what is left, and both copies are kept until both programs are back. The version
        // counts as failed already.
        assert_eq!(pair(&programs), (NEW.0.into(), OLD.1.into()));
        assert_eq!(record_in(&dir).map(|r| r.phase), Some(Phase::DidNotStart));
        assert_eq!((read(&rec.previous(CONSOLE)), read(&rec.previous(RUNNER))), owned(OLD));
        assert_eq!(failed_update(&state, "0.8.0"), Some("0.8.1".into()));
        // While an update still holds the lock nothing is touched.
        let lock = UpdateLock::acquire(&state, |_| true).unwrap();
        assert_eq!(command(&dir), None);
        drop(lock);
        // The next command finishes it: a pair, the record gone. The background run's program
        // is as it was, so nothing restarts.
        let recovered = command(&dir).unwrap();
        assert_eq!(recovered.next, Next::Go);
        assert!(recovered.message.contains("rex-duo-helper.exe"), "{}", recovered.message);
        assert_eq!(pair(&programs), owned(OLD));
        assert!(!record.exists());
        assert_eq!(command(&dir), None, "once is enough");
        assert_eq!(failed_update(&state, "0.8.0"), Some("0.8.1".into()));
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
            let Some(rec) = record_in(&dir) else {
                std::fs::remove_dir_all(&dir).unwrap();
                continue;
            };
            // The recovery itself is ended at each of its steps, then the next one runs, with
            // the console program running from its name (the user ran a command), and then
            // the background run's, whose finisher can't be started: no new version reports in.
            let mut k = 1;
            loop {
                let sim = Sim::new(k, &[rec.target(CONSOLE)]);
                let finished = settle(&state.join(RECORD_FILE), &rec, &mut sim.ops()).is_ok();
                let by_command = command(&dir);
                let by_run = recover_at(&state, &dir.join("programs"), Role::Runner { finisher: &|_| Err("not here".into()) }, &mut on_disk);
                let names = pair(&rec.dir);
                assert!(names == owned(OLD) || names == owned(NEW), "update ended at {end}, recovery at {k}: {names:?} {by_command:?} {by_run:?}");
                assert!(!state.join(RECORD_FILE).exists(), "update ended at {end}, recovery at {k}: {by_command:?} {by_run:?}");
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
    fn an_update_that_was_not_confirmed_waits_for_a_finisher_that_confirms_it_or_puts_it_back() {
        let dir = temp("unconfirmed");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let record = state.join(RECORD_FILE);
        let rec = unconfirmed(&dir);
        // A command says so and changes nothing: the copies the update would go back to stay.
        let said = command(&dir).unwrap();
        assert_eq!(said.next, Next::Go);
        assert!(said.message.contains("not confirmed yet"), "{}", said.message);
        assert_eq!(record_in(&dir), Some(rec.clone()));
        assert_eq!((read(&rec.previous(CONSOLE)), read(&rec.previous(RUNNER))), owned(OLD));
        // Nor does another update go ahead over it.
        let (_, downloads) = setup_downloads(&programs);
        let e = begin(&record, &programs, "0.8.2", [&downloads[0], &downloads[1]], [&sha("c2"), &sha("r2")], &mut on_disk).unwrap_err();
        assert!(e.contains("not confirmed yet"), "{e}");
        assert_eq!(record_in(&dir), Some(rec.clone()));
        // The background run, as it starts, starts a finisher and ends; the finisher stops
        // whatever runs, starts the background run again and waits for it.
        let asked = RefCell::new(vec![]);
        let finisher = |v: &str| {
            asked.borrow_mut().push(v.to_string());
            Ok(())
        };
        let resumed = recover_at(&state, &programs, Role::Runner { finisher: &finisher }, &mut on_disk).unwrap();
        assert_eq!(resumed.next, Next::Resumed);
        assert_eq!(*asked.borrow(), ["0.8.1"]);
        let rec = record_in(&dir).unwrap();
        assert_eq!((rec.phase, rec.tries), (Phase::Update, 1));
        // The lock is left for the finisher, which takes it over.
        let lock = state.join("update.lock");
        assert_eq!(read(&lock), std::process::id().to_string(), "handed over, not removed");
        let adopted = UpdateLock::adopt(&state);
        // It does not report in: the version counts as failed and both go back.
        let starts = Cell::new(0);
        let run = Run {
            stop: &|| true,
            start: &|| {
                starts.set(starts.get() + 1);
                true
            },
            running_version: &|| None,
            wait: ms(10),
            poll: ms(2),
        };
        let e = finish(&record, &rec, &run, &mut on_disk).unwrap_err();
        assert!(e.contains("did not start"), "{e}");
        assert_eq!(starts.get(), 2, "once into the new version, once back into the old");
        drop(adopted);
        assert!(!lock.exists());
        assert_eq!(pair(&programs), owned(OLD));
        assert!(!record.exists());
        assert_eq!(failed_update(&state, "0.8.0"), Some("0.8.1".into()));
        std::fs::remove_dir_all(&dir).unwrap();

        // It reports in: confirmed, the record goes and only then the copies.
        let dir = temp("confirmed");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let record = state.join(RECORD_FILE);
        unconfirmed(&dir);
        recover_at(&state, &programs, Role::Runner { finisher: &|_| Ok(()) }, &mut on_disk).unwrap();
        let rec = record_in(&dir).unwrap();
        let run = Run { stop: &|| true, start: &|| true, running_version: &|| Some("0.8.1".into()), wait: ms(10), poll: ms(2) };
        finish(&record, &rec, &run, &mut on_disk).unwrap();
        assert_eq!(pair(&programs), owned(NEW));
        assert!(!record.exists());
        assert!(Place::WindowsPrograms(programs.join(WINDOWS_CONSOLE)).windows_leftovers().is_empty());
        // A confirmation whose record could not go yet: the next start keeps the new pair.
        std::fs::remove_dir_all(&dir).unwrap();
        let dir = temp("confirmed-left");
        let rec = unconfirmed(&dir);
        let record = dir.join("state").join(RECORD_FILE);
        on_disk(Op::Write(&record, &rec.with_phase(Phase::Confirmed).json().unwrap())).unwrap();
        assert!(command(&dir).unwrap().message.contains("was confirmed"));
        assert!(record.exists(), "a command leaves it to the background run");
        let r = next_start(&dir, false).unwrap();
        assert_eq!(r.next, Next::Go);
        assert!(r.message.contains("confirmed"), "{}", r.message);
        assert_eq!(pair(&dir.join("programs")), owned(NEW));
        assert!(!record.exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Downloads of another version beside the programs.
    fn setup_downloads(programs: &Path) -> ((), [PathBuf; 2]) {
        let downloads = [programs.join(".c2.download"), programs.join(".r2.download")];
        std::fs::write(&downloads[0], "c2").unwrap();
        std::fs::write(&downloads[1], "r2").unwrap();
        ((), downloads)
    }

    #[test]
    fn a_finisher_that_never_confirms_puts_the_previous_version_back_after_three_tries() {
        for (tries, start) in [(MAX_TRIES, Ok(())), (0, Err("the new console program did not start".to_string()))] {
            let dir = temp("tries");
            let (state, programs) = (dir.join("state"), dir.join("programs"));
            let rec = unconfirmed(&dir);
            on_disk(Op::Write(&state.join(RECORD_FILE), &Record { tries, ..rec.clone() }.json().unwrap())).unwrap();
            let asked = Cell::new(false);
            let finisher = |_: &str| {
                asked.set(true);
                start.clone()
            };
            let r = recover_at(&state, &programs, Role::Runner { finisher: &finisher }, &mut on_disk).unwrap();
            assert_eq!(asked.get(), tries < MAX_TRIES);
            // It put its own program back: it starts the installed one and ends.
            assert_eq!(r.next, Next::Restart(programs.join(WINDOWS_RUNNER)), "{}", r.message);
            assert_eq!(pair(&programs), owned(OLD));
            assert!(!state.join(RECORD_FILE).exists());
            assert_eq!(failed_update(&state, "0.8.0"), Some("0.8.1".into()), "{}", r.message);
            assert!(!state.join("update.lock").exists(), "no finisher took the lock");
            std::fs::remove_dir_all(&dir).unwrap();
        }
    }

    /// The background run as it starts (`recover_starting`), with `finisher` and `ops`, and a
    /// short wait for the finisher to take the lock over. Gives back what it said besides.
    fn starting(dir: &Path, finisher: &dyn Fn(&str) -> Result<(), String>, ops: &mut Ops) -> (Option<Next>, Vec<String>) {
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let notes = RefCell::new(vec![]);
        let mut recover = || recover_at(&state, &programs, Role::Runner { finisher }, ops);
        let next = recover_starting(&state, &mut recover, &|m| notes.borrow_mut().push(m), ms(60), ms(5));
        (next, notes.into_inner())
    }

    #[test]
    fn a_starting_background_run_ends_only_once_its_finisher_took_the_lock_over() {
        // The first finisher ends before it takes update.lock over; the second takes it.
        let dir = temp("took-over");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let lock = state.join("update.lock");
        unconfirmed(&dir);
        let started = Cell::new(0);
        let finisher = |_: &str| {
            started.set(started.get() + 1);
            if started.get() == 2 {
                std::fs::write(&lock, "4242").unwrap();
            }
            Ok(())
        };
        let (next, notes) = starting(&dir, &finisher, &mut on_disk);
        assert_eq!(next, Some(Next::Resumed));
        assert_eq!(started.get(), 2);
        assert_eq!(notes.len(), 1, "{notes:?}");
        assert!(notes[0].contains("took update.lock back"), "{notes:?}");
        assert_eq!(read(&lock), "4242", "the finisher's lock stays");
        assert_eq!(record_in(&dir).map(|r| r.tries), Some(2));
        assert_eq!(pair(&programs), owned(NEW));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_starting_background_run_whose_finishers_never_take_the_lock_over_puts_the_previous_version_back() {
        // Each finisher ends before it takes update.lock over: after three, the background
        // run puts its own program back, and starts the installed one instead of ending.
        let dir = temp("never-took-over");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        unconfirmed(&dir);
        let started = Cell::new(0);
        let finisher = |_: &str| {
            started.set(started.get() + 1);
            Ok(())
        };
        let (next, notes) = starting(&dir, &finisher, &mut on_disk);
        assert_eq!(next, Some(Next::Restart(programs.join(WINDOWS_RUNNER))), "{notes:?}");
        assert_eq!(started.get(), MAX_TRIES);
        assert_eq!(notes.len(), MAX_TRIES as usize, "{notes:?}");
        assert_eq!(pair(&programs), owned(OLD));
        assert!(!state.join(RECORD_FILE).exists());
        assert!(!state.join("update.lock").exists());
        assert_eq!(failed_update(&state, "0.8.0"), Some("0.8.1".into()));
        std::fs::remove_dir_all(&dir).unwrap();

        // A record that can't be written does not count the finishers: the background run
        // goes on after as many rounds, and runs.
        let dir = temp("uncounted");
        let state = dir.join("state");
        let record = state.join(RECORD_FILE);
        unconfirmed(&dir);
        started.set(0);
        let mut ops = |op: Op| match op {
            Op::Write(path, _) if path == record => Err(std::io::Error::other("held for the test")),
            op => on_disk(op),
        };
        let (next, notes) = starting(&dir, &finisher, &mut ops);
        assert_eq!(next, Some(Next::Go), "{notes:?}");
        assert_eq!(started.get(), MAX_TRIES + 1);
        assert!(notes.last().is_some_and(|n| n.contains("goes on")), "{notes:?}");
        assert!(!state.join("update.lock").exists());
        assert_eq!(record_in(&dir).map(|r| r.tries), Some(0));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_finisher_that_takes_the_lock_over_before_it_is_said_to_have_started_keeps_it() {
        // Started through WMI, the finisher may run, and take update.lock over, before the
        // call that started it returns. The lock is then the finisher's: the background run
        // that started it leaves it, and the next one to start (the one the finisher starts)
        // finds an update that runs and starts no second finisher.
        let dir = temp("adopted");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let lock = state.join("update.lock");
        unconfirmed(&dir);
        let finisher_pid = "4242";
        let finisher = |_: &str| {
            std::fs::write(&lock, finisher_pid).unwrap();
            Ok(())
        };
        let r = recover_at(&state, &programs, Role::Runner { finisher: &finisher }, &mut on_disk).unwrap();
        assert_eq!(r.next, Next::Resumed, "{}", r.message);
        assert_eq!(read(&lock), finisher_pid, "the finisher's lock stays");
        // While the finisher runs, the background run it starts again leaves the update to it.
        let none = |_: &str| -> Result<(), String> { panic!("a second finisher") };
        let running = |pid: u64| pid == 4242;
        assert!(UpdateLock::busy(&state, running));
        assert!(UpdateLock::acquire(&state, running).is_err());
        assert_eq!(record_in(&dir).map(|r| r.tries), Some(1));
        // `recover_at` asks whether the process is alive itself: here, with this process's id.
        std::fs::write(&lock, std::process::id().to_string()).unwrap();
        assert_eq!(recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut on_disk), None);
        assert_eq!(record_in(&dir).map(|r| r.tries), Some(1));
        assert_eq!(pair(&programs), owned(NEW));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_background_run_whose_program_was_put_back_does_not_go_on() {
        // A finisher that was ended after it said the version did not start, before anything
        // moved; a scanner holds the console program's file through the first recovery.
        let dir = temp("partial");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let record = state.join(RECORD_FILE);
        let rec = unconfirmed(&dir);
        on_disk(Op::Write(&record, &rec.with_phase(Phase::DidNotStart).json().unwrap())).unwrap();
        // A command while the background run runs leaves the background run's program to it.
        let r = recover_at(&state, &programs, Role::Console { runner_runs: &|| true }, &mut on_disk).unwrap();
        assert!(r.message.contains("background run, which runs"), "{}", r.message);
        assert_eq!(pair(&programs), owned(NEW));
        // The background run that runs, from the new program: its program goes back, the
        // console program can't. It does not go on: it starts the installed program and ends.
        let runner = programs.join(WINDOWS_RUNNER);
        let sim = Sim::new(usize::MAX, std::slice::from_ref(&runner));
        *sim.stuck.borrow_mut() = Some(programs.join(WINDOWS_CONSOLE));
        let none = |_: &str| -> Result<(), String> { panic!("no finisher for a version that did not start") };
        let r = recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut sim.ops()).unwrap();
        assert_eq!(r.next, Next::Restart(runner.clone()), "{}", r.message);
        assert!(r.message.contains("could not be made a pair yet"), "{}", r.message);
        assert_eq!(pair(&programs), (NEW.0.into(), OLD.1.into()));
        assert_eq!(*sim.running.borrow(), [programs.join(format!("rex-duo-helperw.exe.failed-{}", std::process::id()))], "it runs on aside until it ends");
        // What is left is in the record, and the version counts as failed.
        assert_eq!(record_in(&dir).map(|r| r.phase), Some(Phase::DidNotStart));
        assert_eq!(failed_update(&state, "0.8.0"), Some("0.8.1".into()));
        // The installed program it started: the file is still held, so it goes on as the
        // installed program and tries again later.
        let r = recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut sim.ops()).unwrap();
        assert_eq!(r.next, Next::Go, "{}", r.message);
        assert!(record.exists());
        // Let go of: done, a pair, nothing restarts.
        *sim.stuck.borrow_mut() = None;
        let r = recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut sim.ops()).unwrap();
        assert_eq!(r.next, Next::Go, "{}", r.message);
        assert_eq!(pair(&programs), owned(OLD));
        assert!(!record.exists());
        std::fs::remove_dir_all(&dir).unwrap();

        // The background run's own program can't go back: it is still the installed program,
        // goes on, and tries again later.
        let dir = temp("partial-runner");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let rec = unconfirmed(&dir);
        on_disk(Op::Write(&state.join(RECORD_FILE), &rec.with_phase(Phase::DidNotStart).json().unwrap())).unwrap();
        let sim = Sim::new(usize::MAX, &[]);
        *sim.stuck.borrow_mut() = Some(rec.restore(RUNNER));
        let r = recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut sim.ops()).unwrap();
        assert_eq!(r.next, Next::Go, "{}", r.message);
        assert_eq!(pair(&programs), owned(NEW));
        assert!(state.join(RECORD_FILE).exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_version_that_did_not_start_stays_failed_however_its_put_back_is_ended() {
        let dir = temp("mark");
        let (steps, _) = update(&dir, usize::MAX, Flow::Background { starts: false });
        std::fs::remove_dir_all(&dir).unwrap();
        let mut put_back = 0;
        for k in 1..=steps {
            let dir = temp("marks");
            let state = dir.join("state");
            update(&dir, k, Flow::Background { starts: false });
            if record_in(&dir).map(|r| r.phase) != Some(Phase::DidNotStart) {
                std::fs::remove_dir_all(&dir).unwrap();
                continue;
            }
            put_back += 1;
            // The next background run finishes the put back, and the version still counts as
            // failed, so the timer does not install it again.
            next_start(&dir, false);
            assert_eq!(pair(&dir.join("programs")), owned(OLD), "ended at {k}");
            assert_eq!(failed_update(&state, "0.8.0"), Some("0.8.1".into()), "ended at {k}");
            std::fs::remove_dir_all(&dir).unwrap();
        }
        // Ended before the mark was written, and after, at each step of the put back.
        assert!(put_back >= 4, "{put_back}");
    }

    #[test]
    fn a_name_is_left_empty_only_when_neither_file_can_take_it() {
        // `put` over the file of a program that runs: the replace is refused, the file is
        // renamed aside, the new one takes the name, and when it can't, the one aside takes
        // it back. Each move fails in turn.
        for fails in [vec![1], vec![1, 2], vec![1, 3], vec![1, 3, 4]] {
            let dir = temp("put");
            let p = dir.join("programs");
            let (from, target, aside) = (p.join("x.restore"), p.join("x.exe"), p.join("x.exe.failed-1"));
            std::fs::write(&from, "previous").unwrap();
            std::fs::write(&target, "runs").unwrap();
            let calls = Cell::new(0);
            let mut ops = |op: Op| {
                calls.set(calls.get() + 1);
                if fails.contains(&calls.get()) {
                    return Err(std::io::Error::other("held for the test"));
                }
                on_disk(op)
            };
            let r = put(&from, &target, &aside, &mut ops);
            let now = (read(&from), read(&target), read(&aside));
            let missing = || "(missing)".to_string();
            match fails.as_slice() {
                [1] => {
                    assert!(r.is_ok());
                    assert_eq!(now, (missing(), "previous".into(), "runs".into()));
                }
                [1, 2] | [1, 3] => {
                    assert!(matches!(r, Err(NotPut::Kept(_))), "{fails:?}: {r:?}");
                    assert_eq!(now, ("previous".into(), "runs".into(), missing()), "{fails:?}");
                }
                _ => {
                    let e = r.unwrap_err();
                    assert!(matches!(e, NotPut::Emptied(_)) && e.to_string().contains("could not take its name back"), "{e}");
                    assert_eq!(now, ("previous".into(), missing(), "runs".into()));
                }
            }
            std::fs::remove_dir_all(&dir).unwrap();
        }
    }

    #[test]
    fn a_background_run_whose_name_was_left_empty_ends_with_an_error() {
        // A finisher that was ended after it said the version did not start. The background
        // run, from the new program, puts the previous one back: its own file is renamed aside
        // and a scanner holds `.restore` without delete sharing, so the previous program can't
        // take the name.
        let none = |_: &str| -> Result<(), String> { panic!("no finisher for a version that did not start") };
        let dir = temp("held-restore");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let record = state.join(RECORD_FILE);
        let rec = unconfirmed(&dir);
        on_disk(Op::Write(&record, &rec.with_phase(Phase::DidNotStart).json().unwrap())).unwrap();
        let runner = programs.join(WINDOWS_RUNNER);
        let (restore, aside) = (rec.restore(RUNNER), rec.failed(RUNNER));
        let sim = Sim::new(usize::MAX, std::slice::from_ref(&runner));
        let held = || Err(std::io::Error::other("held for the test"));
        // The file aside takes its name back: the background run is still the installed
        // program, goes on, and tries again later.
        let mut inner = sim.ops();
        let mut ops = |op: Op| match op {
            Op::Replace(from, _) | Op::Move(from, _) if from == restore => held(),
            op => inner(op),
        };
        let r = recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut ops).unwrap();
        assert_eq!(r.next, Next::Go, "{}", r.message);
        assert_eq!(pair(&programs), owned(NEW));
        assert_eq!(*sim.running.borrow(), [runner.clone()]);
        assert!(!aside.exists());
        assert_eq!(record_in(&dir).map(|r| r.phase), Some(Phase::DidNotStart));
        // It can't take it back either: the name holds no program, and the background run,
        // which runs on aside, does not go on.
        let mut inner = sim.ops();
        let mut ops = |op: Op| match op {
            Op::Replace(from, _) | Op::Move(from, _) if from == restore || from == aside => held(),
            op => inner(op),
        };
        let r = recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut ops).unwrap();
        assert_eq!(r.next, Next::Displaced, "{}", r.message);
        assert!(r.message.contains("could not take its name back"), "{}", r.message);
        assert_eq!(pair(&programs), (NEW.0.into(), "(missing)".into()));
        assert_eq!(*sim.running.borrow(), [aside.clone()]);
        assert_eq!(record_in(&dir).map(|r| r.phase), Some(Phase::DidNotStart));
        // Once it ended, the next command puts the previous programs back from their copies.
        sim.running.borrow_mut().clear();
        let r = command(&dir).unwrap();
        assert_eq!(r.next, Next::Go, "{}", r.message);
        assert_eq!(pair(&programs), owned(OLD));
        assert!(!record.exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_record_that_is_not_this_installations_is_refused_and_nothing_moves() {
        // This installation, at rest.
        let dir = temp("planted");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        setup(&dir);
        // Another folder, with programs and copies of someone else's, and a record that names
        // it and says to put its copies back.
        let elsewhere = dir.join("elsewhere");
        std::fs::create_dir(&elsewhere).unwrap();
        for (name, data) in [(WINDOWS_CONSOLE, "a"), (WINDOWS_RUNNER, "b"), ("rex-duo-helper.exe.previous", "evil console"), ("rex-duo-helperw.exe.previous", "evil runner")] {
            std::fs::write(elsewhere.join(name), data).unwrap();
        }
        let planted = Record { phase: Phase::DidNotStart, version: "9.9.9".into(), dir: elsewhere.clone(), old: [sha("evil console"), sha("evil runner")], new: [sha("a"), sha("b")], tries: 0 };
        let record = state.join(RECORD_FILE);
        std::fs::write(&record, planted.json().unwrap()).unwrap();
        let none = |_: &str| -> Result<(), String> { panic!("nothing is started from a record that is not this installation's") };
        for r in [command(&dir), recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut on_disk)] {
            let r = r.unwrap();
            assert_eq!(r.next, Next::Go);
            assert!(r.message.contains("did not use") && r.message.contains("changed nothing") && r.message.contains("elsewhere"), "{}", r.message);
        }
        assert_eq!(pair(&elsewhere), owned(("a", "b")));
        assert_eq!(pair(&programs), owned(OLD));
        assert!(record.exists(), "left as it is");
        assert_eq!(failed_update(&state, "0.0.1"), None);
        // The same record naming this installation's folder, with hashes it did not write:
        // nothing here holds them, so it is dropped and nothing moves.
        std::fs::write(&record, Record { dir: programs.clone(), ..planted.clone() }.json().unwrap()).unwrap();
        assert!(command(&dir).unwrap().message.contains("installed again"));
        assert_eq!(pair(&programs), owned(OLD));
        assert!(!record.exists());
        // A record naming a folder that is not there.
        std::fs::write(&record, Record { dir: dir.join("gone"), ..planted }.json().unwrap()).unwrap();
        assert!(command(&dir).unwrap().message.contains("did not use"));
        assert!(record.exists());
        // An update replaces such a record with its own.
        let (_, downloads) = setup_downloads(&programs);
        begin(&record, &programs, "0.8.2", [&downloads[0], &downloads[1]], [&sha("c2"), &sha("r2")], &mut on_disk).unwrap();
        assert_eq!(record_in(&dir).map(|r| r.version), Some("0.8.2".into()));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// What only Windows refuses: a record that is a link or another reparse point, a record
    /// of another user's, and a state folder that is a link. Each is left as it is.
    #[cfg(windows)]
    #[test]
    fn a_record_or_state_folder_windows_refuses_is_left_as_it_is() {
        let cmd = |args: &[&str], paths: &[&Path]| crate::tools::command(crate::platform::tool_dirs()[0].join("cmd.exe")).unwrap().args(["/c"]).args(args).args(paths).output().unwrap();
        let icacls = |path: &Path, args: &[&str]| crate::tools::command(crate::platform::tool_dirs()[0].join("icacls.exe")).unwrap().arg(path).args(args).output().unwrap();
        let none = |_: &str| -> Result<(), String> { panic!("nothing is started") };
        let dir = temp("winplanted");
        let (state, programs) = (dir.join("state"), dir.join("programs"));
        let rec = unconfirmed(&dir);
        let record = state.join(RECORD_FILE);
        let data = rec.with_phase(Phase::DidNotStart).json().unwrap();
        std::fs::remove_file(&record).unwrap();
        // The record is a junction (no privilege needed) to a folder.
        let target = dir.join("target");
        std::fs::create_dir(&target).unwrap();
        assert!(cmd(&["mklink", "/J"], &[&record, &target]).status.success());
        let r = recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut on_disk).unwrap();
        assert_eq!(r.next, Next::Go);
        assert!(r.message.contains("reparse point") && r.message.contains("changed nothing"), "{}", r.message);
        assert_eq!(pair(&programs), owned(NEW));
        assert!(std::fs::symlink_metadata(&record).is_ok());
        std::fs::remove_dir(&record).unwrap();
        // The record is another user's: giving a file away takes an elevated process.
        std::fs::write(&record, &data).unwrap();
        if icacls(&record, &["/setowner", "*S-1-5-18"]).status.success() {
            let r = recover_at(&state, &programs, Role::Runner { finisher: &none }, &mut on_disk).unwrap();
            assert!(r.message.contains("owned by another user"), "{}", r.message);
            assert_eq!(pair(&programs), owned(NEW));
            assert!(record.exists());
        } else {
            eprintln!("not elevated: a file can't be given to another user here");
        }
        std::fs::remove_file(&record).unwrap();
        // The state folder is a junction to a folder with the record in it.
        let real_state = dir.join("real-state");
        std::fs::create_dir(&real_state).unwrap();
        std::fs::write(real_state.join(RECORD_FILE), &data).unwrap();
        let linked = dir.join("linked-state");
        assert!(cmd(&["mklink", "/J"], &[&linked, &real_state]).status.success());
        let r = recover_at(&linked, &programs, Role::Runner { finisher: &none }, &mut on_disk).unwrap();
        assert!(r.message.contains("state folder can't be used") && r.message.contains("reparse point"), "{}", r.message);
        assert_eq!(pair(&programs), owned(NEW));
        assert!(real_state.join(RECORD_FILE).exists());
        std::fs::remove_dir(&linked).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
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
        assert!(command(&dir).unwrap().message.contains("could not read"));
        assert!(!record.exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn an_update_refuses_what_it_could_not_undo() {
        let dir = temp("refuse");
        let (programs, downloads) = setup(&dir);
        let record = dir.join("state").join(RECORD_FILE);
        // A download that is not the file that passed the checks.
        let e = begin(&record, &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha("checked"), &sha(NEW.1)], &mut on_disk).unwrap_err();
        assert!(e.contains("not the file that was checked"), "{e}");
        // The same program again would leave nothing to tell the two versions apart.
        std::fs::write(&downloads[0], OLD.0).unwrap();
        let e = begin(&record, &programs, "0.8.1", [&downloads[0], &downloads[1]], [&sha(OLD.0), &sha(NEW.1)], &mut on_disk).unwrap_err();
        assert!(e.contains("installed ones"), "{e}");
        std::fs::write(&downloads[0], NEW.0).unwrap();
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
        for phase in [Phase::Update, Phase::Confirmed, Phase::PutBack, Phase::DidNotStart] {
            let rec = Record { phase, version: "0.8.1".into(), dir: std::env::temp_dir().join("Zoë A"), old: [sha("a"), sha("b")], new: [sha("c"), sha("d")], tries: 2 };
            assert_eq!(Record::parse(&rec.json().unwrap()), Some(rec.clone()));
        }
        let rec = Record { phase: Phase::PutBack, version: "0.8.1".into(), dir: std::env::temp_dir().join("Zoë A"), old: [sha("a"), sha("b")], new: [sha("c"), sha("d")], tries: 0 };
        let mut v: Value = serde_json::from_slice(&rec.json().unwrap()).unwrap();
        v["dir"] = json!("relative");
        assert_eq!(Record::parse(v.to_string().as_bytes()), None);
        for (key, bad) in [("phase", json!("other")), ("old", json!(["ab"])), ("new", json!([sha("c"), "x".repeat(64)])), ("tries", json!(-1))] {
            let mut w: Value = serde_json::from_slice(&rec.json().unwrap()).unwrap();
            w[key] = bad;
            assert_eq!(Record::parse(w.to_string().as_bytes()), None, "{key}");
        }
        // Without a count of tries: none yet.
        let mut w: Value = serde_json::from_slice(&rec.json().unwrap()).unwrap();
        w.as_object_mut().unwrap().remove("tries");
        assert_eq!(Record::parse(w.to_string().as_bytes()), Some(rec));
    }
}
