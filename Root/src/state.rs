//! `/run/pteron-root`: the lock, the counts and the last results. Only root can look into it,
//! and it is gone after a restart of the computer.
//!
//! Room is taken before anything is asked. So a disk that is full refuses a request, and one
//! that fills up later can't touch a command that runs.

use crate::counts::Counts;
use crate::format::Reader;
use crate::frame::{Ending, Tail};
use std::fs::{File, OpenOptions, TryLockError};
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, FileExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

pub struct State(PathBuf);

/// The one lock of the computer. It is free again when this is dropped, or the program ends in
/// any way.
pub struct Lock<'a> {
    state: &'a State,
    file: File,
}

/// The file about one request. It is locked as long as its request lives.
pub struct Record {
    file: File,
}

/// What a file about a request says.
#[derive(Debug, PartialEq, Eq)]
pub enum Kept {
    /// The request still waits, or its command still runs.
    Open,
    NotRun,
    Ended { ending: Ending, total: u64, tail: Vec<u8> },
    /// The program that ran the command was ended before the command was.
    NotKnown,
}

const WAITS: u8 = 1;
const RUNS: u8 = 2;
const NOT_RUN: u8 = 3;
const ENDED: u8 = 4;

/// In front of the output: what became of it, whose it is, how it ended, how long the output
/// was and how much of it is kept.
const FRONT: usize = 1 + 4 + 5 + 8 + 4;
/// How many requests that ran are kept, and as many that didn't.
const KEPT: usize = 4;

impl State {
    /// The folder, made if it isn't there. `owner` is root, except in tests.
    pub fn open(folder: &Path, owner: u32) -> io::Result<State> {
        match std::fs::DirBuilder::new().mode(0o700).create(folder) {
            Err(e) if e.kind() != io::ErrorKind::AlreadyExists => return Err(e),
            _ => {}
        }
        let found = folder.symlink_metadata()?;
        if !found.is_dir() || found.uid() != owner || found.mode() & 0o077 != 0 {
            return Err(io::Error::other(format!("{} isn't root's own", folder.display())));
        }
        Ok(State(folder.into()))
    }

    fn file(&self, name: &str) -> io::Result<File> {
        OpenOptions::new().read(true).write(true).create(true).truncate(false).mode(0o600).open(self.0.join(name))
    }

    /// The lock, or nothing if another request has it.
    pub fn lock(&self) -> io::Result<Option<Lock<'_>>> {
        let file = self.file("lock")?;
        Ok(held(&file)?.then_some(Lock { state: self, file }))
    }

    /// The request that has the lock, and when it was made. It may have ended by now.
    pub fn holder(&self) -> Option<(u64, String)> {
        let text = std::fs::read_to_string(self.0.join("lock")).ok()?;
        let (since, command) = text.trim_end_matches('\0').split_once(' ')?;
        Some((since.parse().ok()?, command.into()))
    }

    /// One of the two places for those who wait for a result.
    pub fn place(&self) -> io::Result<Option<File>> {
        for name in ["place-1", "place-2"] {
            let file = self.file(name)?;
            if held(&file)? {
                return Ok(Some(file));
            }
        }
        Ok(None)
    }

    fn path(&self, number: u32) -> PathBuf {
        self.0.join(format!("result-{number}"))
    }

    /// What is kept about a request of the account `uid`. Nothing if there is none, or it is
    /// somebody else's.
    pub fn kept(&self, number: u32, uid: u32) -> io::Result<Option<Kept>> {
        let file = match File::open(self.path(number)) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            file => file?,
        };
        // Shared, so that two who ask at once don't look to each other like the request itself.
        let open = match file.try_lock_shared() {
            Ok(()) => false,
            Err(TryLockError::WouldBlock) => true,
            Err(TryLockError::Error(e)) => return Err(e),
        };
        // Read after the lock was tried: whoever held it had written its last word.
        let (what, whose, ending, total, kept) = front(&file)?;
        if whose != uid {
            return Ok(None);
        }
        Ok(Some(match what {
            ENDED => {
                let mut tail = vec![0; kept.min(Tail::MOST)];
                file.read_exact_at(&mut tail, FRONT as u64)?;
                Kept::Ended { ending, total, tail }
            }
            _ if open => Kept::Open,
            RUNS => Kept::NotKnown,
            _ => Kept::NotRun,
        }))
    }
}

/// Whether the lock on `file` is ours now.
fn held(file: &File) -> io::Result<bool> {
    match file.try_lock() {
        Ok(()) => Ok(true),
        Err(TryLockError::WouldBlock) => Ok(false),
        Err(TryLockError::Error(e)) => Err(e),
    }
}

