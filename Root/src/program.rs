//! Whether a program's file is one that only root can have put there or can change.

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
    let file = resolve(tool.path(), look)?;
    if tool == Tool::Dnf && !file.ends_with("/dnf5") {
        return Err("This computer's dnf is older than version 5.".into());
    }
    Ok(file)
}

/// The file that `path` leads to, with every link resolved. `look` tells what stands at a path;
/// `on_disk` is the real one. Every folder and link on the way must belong to root, and nobody
/// else may write to any of them or to the file. Then nobody else can change the answer either.
fn resolve(path: &str, look: impl Fn(&Path) -> io::Result<Entry>) -> Result<String, String> {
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
    if entry.what != What::File || entry.mode & 0o111 == 0 {
        return Err(format!("{} is not a program.", at.display()));
    }
    at.into_os_string().into_string().map_err(|_| format!("{path} leads to a name that can't be shown."))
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
