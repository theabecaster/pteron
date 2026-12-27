//! Which session an agent in a pane has open, and the file its agent keeps of it.
//!
//! Two things say it. Most agents tell Rex the command that brings their session back (OSC 7577,
//! `program_resume_records`), signed with a token only programs started in that terminal have.
//! Qwen Code writes a small file beside each open session with its process id. In both cases the
//! process has to be the one Rex names for the report that says "done", run here as this user,
//! have started before the turn did, and descend from the pane's own process (`process`).
//!
//! The agents' folders are taken at their usual places. A session somewhere else is not found,
//! and then there is no answer: nothing is searched for.

use super::Agent;
use crate::idle::Sense;
use crate::policy::seconds_of;
use crate::util::Json;
use serde_json::Value;
use std::fs::File;
use std::path::{Path, PathBuf};

/// How far a process's start may be off: Linux tells the time of its own start in whole seconds.
const START_SLACK: f64 = 2.0;
/// How far up from an agent its pane's own process is looked for.
const PARENTS: usize = 32;
/// The most names read in a search for one session.
const NAMES: usize = 100_000;
/// The largest file beside a session that is read.
const SIDECAR: u64 = 64 * 1024;

/// A process, told from a later one with the same id.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Running {
    pub pid: u32,
    pub started: f64,
}

/// The agent's process `pid`, when it is this user's, started before the turn began and runs in
/// the pane whose own process is `pane`. A process id from another computer or a container, or
/// one a new process was given since, does not pass.
pub fn process(sense: &dyn Sense, pid: u32, pane: u32, began: f64) -> Option<Running> {
    let started = sense.started(pid).filter(|s| *s <= began + START_SLACK)?;
    let agent = sense.process(pid).filter(|p| p.uid == crate::platform::user_id())?;
    let (mut at, mut parent) = (pid, agent.ppid);
    for _ in 0..PARENTS {
        if at == pane {
            return (sense.started(pid) == Some(started)).then_some(Running { pid, started });
        }
        at = parent;
        // The pane's own process is not read: it may be another user's, `login` on a Mac.
        if at != pane {
            parent = sense.process(at).filter(|_| at > 1)?.ppid;
        }
    }
    None
}

/// The session that the resume records of a pane name for the agent's process. `owner` is that
/// process as the status record names it. None unless exactly one record is about it.
pub fn resumed(agent: Agent, records: &[Value], owner: (i64, &str), ended: f64) -> Option<String> {
    let mut own = records.iter().filter(|r| r.obj("owner").and_then(|o| o.int("pid")) == Some(owner.0));
    let (Some(record), None) = (own.next(), own.next()) else { return None };
    // One Rex worked out from the program's arguments says what was started, not what is open.
    let reported = record.get("source").is_none_or(Value::is_null) && record.obj("owner").and_then(|o| o.str("name")) == Some(owner.1);
    if !reported || !agent.is_called(record.str("program")?) {
        return None;
    }
    // A session opened after the turn is not the turn's. Codex tells of a session only once it is
    // saved, which for its first turn is after the end; it says "done" only of the one on screen.
    let told = record.str("reported_at").and_then(seconds_of)?;
    if agent != Agent::Codex && told > ended + 1.0 {
        return None;
    }
    let words = record.get("reported_command").filter(|c| !c.is_null()).or_else(|| record.get("command"))?.as_array()?;
    let words: Vec<&str> = words.iter().map(Value::as_str).collect::<Option<_>>()?;
    let id = named(agent, &words)?;
    (is_id(id) && (agent == Agent::Pi || is_uuid(id))).then(|| id.to_string())
}

/// The session a resume command names. Only the exact forms the agents write.
fn named<'a>(agent: Agent, words: &[&'a str]) -> Option<&'a str> {
    match (agent, words) {
        (Agent::Claude, [program, "--resume", id, flags @ ..]) if agent.is_called(program) => {
            // Each of these opens another session than the one it names, or names one again.
            let same = |f: &&str| !["--resume", "-r", "--continue", "-c", "--fork-session", "--session-id"].contains(&f.split('=').next().unwrap_or(f));
            flags.iter().all(same).then_some(id)
        }
        (Agent::Codex, [program, "resume", id] | [program, "resume", id, "--no-daemon"]) if agent.is_called(program) => Some(id),
        // Other flags come after the session. One before it says that its files are elsewhere.
        (Agent::Pi, [program, "--session", id, flags @ ..]) if agent.is_called(program) => {
            flags.iter().all(|f| !["--session", "--session-dir", "--agent-dir", "--fork"].contains(&f.split('=').next().unwrap_or(f))).then_some(id)
        }
        _ => None,
    }
}