fn front(file: &File) -> io::Result<(u8, u32, Ending, u64, usize)> {
    let mut bytes = [0; FRONT];
    file.read_exact_at(&mut bytes, 0)?;
    let mut r = Reader(&bytes);
    let mut read = || Ok((r.u8()?, r.u32()?, Ending::read(&mut r)?, u64::from_be_bytes(r.array()?), r.u32()? as usize));
    read().map_err(|_: crate::format::Bad| io::Error::other("a result can't be read"))
}

impl Lock<'_> {
    /// Says who has the lock, for those who find it taken.
    pub fn name(&self, now: u64, command: &str) -> io::Result<()> {
        self.file.set_len(0)?;
        self.file.write_all_at(format!("{now} {command}").as_bytes(), 0)
    }

    /// The counts. `random` is used after a start of the computer.
    pub fn counts(&self, random: u32) -> io::Result<Counts> {
        let mut bytes = Vec::new();
        self.state.file("counts")?.take(1 + Counts::LENGTH as u64).read_to_end(&mut bytes)?;
        if bytes.is_empty() {
            return Ok(Counts::new(random));
        }
        Counts::decode(&bytes).map_err(|_| io::Error::other("the counts can't be read"))
    }

    pub fn keep(&self, counts: &Counts) -> io::Result<()> {
        self.state.file("counts")?.write_all_at(&counts.encode(), 0)
    }

    /// The file about a new request, with all the room it can need, and without the oldest ones.
    pub fn record(&self, number: u32, uid: u32) -> io::Result<Record> {
        self.forget()?;
        // Filled and locked under another name first, so that nobody who guesses the number finds
        // it before that.
        let path = self.state.0.join("new");
        let _ = std::fs::remove_file(&path);
        let mut file = OpenOptions::new().read(true).write(true).create_new(true).mode(0o600).open(&path)?;
        let front = [&[WAITS], uid.to_be_bytes().as_slice(), &Ending::Code(0).encode(), &[0; 12]].concat();
        let whole = [front.as_slice(), &[0; Tail::MOST]].concat();
        let made = file.lock().and_then(|_| file.write_all(&whole)).and_then(|_| std::fs::rename(&path, self.state.path(number)));
        if let Err(e) = made {
            let _ = std::fs::remove_file(&path);
            return Err(e);
        }
        Ok(Record { file })
    }

    /// Removes all but the newest of each kind. Whoever has the lock knows that no request lives.
    fn forget(&self) -> io::Result<()> {
        let mut ran = Vec::new();
        let mut not = Vec::new();
        for entry in std::fs::read_dir(&self.state.0)? {
            let name = entry?.file_name();
            let Some(number) = name.to_str().and_then(|n| n.strip_prefix("result-")).and_then(|n| n.parse::<u32>().ok()) else { continue };
            let what = File::open(self.state.path(number)).and_then(|f| front(&f)).map_or(NOT_RUN, |f| f.0);
            if what == RUNS || what == ENDED { &mut ran } else { &mut not }.push(number);
        }
        for mut numbers in [ran, not] {
            numbers.sort_unstable();
            for number in numbers.iter().rev().skip(KEPT) {
                std::fs::remove_file(self.state.path(*number))?;
            }
        }
        Ok(())
    }
}

impl Record {
    /// Right before the start. From here on nobody may say that nothing ran, unless `not_run`
    /// takes it back.
    pub fn starts(&self) -> io::Result<()> {
        self.file.write_all_at(&[RUNS], 0)
    }

    pub fn not_run(self) -> io::Result<()> {
        self.file.write_all_at(&[NOT_RUN], 0)?;
        self.file.set_len(FRONT as u64)
    }

    pub fn ended(self, ending: Ending, mut tail: Tail) -> io::Result<()> {
        let total = tail.total().to_be_bytes();
        let bytes = tail.bytes();
        self.file.write_all_at(bytes, FRONT as u64)?;
        let front = [ending.encode().as_slice(), &total, &(bytes.len() as u32).to_be_bytes()].concat();
        self.file.write_all_at(&front, 5)?;
        // Last, so that a file that says so is whole.
        self.file.write_all_at(&[ENDED], 0)
    }
}

/// After ten minutes it also says how a command that hangs is ended. The caller can't do that itself.
pub fn busy(holder: Option<(u64, String)>, now: u64) -> String {
    let named = holder.map_or(String::new(), |(since, command)| {
        let minutes = now.saturating_sub(since) / 60;
        let since = match minutes {
            0 => "less than a minute ago".into(),
            1 => "1 minute ago".into(),
            _ => format!("{minutes} minutes ago"),
        };
        let hangs = if minutes < 10 { "" } else { " If it hangs, the person can end it: sudo systemctl kill -s KILL 'pteron-root@*.service'" };
        format!(" It is: {command}, asked for {since}.{hangs}")
    });
    format!("Another command is waiting or running. Nothing was asked.{named}")
}
