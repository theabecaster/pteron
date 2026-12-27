//! `last_answer`: the final answer of the turn that an agent in a pane just ended, as text, for a
//! phone that someone at this computer allowed (grants.rs).
//!
//! The answer comes out of the file in which the agent keeps its session. Several sessions, turns
//! and panes look alike from outside, so it is given only when all of this holds, and otherwise
//! the phone is told to open the pane. Nothing here guesses.
//!
//! 1. Beacon saw the turn begin and end itself, and the phone names that end: the record and the
//!    time of its report (turns.rs). The record still says so, before and after the file is read.
//! 2. The agent's process is known, runs in that pane on this computer, and has the session open
//!    (session.rs), before and after.
//! 3. The newest turn in the file ended well, with an answer written between those two times and
//!    right before the second (`fits`, read.rs). A turn whose rows have not reached the file
//!    leaves the answer of the one before it there, which is too old.
//!
//! A file is read only when a phone asks. The answer goes into the reply and nowhere else: it is
//! not kept, and the log has only how a request ended. All of the reading is done on a thread of
//! its own.

pub mod grants;
mod read;
mod session;
pub mod turns;

use crate::idle::Sense;
use crate::platform::{Os, OS};
use crate::rex::Conn;
use crate::util::{now, Json};
use read::Tail;
use serde_json::{json, Value};
use session::Running;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::OwnedMutexGuard;
use turns::Turn;

/// How long one request may take. Rex waits 10 s for an answer.
const WAIT: Duration = Duration::from_secs(6);
/// How long after the end of a turn its last rows are waited for, in seconds.
const SETTLE: f64 = 1.0;
/// While a turn ended less than this long ago, a file without its answer is read again.
const LATE: f64 = 4.0;
const AGAIN: Duration = Duration::from_millis(500);
/// How long before the end of its turn an answer may have been written: an agent runs its hooks
/// in between. Of 15,349 turns of Claude Code the longest such time was 1.4 s.
const BEFORE_END: f64 = 5.0;
/// How long after it, by clocks and buffers.
const AFTER_END: f64 = 2.0;
/// The most bytes of an answer.
const TEXT: usize = 64 * 1024;
/// What is kept free in a reply for the words around the result.
const ENVELOPE: usize = 4096;

/// The agents whose answers can be read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Agent {
    Claude,
    Codex,
    Pi,
    Qwen,
}

impl Agent {
    const ALL: [Agent; 4] = [Agent::Claude, Agent::Codex, Agent::Pi, Agent::Qwen];

    /// What it calls itself in its status record.
    fn app(self) -> &'static str {
        match self {
            Agent::Claude => "claude",
            Agent::Codex => "codex",
            Agent::Pi => "pi",
            Agent::Qwen => "qwen-code",
        }
    }

    /// Codex tells Rex of its session on macOS and Linux only.
    fn is_here(self) -> bool {
        self != Agent::Codex || OS != Os::Windows
    }

    /// Whether a program's name or path is this agent's.
    fn is_called(self, program: &str) -> bool {
        let name = program.rsplit(['/', '\\']).next().unwrap_or(program).to_ascii_lowercase();
        let name = name.strip_suffix(".exe").unwrap_or(&name);
        // Some packages of Codex add the system it is for: `codex-aarch64-apple-darwin`.
        name == self.app() || (self == Agent::Codex && name.starts_with("codex-"))
    }
}

/// The names of those agents, as a status record's `app` has them.
pub fn supported() -> Vec<&'static str> {
    Agent::ALL.into_iter().filter(|a| a.is_here()).map(Agent::app).collect()
}

/// Which end of a turn a phone asks about.
#[derive(Clone, Debug, PartialEq)]
pub struct Ask {
    pub session: String,
    pub block: String,
    /// The status record's id. Empty: the root record.
    pub record: String,
    /// The record's `updated_at`, as Rex wrote it.
    pub at: String,
}

impl Ask {
    pub fn parse(args: &Value) -> Option<Ask> {
        let get = |k: &str| args.str(k).filter(|v| v.len() <= 200).map(String::from);
        Some(Ask { session: get("session")?, block: get("block")?, record: get("record")?, at: get("at")? })
    }
}

/// Why there is no answer. What exactly was missing is not told: the phone opens the pane.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    NotSupported,
    NotAvailable,
    Busy,
}

impl Refusal {
    /// The error's `code` and `message`.
    pub fn words(self) -> (&'static str, &'static str) {
        match self {
            Refusal::NotSupported => ("not_supported", concat!(crate::beacon_name!(), " can't read this agent's answers.")),
            Refusal::NotAvailable => ("not_available", "The answer can't be read. Open the pane to see it."),
            Refusal::Busy => ("busy", "Another answer is being read. Try again."),
        }
    }
}

type Answer<T> = Result<T, Refusal>;

