//! Which session an agent in a pane has open, and the file its agent keeps of it.
//!
//! Two things say it. For most agents Rex has the command that brings their session back (OSC 7577,
//! `program_resume_records`), signed with a token only programs started in that terminal have:
//! Codex and Pi send it, and for Claude Code a hook that `rex skill setup` installs.
//! Qwen Code writes a small file beside each open session with its process and, on Linux, the
//! time that process started; so does Claude Code, which counts where that hook is missing
//! (`claimed`). In all cases the process has to be the one Rex names for the
//! status report, run here as this user, and descend from the pane's own process (`process`).
//!
//! The agents' folders are taken at their usual places. A session somewhere else is not found,
//! and then there is no answer: nothing is searched for. An agent's own folder may be a link, as
//! people keep such folders elsewhere; under it none is followed. Whatever can't be looked at
//! could be a second file of the session, so it ends the search (`Unsure`).

use super::Agent;
use crate::idle::Sense;
use crate::platform::{Birth, Os, OS};
use crate::util::Json;
use serde_json::Value;
use std::fs::File;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::Instant;

/// How far up from an agent its pane's own process is looked for.
const PARENTS: usize = 32;
/// The most folders, names and small files looked at in a search for one session.
const NAMES: usize = 100_000;
/// The largest file beside a session that is read.
const SIDECAR: u64 = 64 * 1024;

/// It can't be told.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Unsure;

type Sure<T> = Result<T, Unsure>;

/// A process, told from a later one with the same id.
#[derive(Clone, Debug, PartialEq)]
pub struct Running {
    pub pid: u32,
    pub birth: Birth,
}

