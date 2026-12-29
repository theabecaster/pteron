//! Whether APT's list of packages is still the one that was looked through. Reading the whole
//! list takes a while, so it is done once, before the phone is asked. After the approval it is
//! enough that no file changed that the list is made from.

use std::io::{self, ErrorKind};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

/// Everything that decides what `apt-cache dumpavail` says: the settings with the sources, what
/// was fetched from them, and the architectures. All of it is root's.
pub const SOURCES: [&str; 3] = ["/etc/apt", "/var/lib/apt/lists", "/var/lib/dpkg/arch"];

/// More files than any real computer has there. Looking at them takes no time that counts.
const MOST: usize = 10_000;

/// What stood at each path. The time of the last change can't be set by anybody, so a file that was
/// written anew is seen even if its size and its date are the old ones.
#[derive(Debug, PartialEq, Eq)]
pub struct Sources(Vec<(PathBuf, Option<[i64; 7]>)>);

impl Sources {
    /// Looks at all files in and below `paths`, and at what links lead to. Any doubt is an error.
    pub fn look(paths: &[&str]) -> io::Result<Sources> {
        let mut seen = Vec::new();
        let mut rest: Vec<PathBuf> = paths.iter().map(PathBuf::from).collect();
        while let Some(path) = rest.pop() {
            if seen.len() == MOST {
                return Err(io::Error::other("too many files"));
            }
            let found = match path.metadata() {
                Ok(found) => found,
                // Not there, or gone since its folder was read. If it comes back, that is a change.
                Err(e) if e.kind() == ErrorKind::NotFound => {
                    seen.push((path, None));
                    continue;
                }
                Err(e) => return Err(e),
            };
            if found.is_dir() {
                rest.append(&mut names(&path)?);
            }
            let (id, size) = ([found.dev() as i64, found.ino() as i64], found.size() as i64);
            seen.push((path, Some([id[0], id[1], size, found.mtime(), found.mtime_nsec(), found.ctime(), found.ctime_nsec()])));
        }
        Ok(Sources(seen))
    }
}

/// What is in a folder, always in the same order.
fn names(folder: &Path) -> io::Result<Vec<PathBuf>> {
    let mut names = folder.read_dir()?.map(|entry| entry.map(|entry| entry.path())).collect::<io::Result<Vec<_>>>()?;
    names.sort_unstable();
    Ok(names)
}