/// An id that is one plain part of a file's name.
fn is_id(id: &str) -> bool {
    (1..=128).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b)) && !id.starts_with('.')
}

fn is_uuid(id: &str) -> bool {
    id.len() == 36 && id.bytes().enumerate().all(|(i, b)| if [8, 13, 18, 23].contains(&i) { b == b'-' } else { b.is_ascii_hexdigit() })
}

/// The file of a session. Its folders and it itself are no links; the agent's own folder may be
/// one, as people keep such folders elsewhere.
#[derive(Clone, Debug, PartialEq)]
pub struct Kept(PathBuf);

impl Kept {
    pub fn open(&self) -> Option<File> {
        let file = crate::platform::open_owned(&self.0)?;
        // A folder on the way that was swapped for a link since the search.
        (self.0.canonicalize().ok()? == self.0).then_some(file)
    }
}

/// The names in the folders under one place, with a limit on them all together.
struct Search {
    left: usize,
}

impl Search {
    fn names(&mut self, folder: &Path) -> Option<Vec<std::fs::DirEntry>> {
        let mut found = vec![];
        for entry in std::fs::read_dir(folder).ok()?.flatten() {
            self.left = self.left.checked_sub(1)?;
            found.push(entry);
        }
        Some(found)
    }

    /// The folders `depth` levels below `root`. No link is followed.
    fn folders(&mut self, root: &Path, depth: usize) -> Option<Vec<PathBuf>> {
        let mut level = vec![root.to_path_buf()];
        for _ in 0..depth {
            let mut next = vec![];
            for folder in level {
                // One that can't be read could hold a second file of the session.
                next.extend(self.names(&folder)?.into_iter().filter(|e| e.file_type().is_ok_and(|t| t.is_dir())).map(|e| e.path()));
            }
            level = next;
        }
        Some(level)
    }
}

/// The one file `depth` folders below `root` whose name `is` takes. None when there are more.
fn one_file(root: &Path, depth: usize, is: impl Fn(&str) -> bool) -> Option<Kept> {
    let root = root.canonicalize().ok()?;
    let mut search = Search { left: NAMES };
    let mut found = vec![];
    for folder in search.folders(&root, depth)? {
        found.extend(search.names(&folder)?.into_iter().filter(|e| e.file_name().to_str().is_some_and(&is)).map(|e| e.path()));
    }
    match found.as_slice() {
        [one] => Some(Kept(one.clone())),
        _ => None,
    }
}

/// The file the agent keeps of the session `id`, which `process` has open.
pub fn file(agent: Agent, home: &Path, id: &str, process: Running) -> Option<Kept> {
    match agent {
        Agent::Claude => {
            // Claude Code also notes which session each of its processes has open. It is no
            // documented file, so it may be missing, but it must not say something else.
            let note = home.join(format!(".claude/sessions/{}.json", process.pid));
            if small(&note).is_some_and(|n| n.str("sessionId").is_some_and(|open| open != id)) {
                return None;
            }
            let name = format!("{id}.jsonl");
            one_file(&home.join(".claude/projects"), 1, |n| n == name)
        }
        Agent::Codex => {
            // `rollout-<time>-<id>.jsonl`; a session that was taken back to an earlier turn
            // adds `_<another id>` to a second file.
            let (whole, part) = (format!("-{id}.jsonl"), format!("-{id}_"));
            one_file(&home.join(".codex/sessions"), 3, |n| n.starts_with("rollout-") && (n.ends_with(&whole) || (n.contains(&part) && n.ends_with(".jsonl"))))
        }
        Agent::Pi => {
            let end = format!("_{id}.jsonl");
            one_file(&home.join(".pi/agent/sessions"), 1, |n| n.ends_with(&end))
        }
        Agent::Qwen => {
            let name = format!("{id}.jsonl");
            one_file(&home.join(".qwen/projects"), 2, |n| n == name)
        }
    }
}

