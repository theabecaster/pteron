//! What Codex waits with, from its own background service.
//!
//! Codex keeps its threads in one service of the user's, on a Unix socket under its folder, and
//! a second client that joins a thread is sent the requests that are open in it. Beacon joins
//! only a thread that is loaded and that Rex names for the pane, only while the pane says that
//! the agent waits, and leaves when nothing is open any more: joined, it keeps the thread loaded.
//! The prompt at the computer stays usable, and the first answer counts. That it is still this
//! thread, of this process, in this pane is asked again before a request is noted and before an
//! answer is passed on (`Stand`).
//!
//! The service counts its requests from 0 each time it starts, so a request is known only on the
//! connection it came on. Beacon never refuses or answers one it can't show, and does not claim
//! that a person sits here (`requiredHumanApproval`).

use super::choice::{differ, Choice, Choices, Given, Look, Outcome, Place, Question, Role, Tie, Told};
use super::explain::{count, explain, At, Change, Request, Summary};
use super::{session, Agent, Stand};
use crate::debug;
use crate::platform::{LocalStream, SocketCheck};
use crate::util::Json;
use futures_util::{FutureExt, SinkExt, StreamExt};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::WebSocketStream;

/// The service's socket in Codex's folder. It is a link to where the socket is.
const SOCKET: &str = "app-server-control/app-server-control.sock";
/// How long an open request is waited for, once the service says that there is one.
const REPLAY: Duration = Duration::from_secs(2);
/// How long more of them may take.
const MORE: Duration = Duration::from_millis(100);
/// How long the service has to say that a request is settled, once it was given an answer.
const SETTLED: Duration = Duration::from_secs(4);
/// How long Beacon stays joined at most.
const STAY: Duration = Duration::from_secs(3600);
/// The most pages of loaded threads that are read.
const PAGES: usize = 20;
/// The largest message that is taken, and the most bytes that are kept of all those that wait to be
/// looked at, and of the items that a request may be about.
const ROOM: usize = 16 << 20;
/// The most of either that are kept.
const KEPT: usize = 256;
/// What Codex sends for text typed in the place of an option, and before such text.
const OTHER: &str = "None of the above";
const NOTE: &str = "user_note: ";

/// Notifications that would come for every word of a turn.
const UNHEARD: [&str; 9] = [
    "item/agentMessage/delta",
    "item/reasoning/textDelta",
    "item/reasoning/summaryTextDelta",
    "item/reasoning/summaryPartAdded",
    "item/commandExecution/outputDelta",
    "item/fileChange/outputDelta",
    "item/plan/delta",
    "thread/tokenUsage/updated",
    "account/rateLimits/updated",
];

/// What the answer to a request is made of, in the order of its choice's lists.
#[derive(Clone, Debug, PartialEq)]
enum Native {
    Decisions(Vec<Value>),
    /// Each question's id and the labels of its options.
    Questions(Vec<(String, Vec<String>)>),
}

impl Native {
    /// The result that answers the request.
    fn result(&self, given: &Given) -> Option<Value> {
        match (self, given) {
            (Native::Decisions(all), Given::Decision(n)) => Some(json!({"decision": all.get(*n)?})),
            (Native::Questions(all), Given::Answers(answers)) if all.len() == answers.len() => {
                let mut out = json!({});
                for ((id, labels), (options, text)) in all.iter().zip(answers) {
                    let mut words: Vec<String> = options.iter().map(|o| labels.get(*o).cloned()).collect::<Option<_>>()?;
                    if let Some(text) = text {
                        if !labels.is_empty() {
                            words.push(OTHER.into());
                        }
                        words.push(format!("{NOTE}{text}"));
                    }
                    out[id] = json!({"answers": words});
                }
                Some(json!({"answers": out}))
            }
            _ => None,
        }
    }
}

/// Words as a shell would be given them, so that it can be seen where each begins and ends.
fn quoted(words: &[&str]) -> String {
    let plain = |w: &str| !w.is_empty() && w.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_./:=@%+,".contains(&b));
    words.iter().map(|w| if plain(w) { w.to_string() } else { format!("'{}'", w.replace('\'', "'\\''")) }).collect::<Vec<_>>().join(" ")
}

/// The value of the one part `name` that `v` has.
fn one<'a>(v: &'a Value, name: &str) -> Option<&'a Value> {
    v.as_object().filter(|o| o.len() == 1)?.get(name)
}

/// A decision of `availableDecisions` as Codex words it, with all that a lasting one covers. None:
/// not one that is known in every part.
fn decision(d: &Value) -> Option<(String, Role)> {
    match d.as_str() {
        Some("accept") => return Some(("Allow Once".into(), Role::Allow)),
        Some("acceptForSession") => return Some(("Allow for This Session".into(), Role::AllowAlways)),
        Some("decline") => return Some(("Deny".into(), Role::Deny)),
        Some("cancel") => return Some(("Deny and Stop".into(), Role::Deny)),
        Some(_) => return None,
        None => {}
    }
    if let Some(a) = one(d, "acceptWithExecpolicyAmendment") {
        let words: Vec<&str> = one(a, "execpolicy_amendment")?.as_array()?.iter().map(Value::as_str).collect::<Option<_>>()?;
        return (!words.is_empty()).then(|| (format!("Always Allow Commands That Start with `{}`", quoted(&words)), Role::AllowAlways));
    }
    let rule = one(one(d, "applyNetworkPolicyAmendment")?, "network_policy_amendment")?;
    (only(rule, &["action", "host"]) && rule.str("action") == Some("allow")).then_some(())?;
    Some((format!("Always Allow Every Command to Reach {}", rule.str("host").filter(|h| !h.is_empty())?), Role::AllowAlways))
}

