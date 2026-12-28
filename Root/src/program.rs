//! Whether a file is one that only root can have put there or can change: a program's, and the
//! settings file that commands are started with.

use crate::list::Tool;
use std::io;
use std::path::{Component, Path, PathBuf};

/// What stands at a path, without following a link.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    pub uid: u32,
    /// The permission bits. An access list's rights show in the group's bits (acl(5)), so
    /// refusing the group's right to write covers them.
    pub mode: u32,
    pub what: What,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum What {
    Folder,
    File,
    Link(PathBuf),
    Other,
}

/// The most links on the way to one file, so that a circle ends.
const MAX_LINKS: usize = 8;

/// The file of a tool that this computer has and only root can change. A `dnf` that isn't
/// version 5 has no row in the list.
pub fn file(tool: Tool, look: impl Fn(&Path) -> io::Result<Entry>) -> Result<String, String> {
    let file = program(tool.path(), look)?;
    if tool == Tool::Dnf && !file.ends_with("/dnf5") {
        return Err("This computer's dnf is older than version 5.".into());
    }
    Ok(file)
}

/// The file of a program that only root can change.
pub fn program(path: &str, look: impl Fn(&Path) -> io::Result<Entry>) -> Result<String, String> {
    let (file, entry) = file_at(path, look)?;
    if entry.mode & 0o111 == 0 {
        return Err(format!("{file} is not a program."));
    }
    Ok(file)
}

/// Settings for APT that every command is started with (`APT_CONFIG`). Without the first an
/// install step gets a terminal, and one that reads from it would hang. Without the second APT
/// reads a name with a dot or a plus that it doesn't know as a pattern, and takes every package
/// that matches: `tool1.2:i386` where `tool1.2` is only there for another architecture.
pub const SETTINGS: &str = "/opt/pteron-root/apt.conf";
pub const SETTINGS_TEXT: &str = "Dpkg::Use-Pty \"0\";\nAPT::Cmd::Pattern-Only \"true\";\n";

/// Whether the settings file is there, whole, and nobody but root can change it. `read` gives at
/// most one byte more than the text has.
pub fn settings(look: impl Fn(&Path) -> io::Result<Entry>, read: impl Fn(&Path) -> io::Result<Vec<u8>>) -> Result<(), String> {
    plain(SETTINGS, look)?;
    match read(Path::new(SETTINGS)) {
        Ok(bytes) if bytes == SETTINGS_TEXT.as_bytes() => Ok(()),
        Ok(_) => Err(format!("{SETTINGS} was changed.")),
        Err(e) => Err(format!("Can't read {SETTINGS}: {e}.")),
    }
}

/// Checks a file of our own: it must be a file itself, not a link to one, and nobody but root
/// can have changed it. A folder above it may be a link, as `/opt` is on some systems.
pub fn plain(path: &str, look: impl Fn(&Path) -> io::Result<Entry>) -> Result<(), String> {
    if look(Path::new(path)).is_ok_and(|entry| entry.what != What::File) {
        return Err(format!("{path} is not a file."));
    }
    file_at(path, look).map(|_| ())
}

/// Checks a folder: only root can put something into it, or put another folder in its place.
pub fn folder(path: &str, look: impl Fn(&Path) -> io::Result<Entry>) -> Result<(), String> {
    match resolve(path, look)? {
        (_, Entry { what: What::Folder, .. }) => Ok(()),
        (at, _) => Err(format!("{at} is not a folder.")),
    }
}

fn file_at(path: &str, look: impl Fn(&Path) -> io::Result<Entry>) -> Result<(String, Entry), String> {
    match resolve(path, look)? {
        (file, entry) if entry.what == What::File => Ok((file, entry)),
        (at, _) => Err(format!("{at} is not a file.")),
    }
}

/// The start of a file, up to `most` bytes.
pub fn read(path: &Path, most: usize) -> io::Result<Vec<u8>> {
    use std::io::Read;
    let mut bytes = Vec::new();
    std::fs::File::open(path)?.take(most as u64).read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// What `path` leads to, with every link resolved. `look` tells what stands at a path;
/// `on_disk` is the real one. Every folder and link on the way must belong to root, and nobody
/// else may write to any of them or to what is there. Then nobody else can change the answer either.
fn resolve(path: &str, look: impl Fn(&Path) -> io::Result<Entry>) -> Result<(String, Entry), String> {
    let mut links = 0;
    let mut at = PathBuf::from("/");
    let mut rest: Vec<PathBuf> = steps(Path::new(path));
    let mut entry = own(&at, &look)?;
    while let Some(step) = rest.pop() {
        if entry.what != What::Folder {
            return Err(format!("{} is not a folder.", at.display()));
        }
        if step == Path::new("..") {
            at.pop();
            entry = own(&at, &look)?;
            continue;
        }
        let next = at.join(step);
        entry = own(&next, &look)?;
        if let What::Link(target) = &entry.what {
            links += 1;
            if links > MAX_LINKS {
                return Err(format!("{path} has too many links."));
            }
            if target.is_absolute() {
                at = PathBuf::from("/");
            }
            rest.extend(steps(target));
            entry = own(&at, &look)?;
        } else {
            at = next;
        }
    }
    let file = at.into_os_string().into_string().map_err(|_| format!("{path} leads to a name that can't be shown."))?;
    Ok((file, entry))
}

/// The parts of a path, the last one first.
fn steps(path: &Path) -> Vec<PathBuf> {
    let parts = path.components().filter(|c| matches!(c, Component::Normal(_) | Component::ParentDir));
    parts.map(|c| PathBuf::from(c.as_os_str())).rev().collect()
}

/// What stands at `path`, if only root can change it. A link's own bits mean nothing.
fn own(path: &Path, look: &impl Fn(&Path) -> io::Result<Entry>) -> Result<Entry, String> {
    let entry = look(path).map_err(|e| format!("Can't look at {}: {e}.", path.display()))?;
    let open = !matches!(entry.what, What::Link(_)) && entry.mode & 0o022 != 0;
    if entry.uid != 0 || open {
        return Err(format!("{} can be changed by others than root.", path.display()));
    }
    Ok(entry)
}

/// Whether a program with this name and environment is one that lets other programs type into its
/// terminals, or runs in one of those.
pub fn types_for_others(name: &str, environment: &[u8]) -> bool {
    let marks = ["TMUX=", "STY=", "ZELLIJ=", "REX_SERVER="];
    matches!(name, "tmux: server" | "tmux: client" | "screen" | "zellij" | "rex")
        || environment.split(|b| *b == 0).any(|word| marks.iter().any(|mark| word.starts_with(mark.as_bytes())))
}

/// What the file system has at a path.
pub fn on_disk(path: &Path) -> io::Result<Entry> {
    use std::os::unix::fs::MetadataExt;
    let found = path.symlink_metadata()?;
    let kind = found.file_type();
    let what = if kind.is_symlink() {
        What::Link(path.read_link()?)
    } else if kind.is_dir() {
        What::Folder
    } else if kind.is_file() {
        What::File
    } else {
        What::Other
    };
    Ok(Entry { uid: found.uid(), mode: found.mode(), what })
}
