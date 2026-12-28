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
//!    (session.rs). All of that is taken down when the turn begins (`Seen`), and is the same
//!    when it ends, and before and after the file is read. The process is older than the turn, and
//!    no other pane had the session open since the turn began, or may have had it.
//! 3. The newest turn in the file ended well, with an answer that was not in the file when the
//!    turn began, and that was written between those two times and right before the second
//!    (`fits`, read.rs). A turn whose rows have not reached the file has none.
//!
//! While no phone is allowed, nothing is looked at, and a phone gets no turn that began before it
//! was. Then the file is only found and measured
//! when a turn begins and ends, and read when a phone asks. The answer goes into the reply and
//! nowhere else: it is not kept, and the log has only how a request ended. All of it is done on
//! threads of its own, for a limited time.

pub mod asks;
pub mod choice;
mod codex;
pub mod door;
pub mod explain;
pub mod grants;
pub mod hooks;
mod read;
mod session;
pub mod turns;

use crate::idle::Sense;
use crate::platform::{Os, OS};
use crate::rex::{Conn, RESUME_RECORDS};
use crate::util::Json;
use read::Tail;
use serde_json::{json, Value};
use session::{Kept, Running, Search, Session};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::OwnedMutexGuard;
use turns::{Turn, Whole};

/// How long one request may take. Rex waits 10 s for an answer.
const WAIT: Duration = Duration::from_secs(6);
/// How long an agent is looked at when its turn begins or ends.
const LOOK: Duration = Duration::from_secs(2);
/// How long its files are searched and read for one request.
const READ: Duration = Duration::from_secs(4);
/// How long after the end of a turn its last rows are waited for, in seconds.
const SETTLE: f64 = 1.0;
/// While a turn ended less than this long ago, a file without its answer is read again.
const LATE: f64 = 4.0;
const AGAIN: Duration = Duration::from_millis(500);
/// How long before the end of its turn an answer may have been written: an agent runs its hooks
/// in between.
const BEFORE_END: f64 = 5.0;
/// How long after it, by clocks and buffers.
const AFTER_END: f64 = 2.0;
/// How long before the start of its turn, as Rex tells it, an agent may say that it began, by
/// clocks and whole seconds.
const BEFORE_START: f64 = 2.0;
/// How far the wall clock may go from the other one before it counts as set, in seconds.
const SET: f64 = 2.0;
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

    /// The one with that name, if its answers can be read here.
    fn named(app: &str) -> Option<Agent> {
        Agent::ALL.into_iter().find(|a| a.is_here() && a.names().contains(&app))
    }

    /// Whether they can through a Rex of that API revision: an older one can't tell which session
    /// an agent has open. Qwen Code tells it itself.
    fn can_be_read(self, revision: i64) -> bool {
        self.is_here() && (self == Agent::Qwen || revision >= RESUME_RECORDS)
    }

    /// Whether a Rex of that API revision has its resume records.
    fn is_told_by_rex(self, revision: i64) -> bool {
        self != Agent::Qwen && revision >= RESUME_RECORDS
    }

    pub fn is_named(self, name: &str) -> bool {
        self.names().contains(&name)
    }

    /// Every name its releases give themselves in a status record's `app`, as real records have
    /// it (fixtures/records.json). Whole names only: one that merely begins like an agent's may be
    /// any program's.
    fn names(self) -> &'static [&'static str] {
        match self {
            Agent::Claude => &["claude-code", "claude"],
            Agent::Codex => &["codex"],
            Agent::Pi => &["pi"],
            Agent::Qwen => &["qwen-code"],
        }
    }

    /// The program that its resume command starts, which need not have the name above.
    fn program(self) -> &'static str {
        match self {
            Agent::Claude => "claude",
            Agent::Codex => "codex",
            Agent::Pi => "pi",
            Agent::Qwen => "qwen",
        }
    }

    /// Whether it says on this system which session it has open. Codex tells Rex on macOS and
    /// Linux only. Qwen Code's note names its process for certain on Linux only: elsewhere it
    /// leaves out when that started.
    fn is_here(self) -> bool {
        match self {
            Agent::Claude | Agent::Pi => true,
            Agent::Codex => OS != Os::Windows,
            Agent::Qwen => OS == Os::Linux,
        }
    }

    /// Whether the name or path of a program in a resume record is this agent's.
    fn is_called(self, program: &str) -> bool {
        let name = program.rsplit(['/', '\\']).next().unwrap_or(program).to_ascii_lowercase();
        let name = name.strip_suffix(".exe").unwrap_or(&name);
        // Some packages of Codex add the system it is for: `codex-aarch64-apple-darwin`.
        name == self.program() || (self == Agent::Codex && name.starts_with("codex-"))
    }
}