/// The session Qwen Code's process has open, by the file `<id>.runtime.json` it keeps for other
/// programs beside the session's own. It takes the old one away when it opens another. None
/// unless exactly one names this process.
pub fn noted(home: &Path, process: Running, ended: f64) -> Option<String> {
    let root = home.join(".qwen/projects").canonicalize().ok()?;
    let mut search = Search { left: NAMES };
    let mut found = vec![];
    for folder in search.folders(&root, 1)? {
        // A project without a session has no such folder.
        let Some(names) = search.names(&folder.join("chats")).or_else(|| (search.left > 0).then(Vec::new)) else { return None };
        for entry in names {
            let Some(id) = entry.file_name().to_str().and_then(|n| n.strip_suffix(".runtime.json")).map(String::from) else { continue };
            let Some(note) = small(&entry.path()) else { continue };
            let since = note.get("started_at").and_then(Value::as_f64).unwrap_or(0.0);
            // One left behind by an earlier process with the same id is older than this one.
            if note.int("pid") == Some(process.pid.into()) && since >= process.started - START_SLACK {
                let known = note.int("schema_version") == Some(1) && note.str("session_id") == Some(&id) && is_uuid(&id) && since <= ended + 1.0;
                found.push(known.then_some(id)?);
            }
        }
    }
    if found.len() == 1 { found.pop() } else { None }
}