/// The texts of the list `name` in `v`.
fn texts<'a>(v: &'a Value, name: &str) -> Vec<&'a str> {
    v.get(name).and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_str).collect()).unwrap_or_default()
}

/// Whether `v` is an object that has nothing but `known` names, or what it has is empty.
fn only(v: &Value, known: &[&str]) -> bool {
    v.as_object().is_some_and(|o| o.iter().all(|(k, v)| v.is_null() || known.contains(&k.as_str())))
}

/// The parts of a request, read by the kind each has to have.
struct Parts<'a> {
    of: &'a Value,
    /// Each of them could be read.
    fine: bool,
}

impl<'a> Parts<'a> {
    fn new(of: &'a Value, known: &[&str]) -> Parts<'a> {
        Parts { of, fine: only(of, known) }
    }

    fn get<T>(&mut self, name: &str, read: impl Fn(&'a Value) -> Option<T>) -> Option<T> {
        let value = self.of.get(name).filter(|v| !v.is_null())?;
        let read = read(value);
        self.fine &= read.is_some();
        read
    }

    fn text(&mut self, name: &str) -> Option<&'a str> {
        self.get(name, Value::as_str)
    }
}

/// The changes of a `fileChange` item, each line of them with its mark. None: one can't be read.
fn changes(item: &Value) -> Option<Vec<(&'static str, String)>> {
    let mut found = vec![];
    for change in item.get("changes")?.as_array()? {
        let kind = change.get("kind")?;
        let to = match kind.get("move_path").filter(|to| !to.is_null()) {
            None => None,
            Some(to) => Some(to.as_str()?),
        };
        (only(change, &["path", "kind", "diff"]) && only(kind, &["type", "move_path"])).then_some(())?;
        let (path, diff) = (change.str("path")?, change.str("diff")?);
        // Of a file that comes or goes Codex gives the text, and of one that changes the lines. A text
        // that ends its last line has an empty one after it.
        let (what, diff) = match (kind.str("type")?, to) {
            ("add", None) => ("new".to_string(), super::asks::marked('+', diff)),
            ("delete", None) => ("deleted".into(), super::asks::marked('-', diff)),
            ("update", None) => ("changed".into(), diff.into()),
            ("update", Some(to)) => (format!("changed, and moved to {to}"), diff.into()),
            _ => return None,
        };
        found.push(("file", format!("{path} ({what})")));
        found.push(("change", diff));
    }
    (!found.is_empty()).then_some(found)
}

/// The same changes, for the line. In a file that changes each line that goes or comes has its mark.
fn edits(item: &Value) -> Option<Vec<(&str, Change<'_>)>> {
    item.get("changes")?.as_array()?.iter().map(edit_of).collect()
}

fn edit_of(change: &Value) -> Option<(&str, Change<'_>)> {
    let (kind, diff) = (change.get("kind")?, change.str("diff")?);
    let marked = |mark: char| diff.lines().filter(|l| l.starts_with(mark)).count();
    let what = match (kind.str("type")?, kind.str("move_path")) {
        ("add", _) => Change::Written(count(diff)),
        ("delete", _) => Change::Deleted,
        (_, Some(to)) => Change::MovedTo(to),
        _ => Change::Edited(marked('-'), marked('+'), false),
    };
    Some((change.str("path")?, what))
}

/// A question as Codex asks it, with its id. None: it is secret, or a part of it isn't known.
fn question(q: &Value) -> Option<(Question, String)> {
    // Something nobody should see on the way.
    (only(q, &["id", "header", "question", "isOther", "isSecret", "options"]) && q.bool("isSecret") == Some(false)).then_some(())?;
    let mut parts = Parts::new(q, &["id", "header", "question", "isOther", "isSecret", "options"]);
    let options = parts.get("options", |o| {
        let options = o.as_array()?.iter();
        options.map(|o| only(o, &["label", "description"]).then(|| Some((o.str("label")?.to_string(), o.str("description")?.to_string())))?).collect::<Option<Vec<_>>>()
    });
    let options = options.unwrap_or_default();
    let other = parts.get("isOther", Value::as_bool).unwrap_or(false) || options.is_empty();
    let header = parts.text("header").unwrap_or("").into();
    let (id, text) = (parts.text("id")?.to_string(), parts.text("question")?.to_string());
    (parts.fine && differ(&options)).then_some((Question { header, text, multiple: false, other, options }, id))
}

/// A request of the service as a choice, and what answers it. `item` is what it is about, where
/// the service told that. None: Beacon doesn't know it, or may not show it.
/// `at`: the thread's folder.
fn choice(agent: &str, method: &str, p: &Value, item: Option<&Value>, at: At) -> Option<(Choice, Native)> {
    let base = Choice { agent: agent.into(), whole: true, ..Choice::default() };
    match method {
        "item/commandExecution/requestApproval" => {
            // `commandActions` and the two that are proposed say again what is in the command and in the
            // decisions, and the ids say which request it is.
            let mut parts = Parts::new(p, &[
                "kind", "threadId", "turnId", "itemId", "startedAtMs", "approvalId", "environmentId", "reason", "networkApprovalContext", "command", "cwd", "commandActions", "additionalPermissions",
                "proposedExecpolicyAmendment", "proposedNetworkPolicyAmendments", "availableDecisions",
            ]);
            let mut details = vec![];
            let run = parts.text("command").filter(|c| !c.is_empty());
            details.extend(run.map(|c| ("command", c.to_string())));
            let network = parts.get("networkApprovalContext", |n| only(n, &["host", "protocol"]).then(|| Some((n.str("host").filter(|h| !h.is_empty())?, n.str("protocol")?)))?);
            if let Some((host, protocol)) = network {
                details.extend([("host", host.to_string()), ("input", format!("protocol: {protocol}"))]);
            }
            let folder = parts.text("cwd").filter(|c| !c.is_empty());
            details.extend(folder.map(|c| ("folder", c.to_string())));
            details.extend(p.get("additionalPermissions").filter(|a| !a.is_null()).map(|a| ("input", format!("additional permissions: {a}"))));
            details.extend(parts.text("reason").filter(|r| !r.is_empty()).map(|r| ("reason", r.to_string())));
            let here = parts.text("environmentId").is_none_or(|e| e == "local");
            let runs = parts.text("kind").is_none_or(|k| k == "command");
            let whole = parts.fine && here && runs && if run.is_some() { folder.is_some() } else { network.is_some() };
            let (decisions, natives) = p.get("availableDecisions")?.as_array()?.iter().filter_map(|d| Some((decision(d)?, d.clone()))).unzip();
            let title = if p.get("networkApprovalContext").is_some_and(|n| !n.is_null()) { "Reach the network?" } else { "Run a command?" };
            let at = At { folder, ..at };
            let unlimited = p.get("additionalPermissions").is_some_and(|a| !a.is_null());
            let of_run = explain(&run.map_or(Request::OtherShell, Request::Codex), at, unlimited);
            // Of a host, the command is what would reach it.
            let summary = Some(match network {
                Some((host, _)) => {
                    let of_host = explain(&Request::Host(host), at, unlimited);
                    Summary { findings: if run.is_some() { of_run.findings } else { of_host.findings }, ..of_host }
                }
                None => of_run,
            });
            Some((Choice { title: title.into(), summary, details, whole, decisions, ..base }, Native::Decisions(natives)))
        }
        "item/fileChange/requestApproval" => {
            let mut parts = Parts::new(p, &["threadId", "turnId", "itemId", "startedAtMs", "reason"]);
            let changed = item.filter(|i| i.str("type") == Some("fileChange")).and_then(changes);
            let known = changed.is_some();
            let summary = Some(explain(&Request::Files(item.and_then(edits).unwrap_or_default()), at, false));
            let mut details = changed.unwrap_or_default();
            details.extend(parts.text("reason").filter(|r| !r.is_empty()).map(|r| ("reason", r.to_string())));
            // What its own prompt offers, without what it says is unclear to be kept to.
            let natives = vec![json!("accept"), json!("cancel")];
            let decisions = natives.iter().filter_map(decision).collect();
            Some((Choice { title: "Change files?".into(), summary, details, whole: known && parts.fine, decisions, ..base }, Native::Decisions(natives)))
        }
        "item/tool/requestUserInput" => {
            // The last two say how long Codex waits.
            only(p, &["threadId", "turnId", "itemId", "questions", "autoResolutionMs", "isBlocking"]).then_some(())?;
            let (questions, ids): (Vec<Question>, Vec<String>) = p.get("questions")?.as_array()?.iter().map(question).collect::<Option<Vec<_>>>()?.into_iter().unzip();
            let natives = ids.iter().zip(&questions).map(|(id, q)| (id.clone(), q.options.iter().map(|(label, _)| label.clone()).collect())).collect();
            let mut apart: Vec<&String> = ids.iter().collect();
            apart.sort_unstable();
            apart.dedup();
            (!questions.is_empty() && apart.len() == questions.len()).then_some(())?;
            Some((Choice { title: "Codex has a question.".into(), questions, ..base }, Native::Questions(natives)))
        }
        _ => None,
    }
}

/// The service's socket, if it is this user's.
fn socket(home: &Path) -> Option<PathBuf> {
    let path = session::root(Agent::Codex, home)?.join(SOCKET).canonicalize().ok()?;
    (crate::platform::check_socket(&path, crate::platform::user_id()) == SocketCheck::Ours).then_some(path)
}

/// A connection to the service.
struct Service {
    ws: WebSocketStream<LocalStream>,
    calls: u64,
    /// What came while an answer was waited for, and how many bytes that is.
    heard: Vec<Value>,
    bytes: usize,
}

impl Service {
    async fn connect(home: &Path) -> Option<Service> {
        let home = home.to_path_buf();
        // A home folder can take long to answer.
        let path = tokio::task::spawn_blocking(move || socket(&home)).await.ok()??;
        let io = crate::platform::connect_local(&path).await.ok().filter(crate::platform::is_own)?;
        let limits = WebSocketConfig::default().max_message_size(Some(ROOM));
        let (ws, _) = tokio_tungstenite::client_async_with_config("ws://localhost/", io, Some(limits)).await.ok()?;
        let mut service = Service { ws, calls: 0, heard: vec![], bytes: 0 };
        let me = json!({"name": "rex-duo-helper", "title": crate::brand::BEACON, "version": env!("CARGO_PKG_VERSION")});
        service.call("initialize", json!({"clientInfo": me, "capabilities": {"experimentalApi": false, "requestAttestation": false, "optOutNotificationMethods": UNHEARD}})).await?;
        service.send(json!({"method": "initialized"})).await.then_some(service)
    }

