//! What Codex waits with, from its own background service.
//!
//! Codex keeps its threads in one service of the user's, on a Unix socket under its folder, and
//! a second client that joins a thread is sent the requests that are open in it. Beacon joins
//! only a thread that is loaded and that Rex names for the pane, only while the pane says that
//! the agent waits, and leaves when nothing is open any more: joined, it keeps the thread loaded.
//! The prompt at the computer stays usable, and the first answer counts.
//!
//! The service counts its requests from 0 each time it starts, so a request is known only on the
//! connection it came on. Beacon never refuses or answers one it can't show, and does not claim
//! that a person sits here (`requiredHumanApproval`).

use super::choice::{Choice, Choices, Given, Outcome, Place, Question, Role, Tie, Told};
use crate::debug;
use crate::platform::{LocalStream, SocketCheck};
use crate::util::Json;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::Path;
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

/// A command as it is run, without the shell that Codex starts it with where that is certain.
fn command(whole: &str) -> &str {
    let inner = ["/bin/bash -lc '", "/bin/zsh -lc '", "/bin/sh -lc '", "/usr/bin/bash -lc '", "/usr/bin/zsh -lc '"].iter().find_map(|shell| whole.strip_prefix(shell)?.strip_suffix('\''));
    inner.filter(|c| !c.contains('\'')).unwrap_or(whole)
}

/// A decision of `availableDecisions` as Codex words it. None: not one that is known.
fn decision(d: &Value) -> Option<(String, Role)> {
    let one = |name: &str| d.as_object().filter(|o| o.len() == 1)?.get(name);
    match d.as_str() {
        Some("accept") => return Some(("Allow Once".into(), Role::Allow)),
        Some("acceptForSession") => return Some(("Allow for This Session".into(), Role::AllowAlways)),
        Some("decline") => return Some(("Deny".into(), Role::Deny)),
        Some("cancel") => return Some(("Deny and Stop".into(), Role::Deny)),
        Some(_) => return None,
        None => {}
    }
    if let Some(a) = one("acceptWithExecpolicyAmendment") {
        let words: Vec<&str> = a.get("execpolicy_amendment")?.as_array()?.iter().map(Value::as_str).collect::<Option<_>>()?;
        return (!words.is_empty()).then(|| (format!("Always Allow Commands That Start with `{}`", words.join(" ")), Role::AllowAlways));
    }
    let rule = one("applyNetworkPolicyAmendment")?.get("network_policy_amendment")?;
    (rule.str("action") == Some("allow")).then_some(())?;
    Some((format!("Always Allow {}", rule.str("host")?), Role::AllowAlways))
}

/// The texts of the list `name` in `v`.
fn texts<'a>(v: &'a Value, name: &str) -> Vec<&'a str> {
    v.get(name).and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_str).collect()).unwrap_or_default()
}

/// Whether `params` has nothing but `known` names, or what it has is empty.
fn only(params: &Value, known: &[&str]) -> bool {
    params.as_object().is_some_and(|o| o.iter().all(|(k, v)| v.is_null() || known.contains(&k.as_str())))
}

/// The changes of a `fileChange` item. None: one can't be read.
fn changes(item: &Value) -> Option<Vec<(&'static str, String)>> {
    let mut found = vec![];
    for change in item.get("changes")?.as_array()? {
        let kind = change.get("kind").and_then(|k| k.str("type").or(k.as_str()))?;
        let to = change.get("kind").and_then(|k| k.str("move_path"));
        let path = change.str("path")?;
        found.push(("file", to.map_or_else(|| format!("{path} ({kind})"), |to| format!("{path} ({kind}, to {to})"))));
        found.push(("change", change.str("diff")?.to_string()));
    }
    (!found.is_empty()).then_some(found)
}