/// The three actions as `client.keymap` declares them.
pub fn declared() -> [Value; 3] {
    [
        json!({
            "name": "allow_agents", "kind": "client", "category": crate::brand::BEACON,
            "title": "Allow Reading Agents' Answers",
            "description": "Let the calling iPhone read the last answer of an agent on this computer. Needs a code that was given at this computer.",
            "args": {"type": "object", "properties": {
                "allow": {"type": "array", "items": {"type": "string"}, "description": "What to allow: answers."},
                "key": {"type": "string", "description": "The iPhone's public key for this, base64 of 32 bytes."},
                "seal": {"type": "string", "description": "Made with the code over this request, base64."}
            }}
        }),
        json!({
            "name": "revoke_agents", "kind": "client", "category": crate::brand::BEACON,
            "title": "Stop Allowing Agents' Answers",
            "description": "Take back what allow_agents allowed the calling iPhone.",
            "args": {"type": "object", "properties": {}}
        }),
        json!({
            "name": "last_answer", "kind": "client", "category": crate::brand::BEACON,
            "title": "Read an Agent's Last Answer",
            "description": "The final answer of the turn that an agent in a pane just ended, as text. Only for an iPhone that was allowed at this computer.",
            "args": {"type": "object", "properties": {
                "session": {"type": "string"},
                "block": {"type": "string", "description": "The pane."},
                "record": {"type": "string", "description": "The id of the status record that says done."},
                "at": {"type": "string", "description": "That record's updated_at."},
                "signature": {"type": "string", "description": "Made with the iPhone's key over this request, base64."}
            }}
        }),
    ]
}

/// What Beacon knows of the agents' sessions.
pub struct Agents {
    pub turns: Mutex<turns::Turns>,
    pub grants: Mutex<grants::Grants>,
    /// The user's home folder, where the agents keep their own.
    home: PathBuf,
    /// Held while an answer is read: one at a time.
    reading: Arc<tokio::sync::Mutex<()>>,
}

impl Agents {
    pub fn new(grants: grants::Grants, home: PathBuf) -> Agents {
        Agents { turns: Mutex::default(), grants: Mutex::new(grants), home, reading: Arc::default() }
    }

    /// The answer that ended `turn`, with whether it was cut. `conn` is the server of the pane,
    /// which has to be this computer's.
    pub async fn answer(&self, conn: &Conn, sense: Arc<dyn Sense>, ask: &Ask, turn: Option<Turn>) -> Answer<Value> {
        let reading = self.reading.clone().try_lock_owned().map_err(|_| Refusal::Busy)?;
        let room = conn.max_message().saturating_sub(ENVELOPE);
        tokio::time::timeout(WAIT, self.read(conn, sense, ask, turn, room, reading)).await.unwrap_or(Err(Refusal::NotAvailable))
    }

    async fn read(&self, conn: &Conn, sense: Arc<dyn Sense>, ask: &Ask, turn: Option<Turn>, room: usize, reading: OwnedMutexGuard<()>) -> Answer<Value> {
        let before = Pane::look(conn, ask).await?;
        let turn = turn.ok_or(Refusal::NotAvailable)?;
        let soon = (turn.ended + SETTLE - now()).clamp(0.0, SETTLE);
        tokio::time::sleep(Duration::from_secs_f64(soon)).await;
        let (home, pane) = (self.home.clone(), before.clone());
        let found = tokio::task::spawn_blocking(move || {
            let _reading = reading;
            loop {
                let found = pane.answer(&home, &*sense, turn);
                if found.is_some() || now() > turn.ended + LATE {
                    return found;
                }
                std::thread::sleep(AGAIN);
            }
        });
        let (answer, id) = found.await.ok().flatten().ok_or(Refusal::NotAvailable)?;
        // The agent may have gone on, or been given another session, while the file was read.
        if !Pane::look(conn, ask).await?.is_still(&before, &id, turn) {
            return Err(Refusal::NotAvailable);
        }
        let (text, cut) = shown(&answer, room);
        Ok(json!({"text": text, "cut": cut}))
    }
}

/// Whether an answer written at `at` can be the one that ended `turn`.
fn fits(turn: Turn, at: f64) -> bool {
    (turn.began..=turn.ended + AFTER_END).contains(&at) && turn.ended - at <= BEFORE_END
}

/// What Rex says of the agent in a pane: its record says "done" at the time asked about.
#[derive(Clone)]
struct Pane {
    agent: Agent,
    pid: u32,
    owner: String,
    /// The pane's own process, the first one Rex started there.
    child: u32,
    resumes: Vec<Value>,
}

impl Pane {
    async fn look(conn: &Conn, ask: &Ask) -> Answer<Pane> {
        let of = |method: &str| {
            let method = format!("com.superlogical.terminal.{method}");
            async move { conn.call(&method, json!({"session_id": ask.session, "block_id": ask.block, "args": {}})).await.map_err(|_| Refusal::NotAvailable) }
        };
        let status = of("program_status").await?;
        let records = status.arr("records");
        let record = records.iter().find(|r| r.str("id").unwrap_or("") == ask.record).ok_or(Refusal::NotAvailable)?;
        let app = record.str("effective_app").or_else(|| record.str("app")).unwrap_or("");
        let agent = Agent::ALL.into_iter().find(|a| a.is_here() && a.app() == app).ok_or(Refusal::NotSupported)?;
        if record.str("state") != Some("done") || record.str("updated_at") != Some(&ask.at) {
            return Err(Refusal::NotAvailable);
        }
        let pid = |v: Option<&Value>| v.and_then(|p| p.int("pid")).and_then(|p| u32::try_from(p).ok()).filter(|p| *p > 1).ok_or(Refusal::NotAvailable);
        let owner = record.obj("owner");
        let resumes = if agent == Agent::Qwen { vec![] } else { of("program_resume_records").await?.arr("records").into_iter().cloned().collect() };
        let process = of("process").await?;
        Ok(Pane { agent, pid: pid(owner)?, owner: owner.and_then(|o| o.str("name")).unwrap_or("").into(), child: pid(process.obj("child"))?, resumes })
    }