    async fn send(&mut self, message: Value) -> bool {
        self.ws.send(Message::text(message.to_string())).await.is_ok()
    }

    /// The next message and its length. None: the connection ended.
    async fn next(&mut self) -> Option<(Value, usize)> {
        loop {
            match self.ws.next().await?.ok()? {
                Message::Text(t) => {
                    if let Ok(v) = serde_json::from_str(&t) {
                        return Some((v, t.len()));
                    }
                }
                Message::Close(_) => return None,
                _ => {}
            }
        }
    }

    /// The result of a call. None: an error, more than there is room for came in between, or the
    /// connection ended.
    async fn call(&mut self, method: &str, params: Value) -> Option<Value> {
        self.calls += 1;
        let id = self.calls;
        self.send(json!({"id": id, "method": method, "params": params})).await.then_some(())?;
        loop {
            let (m, len) = self.next().await?;
            match m.str("method") {
                None if m.get("id") == Some(&json!(id)) => return m.get("result").cloned(),
                Some(method) if m.get("id").is_some() || HEARD.contains(&method) => {
                    self.bytes += len;
                    if self.heard.len() >= KEPT || self.bytes > ROOM {
                        return None;
                    }
                    self.heard.push(m);
                }
                _ => {}
            }
        }
    }

    async fn has_loaded(&mut self, thread: &str) -> bool {
        let mut cursor = Value::Null;
        for _ in 0..PAGES {
            let params = if cursor.is_null() { json!({}) } else { json!({"cursor": cursor}) };
            let Some(page) = self.call("thread/loaded/list", params).await else { return false };
            if texts(&page, "data").contains(&thread) {
                return true;
            }
            cursor = page.get("nextCursor").cloned().unwrap_or(Value::Null);
            if cursor.is_null() {
                return false;
            }
        }
        false
    }
}

/// The notifications that are looked at.
const HEARD: [&str; 4] = ["item/started", "item/fileChange/patchUpdated", "item/completed", "serverRequest/resolved"];

/// The changes of files that are under way, by their ids, and their lengths.
#[derive(Default)]
struct Items(HashMap<String, (Value, usize)>);

impl Items {
    /// Keeps one of `len` bytes. Without its item a request is not whole, so one there is no room for
    /// is left out.
    fn add(&mut self, item: &Value, len: usize) {
        let Some(id) = item.str("id") else { return };
        if self.0.len() < KEPT && self.0.values().map(|(_, len)| len).sum::<usize>() + len <= ROOM {
            self.0.insert(id.into(), (item.clone(), len));
        }
    }