/// A small JSON file of this user's, not a link.
fn small(path: &Path) -> Option<Value> {
    use std::io::Read;
    let mut data = vec![];
    crate::platform::open_owned(path)?.take(SIDECAR + 1).read_to_end(&mut data).ok()?;
    if data.len() as u64 > SIDECAR { None } else { serde_json::from_slice(&data).ok() }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::Process;
    use serde_json::json;
    use std::collections::HashMap;

    const ID: &str = "0a1b2c3d-0000-4000-8000-000000000001";
    const OTHER: &str = "0a1b2c3d-0000-4000-8000-000000000002";

    fn record(program: &str, command: Value) -> Value {
        json!({"owner": {"pid": 500, "name": "agent"}, "program": program, "reported_at": "2026-12-26T10:00:00Z", "command": command})
    }

    fn resume(agent: Agent, records: &[Value]) -> Option<String> {
        resumed(agent, records, (500, "agent"), seconds_of("2026-12-26T10:00:09Z").unwrap())
    }

    #[test]
    fn a_resume_command_names_its_session_in_the_agents_own_form_only() {
        let named = |agent: Agent, words: Value| resume(agent, &[record(agent.app(), words)]).is_some();
        for (agent, good) in [
            (Agent::Claude, json!(["claude", "--resume", ID])),
            (Agent::Claude, json!(["/opt/bin/claude", "--resume", ID, "--model", "some-model"])),
            (Agent::Codex, json!(["/opt/codex-aarch64-apple-darwin", "resume", ID])),
            (Agent::Codex, json!(["codex", "resume", ID, "--no-daemon"])),
            (Agent::Pi, json!(["pi", "--session", "abc.1_x", "--model", "some-model"])),
        ] {
            assert!(named(agent, good.clone()), "{good}");
        }
        for (agent, bad) in [
            (Agent::Claude, json!(["claude", "--continue"])),
            (Agent::Claude, json!(["claude", "--resume", ID, "--fork-session"])),
            (Agent::Claude, json!(["claude", "--resume", ID, "--resume=x"])),
            (Agent::Claude, json!(["claude", "--resume", "../../etc/passwd"])),
            (Agent::Claude, json!(["sh", "--resume", ID])),
            (Agent::Claude, json!("claude --resume")),
            (Agent::Claude, json!(["claude", "--resume", ID, 5])),
            (Agent::Codex, json!(["codex", "resume", "--last"])),
            (Agent::Codex, json!(["codex", "resume", ID, "-C", "/x"])),
            (Agent::Pi, json!(["pi", "--session-dir", "/x", "--session", "abc"])),
            (Agent::Pi, json!(["pi", "--session", "abc", "--session-dir=/x"])),
            (Agent::Pi, json!(["pi", "--session", "/x/abc.jsonl"])),
            (Agent::Pi, json!(["pi", "--session", ".."])),
        ] {
            assert!(!named(agent, bad.clone()), "{bad}");
        }
    }

    #[test]
    fn only_the_one_record_of_the_agents_own_process_counts() {
        let good = record("claude", json!(["claude", "--resume", ID]));
        let with = |k: &str, v: Value| {
            let mut r = good.clone();
            r[k] = v;
            r
        };
        assert_eq!(resume(Agent::Claude, &[good.clone()]).as_deref(), Some(ID));
        let another = with("owner", json!({"pid": 501, "name": "agent"}));
        assert_eq!(resume(Agent::Claude, &[another.clone(), good.clone()]).as_deref(), Some(ID));
        assert_eq!(resume(Agent::Claude, &[another]), None);
        assert_eq!(resume(Agent::Claude, &[good.clone(), good.clone()]), None);
        assert_eq!(resume(Agent::Claude, &[]), None);
        for bad in [
            with("owner", json!({"pid": 500, "name": "someone"})),
            with("source", json!("detected")),
            with("program", json!("codex")),
            with("reported_at", json!("2026-12-26T10:00:11Z")),
            with("reported_at", json!("yesterday")),
            with("reported_command", json!(["claude", "--continue"])),
        ] {
            assert_eq!(resume(Agent::Claude, &[bad.clone()]), None, "{bad}");
        }
        // Codex tells of its first session once its first turn is saved.
        let mut late = record("codex", json!(["codex", "resume", ID]));
        late["reported_at"] = json!("2026-12-26T10:00:11Z");
        assert_eq!(resume(Agent::Codex, &[late]).as_deref(), Some(ID));
    }

    #[derive(Default)]
    struct Computer {
        processes: HashMap<u32, (u32, f64, bool)>,
    }

    impl Sense for Computer {
        fn read(&self) -> crate::desk::Reading {
            Default::default()
        }
        fn process(&self, pid: u32) -> Option<Process> {
            self.processes.get(&pid).map(|(ppid, _, mine)| Process { ppid: *ppid, uid: crate::platform::user_id().wrapping_add((!mine).into()), ..Default::default() })
        }
        fn started(&self, pid: u32) -> Option<f64> {
            self.processes.get(&pid).map(|p| p.1)
        }
    }

    #[test]
    fn the_agent_is_this_users_older_than_the_turn_and_in_the_pane() {
        // login 100 (root's) started zsh 200, that the agent 500. 600 has another pane.
        let c = Computer { processes: HashMap::from([(100, (50, 1.0, false)), (200, (100, 2.0, true)), (500, (200, 10.0, true)), (600, (300, 10.0, true)), (300, (50, 1.0, true)), (50, (1, 0.0, true)), (700, (200, 10.0, false)), (800, (801, 1.0, true)), (801, (800, 1.0, true))]) };
        assert_eq!(process(&c, 500, 100, 20.0), Some(Running { pid: 500, started: 10.0 }));
        assert_eq!(process(&c, 500, 500, 20.0), Some(Running { pid: 500, started: 10.0 }));
        assert!(process(&c, 500, 300, 20.0).is_none(), "another pane's");
        assert!(process(&c, 600, 100, 20.0).is_none());
        assert!(process(&c, 500, 100, 7.0).is_none(), "started since the turn began: the id was given again");
        assert!(process(&c, 700, 100, 20.0).is_none(), "another user's");
        assert!(process(&c, 999, 100, 20.0).is_none(), "no such process here");
        assert!(process(&c, 800, 100, 20.0).is_none(), "a circle ends");
    }

    fn home(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("session-{tag}-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn put(home: &Path, at: &str, text: &str) -> PathBuf {
        let path = home.join(at);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, text).unwrap();
        path
    }

    const AGENT: Running = Running { pid: 500, started: 1000.0 };

    #[test]
    fn a_session_has_exactly_one_file_of_its_name() {
        let home = home("files");
        let find = |agent: Agent, id: &str| file(agent, &home, id, AGENT).and_then(|k| k.open());
        for (agent, id, at, again) in [
            (Agent::Claude, ID, format!(".claude/projects/-app/{ID}.jsonl"), format!(".claude/projects/-other/{ID}.jsonl")),
            (Agent::Codex, ID, format!(".codex/sessions/2026/12/26/rollout-2026-12-26T10-00-00-{ID}.jsonl"), format!(".codex/sessions/2026/12/27/rollout-2026-12-27T10-00-00-{ID}_{OTHER}.jsonl")),
            (Agent::Pi, "abc", ".pi/agent/sessions/--app--/2026_abc.jsonl".into(), ".pi/agent/sessions/--b--/2027_abc.jsonl".into()),
            (Agent::Qwen, ID, format!(".qwen/projects/-app/chats/{ID}.jsonl"), format!(".qwen/projects/-b/chats/{ID}.jsonl")),
        ] {
            assert!(find(agent, id).is_none(), "{agent:?}: no folder");
            put(&home, &at, "x");
            assert!(find(agent, id).is_some(), "{agent:?}");
            assert!(find(agent, OTHER).is_none(), "{agent:?}: another session");
            put(&home, &again, "x");
            assert!(find(agent, id).is_none(), "{agent:?}: two files");
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn claudes_own_note_must_not_name_another_session() {
        let home = home("note");
        put(&home, &format!(".claude/projects/-app/{ID}.jsonl"), "x");
        let found = || file(Agent::Claude, &home, ID, AGENT).is_some();
        for (note, fine) in [(ID, true), (OTHER, false)] {
            put(&home, ".claude/sessions/500.json", &json!({"pid": 500, "sessionId": note}).to_string());
            assert_eq!(found(), fine);
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn links_and_odd_files_are_not_read() {
        use std::os::unix::fs::symlink;
        let home = home("links");
        let real = put(&home, "elsewhere/secret.jsonl", "x");
        let at = home.join(format!(".claude/projects/-app/{ID}.jsonl"));
        std::fs::create_dir_all(at.parent().unwrap()).unwrap();
        let found = || file(Agent::Claude, &home, ID, AGENT).and_then(|k| k.open()).is_some();
        symlink(&real, &at).unwrap();
        assert!(!found(), "a link");
        std::fs::remove_file(&at).unwrap();
        std::fs::create_dir(&at).unwrap();
        assert!(!found(), "a folder");
        std::fs::remove_dir(&at).unwrap();
        // A pipe: opening it must not wait for a writer.
        assert!(std::process::Command::new("mkfifo").arg(&at).status().unwrap().success());
        assert!(!found(), "a pipe");
        std::fs::remove_file(&at).unwrap();
        // A folder on the way that is a link, from the start or since the search.
        let kept = put(&home, &format!(".claude/projects/-app/{ID}.jsonl"), "x");
        let first = file(Agent::Claude, &home, ID, AGENT).unwrap();
        assert!(first.open().is_some());
        let folder = kept.parent().unwrap();
        std::fs::rename(folder, home.join("elsewhere/-app")).unwrap();
        symlink(home.join("elsewhere/-app"), folder).unwrap();
        assert!(first.open().is_none() && !found());
        // The agent's own folder may be one.
        std::fs::remove_file(folder).unwrap();
        std::fs::rename(home.join("elsewhere/-app"), folder).unwrap();
        std::fs::rename(home.join(".claude"), home.join("elsewhere/claude")).unwrap();
        symlink(home.join("elsewhere/claude"), home.join(".claude")).unwrap();
        assert!(found());
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn qwens_note_names_the_open_session_of_a_living_process() {
        let home = home("qwen");
        let note = |id: &str, pid: u32, since: f64| put(&home, &format!(".qwen/projects/-app/chats/{id}.runtime.json"), &json!({"schema_version": 1, "pid": pid, "session_id": id, "started_at": since}).to_string());
        std::fs::create_dir_all(home.join(".qwen/projects/-empty")).unwrap();
        assert_eq!(noted(&home, AGENT, 2000.0), None);
        let first = note(ID, 500, 1001.0);
        assert_eq!(noted(&home, AGENT, 2000.0).as_deref(), Some(ID));
        assert_eq!(noted(&home, Running { pid: 501, ..AGENT }, 2000.0), None);
        // Left behind by an earlier process with this id; then a second one of this process.
        note(OTHER, 500, 900.0);
        assert_eq!(noted(&home, AGENT, 2000.0).as_deref(), Some(ID));
        note(OTHER, 500, 1002.0);
        assert_eq!(noted(&home, AGENT, 2000.0), None);
        // The agent opened another session: the old note is gone, and the new one is no older
        // turn's.
        std::fs::remove_file(first).unwrap();
        assert_eq!(noted(&home, AGENT, 2000.0).as_deref(), Some(OTHER));
        assert_eq!(noted(&home, AGENT, 1000.5), None);
        put(&home, &format!(".qwen/projects/-app/chats/{OTHER}.runtime.json"), &json!({"schema_version": 2, "pid": 500, "session_id": OTHER, "started_at": 1002.0}).to_string());
        assert_eq!(noted(&home, AGENT, 2000.0), None, "a form this doesn't know");
        std::fs::remove_dir_all(home).unwrap();
    }
}