    /// The session the agent has open.
    fn session(&self, home: &std::path::Path, process: Running, turn: Turn) -> Option<String> {
        match self.agent {
            Agent::Qwen => session::noted(home, process, turn.ended),
            _ => self.resumed(turn),
        }
    }

    fn resumed(&self, turn: Turn) -> Option<String> {
        session::resumed(self.agent, &self.resumes, (self.pid.into(), &self.owner), turn.ended)
    }

    /// Whether this is the agent `before` was, with the session `id` open. Of Qwen Code's
    /// session Rex says nothing: that was looked at again where the file was read.
    fn is_still(&self, before: &Pane, id: &str, turn: Turn) -> bool {
        (self.agent, self.pid, &self.owner, self.child) == (before.agent, before.pid, &before.owner, before.child)
            && (self.agent == Agent::Qwen || self.resumed(turn).as_deref() == Some(id))
    }

    /// The answer, out of the session's file, and the session's id. The process and its session
    /// are looked at again once it is read.
    fn answer(&self, home: &std::path::Path, sense: &dyn Sense, turn: Turn) -> Option<(String, String)> {
        let process = session::process(sense, self.pid, self.child, turn.began)?;
        let id = self.session(home, process, turn)?;
        let file = session::file(self.agent, home, &id, process)?;
        let answer = Tail::read(file.open()?)?.answer(self.agent).filter(|a| fits(turn, a.at))?;
        let same = session::process(sense, self.pid, self.child, turn.began) == Some(process)
            && self.session(home, process, turn).as_ref() == Some(&id)
            && session::file(self.agent, home, &id, process).as_ref() == Some(&file);
        same.then_some((answer.text, id))
    }
}

/// The text as it goes out: without control characters, and no more than `TEXT` bytes and what
/// `room` bytes of JSON hold. True when some of its end was left out.
fn shown(answer: &str, room: usize) -> (String, bool) {
    let mut text: String = answer.replace("\r\n", "\n").chars().filter(|c| !c.is_control() || ['\n', '\t'].contains(c)).collect();
    let whole = text.len();
    let mut most = TEXT;
    loop {
        text.truncate((0..=most.min(text.len())).rev().find(|i| text.is_char_boundary(*i)).unwrap_or(0));
        let written = Value::from(text.as_str()).to_string().len();
        if written <= room || text.is_empty() {
            return (text.clone(), text.len() < whole);
        }
        most = (text.len() * room / written).min(text.len() - 1);
    }
}

#[cfg(all(test, unix))]
pub use read::tests as fixtures;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_answer_belongs_to_the_turn_it_was_written_right_at_the_end_of() {
        let turn = Turn { began: 100.0, ended: 200.0 };
        for (at, fine) in [(199.9, true), (195.0, true), (202.0, true), (194.9, false), (202.1, false), (99.0, false)] {
            assert_eq!(fits(turn, at), fine, "{at}");
        }
        // The answer of the turn before a short one.
        assert!(!fits(Turn { began: 199.0, ended: 200.0 }, 198.9));
    }

    #[test]
    fn an_answer_goes_out_plain_and_no_longer_than_there_is_room() {
        assert_eq!(shown("a\r\nb\tc\u{1b}[31m\u{7}\u{0}\u{9b}d", 1000), ("a\nb\tc[31md".into(), false));
        let (text, cut) = shown(&"é".repeat(TEXT), 1 << 20);
        assert!(cut && text.len() == TEXT && text.chars().all(|c| c == 'é'));
        for room in [0, 1, 2, 3, 50, 999] {
            let (text, cut) = shown(&"\"\n漢".repeat(500), room);
            assert!(cut && (text.is_empty() || Value::from(text.as_str()).to_string().len() <= room), "{room}");
        }
    }

    #[test]
    fn the_agents_that_can_be_read_are_named_as_their_records_name_them() {
        let codex = OS != Os::Windows;
        assert_eq!(supported(), if codex { vec!["claude", "codex", "pi", "qwen-code"] } else { vec!["claude", "pi", "qwen-code"] });
        assert!(Agent::Claude.is_called("C:\\bin\\Claude.exe") && Agent::Codex.is_called("/x/codex-x86_64-unknown-linux-musl"));
        assert!(!Agent::Claude.is_called("claude-other") && !Agent::Pi.is_called("pip"));
    }
}