    fn get(&self, id: &str) -> Option<&Value> {
        self.0.get(id).map(|(item, _)| item)
    }
}

/// A request that came and isn't noted yet.
struct Came {
    native: Value,
    /// The item it is about.
    item: String,
    choice: Choice,
    answers: Native,
    asked: i64,
}

/// Beacon in one thread of the service, until it leaves (`leave`).
struct Joined {
    service: Service,
    choices: Arc<Choices>,
    look: Look,
    stand: Stand,
    place: Place,
    agent: String,
    /// The folder the thread works in, once the service told it, and the user's home folder.
    folder: Option<String>,
    home: String,
    came: Vec<Came>,
    /// Those that are noted, with our ids.
    open: Vec<(Came, String)>,
    items: Items,
}

/// Has what is open in the thread of `stand` noted in `choices`, if the service has it loaded, and
/// stays joined while that is so. It returns once what was open is noted. `home`: the user's home folder.
pub async fn join(choices: &Arc<Choices>, look: Look, home: &Path, stand: Stand, place: Place, agent: &str) -> Option<()> {
    let mut service = Service::connect(home).await?;
    if !service.has_loaded(&stand.thread).await {
        return None;
    }
    service.call("thread/resume", json!({"threadId": stand.thread, "excludeTurns": true})).await?;
    let mut me = Joined { service, choices: choices.clone(), look, stand, place, agent: agent.into(), folder: None, home: home.to_string_lossy().into(), came: vec![], open: vec![], items: Items::default() };
    let (to, told) = mpsc::unbounded_channel();
    let mut known = me.gather().await.is_some();
    known = known && me.note(&to).await;
    // From here on only the open requests hold it.
    let weak = to.downgrade();
    drop(to);
    if !known || me.open.is_empty() {
        me.leave().await;
        return known.then_some(());
    }
    debug!("joined an agent's thread: {} open", me.open.len());
    tokio::spawn(me.stay(told, weak));
    Some(())
}

impl Joined {
    /// Takes the requests that are open now. The service sends them again to who joins.
    async fn gather(&mut self) -> Option<()> {
        let read = self.service.call("thread/read", json!({"threadId": self.stand.thread, "includeTurns": false})).await?;
        self.folder = read.obj("thread").and_then(|t| t.str("cwd")).map(String::from);
        let waits = read.obj("thread").and_then(|t| t.obj("status")).is_some_and(|s| !texts(s, "activeFlags").is_empty());
        self.service.bytes = 0;
        for m in std::mem::take(&mut self.service.heard) {
            self.take(&m, m.to_string().len());
        }
        let mut until = Instant::now() + if waits && self.came.is_empty() { REPLAY } else { MORE };
        loop {
            match tokio::time::timeout_at(until, self.service.next()).await {
                Ok(Some((m, len))) => {
                    let had = self.came.len();
                    self.take(&m, len);
                    if had == 0 && !self.came.is_empty() {
                        until = Instant::now() + MORE;
                    }
                }
                Ok(None) => return None,
                Err(_) => return Some(()),
            }
        }
    }