/// The names of the agents whose answers can be read through a Rex of that API revision
/// (`Conn::revision`), as a status record's `app` has them.
pub fn supported(revision: i64) -> Vec<&'static str> {
    Agent::ALL.into_iter().filter(|a| a.can_be_read(revision)).flat_map(Agent::names).copied().collect()
}

/// A moment on two clocks: the wall clock, which anyone may set, and one that nobody can and
/// that goes on while the computer sleeps.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Clock {
    pub wall: f64,
    pub boot: f64,
}

impl Clock {
    pub fn now() -> Clock {
        Clock { wall: crate::util::now(), boot: crate::platform::since_boot() }
    }

    /// The moment when the wall clock said `wall`, a little before or after this one.
    fn at(&self, wall: f64) -> Clock {
        Clock { wall, boot: self.boot + wall - self.wall }
    }

    /// Whether the wall clock was not set since `earlier`.
    fn ran_since(&self, earlier: &Clock) -> bool {
        ((self.wall - earlier.wall) - (self.boot - earlier.boot)).abs() <= SET
    }

    /// This moment by the clock of `Birth::by`.
    fn of_births(&self) -> f64 {
        if OS == Os::Linux { self.boot } else { self.wall }
    }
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

/// The agents whose requests can be answered through a Rex of that API revision without a hook, and
/// those of `hooked`, by the names as in `supported`.
pub fn answerable(revision: i64, hooked: &[Agent]) -> Vec<&'static str> {
    let is = |a: &Agent| if *a == Agent::Codex { a.can_be_read(revision) } else { hooked.contains(a) };
    Agent::ALL.iter().filter(|a| is(a)).flat_map(|a| a.names()).copied().collect()
}

