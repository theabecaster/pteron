//! The questions Beacon has already dealt with (questions.json), so that after a restart or a
//! lost connection it can tell a question asked meanwhile from one the phone may have.
//!
//! Every question Beacon sees is noted here, whatever became of it: sent, held or dropped.
//! After connecting, a waiting agent whose question is not noted asked while Beacon was not
//! watching. A server Beacon never finished reading before gives no such answer, so what
//! waits there then is noted and nothing is sent (the first start of a Beacon that keeps this
//! file, a new computer, a file that was lost).
//!
//! It holds ids, fingerprints (`policy::fingerprint`) and digests of the words a question shows,
//! never the words. The digest is there because a fingerprint knows no title. A server is
//! named by the address Beacon connects to, which stays the same while Tailscale is down.
//! A dry run doesn't write it.

use crate::devices::write_json;
use crate::info;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};

pub const SEEN_FILE: &str = "questions.json";

#[derive(Debug, Default, Serialize, Deserialize)]
struct Known {
    /// The server's Tailscale address, as payloads name it, from the last time it was known.
    #[serde(default)]
    name: Option<String>,
    /// Every pane of this server was read once, so a question that is not here is new.
    #[serde(default)]
    read: bool,
    /// Pane -> record id -> the fingerprint of the question it waits with.
    #[serde(default)]
    asked: BTreeMap<String, BTreeMap<String, String>>,
    /// The same with the digest of the words it shows (`digest`). Kept apart so that a Beacon
    /// from before it reads the file. A question that one noted has none.
    #[serde(default)]
    words: BTreeMap<String, BTreeMap<String, String>>,
}

fn digest(words: &str) -> String {
    crate::policy::fingerprint("", None, Some(words))
}

#[derive(Debug, Default)]
pub struct Seen {
    servers: BTreeMap<String, Known>,
    dir: Option<PathBuf>,
}

impl Seen {
    /// What the state folder holds, or nothing when `dir` is None (a dry run) or the file does
    /// not read: every server is then read anew, in silence.
    pub fn load(dir: Option<&Path>) -> Seen {
        let path = dir.map(|d| d.join(SEEN_FILE));
        let servers = match path.as_deref().map(crate::platform::read_secret) {
            Some(Ok(data)) => serde_json::from_slice(&data).unwrap_or_else(|_| {
                info!("{SEEN_FILE} could not be read; questions that wait now are taken as known");
                BTreeMap::new()
            }),
            _ => BTreeMap::new(),
        };
        Seen { servers, dir: dir.map(Path::to_path_buf) }
    }

    fn save(&mut self) {
        for Known { asked, words, .. } in self.servers.values_mut() {
            words.retain(|block, records| {
                records.retain(|r, _| asked.get(block).is_some_and(|a| a.contains_key(r)));
                !records.is_empty()
            });
        }
        if let Some(d) = &self.dir {
            write_json(&d.join(SEEN_FILE), &self.servers);
        }
    }

    /// Whether a question that is not noted for this server is one nobody was told of.
    pub fn was_read(&self, server: &str) -> bool {
        self.servers.get(server).is_some_and(|k| k.read)
    }

    pub fn name(&self, server: &str) -> Option<String> {
        self.servers.get(server)?.name.clone()
    }

    pub fn set_name(&mut self, server: &str, name: &str) {
        let known = self.servers.entry(server.into()).or_default();
        if known.name.as_deref() != Some(name) {
            known.name = Some(name.into());
            self.save();
        }
    }

    /// Whether this question is noted. One without a digest counts whatever words it showed.
    pub fn has(&self, server: &str, block: &str, record: &str, fp: &str, words: &str) -> bool {
        self.servers.get(server).is_some_and(|k| {
            let noted = |map: &BTreeMap<String, BTreeMap<String, String>>| map.get(block)?.get(record).cloned();
            noted(&k.asked).is_some_and(|f| f == fp) && noted(&k.words).is_none_or(|w| w == digest(words))
        })
    }

    /// This question came to Beacon.
    pub fn saw(&mut self, server: &str, block: &str, record: &str, fp: &str, words: &str) {
        let (known, digest) = (self.servers.entry(server.into()).or_default(), digest(words));
        let before = known.asked.entry(block.into()).or_default().insert(record.into(), fp.into());
        let shown = known.words.entry(block.into()).or_default().insert(record.into(), digest.clone());
        if before.as_deref() != Some(fp) || shown != Some(digest) {
            self.save();
        }
    }

    /// The record waits no more; None: nothing of the pane does.
    pub fn left(&mut self, server: &str, block: &str, record: Option<&str>) {
        let Some(known) = self.servers.get_mut(server) else { return };
        let gone = match (known.asked.get_mut(block), record) {
            (None, _) => false,
            (Some(records), Some(r)) => {
                let gone = records.remove(r).is_some();
                if records.is_empty() {
                    known.asked.remove(block);
                }
                gone
            }
            (Some(_), None) => known.asked.remove(block).is_some(),
        };
        if gone {
            self.save();
        }
    }