    /// Notes the requests that came, if the agent still is where it was and waits. False: it isn't.
    async fn note(&mut self, to: &mpsc::UnboundedSender<Told>) -> bool {
        if self.came.is_empty() {
            return true;
        }
        if !self.stand.holds(&self.place.session).await {
            return false;
        }
        for c in std::mem::take(&mut self.came) {
            // None: it went on meanwhile, or too many are open.
            if let Some(id) = self.choices.add(Some(&self.look), c.choice.clone(), self.place.clone(), Tie::Blocked, c.asked, to.clone()) {
                self.open.push((c, id));
            }
        }
        true
    }

    /// Takes one message in, which has `len` bytes. The id of ours that it settles, if any.
    fn take(&mut self, m: &Value, len: usize) -> Option<String> {
        let (method, p) = (m.str("method")?, m.get("params")?);
        if p.str("threadId") != Some(&self.stand.thread) {
            return None;
        }
        let item = || p.get("item").filter(|i| i.str("type") == Some("fileChange"));
        if method == "item/started" {
            self.items.add(item()?, len);
        } else if method == "item/completed" {
            self.items.0.remove(item()?.str("id")?);
        } else if method == "item/fileChange/patchUpdated" {
            // It is another change now than the one that was shown. What it became is not put together here.
            let item = p.str("itemId")?;
            self.items.0.remove(item);
            self.came.retain(|c| c.item != item);
            self.open.iter().filter(|(c, _)| c.item == item).for_each(|(_, id)| self.choices.ended(id));
            self.open.retain(|(c, _)| c.item != item);
        } else if method == "serverRequest/resolved" {
            let native = p.get("requestId")?;
            self.came.retain(|c| c.native != *native);
            let n = self.open.iter().position(|(c, _)| c.native == *native)?;
            let (_, id) = self.open.remove(n);
            self.choices.ended(&id);
            return Some(id);
        } else if let Some(native) = m.get("id") {
            if self.open.iter().map(|(c, _)| c).chain(&self.came).any(|c| c.native == *native) || self.came.len() >= KEPT {
                return None;
            }
            let item = p.str("itemId").unwrap_or("");
            let (choice, answers) = choice(&self.agent, method, p, self.items.get(item), At { folder: self.folder.as_deref(), home: &self.home })?;
            let asked = p.int("startedAtMs").map_or_else(|| crate::util::now() as i64, |ms| ms / 1000);
            self.came.push(Came { native: native.clone(), item: item.into(), choice, answers, asked });
        }
        None
    }

    /// Hears what becomes of the requests and passes on their answers, until none is open.
    async fn stay(mut self, mut told: mpsc::UnboundedReceiver<Told>, to: mpsc::WeakUnboundedSender<Told>) {
        let until = Instant::now() + STAY;
        while !self.open.is_empty() {
            tokio::select! {
                m = self.service.next() => {
                    let Some((m, len)) = m else { break };
                    self.take(&m, len);
                }
                // None: each of them ended without the service (`Choices::heard`).
                t = told.recv() => {
                    let Some(t) = t else { break };
                    self.pass(t).await;
                }
                () = tokio::time::sleep_until(until) => break,
            }
            if let Some(to) = to.upgrade() {
                if !self.note(&to).await {
                    break;
                }
            }
        }
        self.leave().await;
    }

    /// Gives the service an answer, if the agent still is where it was and waits. The service says
    /// nothing to that, only that the request is settled, whoever did it.
    async fn pass(&mut self, t: Told) {
        let stands = self.stand.holds(&t.session).await;
        // It may have been settled before this one.
        while let Some(Some((m, len))) = self.service.next().now_or_never() {
            self.take(&m, len);
        }
        let found = self.open.iter().find(|(_, id)| *id == t.id).filter(|_| stands).and_then(|(c, _)| Some((c.native.clone(), c.answers.result(&t.given)?)));
        let Some((native, result)) = found else {
            self.open.retain(|(_, id)| *id != t.id);
            let _ = t.back.send(Outcome::Ended);
            return;
        };
        let sent = async {
            if !self.service.send(json!({"id": native, "result": result})).await {
                return None;
            }
            loop {
                let (m, len) = self.service.next().await?;
                if self.take(&m, len).as_ref() == Some(&t.id) {
                    return Some(());
                }
            }
        };
        let outcome = match tokio::time::timeout(SETTLED, sent).await {
            Ok(Some(())) => Outcome::Sent,
            _ => Outcome::Unsure,
        };
        self.open.retain(|(_, id)| *id != t.id);
        let _ = t.back.send(outcome);
    }