/// A request of the service as a choice, and what answers it. `item` is what it is about, where
/// the service told that. None: Beacon doesn't know it, or may not show it.
fn choice(agent: &str, method: &str, p: &Value, item: Option<&Value>) -> Option<(Choice, Native)> {
    let base = Choice { agent: agent.into(), whole: true, ..Choice::default() };
    let reason = p.str("reason").filter(|r| !r.is_empty()).map(|r| ("reason", r.to_string()));
    match method {
        "item/commandExecution/requestApproval" => {
            let known = [
                "kind", "threadId", "turnId", "itemId", "startedAtMs", "approvalId", "environmentId", "reason", "networkApprovalContext", "command", "cwd", "commandActions", "additionalPermissions",
                "proposedExecpolicyAmendment", "proposedNetworkPolicyAmendments", "availableDecisions",
            ];
            let mut details = vec![];
            details.extend(p.str("command").map(|c| ("command", command(c).to_string())));
            let network = p.obj("networkApprovalContext");
            details.extend(network.and_then(|n| n.str("host")).map(|h| ("host", h.to_string())));
            details.extend(p.str("cwd").map(|c| ("folder", c.to_string())));
            details.extend(p.get("additionalPermissions").filter(|a| !a.is_null()).map(|a| ("input", format!("additional permissions: {a}"))));
            details.extend(reason);
            let here = p.str("environmentId").is_none_or(|e| e == "local");
            let whole = only(p, &known) && here && p.str("kind").is_none_or(|k| k == "command") && (p.str("command").is_some() || network.is_some());
            let (labels, natives) = p.get("availableDecisions")?.as_array()?.iter().filter_map(|d| Some((decision(d)?, d.clone()))).unzip();
            let title = if network.is_some() { "Reach the network?" } else { "Run a command?" };
            Some((Choice { title: title.into(), details, whole, decisions: labels, ..base }, Native::Decisions(natives)))
        }
        "item/fileChange/requestApproval" => {
            let changed = item.filter(|i| i.str("type") == Some("fileChange")).and_then(changes);
            let whole = changed.is_some() && only(p, &["threadId", "turnId", "itemId", "startedAtMs", "reason"]);
            let mut details = changed.unwrap_or_default();
            details.extend(reason);
            // What its own prompt offers, without what it says is unclear to be kept to.
            let natives = vec![json!("accept"), json!("cancel")];
            let decisions = natives.iter().filter_map(decision).collect();
            Some((Choice { title: "Change files?".into(), details, whole, decisions, ..base }, Native::Decisions(natives)))
        }
        "item/tool/requestUserInput" => {
            let (mut questions, mut natives) = (vec![], vec![]);
            for q in p.get("questions")?.as_array()? {
                // Something nobody should see on the way.
                if q.bool("isSecret") != Some(false) {
                    return None;
                }
                let options = q.get("options").and_then(Value::as_array).map_or(&[][..], |o| o);
                let options: Vec<(String, String)> = options.iter().map(|o| Some((o.str("label")?.to_string(), o.str("description").unwrap_or("").to_string()))).collect::<Option<_>>()?;
                natives.push((q.str("id")?.to_string(), options.iter().map(|(label, _)| label.clone()).collect::<Vec<_>>()));
                let other = q.bool("isOther").unwrap_or(false) || options.is_empty();
                questions.push(Question { header: q.str("header").unwrap_or("").into(), text: q.str("question")?.into(), multiple: false, other, options });
            }
            let mut ids: Vec<&String> = natives.iter().map(|(id, _)| id).collect();
            ids.sort_unstable();
            ids.dedup();
            (!questions.is_empty() && ids.len() == questions.len()).then_some(())?;
            Some((Choice { title: "Codex has a question.".into(), questions, ..base }, Native::Questions(natives)))
        }
        _ => None,
    }
}

/// A connection to the service.
struct Service {
    ws: WebSocketStream<LocalStream>,
    calls: u64,
    /// What came while an answer was waited for.
    heard: Vec<Value>,
}