    /// The pane was read: of its records only these wait.
    pub fn keep(&mut self, server: &str, block: &str, records: &[&str]) {
        let Some(known) = self.servers.get_mut(server) else { return };
        let Some(asked) = known.asked.get_mut(block) else { return };
        let n = asked.len();
        asked.retain(|r, _| records.contains(&r.as_str()));
        let gone = asked.len() != n;
        if asked.is_empty() {
            known.asked.remove(block);
        }
        if gone {
            self.save();
        }
    }

    /// The server was read: notes of panes that are not `there` go. None: it is not known of
    /// every pane whether it is there, and all notes stay.
    pub fn read_all(&mut self, server: &str, there: Option<&HashSet<String>>) {
        let known = self.servers.entry(server.into()).or_default();
        let n = known.asked.len();
        known.asked.retain(|block, _| there.is_none_or(|t| t.contains(block)));
        if known.asked.len() != n || !known.read {
            known.read = true;
            self.save();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const REX: &str = "unix:///run/user/1000/rex/server.sock";

    #[test]
    fn what_was_seen_outlives_a_restart_and_a_dry_run_writes_nothing() {
        let dir = std::env::temp_dir().join(format!("questions-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut dry = Seen::load(None);
        dry.saw(REX, "block:1", "r", "aa", "Q");
        assert!(dry.has(REX, "block:1", "r", "aa", "Q") && !dir.join(SEEN_FILE).exists());

        let mut s = Seen::load(Some(&dir));
        assert!(!s.was_read(REX));
        s.saw(REX, "block:1", "r", "aa", "Q");
        s.saw(REX, "block:2", "", "bb", "Q");
        s.saw(REX, "block:3", "", "cc", "Q");
        s.set_name(REX, "https://studio.example.ts.net");
        s.left(REX, "block:2", Some("other"));
        s.left(REX, "block:3", Some(""));
        assert!(!s.was_read(REX), "noting a question is no full read");
        s.read_all(REX, Some(&["block:1".to_string()].into()));
        let s = Seen::load(Some(&dir));
        assert!(s.was_read(REX) && !s.was_read("unix:///other"));
        assert!(s.has(REX, "block:1", "r", "aa", "Q") && !s.has(REX, "block:1", "r", "ab", "Q"));
        assert!(!s.has(REX, "block:2", "", "bb", "Q") && !s.has(REX, "block:3", "", "cc", "Q"));
        assert_eq!(s.name(REX).as_deref(), Some("https://studio.example.ts.net"));
        std::fs::write(dir.join(SEEN_FILE), "[broken").unwrap();
        assert!(!Seen::load(Some(&dir)).was_read(REX), "a file that was lost: read anew");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn the_words_are_told_apart_and_the_file_reads_in_an_older_and_a_newer_beacon() {
        /// What Beacon 0.10.0 keeps of a server.
        #[derive(Serialize, Deserialize)]
        struct Older {
            name: Option<String>,
            read: bool,
            asked: BTreeMap<String, BTreeMap<String, String>>,
        }
        let dir = std::env::temp_dir().join(format!("questions-words-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut s = Seen::load(Some(&dir));
        s.saw(REX, "block:1", "r", "aa", "Delete staging?");
        s.saw(REX, "block:2", "r", "aa", "Go on?");
        s.read_all(REX, None);
        s.left(REX, "block:2", Some("r"));
        assert!(!s.servers[REX].words.contains_key("block:2"), "a digest goes with its question");
        let s = Seen::load(Some(&dir));
        assert!(s.has(REX, "block:1", "r", "aa", "Delete staging?") && !s.has(REX, "block:1", "r", "aa", "Delete production?"));
        // Rolled back: the older one reads it and writes it its own way.
        let older: BTreeMap<String, Older> = serde_json::from_slice(&std::fs::read(dir.join(SEEN_FILE)).unwrap()).unwrap();
        assert!(older[REX].read && older[REX].asked["block:1"]["r"] == "aa");
        write_json(&dir.join(SEEN_FILE), &older);
        let mut s = Seen::load(Some(&dir));
        assert!(s.was_read(REX) && s.has(REX, "block:1", "r", "aa", "Delete staging?"), "still the question the phone has");
        s.saw(REX, "block:1", "r", "aa", "Delete staging?");
        assert!(!Seen::load(Some(&dir)).has(REX, "block:1", "r", "aa", "Delete production?"), "noted from now on");
        std::fs::remove_dir_all(dir).unwrap();
    }
}
