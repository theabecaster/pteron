//! What the root program looks at before it asks for a command and before it starts it, and the
//! command itself while it runs.

use crate::serve::{log, Caller};
use crate::system::{self, now, Wait};
use pteron_root::frame::{Ending, FromRoot, Tail};
use pteron_root::list::{Listed, Search};
use pteron_root::program::{self, on_disk};
use pteron_root::sources::{Sources, SOURCES};
use pteron_root::state::Record;
use std::fs::File;
use std::io::{ErrorKind, Read};
use std::os::unix::process::ExitStatusExt;
use std::process::Child;
use std::time::Duration;

/// The program file of a listed command, if only root can have changed it and the settings file.
/// Any doubt is an error.
pub fn file(listed: &Listed) -> Result<String, String> {
    program::settings(on_disk, |path| program::read(path, program::SETTINGS_TEXT.len() + 1))?;
    program::file(listed.tool(), on_disk)
}

/// Whether APT knows every package that is named. Any doubt is an error. This can take 20 seconds,
/// so it is only for the time before the phone is asked. It gives what `same_packages` needs.
pub fn packages(listed: &Listed) -> Result<Option<Sources>, String> {
    let names = listed.packages();
    if names.is_empty() {
        return Ok(None);
    }
    // First, so that a change while the list is read counts too.
    let sources = sources()?;
    match look(Search::new(names)).ok_or(UNREAD)? {
        Some(name) => Err(format!("APT's sources have no package named {name}.")),
        None => Ok(Some(sources)),
    }
}

/// Whether the list that `packages` read is still the one APT has. This is quick: after an
/// approval the phone waits for a word, and Beacon gives up after 8 seconds.
pub fn same_packages(before: &Option<Sources>) -> Result<(), String> {
    match before {
        Some(before) if sources()? != *before => Err("The list of packages changed meanwhile.".into()),
        _ => Ok(()),
    }
}

const UNREAD: &str = "Can't read the list of packages.";

fn sources() -> Result<Sources, String> {
    Sources::look(&SOURCES).map_err(|_| UNREAD.into())
}

/// The first package that APT doesn't know, if any. Nothing at all if there is any doubt: no
/// `apt-cache`, an output that stops early or takes too long, or an end that isn't a good one.
fn look(mut search: Search<'_>) -> Option<Option<&str>> {
    let file = program::program("/usr/bin/apt-cache", on_disk).ok()?;
    let (mut child, mut output) = system::start(&file, &["apt-cache".into(), "dumpavail".into()], false).ok()?;
    let end = now() + Duration::from_secs(20);
    let mut part = [0; 1 << 16];
    let mut open = true;
    while now() < end {
        if !open {
            match child.try_wait() {
                Ok(Some(status)) if status.success() => return search.end().ok(),
                Ok(None) => std::thread::sleep(Duration::from_millis(5)),
                _ => return None,
            }
            continue;
        }
        match output.read(&mut part) {
            Ok(0) => open = false,
            Ok(count) if search.read(&part[..count]).is_ok() => {}
            Err(e) if e.kind() == ErrorKind::WouldBlock => {
                system::wait([Wait { file: &output, read: true, write: false }], Duration::from_millis(200));
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            _ => break,
        }
    }
    let _ = child.kill();
    let _ = child.wait();
    None
}

/// Watches a command until it has ended, and hands its output on. Nothing about the caller, the
/// journal or the disk holds it up. The result is written before this returns.
pub fn watch(mut child: Child, mut output: File, record: Record, caller: &mut Caller) -> Option<Ending> {
    let mut tail = Tail::default();
    let mut open = true;
    let status = loop {
        if open {
            // One look at a time, so that a flood of output doesn't keep the end from being seen.
            open = take(&mut output, &mut tail, caller);
        }
        caller.flush();
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {}
            Err(e) => {
                log(&format!("can't tell how the command ended: {e}"));
                return None;
            }
        }
        caller.wait_beside(open.then_some(&output), Duration::from_millis(100));
    };
    // All that the command itself wrote is in the pipe by now, which holds a megabyte at most.
    // Something it left running may hold the pipe or go on writing: that isn't waited for.
    for _ in 0..16 {
        if !open {
            break;
        }
        open = take(&mut output, &mut tail, caller);
    }
    let ending = status.code().map_or_else(|| Ending::Signal(status.signal().unwrap_or(0)), Ending::Code);
    if let Err(e) = record.ended(ending, tail) {
        log(&format!("can't keep the result: {e}"));
    }
    Some(ending)
}

/// Takes what is there, up to 64 KB. False at the end.
fn take(output: &mut File, tail: &mut Tail, caller: &mut Caller) -> bool {
    let mut part = [0; 1 << 16];
    match output.read(&mut part) {
        Ok(0) => false,
        Ok(count) => {
            tail.add(&part[..count]);
            caller.output(&part[..count]);
            true
        }
        Err(e) => matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted),
    }
}

/// How a command ended, in words for the journal.
pub fn words(ending: Option<Ending>) -> String {
    match ending {
        Some(Ending::Code(code)) => format!("ended with {code}"),
        Some(Ending::Signal(signal)) => format!("was ended by signal {signal}"),
        None => "ended, nobody knows how".into(),
    }
}

/// The last word about a command that ended, for its caller.
pub fn last(ending: Option<Ending>, number: u32) -> FromRoot {
    ending.map_or_else(|| FromRoot::NotKnown(format!("Request {number} was started. How it ended isn't known.")), FromRoot::Ended)
}