impl Service {
    async fn connect(root: &Path) -> Option<Service> {
        let path = root.join(SOCKET).canonicalize().ok()?;
        if crate::platform::check_socket(&path, crate::platform::user_id()) != SocketCheck::Ours {
            return None;
        }
        let io = crate::platform::connect_local(&path).await.ok().filter(crate::platform::is_own)?;
        let limits = WebSocketConfig::default().max_message_size(Some(16 << 20));
        let (ws, _) = tokio_tungstenite::client_async_with_config("ws://localhost/", io, Some(limits)).await.ok()?;
        let mut service = Service { ws, calls: 0, heard: vec![] };
        let me = json!({"name": "rex-duo-helper", "title": crate::brand::BEACON, "version": env!("CARGO_PKG_VERSION")});
        service.call("initialize", json!({"clientInfo": me, "capabilities": {"experimentalApi": false, "requestAttestation": false, "optOutNotificationMethods": UNHEARD}})).await?;
        service.send(json!({"method": "initialized"})).await.then_some(service)
    }

    async fn send(&mut self, message: Value) -> bool {
        self.ws.send(Message::text(message.to_string())).await.is_ok()
    }

    /// The next message. None: the connection ended.
    async fn next(&mut self) -> Option<Value> {
        loop {
            match self.ws.next().await?.ok()? {
                Message::Text(t) => {
                    if let Ok(v) = serde_json::from_str(&t) {
                        return Some(v);
                    }
                }
                Message::Close(_) => return None,
                _ => {}
            }
        }
    }