    /// Leaves the thread, so that the service may unload it when it wants to. Its requests end first.
    async fn leave(mut self) {
        for (_, id) in std::mem::take(&mut self.open) {
            self.choices.ended(&id);
        }
        let thread = json!({"threadId": self.stand.thread});
        let _ = tokio::time::timeout(Duration::from_secs(1), self.service.call("thread/unsubscribe", thread)).await;
        let _ = tokio::time::timeout(Duration::from_secs(1), self.service.ws.close(None)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const AT: At = At { folder: Some("/app"), home: "/h" };

    const RUN: &str = "item/commandExecution/requestApproval";

    /// A command's request as Codex 0.180.0 sent it.
    pub fn run(command: &str) -> Value {
        json!({"kind": "command", "threadId": "t", "turnId": "u", "itemId": "call_1", "startedAtMs": 1_798_406_746_000_i64, "environmentId": "local", "reason": null,
            "command": format!("/bin/bash -lc '{command}'"), "cwd": "/app", "commandActions": [{"type": "unknown", "command": command}], "proposedExecpolicyAmendment": ["touch", "x"],
            "availableDecisions": ["accept", {"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["touch", "x"]}}, "cancel"]})
    }

    fn with(mut v: Value, k: &str, to: Value) -> Value {
        v[k] = to;
        v
    }

    #[test]
    fn a_command_is_shown_with_codexs_own_decisions() {
        let (c, native) = choice("codex", RUN, &run("touch x"), None, AT).unwrap();
        assert_eq!(c.details, [("command", "/bin/bash -lc 'touch x'".to_string()), ("folder", "/app".into())]);
        assert!(c.whole);
        assert_eq!(c.decisions, [("Allow Once".to_string(), Role::Allow), ("Always Allow Commands That Start with `touch x`".into(), Role::AllowAlways), ("Deny and Stop".into(), Role::Deny)]);
        assert_eq!(native.result(&Given::Decision(1)), Some(json!({"decision": {"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["touch", "x"]}}})));
        assert_eq!(native.result(&Given::Decision(2)), Some(json!({"decision": "cancel"})));
        assert_eq!((native.result(&Given::Decision(3)), native.result(&Given::Answers(vec![]))), (None, None));
        // Every character of it is shown: only the line looks through the shell.
        for whole in ["/bin/bash -lc \"touch 'a b' && echo hi\"", "/bin/zsh -lc 'ls'", "/bin/sh -c ls", "ls"] {
            let c = choice("codex", RUN, &with(run("x"), "command", json!(whole)), None, AT).unwrap().0;
            assert_eq!(c.details[0].1, whole);
            if c.summary.as_ref().unwrap().findings.is_empty() {
                assert!(c.notice("/h").unwrap().contains(whole), "{whole}");
            }
        }
        assert_eq!(c.summary.as_ref().unwrap().text, "Create x, or mark it as changed now");
    }

    /// As Codex 0.180.0 sent them, with other ids.
    #[test]
    fn real_requests_are_shown_whole() {
        let asks = json!({"kind": "command", "threadId": "t", "turnId": "u", "itemId": "call_1", "startedAtMs": 1_798_430_313_065_i64, "environmentId": "local", "reason": "make it",
            "command": "/bin/bash -lc \"touch 'a b' && echo hi\"", "cwd": "/app", "commandActions": [{"type": "unknown", "command": "touch 'a b' && echo hi"}],
            "proposedExecpolicyAmendment": ["touch", "a b"], "availableDecisions": ["accept", {"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["touch", "a b"]}}, "cancel"]});
        let c = choice("codex", RUN, &asks, None, AT).unwrap().0;
        assert_eq!((c.whole, &c.details), (true, &vec![("command", "/bin/bash -lc \"touch 'a b' && echo hi\"".to_string()), ("folder", "/app".into()), ("reason", "make it".into())]));
        // Where each word begins and ends is a part of the rule: `touch a b` is another one.
        assert_eq!(c.decisions[1].0, "Always Allow Commands That Start with `touch 'a b'`");

        let item = json!({"type": "fileChange", "id": "call_1", "status": "inProgress", "startedAtMs": 1, "completedAtMs": null, "changes": [
            {"path": "/app/gone.txt", "kind": {"type": "delete"}, "diff": "g\n"},
            {"path": "/app/mv.txt", "kind": {"type": "update", "move_path": "/app/mv2.txt"}, "diff": "@@ -1 +1 @@\n-m\n+n\n\n\nMoved to: /app/mv2.txt"},
            {"path": "/app/new.txt", "kind": {"type": "add"}, "diff": "one\n-two\n"},
            {"path": "/app/old.txt", "kind": {"type": "update", "move_path": null}, "diff": "@@ -1,2 +1,2 @@\n-a\n+b\n c\n"}]});
        let p = json!({"threadId": "t", "turnId": "u", "itemId": "call_1", "startedAtMs": 1, "reason": null, "grantRoot": null});
        let c = choice("codex", "item/fileChange/requestApproval", &p, Some(&item), AT).unwrap().0;
        assert!(c.whole);
        assert_eq!(
            c.details,
            [("file", "/app/gone.txt (deleted)"), ("change", "- g\n- "), ("file", "/app/mv.txt (changed, and moved to /app/mv2.txt)"), ("change", "@@ -1 +1 @@\n-m\n+n\n\n\nMoved to: /app/mv2.txt"), ("file", "/app/new.txt (new)"), ("change", "+ one\n+ -two\n+ "), ("file", "/app/old.txt (changed)"), ("change", "@@ -1,2 +1,2 @@\n-a\n+b\n c\n")]
                .map(|(n, t)| (n, t.to_string()))
        );
    }

    #[test]
    fn each_request_has_the_line_of_what_is_asked() {
        let line = |method: &str, p: Value, item: Option<&Value>| {
            let s = choice("codex", method, &p, item, AT).unwrap().0.summary.unwrap();
            (s.text, s.kind.wants(), s.findings.iter().map(|f| f.name).collect::<Vec<_>>())
        };
        let of = |p: Value| line(RUN, p, None);
        let (command, network) = ("Wants to run a command. Open to read it.", "Wants to reach the network. Open to read it.");
        assert_eq!(of(run("rm -r build")), ("Delete build and everything in it".into(), command, vec![]));
        assert_eq!(of(with(run("ls"), "additionalPermissions", json!({"network": true}))), ("List files".into(), command, vec!["unlimited"]));
        let host = |command: Value| with(with(run("x"), "networkApprovalContext", json!({"host": "a.example", "protocol": "https"})), "command", command);
        assert_eq!(of(host(json!("sudo x"))), ("Connect to a.example".into(), network, vec!["admin"]));
        assert_eq!(of(host(json!(null))), ("Connect to a.example".into(), network, vec![]));
        assert_eq!(of(with(host(json!(null)), "additionalPermissions", json!({"network": true}))).2, ["unlimited"]);
        assert_eq!(of(with(run("x"), "command", json!(null))), ("Run a command".into(), command, vec!["unclear"]));
        let p = json!({"threadId": "t", "turnId": "u", "itemId": "call_1", "startedAtMs": 1});
        let files = |changes: Value| line("item/fileChange/requestApproval", p.clone(), Some(&json!({"type": "fileChange", "id": "call_1", "changes": changes}))).0;
        let changed = |to: Value| json!([{"path": "/app/a", "kind": {"type": "update", "move_path": to}, "diff": "@@ -1,2 +1,3 @@\n-a\n+b\n+d\n c\n"}]);
        assert_eq!(files(changed(json!(null))), "Change a: 1 line out, 2 lines in");
        assert_eq!(files(changed(json!("/app/b"))), "Change a and move it to b");
        assert_eq!(files(json!([{"path": "/app/a", "kind": {"type": "add"}, "diff": "-x\ny\n"}])), "Write the file a, 2 lines");
        assert_eq!(line("item/fileChange/requestApproval", p, None).0, "Change files");
    }

    #[test]
    fn what_is_not_known_is_not_whole() {
        let whole = |k: &str, v: Value| choice("codex", RUN, &with(run("x"), k, v), None, AT).unwrap().0.whole;
        for (k, v) in [
            ("newField", json!(1)), ("environmentId", json!("remote-1")), ("environmentId", json!(5)), ("kind", json!("writeStdin")), ("kind", json!(["command"])), ("command", json!(null)), ("command", json!(["x"])),
            ("cwd", json!(null)), ("cwd", json!(5)), ("reason", json!({"a": 1})), ("networkApprovalContext", json!({"host": "a.b"})), ("networkApprovalContext", json!({"host": 5, "protocol": "http"})),
            ("networkApprovalContext", json!({"host": "a.b", "protocol": "http", "port": 5})), ("networkApprovalContext", json!("a.b")),
        ] {
            assert!(!whole(k, v.clone()), "{k} {v}");
        }
        assert!(whole("networkApprovalContext", json!({"host": "a.b", "protocol": "http"})) && whole("environmentId", json!(null)));
        let more = choice("codex", RUN, &with(run("x"), "additionalPermissions", json!({"network": true})), None, AT).unwrap().0;
        assert!(more.details.iter().any(|(n, t)| *n == "input" && t.contains("network")));
        assert!(choice("codex", RUN, &with(run("x"), "availableDecisions", json!(null)), None, AT).is_none());
        assert!(choice("codex", "item/permissions/requestApproval", &run("x"), None, AT).is_none());
    }

    /// Whether a new or deleted file ends its last line can be seen.
    #[test]
    fn a_file_that_comes_or_goes_is_shown_to_its_last_character() {
        let shown = |kind: &str, diff: &str| changes(&json!({"changes": [{"path": "/app/a", "kind": {"type": kind}, "diff": diff}]})).unwrap().pop().unwrap().1;
        for (kind, mark) in [("add", '+'), ("delete", '-')] {
            assert_eq!((shown(kind, "one"), shown(kind, "one\n")), (format!("{mark} one"), format!("{mark} one\n{mark} ")));
            assert_eq!(shown(kind, "one\n\n"), format!("{mark} one\n{mark} \n{mark} "));
        }
    }

    /// The one thread goes on while the home folder doesn't answer.
    #[test]
    fn the_service_is_looked_for_beside_everything_else() {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().max_blocking_threads(1).build().unwrap();
        runtime.block_on(async {
            let (go, stalled) = std::sync::mpsc::channel::<()>();
            let busy = tokio::task::spawn_blocking(move || stalled.recv());
            let mut found = Box::pin(Service::connect(Path::new("/no/such/home")));
            assert!(tokio::time::timeout(Duration::from_millis(50), &mut found).await.is_err());
            go.send(()).unwrap();
            assert!(found.await.is_none() && busy.await.unwrap().is_ok());
        });
    }

    /// A lasting decision goes back as it came, so one with a part that isn't shown isn't offered.
    #[test]
    fn a_lasting_decision_says_all_that_it_covers() {
        let label = |d: Value| choice("codex", RUN, &with(run("x"), "availableDecisions", json!(["accept", d])), None, AT).unwrap().0.decisions.get(1).map(|d| d.0.clone());
        let words = |w: Value| label(json!({"acceptWithExecpolicyAmendment": {"execpolicy_amendment": w}}));
        assert_eq!(words(json!(["git", "it's", ""])).as_deref(), Some(r"Always Allow Commands That Start with `git 'it'\''s' ''`"));
        assert_ne!(words(json!(["rm", "a b"])), words(json!(["rm", "a", "b"])));
        let reach = |rule: Value| label(json!({"applyNetworkPolicyAmendment": {"network_policy_amendment": rule}}));
        assert_eq!(reach(json!({"action": "allow", "host": "example.com"})).as_deref(), Some("Always Allow Every Command to Reach example.com"));
        for hidden in [
            words(json!([])),
            words(json!(["rm", 5])),
            label(json!({"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["rm"], "everywhere": true}})),
            label(json!({"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["rm"]}, "more": 1})),
            reach(json!({"action": "deny", "host": "example.com"})),
            reach(json!({"action": "allow", "host": "example.com", "subdomains": true})),
            reach(json!({"action": "allow", "host": ""})),
            label(json!({"applyNetworkPolicyAmendment": {"network_policy_amendment": {"action": "allow", "host": "a.b"}, "more": 1}})),
            label(json!("obliterate")),
        ] {
            assert_eq!(hidden, None);
        }
    }

    #[test]
    fn a_change_of_files_is_whole_with_its_changes_only() {
        let p = json!({"threadId": "t", "turnId": "u", "itemId": "c", "startedAtMs": 1, "reason": null, "grantRoot": null});
        let item = |change: Value| json!({"type": "fileChange", "id": "c", "changes": [change], "status": "inProgress"});
        let good = json!({"path": "/app/a", "kind": {"type": "update"}, "diff": "-x\n+y"});
        let ask = |p: &Value, item: Option<Value>| choice("codex", "item/fileChange/requestApproval", p, item.as_ref(), AT).unwrap().0;
        assert!(ask(&p, Some(item(good.clone()))).whole);
        assert!(!ask(&p, None).whole && !ask(&with(p.clone(), "grantRoot", json!("/")), Some(item(good.clone()))).whole);
        for (k, v) in [("kind", json!({"type": "link"})), ("kind", json!("update")), ("kind", json!({"type": "update", "mode": 5})), ("kind", json!({"type": "add", "move_path": "/x"})), ("kind", json!({"type": "update", "move_path": 5})), ("mode", json!("0777")), ("diff", json!(null))] {
            let c = ask(&p, Some(item(with(good.clone(), k, v.clone()))));
            assert!(!c.whole && c.details.is_empty(), "{k} {v}");
        }
    }

    #[test]
    fn questions_are_answered_by_label() {
        let ask = |q: &Value| choice("codex", "item/tool/requestUserInput", q, None, AT);
        let q = json!({"threadId": "t", "isBlocking": true, "questions": [{"id": "db", "header": "DB", "question": "Which?", "isOther": true, "isSecret": false, "options": [{"label": "A", "description": "a"}]}, {"id": "n", "header": "", "question": "Name?", "isSecret": false, "options": null}]});
        let (c, native) = ask(&q).unwrap();
        assert!(c.questions[0].other && c.questions[1].other && c.questions[1].options.is_empty());
        assert_eq!(native.result(&Given::Answers(vec![(vec![0], None), (vec![], Some("x".into()))])), Some(json!({"answers": {"db": {"answers": ["A"]}, "n": {"answers": ["user_note: x"]}}})));
        assert_eq!(native.result(&Given::Answers(vec![(vec![], Some("y".into())), (vec![], Some("x".into()))])).unwrap()["answers"]["db"], json!({"answers": [OTHER, "user_note: y"]}));
        // One that is secret, and what isn't known: options that can't be read are no reason to take words.
        for (k, v) in [("isSecret", json!(true)), ("isSecret", json!(null)), ("options", json!("A")), ("options", json!([{"label": "A"}])), ("options", json!([{"label": "A", "description": "a", "danger": true}])), ("isOther", json!("no")), ("least", json!(2)), ("header", json!(5)), ("id", json!("n"))] {
            let mut bad = q.clone();
            bad["questions"][0][k] = v.clone();
            assert!(ask(&bad).is_none(), "{k} {v}");
        }
        assert!(ask(&with(q, "until", json!(5))).is_none());
    }

    /// What a request is about is kept only within a limit, and one left out makes it not whole.
    #[test]
    fn the_changes_that_are_kept_have_a_limit() {
        let item = |id: usize| json!({"type": "fileChange", "id": format!("i{id}"), "changes": []});
        let mut items = Items::default();
        (0..=KEPT).for_each(|n| items.add(&item(n), 10));
        assert!(items.get("i0").is_some() && items.get(&format!("i{KEPT}")).is_none());
        let mut items = Items::default();
        items.add(&item(0), ROOM - 1);
        items.add(&item(1), 2);
        items.add(&item(2), 1);
        assert!(items.get("i0").is_some() && items.get("i1").is_none() && items.get("i2").is_some());
    }

    /// An agent is told the label, so two that look the same can't be offered.
    #[test]
    fn options_that_look_the_same_are_not_offered() {
        let ask = |second: &str| {
            let options = json!([{"label": "Yes", "description": "one"}, {"label": second, "description": "two"}]);
            let q = json!({"id": "a", "header": "", "question": "Which?", "isOther": false, "isSecret": false, "options": options});
            choice("codex", "item/tool/requestUserInput", &json!({"threadId": "t", "turnId": "u", "itemId": "i", "questions": [q]}), None, AT).is_some()
        };
        assert!(ask("No") && !ask("Yes") && !ask("Yes "));
    }
}