/// The five actions as `client.keymap` declares them.
pub fn declared() -> [Value; 5] {
    [
        json!({
            "name": "allow_agents", "kind": "client", "category": crate::brand::BEACON,
            "title": "Allow an iPhone to Reach Agents",
            "description": "Let the calling iPhone read the last answer of an agent on this computer, or answer what one asks. Needs a code that was given at this computer.",
            "args": {"type": "object", "properties": {
                "allow": {"type": "array", "items": {"type": "string"}, "description": "What to allow: answers, choices, and with that hooks. It takes the place of what was allowed."},
                "key": {"type": "string", "description": "The iPhone's public key for this, base64 of 32 bytes."},
                "seal": {"type": "string", "description": "Made with the code over this request, base64."}
            }}
        }),
        json!({
            "name": "revoke_agents", "kind": "client", "category": crate::brand::BEACON,
            "title": "Stop Allowing an iPhone to Reach Agents",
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
        json!({
            "name": "choices", "kind": "client", "category": crate::brand::BEACON,
            "title": "Read What an Agent Asks",
            "description": "The requests an agent in a pane waits with, or one of them by its id. Only for an iPhone that was allowed at this computer.",
            "args": {"type": "object", "properties": {
                "session": {"type": "string"},
                "block": {"type": "string", "description": "The pane."},
                "ask": {"type": "string", "description": "The id of one request, in the place of session and block."},
                "signature": {"type": "string", "description": "Made with the iPhone's key over this request, base64."}
            }}
        }),
        json!({
            "name": "choice_answer", "kind": "client", "category": crate::brand::BEACON,
            "title": "Answer What an Agent Asks",
            "description": "Give one of an agent's own answers to one request, once. Only for an iPhone that was allowed at this computer.",
            "args": {"type": "object", "properties": {
                "id": {"type": "string", "description": "The request's id."},
                "action_id": {"type": "string", "description": "32 hex digits, made by the iPhone for this answer."},
                "answer": {"type": "string", "description": "The answer as JSON."},
                "signature": {"type": "string", "description": "Made with the iPhone's key over this request, base64."}
            }}
        }),
    ]
}

/// What Beacon knows of the agents' sessions.
pub struct Agents {
    pub turns: Mutex<turns::Turns>,
    /// When this Beacon started (`platform::since_boot`). A code from before that is refused.
    pub started: f64,
    /// The user's home folder, where the agents keep their own.
    pub home: PathBuf,
    /// The requests the agents wait with (choice.rs).
    pub choices: Arc<choice::Choices>,
    /// Held while an answer is read: one at a time.
    reading: Arc<tokio::sync::Mutex<()>>,
}

impl Agents {
    pub fn new(home: PathBuf) -> Agents {
        Agents { turns: Mutex::default(), started: crate::platform::since_boot(), home, choices: Arc::default(), reading: Arc::default() }
    }

    /// Takes down what there is of the agent in a pane at `number` (`Turns::heard`): at work, or,
    /// with `at`, done since the report of that time. That nothing was found is noted too.
    pub async fn look(&self, conn: &Conn, sense: Arc<dyn Sense>, server: &str, ask: &Ask, number: u64) {
        let until = Instant::now() + LOOK;
        let seen = async {
            let pane = Pane::look(conn, ask).await.ok()?;
            let home = self.home.clone();
            tokio::task::spawn_blocking(move || {
                // A file that is being written has its whole text a moment later.
                again(until, || pane.seen(&home, &*sense, until))
            })
            .await
            .ok()?
        };
        let seen = tokio::time::timeout(LOOK, seen).await.ok().flatten();
        self.turns.lock().unwrap().seen(server, &ask.block, &ask.record, number, seen);
    }

    /// The answer of the turn that a phone asks about, with whether it was cut. `conn` is the
    /// pane's server `server`, which has to be this computer's. `since` is that of the phone's
    /// grant.
    pub async fn answer(&self, conn: &Conn, sense: Arc<dyn Sense>, server: &str, ask: &Ask, since: f64) -> Answer<Value> {
        let reading = self.reading.clone().try_lock_owned().map_err(|_| Refusal::Busy)?;
        tokio::time::timeout(WAIT, self.read(conn, sense, server, ask, since, reading)).await.unwrap_or(Err(Refusal::NotAvailable))
    }

    /// Has what Codex waits with in a pane noted in `choices`, when its status says that it waits.
    pub async fn look_for_choices(&self, conn: &Arc<Conn>, sense: Arc<dyn Sense>, server: &str, session: &str, block: &str) -> Option<()> {
        let look = self.choices.look(server, block)?;
        let (stand, name) = Stand::find(conn, sense, session, block).await?;
        look.is_about(&stand.record);
        let place = choice::Place { server: server.into(), session: session.into(), block: block.into(), record: stand.record.clone() };
        let root = session::root(Agent::Codex, &self.home)?;
        codex::join(&self.choices, look, &root, &self.home.to_string_lossy(), stand, place, &name).await
    }

    /// The agent in a pane that started the process `pid`, a hook that names the session `id`. None
    /// unless that is one agent, which runs in that pane, and Rex or the agent's own note says that it
    /// has this session open. Rex is told nothing of Qwen Code's, so there only the note counts.
    pub async fn hook_of(&self, conn: &Conn, sense: Arc<dyn Sense>, session: &str, block: &str, agent: Agent, pid: u32, id: &str) -> Option<Hooked> {
        let records = Pane::records(conn, session, block).await.ok()?;
        let mut found = vec![];
        for record in records.into_iter().filter(|r| app(r) == Some(agent)) {
            let pane = Pane::of(conn, session, block, &record).await.ok()?;
            found.push((record, pane));
        }
        let (home, id, until) = (self.home.clone(), id.to_string(), Instant::now() + LOOK);
        tokio::task::spawn_blocking(move || {
            found.retain(|(_, pane)| session::process(&*sense, pid, pane.pid).is_some() && session::process(&*sense, pane.pid, pane.child).is_some());
            // An agent may have records of its helpers' beside its own, which has no id.
            if found.len() > 1 {
                found.retain(|(record, _)| record.str("id").unwrap_or("").is_empty());
            }
            let (record, pane) = found.pop().filter(|_| found.is_empty())?;
            let root = session::root(agent, &home)?;
            let is_open = match agent {
                Agent::Qwen => session::noted(&root, &session::process(&*sense, pane.pid, pane.child)?, Search::new(until))?.id == id,
                _ => session::is_open(&root, pane.pid, pane.resumed().as_deref(), &id),
            };
            is_open.then(|| Hooked::of(&record))
        })
        .await
        .ok()?
    }

    /// The record `id` of a pane as it is now.
    pub async fn record(&self, conn: &Conn, session: &str, block: &str, id: &str) -> Option<Hooked> {
        let records = Pane::records(conn, session, block).await.ok()?;
        records.iter().find(|r| r.str("id").unwrap_or("") == id).map(Hooked::of)
    }

    async fn read(&self, conn: &Conn, sense: Arc<dyn Sense>, server: &str, ask: &Ask, since: f64, reading: OwnedMutexGuard<()>) -> Answer<Value> {
        let before = Pane::look(conn, ask).await?;
        let ended = self.turns.lock().unwrap().ended(server, &ask.block, &ask.record, &ask.at).ok_or(Refusal::NotAvailable)?;
        let age = Clock::now().boot - ended.boot;
        tokio::time::sleep(Duration::from_secs_f64((SETTLE - age).clamp(0.0, SETTLE))).await;
        let whole = || self.turns.lock().unwrap().whole(server, &ask.block, &ask.record, &ask.at, since, Clock::now());
        let turn = whole().ok_or(Refusal::NotAvailable)?;
        let (home, pane, seen) = (self.home.clone(), before.clone(), turn.clone());
        let now = Instant::now();
        let (late, until) = (now + Duration::from_secs_f64((LATE - age.max(SETTLE)).max(0.0)), now + READ);
        let found = tokio::task::spawn_blocking(move || {
            let _reading = reading;
            again(late, || pane.answer(&home, &*sense, &seen, until))
        });
        let answer = found.await.ok().flatten().ok_or(Refusal::NotAvailable)?;
        // The agent may have gone on, or been given another session, while the file was read.
        if !Pane::look(conn, ask).await?.is_still(&before, &turn.end) || whole().as_ref() != Some(&turn) {
            return Err(Refusal::NotAvailable);
        }
        let (text, cut) = shown(&answer, conn.max_message().saturating_sub(ENVELOPE));
        Ok(json!({"text": text, "cut": cut}))
    }
}

/// What `look` finds, which is tried again until `late`. It blocks.
fn again<T>(late: Instant, look: impl Fn() -> Option<T>) -> Option<T> {
    loop {
        let found = look();
        if found.is_some() || Instant::now() + AGAIN > late {
            return found;
        }
        std::thread::sleep(AGAIN);
    }
}

/// Whether an answer can be the one that ended `turn`.
fn fits(turn: Turn, answer: &read::Answer) -> bool {
    (turn.began..=turn.ended + AFTER_END).contains(&answer.at) && turn.ended - answer.at <= BEFORE_END && answer.began.is_none_or(|began| began >= turn.began - BEFORE_START)
}

/// What there was of an agent at one time: its process in its pane, the session it had open,
/// and the file of that, if there was one.
#[derive(Clone, Debug, PartialEq)]
pub struct Seen {
    agent: Agent,
    /// The process as Rex names it.
    owner: String,
    /// The pane's own process.
    child: u32,
    process: Running,
    session: Session,
    file: Option<Kept>,
}

impl Seen {
    /// Whether `later` is the same agent with the same session in the same file.
    fn became(&self, later: &Seen) -> bool {
        let file = match (&self.file, &later.file) {
            (None, _) => true,
            (Some(before), Some(after)) => before.grew_to(after),
            (Some(_), None) => false,
        };
        file && (self.agent, &self.owner, self.child, &self.process, &self.session) == (later.agent, &later.owner, later.child, &later.process, &later.session)
    }

    /// Whether the process had started before `moment`: one with its id that started since may be
    /// all that Beacon ever saw.
    fn is_older_than(&self, moment: &Clock) -> bool {
        self.process.birth.by < moment.of_births()
    }

    /// Whether `other` is another process with the same session open.
    fn shares_session(&self, other: &Seen) -> bool {
        (self.agent, &self.session.id) == (other.agent, &other.session.id) && self.process != other.process
    }
}

/// The agent of a status record, if it is one that is known here.
fn app(record: &Value) -> Option<Agent> {
    Agent::named(called(record))
}

/// What the agent of a status record calls itself.
fn called(record: &Value) -> &str {
    record.str("effective_app").or_else(|| record.str("app")).unwrap_or("")
}

/// The status record of an agent whose hook runs.
pub struct Hooked {
    pub name: String,
    pub record: String,
    pub state: String,
    /// When it was reported, in seconds since 1970.
    pub told: Option<f64>,
}

impl Hooked {
    fn of(record: &Value) -> Hooked {
        let get = |k: &str| record.str(k).unwrap_or("").to_string();
        Hooked { name: called(record).into(), record: get("id"), state: get("state"), told: record.str("updated_at").and_then(crate::policy::seconds_of) }
    }
}

/// Codex in a pane, waiting, as it was found: a request of its thread is noted and an answer passed
/// on only while all of this is still so.
struct Stand {
    conn: Arc<Conn>,
    sense: Arc<dyn Sense>,
    block: String,
    /// The one status record of the pane by which a Codex waits.
    record: String,
    pane: (u32, String, u32),
    process: Running,
    thread: String,
}

impl Stand {
    /// It, and what it calls itself. None: it doesn't wait, or it isn't certain which thread it has open
    /// in the service that all of them share.
    async fn find(conn: &Arc<Conn>, sense: Arc<dyn Sense>, session: &str, block: &str) -> Option<(Stand, String)> {
        let records = Pane::records(conn, session, block).await.ok()?;
        let mut waiting = records.iter().filter(|r| app(r) == Some(Agent::Codex) && r.str("state") == Some("blocked"));
        let (record, None) = (waiting.next()?, waiting.next()) else { return None };
        let pane = Pane::of(conn, session, block, record).await.ok()?;
        let thread = pane.resumed().filter(|_| !session::is_apart(&pane.resumes, pane.pid))?;
        let (at, looks) = ((pane.pid, pane.owner, pane.child), sense.clone());
        let process = tokio::task::spawn_blocking(move || session::process(&*looks, pane.pid, pane.child)).await.ok()??;
        let stand = Stand { conn: conn.clone(), sense, block: block.into(), record: record.str("id").unwrap_or("").into(), pane: at, process, thread };
        Some((stand, called(record).into()))
    }

    /// Whether it is so now, with the pane in `session`.
    async fn holds(&self, session: &str) -> bool {
        let now = tokio::time::timeout(LOOK, Stand::find(&self.conn, self.sense.clone(), session, &self.block)).await.ok().flatten();
        now.is_some_and(|(now, _)| (&now.record, &now.pane, &now.process, &now.thread) == (&self.record, &self.pane, &self.process, &self.thread))
    }
}

/// What Rex says of the agent in a pane, while its record says what is asked about.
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
    /// `ask.at` empty: the agent works, or waits in the middle of its turn. Otherwise it is done
    /// since then.
    async fn look(conn: &Conn, ask: &Ask) -> Answer<Pane> {
        let records = Pane::records(conn, &ask.session, &ask.block).await?;
        let record = records.iter().find(|r| r.str("id").unwrap_or("") == ask.record).ok_or(Refusal::NotAvailable)?;
        app(record).filter(|a| a.can_be_read(conn.revision())).ok_or(Refusal::NotSupported)?;
        let state = record.str("state").unwrap_or("");
        let as_asked = if ask.at.is_empty() { ["working", "blocked"].contains(&state) } else { state == "done" && record.str("updated_at") == Some(&ask.at) };
        if !as_asked {
            return Err(Refusal::NotAvailable);
        }
        Pane::of(conn, &ask.session, &ask.block, record).await
    }

    /// What the terminal of a pane says to `method`.
    async fn ask(conn: &Conn, session: &str, block: &str, method: &str) -> Answer<Value> {
        let method = format!("com.superlogical.terminal.{method}");
        conn.call(&method, json!({"session_id": session, "block_id": block, "args": {}})).await.map_err(|_| Refusal::NotAvailable)
    }

    async fn records(conn: &Conn, session: &str, block: &str) -> Answer<Vec<Value>> {
        Ok(Pane::ask(conn, session, block, "program_status").await?.arr("records").into_iter().cloned().collect())
    }

    /// The agent that a status record of the pane is about.
    async fn of(conn: &Conn, session: &str, block: &str, record: &Value) -> Answer<Pane> {
        let agent = app(record).ok_or(Refusal::NotSupported)?;
        let pid = |v: Option<&Value>| v.and_then(|p| p.int("pid")).and_then(|p| u32::try_from(p).ok()).filter(|p| *p > 1).ok_or(Refusal::NotAvailable);
        let owner = record.obj("owner");
        // An older Rex keeps no such records.
        let resumes = if agent.is_told_by_rex(conn.revision()) { Pane::ask(conn, session, block, "program_resume_records").await?.arr("records").into_iter().cloned().collect() } else { vec![] };
        let process = Pane::ask(conn, session, block, "process").await?;
        Ok(Pane { agent, pid: pid(owner)?, owner: owner.and_then(|o| o.str("name")).unwrap_or("").into(), child: pid(process.obj("child"))?, resumes })
    }

    fn resumed(&self) -> Option<String> {
        session::resumed(self.agent, &self.resumes, (self.pid.into(), &self.owner))
    }

    /// Whether Rex says nothing of this agent's session, and the agent's own note does: never for
    /// Qwen Code, nor for Claude Code without Rex's hook.
    fn names_its_own(&self) -> bool {
        self.agent == Agent::Qwen || (self.agent == Agent::Claude && !session::is_told_of(&self.resumes, self.pid))
    }

    /// Whether this is the agent `before` was, with the session of `seen` open, by what named that:
    /// Rex, or the agent's own note while Rex still says nothing. The note was looked at again where
    /// the file was read.
    fn is_still(&self, before: &Pane, seen: &Seen) -> bool {
        let named = if seen.session.noted { self.names_its_own() } else { self.resumed().as_ref() == Some(&seen.session.id) };
        named && (self.agent, self.pid, &self.owner, self.child) == (before.agent, before.pid, &before.owner, before.child)
    }

    /// What there is of the agent now. None when any of it can't be told for certain.
    fn seen(&self, home: &Path, sense: &dyn Sense, until: Instant) -> Option<Seen> {
        let process = session::process(sense, self.pid, self.child)?;
        let root = session::root(self.agent, home)?;
        let session = match self.agent {
            Agent::Qwen => session::noted(&root, &process, Search::new(until))?,
            Agent::Claude if self.names_its_own() => session::claimed(&root, &process)?,
            _ => Session::new(self.resumed()?),
        };
        if self.agent == Agent::Claude && !session::agrees(&root, self.pid, &session.id) {
            return None;
        }
        let file = session::file(self.agent, &root, &session, Search::new(until)).ok()?;
        let same = session::process(sense, self.pid, self.child).as_ref() == Some(&process);
        same.then(|| Seen { agent: self.agent, owner: self.owner.clone(), child: self.child, process, session, file })
    }

    /// The answer, out of the part of the session's file that was written since the turn began.
    /// The agent is looked at again once it is read, while the file is still open: no other file
    /// can have its id then.
    fn answer(&self, home: &Path, sense: &dyn Sense, turn: &Whole, until: Instant) -> Option<String> {
        let seen = self.seen(home, sense, until).filter(|seen| turn.end.became(seen))?;
        let file = seen.file.as_ref()?.open()?;
        let from = turn.start.file.as_ref().map_or(0, |f| f.len);
        let answer = Tail::read(&file, from)?.answer(self.agent, &seen.session.id).filter(|a| fits(turn.turn, a))?;
        self.seen(home, sense, until).filter(|after| seen.became(after)).map(|_| answer.text)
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

/// What a real release of an agent told Rex and wrote into its files in one turn with a tool call:
/// every name, field and row as it was, without the texts, and with other ids.
#[cfg(test)]
pub fn recorded(agent: &str) -> Value {
    let all: Value = serde_json::from_str(include_str!("../../fixtures/records.json")).unwrap();
    all["agents"][agent].clone()
}

#[cfg(test)]
pub mod tests {
    use super::*;

    /// An agent with the process `pid` and the session `id`, which has no file yet.
    pub fn seen(id: &str, pid: u32) -> Seen {
        let process = Running { pid, birth: crate::platform::Birth { mark: "10".into(), by: 10.0 } };
        Seen { agent: Agent::Claude, owner: "agent".into(), child: 100, process, session: Session::new(id.into()), file: None }
    }

    #[test]
    fn an_answer_belongs_to_the_turn_it_was_written_right_at_the_end_of() {
        let at = |turn: Turn, at: f64, began: Option<f64>| fits(turn, &read::Answer { text: "x".into(), at, began });
        let turn = Turn { began: 100.0, ended: 200.0 };
        for (s, fine) in [(199.9, true), (195.0, true), (202.0, true), (194.9, false), (202.1, false), (99.0, false)] {
            assert_eq!(at(turn, s, None), fine, "{s}");
        }
        // The answer of the turn before a short one.
        assert!(!at(Turn { began: 199.0, ended: 200.0 }, 198.9, None));
        // A turn that had begun before: not this one, whenever it ended.
        assert!(at(turn, 199.0, Some(99.0)) && at(turn, 199.0, Some(150.0)) && !at(turn, 199.0, Some(97.0)));
    }

    #[test]
    fn a_clock_that_was_set_is_noticed() {
        let first = Clock { wall: 1000.0, boot: 50.0 };
        let ran = |wall: f64, boot: f64| Clock { wall, boot }.ran_since(&first);
        assert!(ran(1010.0, 60.0) && ran(1011.5, 60.0) && ran(1000.0, 50.0));
        assert!(!ran(1013.0, 60.0) && !ran(1007.0, 60.0), "forward and back");
        assert_eq!(first.at(998.5), Clock { wall: 998.5, boot: 48.5 });
        let (a, began) = (Clock::now(), Instant::now());
        std::thread::sleep(Duration::from_millis(60));
        let passed = Clock::now().boot - a.boot;
        assert!((0.03..=began.elapsed().as_secs_f64() + 0.03).contains(&passed), "{passed}");
    }

    #[test]
    fn looking_again_ends_in_time_whatever_the_clocks_say() {
        let (began, looks) = (Instant::now(), std::cell::Cell::new(0));
        assert_eq!(again(began + Duration::from_millis(1200), || { looks.set(looks.get() + 1); None::<()> }), None);
        assert!(looks.get() == 3 && began.elapsed() < Duration::from_secs(5), "{}", looks.get());
        assert_eq!(again(began, || Some(1)), Some(1));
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

    /// An agent as its fixture has it.
    pub const RECORDED: [(Agent, &str); 4] = [(Agent::Claude, "claude"), (Agent::Codex, "codex"), (Agent::Pi, "pi"), (Agent::Qwen, "qwen")];

    #[test]
    fn real_records_are_known_by_their_names() {
        for (agent, name) in RECORDED {
            let real = recorded(name);
            let app = real["status"]["effective_app"].as_str().unwrap();
            assert_eq!(Agent::named(app), agent.is_here().then_some(agent), "{app}");
            assert_eq!(supported(RESUME_RECORDS).contains(&app), agent.is_here(), "{app}");
            assert_eq!(real["status"]["app"], app);
            for other in [format!("{app}-other"), format!("{app}s"), app.to_uppercase(), String::new()] {
                assert_eq!(Agent::named(&other), None, "{other}");
            }
        }
    }

    #[test]
    fn the_agents_that_can_be_read_are_named_as_their_records_name_them() {
        let served = match OS {
            Os::Mac => vec!["claude-code", "claude", "codex", "pi"],
            Os::Linux => vec!["claude-code", "claude", "codex", "pi", "qwen-code"],
            Os::Windows => vec!["claude-code", "claude", "pi"],
        };
        assert_eq!(supported(RESUME_RECORDS), served);
        // Without resume records only an agent that names its session itself is left.
        let alone: Vec<&str> = served.into_iter().filter(|a| *a == "qwen-code").collect();
        for older in [0, 14, 19, RESUME_RECORDS - 1] {
            assert_eq!(supported(older), alone, "{older}");
        }
        assert!(Agent::Claude.is_called("C:\\bin\\Claude.exe") && Agent::Codex.is_called("/x/codex-x86_64-unknown-linux-musl"));
        assert!(!Agent::Claude.is_called("claude-other") && !Agent::Pi.is_called("pip"));
    }
}