/// The agent's process `pid`, when it is this user's and runs in the pane whose own process is
/// `pane`. A process id from another computer or a container does not pass.
pub fn process(sense: &dyn Sense, pid: u32, pane: u32) -> Option<Running> {
    let birth = sense.birth(pid)?;
    let (mut at, mut parent) = (pid, sense.process(pid).filter(|p| p.uid == crate::platform::user_id())?.ppid);
    for _ in 0..PARENTS {
        if at == pane {
            return (sense.birth(pid).as_ref() == Some(&birth)).then_some(Running { pid, birth });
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
pub fn resumed(agent: Agent, records: &[Value], owner: (i64, &str)) -> Option<String> {
    let mut own = records.iter().filter(|r| r.obj("owner").and_then(|o| o.int("pid")) == Some(owner.0));
    let (Some(record), None) = (own.next(), own.next()) else { return None };
    // One Rex worked out from the program's arguments says what was started, not what is open.
    let reported = record.get("source").is_none_or(Value::is_null) && record.obj("owner").and_then(|o| o.str("name")) == Some(owner.1);
    if !reported || !agent.is_called(record.str("program")?) {
        return None;
    }
    let words = record.get("reported_command").filter(|c| !c.is_null()).or_else(|| record.get("command"))?.as_array()?;
    let words: Vec<&str> = words.iter().map(Value::as_str).collect::<Option<_>>()?;
    let id = named(agent, &words)?;
    (is_id(id) && (agent == Agent::Pi || is_uuid(id))).then(|| id.to_string())
}

/// Whether any resume record of a pane is about the process `pid`.
pub fn is_told_of(records: &[Value], pid: u32) -> bool {
    records.iter().any(|r| r.obj("owner").and_then(|o| o.int("pid")) == Some(pid.into()))
}

/// Whether the agent with the process `pid` keeps its thread to itself, and not in the service that
/// Codex's others share (`--no-daemon`): that one may have the same thread, for somebody else.
pub fn is_apart(records: &[Value], pid: u32) -> bool {
    let words = |r: &Value, k: &str| r.get(k).and_then(Value::as_array).is_some_and(|w| w.iter().any(|w| w.as_str() == Some("--no-daemon")));
    records.iter().any(|r| r.obj("owner").and_then(|o| o.int("pid")) == Some(pid.into()) && (words(r, "command") || words(r, "reported_command")))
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

/// The session an agent has open.
#[derive(Clone, Debug, PartialEq)]
pub struct Session {
    pub id: String,
    /// The folder of its file, for an agent that says so itself (Qwen Code).
    folder: Option<PathBuf>,
    /// The agent's own note named it, and not Rex. One that goes from one to the other during a
    /// turn is not the same.
    pub noted: bool,
}

impl Session {
    /// One that Rex named.
    pub fn new(id: String) -> Session {
        Session { id, folder: None, noted: false }
    }
}

/// The file of a session as it was when it was looked at.
#[derive(Clone, Debug, PartialEq)]
pub struct Kept {
    path: PathBuf,
    /// Which file that is, whatever has its name later.
    id: (u64, u64),
    /// How long it was.
    pub len: u64,
}

impl Kept {
    fn at(path: PathBuf) -> Sure<Kept> {
        let file = open(&path).ok_or(Unsure)?;
        let len = file.metadata().map_err(|_| Unsure)?.len();
        Ok(Kept { id: crate::platform::file_id(&file).ok_or(Unsure)?, len, path })
    }

    /// The same file, open.
    pub fn open(&self) -> Option<File> {
        open(&self.path).filter(|f| crate::platform::file_id(f) == Some(self.id))
    }

    /// Whether `later` is this file, which has at most grown since.
    pub fn grew_to(&self, later: &Kept) -> bool {
        (&self.path, self.id) == (&later.path, later.id) && self.len <= later.len
    }
}

/// The regular file of this user at `path`, a path without a link in it.
fn open(path: &Path) -> Option<File> {
    let file = crate::platform::open_owned(path)?;
    // A folder on the way that was swapped for a link since the search.
    (path.canonicalize().ok()? == path).then_some(file)
}

/// The agent's own folder, with the links in its path followed this once.
pub fn root(agent: Agent, home: &Path) -> Option<PathBuf> {
    let folder = match agent {
        Agent::Claude => ".claude",
        Agent::Codex => ".codex",
        Agent::Pi => ".pi/agent",
        Agent::Qwen => ".qwen",
    };
    home.join(folder).canonicalize().ok()
}

/// The folder `name` in `folder`. None when there is nothing of that name.
fn below(folder: &Path, name: &str) -> Sure<Option<PathBuf>> {
    let path = folder.join(name);
    match std::fs::symlink_metadata(&path) {
        Ok(m) if m.is_dir() => Ok(Some(path)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        _ => Err(Unsure),
    }
}

/// A search under one place, with a limit on all it looks at and on the time.
pub struct Search {
    left: usize,
    until: Instant,
}

impl Search {
    pub fn new(until: Instant) -> Search {
        Search { left: NAMES, until }
    }

    /// Asked before each folder, name and file.
    fn goes_on(&mut self) -> Sure<()> {
        self.left = self.left.checked_sub(1).filter(|_| Instant::now() < self.until).ok_or(Unsure)?;
        Ok(())
    }

    fn names(&mut self, folder: &Path) -> Sure<Vec<std::fs::DirEntry>> {
        self.goes_on()?;
        let mut found = vec![];
        for entry in std::fs::read_dir(folder).map_err(|_| Unsure)? {
            self.goes_on()?;
            found.push(entry.map_err(|_| Unsure)?);
        }
        Ok(found)
    }

    /// The folders `depth` levels below `root`. No link is followed.
    fn folders(&mut self, root: &Path, depth: usize) -> Sure<Vec<PathBuf>> {
        let mut level = vec![root.to_path_buf()];
        for _ in 0..depth {
            let mut next = vec![];
            for folder in level {
                for entry in self.names(&folder)? {
                    if entry.file_type().map_err(|_| Unsure)?.is_dir() {
                        next.push(entry.path());
                    }
                }
            }
            level = next;
        }
        Ok(level)
    }

    /// The one file `depth` folders below `root` whose name `is` takes. None when there is none.
    fn one_file(&mut self, root: &Path, depth: usize, is: impl Fn(&str) -> bool) -> Sure<Option<Kept>> {
        let mut found = vec![];
        for folder in self.folders(root, depth)? {
            found.extend(self.names(&folder)?.into_iter().filter(|e| e.file_name().to_str().is_some_and(&is)).map(|e| e.path()));
        }
        match found.len() {
            0 => Ok(None),
            1 => Kept::at(found.remove(0)).map(Some),
            _ => Err(Unsure),
        }
    }
}

/// The file the agent keeps of `session` under its own folder `root`. None while there is none:
/// an agent makes it with the first message.
pub fn file(agent: Agent, root: &Path, session: &Session, mut search: Search) -> Sure<Option<Kept>> {
    let id = &session.id;
    let (folder, depth) = match agent {
        Agent::Claude => ("projects", 1),
        Agent::Codex => ("sessions", 3),
        Agent::Pi => ("sessions", 1),
        Agent::Qwen => {
            let path = session.folder.as_ref().ok_or(Unsure)?.join(format!("{id}.jsonl"));
            return match std::fs::symlink_metadata(&path) {
                Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
                _ => Kept::at(path).map(Some),
            };
        }
    };
    let Some(folder) = below(root, folder)? else { return Ok(None) };
    let (whole, part) = match agent {
        // `rollout-<time>-<id>.jsonl`; a session that was taken back to an earlier turn adds
        // `_<another id>` to a second file.
        Agent::Codex => (format!("-{id}.jsonl"), Some(format!("-{id}_"))),
        Agent::Pi => (format!("_{id}.jsonl"), None),
        _ => (format!("{id}.jsonl"), None),
    };
    search.one_file(&folder, depth, |n| match &part {
        _ if agent == Agent::Claude => n == whole,
        Some(part) => n.starts_with("rollout-") && (n.ends_with(&whole) || (n.contains(part) && n.ends_with(".jsonl"))),
        None => n.ends_with(&whole),
    })
}

/// Whether Claude Code's own note of what process `pid` has open, under its folder `root`, does
/// not speak against the session `id`. It is no documented file, so it may be missing.
pub fn agrees(root: &Path, pid: u32, id: &str) -> bool {
    note_of(root, pid).is_ok_and(|note| note.is_none_or(|n| n.str("sessionId") == Some(id)))
}

/// Whether Claude Code's process `pid` is known to have the session `id` open: Rex says so, whose word
/// is `told`, or its own note, and neither of them names another.
pub fn is_open(root: &Path, pid: u32, told: Option<&str>, id: &str) -> bool {
    let Ok(note) = note_of(root, pid) else { return false };
    let words = [told.map(Some), note.as_ref().map(|n| n.str("sessionId"))];
    words.iter().any(Option::is_some) && words.iter().flatten().all(|w| *w == Some(id))
}

/// That note, if there is one.
fn note_of(root: &Path, pid: u32) -> Sure<Option<Value>> {
    below(root, "sessions")?.map_or(Ok(None), |folder| small(&folder.join(format!("{pid}.json"))))
}

/// The session Claude Code's process has open, by its own note alone. Claude Code tells Rex nothing
/// of its session: a hook does, which `rex skill setup` puts into its settings, so without that no
/// resume record is there. On Linux the note has the start of its process, as the system counts it.
/// Elsewhere it isn't known to say for certain whose it is, so there it gives nothing.
pub fn claimed(root: &Path, process: &Running) -> Option<Session> {
    let note = small(&below(root, "sessions").ok()??.join(format!("{}.json", process.pid))).ok()??;
    let start = process.birth.mark.rsplit_once(':')?.1;
    let id = note.str("sessionId").filter(|id| is_uuid(id))?;
    (OS == Os::Linux && note.int("pid") == Some(process.pid.into()) && note.str("procStart") == Some(start)).then(|| Session { noted: true, ..Session::new(id.into()) })
}

/// The session Qwen Code's process has open, by the file `<id>.runtime.json` it keeps for other
/// programs beside the session's own. It takes the old one away when it opens another, and
/// leaves the last one behind when it ends. None unless exactly one names this process, by its
/// id and its start.
pub fn noted(root: &Path, process: &Running, mut search: Search) -> Option<Session> {
    let mut found = vec![];
    for project in search.folders(&below(root, "projects").ok()??, 1).ok()? {
        search.goes_on().ok()?;
        // A project without a session has no such folder.
        let Some(folder) = below(&project, "chats").ok()? else { continue };
        for entry in search.names(&folder).ok()? {
            let Some(id) = entry.file_name().to_str().and_then(|n| n.strip_suffix(".runtime.json")).map(String::from) else { continue };
            search.goes_on().ok()?;
            let Some(note) = small(&entry.path()).ok()? else { continue };
            // One without the start may be an earlier process's as well as this one's.
            if note.int("pid") == Some(process.pid.into()) && note.str("proc_start").is_none_or(|start| start == process.birth.mark) {
                let known = note.int("schema_version") == Some(1) && note.str("proc_start").is_some() && note.str("session_id") == Some(&id) && is_uuid(&id);
                found.push(known.then(|| Session { id, folder: Some(folder.clone()), noted: true })?);
            }
        }
    }
    if found.len() == 1 { found.pop() } else { None }
}

/// A small JSON file of this user's, not a link. None when there is nothing of that name.
fn small(path: &Path) -> Sure<Option<Value>> {
    use std::io::Read;
    if std::fs::symlink_metadata(path).is_err_and(|e| e.kind() == ErrorKind::NotFound) {
        return Ok(None);
    }
    let mut data = vec![];
    crate::platform::open_owned(path).ok_or(Unsure)?.take(SIDECAR + 1).read_to_end(&mut data).map_err(|_| Unsure)?;
    if data.len() as u64 > SIDECAR { Err(Unsure) } else { serde_json::from_slice(&data).map(Some).map_err(|_| Unsure) }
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
        resumed(agent, records, (500, "agent"))
    }

    #[test]
    fn a_resume_command_names_its_session_in_the_agents_own_form_only() {
        let named = |agent: Agent, words: Value| resume(agent, &[record(agent.program(), words)]).is_some();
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
    fn real_records_and_notes_name_the_session_of_their_file() {
        use crate::agents::{recorded, tests::RECORDED};
        for (agent, name) in RECORDED {
            let real = recorded(name);
            let (owner, records) = (&real["status"]["owner"], real["resume"].as_array().unwrap());
            let (pid, called) = (owner.int("pid").unwrap(), owner.str("name").unwrap());
            // Qwen Code tells Rex nothing.
            assert_eq!(resumed(agent, records, (pid, called)).as_deref(), (agent != Agent::Qwen).then_some(ID), "{name}");
            let home = home(name).canonicalize().unwrap();
            put(&home, real.str("file").unwrap(), "x");
            let root = root(agent, &home).unwrap();
            let mark = match agent {
                Agent::Claude => format!("boot:{}", real["note"].str("procStart").unwrap()),
                Agent::Qwen => real["note"].str("proc_start").unwrap().into(),
                _ => String::new(),
            };
            let process = Running { pid: pid.try_into().unwrap(), birth: born(&mark) };
            let session = match agent {
                Agent::Claude => {
                    put(&home, &format!(".claude/sessions/{pid}.json"), &real["note"].to_string());
                    assert!(agrees(&root, process.pid, ID) && !agrees(&root, process.pid, OTHER));
                    Session::new(ID.into())
                }
                Agent::Qwen => {
                    let file = Path::new(real.str("file").unwrap()).with_extension("runtime.json");
                    put(&home, file.to_str().unwrap(), &real["note"].to_string());
                    noted(&root, &process, soon()).unwrap()
                }
                _ => Session::new(ID.into()),
            };
            assert_eq!(session.id, ID);
            assert!(file(agent, &root, &session, soon()).unwrap().is_some(), "{name}");
            std::fs::remove_dir_all(home).unwrap();
        }
    }

    #[test]
    fn claudes_note_alone_names_the_session_of_a_process_with_its_start() {
        let home = home("claimed");
        let real = crate::agents::recorded("claude")["note"].clone();
        let pid: u32 = real.int("pid").unwrap().try_into().unwrap();
        let mark = format!("boot:{}", real.str("procStart").unwrap());
        let process = Running { pid, birth: born(&mark) };
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        let of = |process: &Running| claimed(&root(Agent::Claude, &home).unwrap(), process).map(|s| s.id);
        assert_eq!(of(&process), None, "no note");
        put(&home, &format!(".claude/sessions/{pid}.json"), &real.to_string());
        // Elsewhere the note isn't known to say when its process started.
        assert_eq!(of(&process).as_deref(), (OS == Os::Linux).then_some(ID));
        assert_eq!(of(&Running { pid, birth: born("boot:1") }), None, "an earlier process with this id");
        for (field, bad) in [("procStart", json!(null)), ("pid", json!(pid + 1)), ("sessionId", json!("../x")), ("sessionId", json!(null))] {
            let mut note = real.clone();
            note[field] = bad;
            put(&home, &format!(".claude/sessions/{pid}.json"), &note.to_string());
            assert_eq!(of(&process), None, "{field}");
        }
        std::fs::remove_dir_all(home).unwrap();
        // It counts only while Rex has nothing of that process.
        let told = [record("claude", json!(["claude", "--continue"]))];
        assert!(is_told_of(&told, 500) && !is_told_of(&told, 501) && !is_told_of(&[], 500));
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
        let apart = |r: Value| is_apart(&[r], 500);
        assert!(apart(with("command", json!(["codex", "resume", ID, "--no-daemon"]))) && apart(with("reported_command", json!(["codex", "--no-daemon"]))) && !apart(good.clone()));
        for bad in [
            with("owner", json!({"pid": 500, "name": "someone"})),
            with("source", json!("detected")),
            with("program", json!("codex")),
            with("reported_command", json!(["claude", "--continue"])),
        ] {
            assert_eq!(resume(Agent::Claude, &[bad.clone()]), None, "{bad}");
        }
    }

    /// A process's parent, start and whether it is this user's.
    type Told = (u32, &'static str, bool);

    #[derive(Default)]
    struct Computer {
        processes: HashMap<u32, Told>,
    }

    impl Sense for Computer {
        fn read(&self) -> crate::desk::Reading {
            Default::default()
        }
        fn process(&self, pid: u32) -> Option<Process> {
            self.processes.get(&pid).map(|(ppid, _, mine)| Process { ppid: *ppid, uid: crate::platform::user_id().wrapping_add((!mine).into()), ..Default::default() })
        }
        fn birth(&self, pid: u32) -> Option<Birth> {
            self.processes.get(&pid).map(|p| born(p.1))
        }
    }

    fn born(mark: &str) -> Birth {
        Birth { mark: mark.into(), by: 10.0 }
    }

    #[test]
    fn the_agent_is_this_users_and_in_the_pane() {
        // login 100 (root's) started zsh 200, that the agent 500. 600 has another pane.
        let told: [(u32, Told); 9] = [
            (100, (50, "1", false)),
            (200, (100, "2", true)),
            (500, (200, "10", true)),
            (600, (300, "10", true)),
            (300, (50, "1", true)),
            (50, (1, "0", true)),
            (700, (200, "10", false)),
            (800, (801, "1", true)),
            (801, (800, "1", true)),
        ];
        let c = Computer { processes: HashMap::from(told) };
        let agent = Some(agent());
        assert_eq!(process(&c, 500, 100), agent);
        assert_eq!(process(&c, 500, 500), agent);
        assert!(process(&c, 500, 300).is_none(), "another pane's");
        assert!(process(&c, 600, 100).is_none());
        assert!(process(&c, 700, 100).is_none(), "another user's");
        assert!(process(&c, 999, 100).is_none(), "no such process here");
        assert!(process(&c, 800, 100).is_none(), "a circle ends");
        // The id was given to a new process a moment later.
        let c = Computer { processes: HashMap::from([(500, (200, "10.5", true)), (200, (100, "2", true))]) };
        assert!(process(&c, 500, 100).is_some_and(|p| Some(p) != agent));
    }

    fn agent() -> Running {
        Running { pid: 500, birth: born("10") }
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

    fn soon() -> Search {
        Search::new(Instant::now() + std::time::Duration::from_secs(20))
    }

    fn find(agent: Agent, home: &Path, id: &str) -> Sure<Option<Kept>> {
        file(agent, &root(agent, home).ok_or(Unsure)?, &Session::new(id.into()), soon())
    }

    fn opens(agent: Agent, home: &Path, id: &str) -> bool {
        find(agent, home, id).is_ok_and(|kept| kept.is_some_and(|k| k.open().is_some()))
    }

    #[test]
    fn a_session_has_exactly_one_file_of_its_name() {
        let home = home("files");
        for (agent, id, at, again) in [
            (Agent::Claude, ID, format!(".claude/projects/-app/{ID}.jsonl"), format!(".claude/projects/-other/{ID}.jsonl")),
            (Agent::Codex, ID, format!(".codex/sessions/2026/12/26/rollout-2026-12-26T10-00-00-{ID}.jsonl"), format!(".codex/sessions/2026/12/27/rollout-2026-12-27T10-00-00-{ID}_{OTHER}.jsonl")),
            (Agent::Pi, "abc", ".pi/agent/sessions/--app--/2026_abc.jsonl".into(), ".pi/agent/sessions/--b--/2027_abc.jsonl".into()),
        ] {
            assert_eq!(find(agent, &home, id), Err(Unsure), "{agent:?}: no folder of its own");
            put(&home, &at.replace(id, "another"), "x");
            assert_eq!(find(agent, &home, id), Ok(None), "{agent:?}: not made yet");
            put(&home, &at, "x");
            assert!(opens(agent, &home, id), "{agent:?}");
            // Out of time before all of it was looked through.
            assert_eq!(file(agent, &root(agent, &home).unwrap(), &Session::new(id.into()), Search::new(Instant::now())), Err(Unsure));
            assert_eq!(find(agent, &home, OTHER), Ok(None), "{agent:?}: another session");
            put(&home, &again, "x");
            assert_eq!(find(agent, &home, id), Err(Unsure), "{agent:?}: two files");
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn claudes_own_note_must_not_name_another_session() {
        let home = home("note");
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        let fine = || agrees(&root(Agent::Claude, &home).unwrap(), 500, ID);
        let is_open = |told: Option<&str>| super::is_open(&root(Agent::Claude, &home).unwrap(), 500, told, ID);
        assert!(fine(), "no such folder");
        // One of the two has to name it, and neither may name another.
        assert!(is_open(Some(ID)) && !is_open(None) && !is_open(Some(OTHER)));
        put(&home, ".claude/sessions/501.json", &json!({"pid": 501, "sessionId": OTHER}).to_string());
        assert!(fine(), "no note of this process");
        for (note, as_it_should) in [(json!({"sessionId": ID}).to_string(), true), (json!({"sessionId": OTHER}).to_string(), false), (json!({"pid": 500}).to_string(), false), ("{\"sess".into(), false)] {
            put(&home, ".claude/sessions/500.json", &note);
            assert_eq!(fine(), as_it_should, "{note}");
            assert_eq!((is_open(Some(ID)), is_open(None), is_open(Some(OTHER))), (as_it_should, as_it_should, false), "{note}");
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn another_file_under_the_same_name_is_not_the_one_that_was_seen() {
        let home = home("replaced");
        let path = put(&home, &format!(".claude/projects/-app/{ID}.jsonl"), "one\n");
        let first = find(Agent::Claude, &home, ID).unwrap().unwrap();
        std::fs::write(&path, "one\ntwo\n").unwrap();
        let grown = find(Agent::Claude, &home, ID).unwrap().unwrap();
        assert!(first.open().is_some() && first.grew_to(&grown) && !grown.grew_to(&first));
        // Rotated: the old file is still there under another name.
        std::fs::rename(&path, home.join("old")).unwrap();
        std::fs::write(&path, "one\ntwo\nthree\n").unwrap();
        let another = find(Agent::Claude, &home, ID).unwrap().unwrap();
        assert!(first.open().is_none() && !first.grew_to(&another) && another.open().is_some());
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
        let found = || opens(Agent::Claude, &home, ID);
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
        let first = find(Agent::Claude, &home, ID).unwrap().unwrap();
        assert!(first.open().is_some());
        let folder = kept.parent().unwrap();
        std::fs::rename(folder, home.join("elsewhere/-app")).unwrap();
        symlink(home.join("elsewhere/-app"), folder).unwrap();
        assert!(first.open().is_none() && !found());
        std::fs::remove_file(folder).unwrap();
        std::fs::rename(home.join("elsewhere/-app"), folder).unwrap();
        assert!(found());
        // The folder that is searched is one.
        let projects = home.join(".claude/projects");
        std::fs::rename(&projects, home.join("elsewhere/projects")).unwrap();
        symlink(home.join("elsewhere/projects"), &projects).unwrap();
        assert_eq!(find(Agent::Claude, &home, ID), Err(Unsure));
        std::fs::remove_file(&projects).unwrap();
        std::fs::rename(home.join("elsewhere/projects"), &projects).unwrap();
        // So are those of the agents' notes.
        std::fs::create_dir_all(home.join("elsewhere/sessions")).unwrap();
        symlink(home.join("elsewhere/sessions"), home.join(".claude/sessions")).unwrap();
        assert!(!agrees(&root(Agent::Claude, &home).unwrap(), 500, ID));
        let sees = || noted(&root(Agent::Qwen, &home).unwrap(), &agent(), soon()).is_some();
        let note = put(&home, &format!(".qwen/projects/-app/chats/{ID}.runtime.json"), &qwen(ID, 500, json!("10")));
        assert!(sees());
        let chats = note.parent().unwrap();
        std::fs::rename(chats, home.join("elsewhere/chats")).unwrap();
        symlink(home.join("elsewhere/chats"), chats).unwrap();
        assert!(!sees());
        // The agent's own folder may be one.
        std::fs::rename(home.join(".claude"), home.join("elsewhere/claude")).unwrap();
        symlink(home.join("elsewhere/claude"), home.join(".claude")).unwrap();
        assert!(found());
        std::fs::remove_dir_all(home).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_folder_that_cannot_be_read_could_hold_a_second_file() {
        use std::os::unix::fs::PermissionsExt;
        let home = home("unread");
        put(&home, &format!(".claude/projects/-app/{ID}.jsonl"), "x");
        let shut = home.join(".claude/projects/-shut");
        std::fs::create_dir(&shut).unwrap();
        put(&home, &format!(".qwen/projects/-app/chats/{ID}.runtime.json"), &qwen(ID, 500, json!("10")));
        let chats = home.join(".qwen/projects/-shut/chats");
        std::fs::create_dir_all(&chats).unwrap();
        let sees = || (opens(Agent::Claude, &home, ID), noted(&root(Agent::Qwen, &home).unwrap(), &agent(), soon()).is_some());
        assert_eq!(sees(), (true, true));
        for folder in [&shut, &chats] {
            std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0)).unwrap();
        }
        // An administrator reads them all the same.
        if std::fs::read_dir(&shut).is_err() {
            assert_eq!(sees(), (false, false));
        }
        for folder in [&shut, &chats] {
            std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    fn qwen(id: &str, pid: u32, start: Value) -> String {
        json!({"schema_version": 1, "pid": pid, "proc_start": start, "session_id": id, "started_at": 1001.5}).to_string()
    }

    #[test]
    fn qwens_note_names_the_open_session_of_a_living_process() {
        let home = home("qwen");
        let at = |id: &str| format!(".qwen/projects/-app/chats/{id}.runtime.json");
        std::fs::create_dir_all(home.join(".qwen/projects/-empty")).unwrap();
        let of = |process: &Running| noted(&root(Agent::Qwen, &home).unwrap(), process, soon()).map(|s| s.id);
        assert_eq!(of(&agent()), None);
        let first = put(&home, &at(ID), &qwen(ID, 500, json!("10")));
        assert_eq!(of(&agent()).as_deref(), Some(ID));
        assert_eq!(of(&Running { pid: 501, ..agent() }), None);
        assert_eq!(of(&Running { birth: born("11"), ..agent() }), None, "a later process with the same id");
        // Left behind by an earlier process with this id; then a second one of this process, or
        // one that doesn't say whose it is, or that can't be read.
        put(&home, &at(OTHER), &qwen(OTHER, 500, json!("9")));
        assert_eq!(of(&agent()).as_deref(), Some(ID));
        for bad in [qwen(OTHER, 500, json!("10")), qwen(OTHER, 500, json!(null)), "{\"pid".into()] {
            put(&home, &at(OTHER), &bad);
            assert_eq!(of(&agent()), None, "{bad}");
        }
        // The agent opened another session: the old note is gone.
        std::fs::remove_file(first).unwrap();
        put(&home, &at(OTHER), &qwen(OTHER, 500, json!("10")));
        assert_eq!(of(&agent()).as_deref(), Some(OTHER));
        for bad in [qwen(OTHER, 500, json!(null)), qwen(ID, 500, json!("10")), qwen(OTHER, 500, json!("10")).replace("\"schema_version\":1", "\"schema_version\":2")] {
            put(&home, &at(OTHER), &bad);
            assert_eq!(of(&agent()), None, "{bad}");
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn a_search_asks_for_each_folder_name_and_file_whether_to_go_on() {
        let home = home("limit");
        let empty = home.join(".qwen/projects/-empty");
        std::fs::create_dir_all(&empty).unwrap();
        for (id, pid) in [(ID, 500), (OTHER, 501)] {
            put(&home, &format!(".qwen/projects/-app/chats/{id}.runtime.json"), &qwen(id, pid, json!("10")));
        }
        let root = root(Agent::Qwen, &home).unwrap();
        let sees = |left: usize| noted(&root, &agent(), Search { left, ..soon() }).is_some();
        // `projects` and its two names, each of these, `chats` and its two names, and each of those.
        assert!(sees(3 + 2 + 3 + 2) && !sees(3 + 2 + 3 + 1));
        assert!(Search::new(Instant::now()).names(&empty).is_err());
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn qwens_session_is_the_file_beside_its_note() {
        let home = home("beside");
        put(&home, &format!(".qwen/projects/-a/chats/{ID}.runtime.json"), &qwen(ID, 500, json!("10")));
        // A copy in another project, while its own is not there.
        put(&home, &format!(".qwen/projects/-b/chats/{ID}.jsonl"), "x");
        let root = root(Agent::Qwen, &home).unwrap();
        let session = noted(&root, &agent(), soon()).unwrap();
        assert_eq!(file(Agent::Qwen, &root, &session, soon()), Ok(None));
        let own = put(&home, &format!(".qwen/projects/-a/chats/{ID}.jsonl"), "own");
        let kept = file(Agent::Qwen, &root, &session, soon()).unwrap().unwrap();
        assert_eq!((kept.path, kept.len), (own.canonicalize().unwrap(), 3));
        std::fs::remove_dir_all(home).unwrap();
    }
}