    /// The result of a call. None: an error, or the connection ended.
    async fn call(&mut self, method: &str, params: Value) -> Option<Value> {
        self.calls += 1;
        let id = self.calls;
        self.send(json!({"id": id, "method": method, "params": params})).await.then_some(())?;
        loop {
            let m = self.next().await?;
            if m.get("method").is_none() && m.get("id") == Some(&json!(id)) {
                return m.get("result").cloned();
            }
            self.heard.push(m);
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

/// Beacon in one thread of the service.
struct Joined {
    service: Service,
    choices: Arc<Choices>,
    place: Place,
    agent: String,
    thread: String,
    /// The service's id of each request that is open here, with ours.
    open: Vec<(Value, String, Native)>,
    items: HashMap<String, Value>,
}

/// Has what is open in the loaded thread `thread` noted in `choices`, and stays joined while that
/// is so. It returns once what was open is noted. `root` is Codex's folder.
pub async fn join(choices: &Arc<Choices>, root: &Path, place: Place, agent: &str, thread: &str) -> Option<()> {
    let mut service = Service::connect(root).await?;
    if !service.has_loaded(thread).await {
        return None;
    }
    service.call("thread/resume", json!({"threadId": thread, "excludeTurns": true})).await?;
    let mut me = Joined { service, choices: choices.clone(), place, agent: agent.into(), thread: thread.into(), open: vec![], items: HashMap::new() };
    let (to, told) = mpsc::unbounded_channel();
    let known = me.gather(&to).await;
    let any = !me.open.is_empty();
    // From here on only the open requests hold it.
    let weak = to.downgrade();
    drop(to);
    if known.is_none() || !any {
        me.leave().await;
        return known;
    }
    debug!("joined an agent's thread: {} open", me.open.len());
    tokio::spawn(me.stay(told, weak));
    Some(())
}

impl Joined {
    /// Takes the requests that are open now. The service sends them again to who joins.
    async fn gather(&mut self, to: &mpsc::UnboundedSender<Told>) -> Option<()> {
        let read = self.service.call("thread/read", json!({"threadId": self.thread, "includeTurns": false})).await?;
        let waits = read.obj("thread").and_then(|t| t.obj("status")).is_some_and(|s| !texts(s, "activeFlags").is_empty());
        let mut until = Instant::now() + if waits { REPLAY } else { MORE };
        loop {
            for m in std::mem::take(&mut self.service.heard) {
                let had = self.open.len();
                self.take(&m, Some(to));
                if had == 0 && !self.open.is_empty() {
                    until = Instant::now() + MORE;
                }
            }
            match tokio::time::timeout_at(until, self.service.next()).await {
                Ok(Some(m)) => self.service.heard.push(m),
                Ok(None) => return None,
                Err(_) => return Some(()),
            }
        }
    }

    /// Takes one message in. `to`: where answers to a new request go. The id of ours that it
    /// settles, if any.
    fn take(&mut self, m: &Value, to: Option<&mpsc::UnboundedSender<Told>>) -> Option<String> {
        let (method, p) = (m.str("method")?, m.get("params")?);
        if p.str("threadId") != Some(&self.thread) {
            return None;
        }
        if method == "item/started" {
            let item = p.get("item").filter(|i| i.str("type") == Some("fileChange"))?;
            self.items.insert(item.str("id")?.into(), item.clone());
        } else if method == "serverRequest/resolved" {
            let n = self.open.iter().position(|(native, ..)| Some(native) == p.get("requestId"))?;
            let (_, id, _) = self.open.remove(n);
            self.choices.ended(&id);
            return Some(id);
        } else if let Some(native) = m.get("id") {
            if self.open.iter().any(|(known, ..)| known == native) {
                return None;
            }
            let item = p.str("itemId").and_then(|i| self.items.get(i));
            let (choice, answers) = choice(&self.agent, method, p, item)?;
            let asked = p.int("startedAtMs").map_or_else(|| crate::util::now() as i64, |ms| ms / 1000);
            let id = self.choices.add(choice, self.place.clone(), Tie::Blocked, asked, to?.clone())?;
            self.open.push((native.clone(), id, answers));
        }
        None
    }

    /// Hears what becomes of the requests and passes on their answers, until none is open.
    async fn stay(mut self, mut told: mpsc::UnboundedReceiver<Told>, to: mpsc::WeakUnboundedSender<Told>) {
        let until = Instant::now() + STAY;
        while !self.open.is_empty() {
            tokio::select! {
                m = self.service.next() => {
                    let Some(m) = m else { break };
                    self.take(&m, to.upgrade().as_ref());
                }
                // None: each of them ended without the service (`Choices::heard`).
                t = told.recv() => {
                    let Some(t) = t else { break };
                    self.pass(t, &to).await;
                }
                () = tokio::time::sleep_until(until) => break,
            }
        }
        for (_, id, _) in std::mem::take(&mut self.open) {
            self.choices.ended(&id);
        }
        self.leave().await;
    }

    /// Gives the service an answer. It says nothing to that, only that the request is settled,
    /// whoever did it.
    async fn pass(&mut self, t: Told, to: &mpsc::WeakUnboundedSender<Told>) {
        let found = self.open.iter().find(|(_, id, _)| *id == t.id).and_then(|(native, _, answers)| Some((native.clone(), answers.result(&t.given)?)));
        let Some((native, result)) = found else {
            let _ = t.back.send(Outcome::Ended);
            return;
        };
        let sent = async {
            if !self.service.send(json!({"id": native, "result": result})).await {
                return None;
            }
            loop {
                let m = self.service.next().await?;
                if self.take(&m, to.upgrade().as_ref()).as_ref() == Some(&t.id) {
                    return Some(());
                }
            }
        };
        let outcome = match tokio::time::timeout(SETTLED, sent).await {
            Ok(Some(())) => Outcome::Sent,
            _ => Outcome::Unsure,
        };
        self.open.retain(|(_, id, _)| *id != t.id);
        let _ = t.back.send(outcome);
    }

    /// Leaves the thread, so that the service may unload it when it wants to.
    async fn leave(mut self) {
        let thread = json!({"threadId": self.thread});
        let _ = tokio::time::timeout(Duration::from_secs(1), self.service.call("thread/unsubscribe", thread)).await;
        let _ = tokio::time::timeout(Duration::from_secs(1), self.service.ws.close(None)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let (c, native) = choice("codex", RUN, &run("touch x"), None).unwrap();
        assert_eq!(c.details, [("command", "touch x".to_string()), ("folder", "/app".into())]);
        assert!(c.whole && c.notice().is_some());
        assert_eq!(c.decisions, [("Allow Once".to_string(), Role::Allow), ("Always Allow Commands That Start with `touch x`".into(), Role::AllowAlways), ("Deny and Stop".into(), Role::Deny)]);
        assert_eq!(native.result(&Given::Decision(1)), Some(json!({"decision": {"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["touch", "x"]}}})));
        assert_eq!(native.result(&Given::Decision(2)), Some(json!({"decision": "cancel"})));
        assert_eq!((native.result(&Given::Decision(3)), native.result(&Given::Answers(vec![]))), (None, None));
        // A shell's quotes stay where they could mean something else.
        assert_eq!(command("/bin/zsh -lc 'a '\\''b'"), "/bin/zsh -lc 'a '\\''b'");
        assert_eq!(command("rm -rf x"), "rm -rf x");
    }

    #[test]
    fn what_is_not_known_is_not_whole() {
        for (k, v) in [("newField", json!(1)), ("environmentId", json!("remote-1")), ("kind", json!("other")), ("command", json!(null))] {
            assert!(!choice("codex", RUN, &with(run("x"), k, v), None).unwrap().0.whole, "{k}");
        }
        let more = choice("codex", RUN, &with(run("x"), "additionalPermissions", json!({"network": true})), None).unwrap().0;
        assert!(more.details.iter().any(|(n, t)| *n == "input" && t.contains("network")));
        let odd = with(run("x"), "availableDecisions", json!(["accept", "obliterate", {"accept": 1, "b": 2}]));
        assert_eq!(choice("codex", RUN, &odd, None).unwrap().0.decisions.len(), 1);
        assert!(choice("codex", RUN, &with(run("x"), "availableDecisions", json!(null)), None).is_none());
        assert!(choice("codex", "item/permissions/requestApproval", &run("x"), None).is_none());
        let host = json!({"action": "allow", "host": "example.com"});
        let net = with(with(run("x"), "networkApprovalContext", json!({"host": "example.com", "protocol": "https"})), "availableDecisions", json!([{"applyNetworkPolicyAmendment": {"network_policy_amendment": host}}]));
        let c = choice("codex", RUN, &net, None).unwrap().0;
        assert_eq!((c.title.as_str(), &c.decisions[0].0), ("Reach the network?", &"Always Allow example.com".to_string()));
    }

    #[test]
    fn a_change_of_files_is_whole_with_its_changes_only() {
        let p = json!({"threadId": "t", "turnId": "u", "itemId": "c", "startedAtMs": 1, "reason": null, "grantRoot": null});
        let item = json!({"type": "fileChange", "id": "c", "changes": [{"path": "/app/a", "kind": {"type": "update", "move_path": "/app/b"}, "diff": "-x\n+y"}], "status": "inProgress"});
        let ask = |p: &Value, item| choice("codex", "item/fileChange/requestApproval", p, item).unwrap().0;
        let c = ask(&p, Some(&item));
        assert_eq!((c.whole, &c.details), (true, &vec![("file", "/app/a (update, to /app/b)".to_string()), ("change", "-x\n+y".into())]));
        assert!(!ask(&p, None).whole && !ask(&with(p.clone(), "grantRoot", json!("/")), Some(&item)).whole);
    }

    #[test]
    fn questions_are_answered_by_label() {
        let q = json!({"questions": [{"id": "db", "header": "DB", "question": "Which?", "isOther": true, "isSecret": false, "options": [{"label": "A", "description": "a"}]}, {"id": "n", "header": "", "question": "Name?", "isSecret": false, "options": null}]});
        let (c, native) = choice("codex", "item/tool/requestUserInput", &q, None).unwrap();
        assert!(c.questions[0].other && c.questions[1].other && c.questions[1].options.is_empty());
        assert_eq!(native.result(&Given::Answers(vec![(vec![0], None), (vec![], Some("x".into()))])), Some(json!({"answers": {"db": {"answers": ["A"]}, "n": {"answers": ["user_note: x"]}}})));
        assert_eq!(native.result(&Given::Answers(vec![(vec![], Some("y".into())), (vec![], Some("x".into()))])).unwrap()["answers"]["db"], json!({"answers": [OTHER, "user_note: y"]}));
        let mut secret = q;
        secret["questions"][1]["isSecret"] = json!(true);
        assert!(choice("codex", "item/tool/requestUserInput", &secret, None).is_none());
    }
}
