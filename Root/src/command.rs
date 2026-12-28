//! What the root program looks at before it asks for a command and again before it starts it,
//! and the command itself while it runs.

use crate::serve::{log, Caller};
use crate::system::{self, now, Wait};
use pteron_root::frame::{Ending, FromRoot, Tail};
use pteron_root::list::{Listed, Tool};
use pteron_root::program::{self, on_disk};
use pteron_root::state::Record;
use std::fs::File;
use std::io::{ErrorKind, Read};
use std::os::unix::process::ExitStatusExt;
use std::process::Child;
use std::time::Duration;

/// The program file of a listed command, if everything it depends on is as it should be: only
/// root can have changed the program and the settings file, and APT knows every package that is
/// named. Any doubt is an error.
pub fn file(listed: &Listed) -> Result<String, String> {
    program::settings(on_disk, |path| program::read(path, program::SETTINGS_TEXT.len() + 1))?;
    let file = program::file(listed.tool(), on_disk)?;
    if listed.tool() == Tool::AptGet && listed.names_packages() {
        let known = known_packages()?;
        if let Some(name) = listed.unknown_package(&known) {
            return Err(format!("There is no package named {name}."));
        }
    }
    Ok(file)
}

/// What `apt-cache pkgnames` says, or why it can't be known.
fn known_packages() -> Result<String, String> {
    const MOST: usize = 64 << 20;
    let failed = || "Can't read the list of packages.".to_string();
    let file = program::program("/usr/bin/apt-cache", on_disk)?;
    let (mut child, mut output) = system::start(&file, &["apt-cache".into(), "pkgnames".into()], false).map_err(|_| failed())?;
    let end = now() + Duration::from_secs(20);
    let mut known = Vec::new();
    let mut part = [0; 1 << 16];
    let whole = loop {
        match output.read(&mut part) {
            Ok(0) => break true,
            Ok(count) => known.extend(&part[..count]),
            Err(e) if e.kind() == ErrorKind::WouldBlock => {
                system::wait([Wait { file: &output, read: true, write: false }], Duration::from_millis(200));
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(_) => break false,
        }
        if now() > end || known.len() > MOST {
            break false;
        }
    };
    if !whole {
        let _ = child.kill();
    }
    let well = child.wait().is_ok_and(|status| status.success());
    let known = String::from_utf8(known).map_err(|_| failed())?;
    if whole && well && !known.trim().is_empty() { Ok(known) } else { Err(failed()) }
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
