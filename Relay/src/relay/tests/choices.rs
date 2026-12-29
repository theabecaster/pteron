//! The requests agents wait with, from their source to a phone and back (relay/choices.rs), with
//! a stand-in for Codex's service, and with the test itself in the hook's place.

use super::*;
use crate::agents::hooks::Hooks;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

const THREAD: &str = Desk::SESSION;

/// Codex's service, as 0.180.0 behaves: it sends what is open to who joins a thread, says nothing
/// to an answer but that the request is settled, and numbers its requests from 0. It has two
/// threads loaded, `another` and `THREAD`.
#[derive(Default)]
struct Service {
    /// The requests: id, method, parameters.
    open: Mutex<Vec<(u64, String, Value)>>,
    /// What was answered while it was open, and what came after.
    answers: Mutex<Vec<Value>>,
    late: Mutex<Vec<Value>>,
    /// What happens before it says how the thread is, once.
    during: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    /// What it says to who joins, before the requests.
    first: Mutex<Vec<Value>>,
    /// The connection ends right after that.
    breaks: AtomicBool,
    joined: AtomicBool,
    joins: std::sync::atomic::AtomicUsize,
    /// It does not say what comes of an answer.
    mute: AtomicBool,
    out: Mutex<Option<tokio::sync::mpsc::UnboundedSender<Value>>>,
}

impl Service {
    fn start(dir: &std::path::Path) -> Arc<Service> {
        let me = Arc::new(Service::default());
        // The name in Codex's folder is a link: the path of a socket has to be short.
        let (socket, link) = (dir.join("x"), dir.join("home/.codex/app-server-control/app-server-control.sock"));
        std::fs::create_dir_all(link.parent().unwrap()).unwrap();
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        std::os::unix::fs::symlink(&socket, &link).unwrap();
        let service = me.clone();
        tokio::spawn(async move {
            while let Ok((io, _)) = listener.accept().await {
                tokio::spawn(service.clone().serve(io));
            }
        });
        me
    }

    fn mutes(&self, on: bool) {
        self.mute.store(on, Ordering::SeqCst);
    }

    fn joins(&self) -> usize {
        self.joins.load(Ordering::SeqCst)
    }

    fn settle(&self, id: &Value) {
        self.open.lock().unwrap().retain(|(n, ..)| json!(n) != *id);
        if let Some(out) = &*self.out.lock().unwrap() {
            let _ = out.send(json!({"method": "serverRequest/resolved", "params": {"threadId": THREAD, "requestId": id}}));
        }
    }

    fn asks(&self, id: u64, method: &str, mut params: Value) {
        if params.get("threadId").is_none() {
            params["threadId"] = json!(THREAD);
        }
        self.open.lock().unwrap().push((id, method.into(), params));
    }

    async fn serve(self: Arc<Self>, io: tokio::net::UnixStream) {
        use futures_util::SinkExt;
        use tokio_tungstenite::tungstenite::Message;
        let (mut sink, mut stream) = tokio_tungstenite::accept_async(io).await.unwrap().split();
        let (out, mut events) = tokio::sync::mpsc::unbounded_channel();
        *self.out.lock().unwrap() = Some(out.clone());
        loop {
            let q: Value = tokio::select! {
                Some(e) = events.recv() => {
                    if e.is_null() || sink.send(Message::text(e.to_string())).await.is_err() {
                        break;
                    }
                    continue;
                }
                m = stream.next() => match m {
                    Some(Ok(Message::Text(t))) => serde_json::from_str(&t).unwrap(),
                    _ => break,
                },
            };
            let Some(method) = q.str("method") else {
                if !self.open.lock().unwrap().iter().any(|(id, ..)| json!(id) == q["id"]) {
                    self.late.lock().unwrap().push(q);
                    continue;
                }
                self.answers.lock().unwrap().push(q.clone());
                if !self.mute.load(Ordering::SeqCst) {
                    self.settle(&q["id"]);
                }
                continue;
            };
            let thread = q["params"].str("threadId").unwrap_or("").to_string();
            let of_thread = |p: &Value| p.str("threadId") == Some(&thread);
            if method == "thread/read" {
                if let Some(what) = self.during.lock().unwrap().take() {
                    what();
                }
            }
            let result = match method {
                "initialize" => json!({"userAgent": "x"}),
                "initialized" => continue,
                "thread/loaded/list" if q["params"].get("cursor").is_none() => json!({"data": ["another"], "nextCursor": "2"}),
                "thread/loaded/list" => json!({"data": [THREAD], "nextCursor": null}),
                "thread/read" => {
                    let waits = self.open.lock().unwrap().iter().any(|(_, _, p)| of_thread(p));
                    let flags = if waits { json!(["waitingOnApproval"]) } else { json!([]) };
                    json!({"thread": {"id": thread, "status": {"type": "active", "activeFlags": flags}}})
                }
                "thread/resume" => {
                    self.joined.store(true, Ordering::SeqCst);
                    self.joins.fetch_add(1, Ordering::SeqCst);
                    json!({"thread": {"id": thread}})
                }
                "thread/unsubscribe" => {
                    self.joined.store(false, Ordering::SeqCst);
                    json!({"status": "unsubscribed"})
                }
                other => panic!("{other}"),
            };
            let _ = out.send(json!({"id": q["id"], "result": result}));
            if method == "thread/read" && self.breaks.swap(false, Ordering::SeqCst) {
                let out = out.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(30)).await;
                    out.send(Value::Null)
                });
            }
            if method == "thread/resume" {
                self.first.lock().unwrap().iter().for_each(|m| drop(out.send(m.clone())));
                for (id, method, params) in self.open.lock().unwrap().iter().filter(|(_, _, p)| of_thread(p)) {
                    let _ = out.send(json!({"id": id, "method": method, "params": params}));
                }
            }
        }
        self.joined.store(false, Ordering::SeqCst);
    }
}

/// Codex's word of the thread it has open.
fn resume(thread: &str) -> Value {
    let mut resume = agents::recorded("codex")["resume"][0].clone();
    (resume["owner"]["pid"], resume["command"][2]) = (json!(4242), json!(thread));
    resume
}

fn run(command: &str) -> Value {
    json!({"kind": "command", "turnId": "u", "itemId": "call_1", "startedAtMs": 1_798_406_746_000_i64, "environmentId": "local", "command": format!("/bin/bash -lc '{command}'"), "cwd": "/app",
        "availableDecisions": ["accept", {"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["touch"]}}, "cancel"]})
}

const RUN: &str = "item/commandExecution/requestApproval";
const YES: &str = r#"{"decision":"d0"}"#;

impl Desk {
    /// The agent in the pane is Codex, and its service runs.
    fn codex(&self) -> Arc<Service> {
        *self.rex.resumes.lock().unwrap() = vec![resume(THREAD)];
        Service::start(&self.dir)
    }

    fn reports(&self, agent: &str, state: &str) -> Value {
        let mut record = agents::recorded(agent)["status"].clone();
        (record["state"], record["updated_at"], record["owner"]["pid"]) = (json!(state), json!(precisely(now())), json!(4242));
        self.rex.panes.lock().unwrap().insert("block:1".into(), vec![record.clone()]);
        self.rex.tell("block:1", record.clone());
        record
    }

    async fn allows(&self, names: &[&str]) -> Value {
        grants::store_code(&self.dir, grants::testing::CODE, crate::platform::since_boot()).unwrap();
        let names: Vec<String> = names.iter().map(|n| n.to_string()).collect();
        let alex = app("a1b2c3d4", Some(ALEX));
        let ends = grants::Ends { helper: "client:helper", requester: &alex.client_id };
        let seal = grants::testing::seal(grants::testing::CODE, &grants::seal_message(&names, &self.key.key(), "a1b2c3d4", ends).unwrap());
        self.r.act(&self.r.servers[0], "allow_agents", &json!({"allow": names, "key": self.key.key(), "seal": seal}), &alex).await.0.unwrap()
    }

    async fn asked_for(&self, which: grants::Which) -> Result<Vec<Value>, Value> {
        let alex = app("a1b2c3d4", Some(ALEX));
        let message = grants::choices_message(&which, grants::Ends { helper: "client:helper", requester: &alex.client_id }).unwrap();
        let mut args = match which {
            grants::Which::Pane(session, block) => json!({"session": session, "block": block}),
            grants::Which::One(id) => json!({"ask": id}),
        };
        args["signature"] = json!(self.key.sign(&message));
        let reply = self.r.act(&self.r.servers[0], "choices", &args, &alex).await.0?;
        Ok(reply["choices"].as_array().unwrap().clone())
    }

    /// What a push of the agent `app` to `device` names.
    async fn offered(&self, device: &Device, app: &str) -> Option<crate::push::Ask> {
        let block = self.r.block_ref(&self.r.servers[0], "session:1", "block:1");
        let mut i = PushIntent::new(PushCategory::Blocked, block);
        (i.record_id, i.agent) = (Some(String::new()), Some(app.into()));
        let mut m = PushMessage::compose(&i, &BlockContext::default());
        self.r.offer(device, &i, &mut m).await;
        m.ask
    }

    async fn choices(&self) -> Vec<Value> {
        self.asked_for(grants::Which::Pane("session:1".into(), "block:1".into())).await.unwrap()
    }

    async fn chooses(&self, id: &str, action: char, answer: &str) -> String {
        let alex = app("a1b2c3d4", Some(ALEX));
        let action = action.to_string().repeat(32);
        let message = grants::choice_answer_message(id, &action, answer, grants::Ends { helper: "client:helper", requester: &alex.client_id }).unwrap();
        let args = json!({"id": id, "action_id": action, "answer": answer, "signature": self.key.sign(&message)});
        let reply = self.r.act(&self.r.servers[0], "choice_answer", &args, &alex).await.0;
        reply.map_or_else(|e| e["code"].as_str().unwrap().into(), |v| v["result"].as_str().unwrap().into())
    }

    fn open(&self) -> usize {
        self.r.agents.choices.len()
    }

    /// The agent's process runs its hook, whose process id is this program's.
    fn hook_runs(&self) {
        let mine = crate::desk::Process { uid: crate::platform::user_id(), ppid: 4242, path: "/hook".into(), ..Default::default() };
        self.sense.processes.lock().unwrap().insert(std::process::id(), mine);
        self.born(std::process::id(), "11.0");
    }

    /// The hook comes with `input`. None: Beacon does not hold it.
    async fn hook(&self, agent: &str, input: &Value) -> BufReader<crate::platform::LocalStream> {
        self.hook_runs();
        let mut io = BufReader::new(crate::platform::knock(&self.dir).await.unwrap());
        io.write_all(format!("{}\n", json!({"agent": agent, "block": "block:1", "input": input})).as_bytes()).await.unwrap();
        assert_eq!(said(&mut io).await, Some(json!({"held": true})));
        io
    }

    async fn is_open(&self) -> bool {
        self.door(true).await
    }

    /// Waits until the door is open, or closed.
    async fn door(&self, open: bool) -> bool {
        for _ in 0..500 {
            if crate::platform::knock(&self.dir).await.is_ok() == open {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        false
    }
}

async fn said(io: &mut BufReader<crate::platform::LocalStream>) -> Option<Value> {
    let mut line = String::new();
    tokio::time::timeout(Duration::from_secs(10), io.read_line(&mut line)).await.expect("the hook is told something").ok()?;
    serde_json::from_str(&line).ok()
}

/// What Qwen Code's hook is given for a command.
fn shell(command: &str) -> Value {
    json!({"hook_event_name": "PermissionRequest", "session_id": Desk::SESSION, "cwd": "/app", "tool_name": "run_shell_command", "tool_input": {"command": command}})
}

fn bash(command: &str) -> Value {
    json!({"hook_event_name": "PermissionRequest", "session_id": Desk::SESSION, "cwd": "/app", "tool_name": "Bash", "tool_input": {"command": command}})
}

#[tokio::test]
async fn what_codex_waits_with_is_answered_once() {
    let d = Desk::new("codex").await;
    capture_log();
    let service = d.codex();
    service.asks(0, RUN, run("touch secret-x"));
    d.reports("codex", "blocked");
    let pane = || grants::Which::Pane("session:1".into(), "block:1".into());
    assert_eq!(d.asked_for(pane()).await.unwrap_err()["code"], "not_allowed");
    assert_eq!(d.allows(&["answers", "choices"]).await, json!({"allowed": ["answers", "choices"]}));
    let found = d.choices().await;
    assert_eq!(found.len(), 1, "{found:?}");
    assert_eq!((&found[0]["details"][0], &found[0]["whole"], &found[0]["agent"]), (&json!({"name": "command", "text": "/bin/bash -lc 'touch secret-x'"}), &json!(true), &json!("codex")));
    let id = found[0]["id"].as_str().unwrap().to_string();
    assert_eq!((d.choices().await, service.joins.load(Ordering::SeqCst)), (found.clone(), 1), "it is not joined twice");
    assert_eq!(d.asked_for(grants::Which::One(id.clone())).await.unwrap(), found);
    assert_eq!(d.asked_for(grants::Which::One("0".repeat(16))).await.unwrap(), Vec::<Value>::new());

    // Signed for something else.
    let (alex, s) = (app("a1b2c3d4", Some(ALEX)), &d.r.servers[0]);
    let seen = json!({"id": id, "action_id": "a".repeat(32), "answer": YES, "signature": d.key.sign("x")});
    assert_eq!(code(&d.r, s, "choice_answer", &alex, &seen).await, "not_allowed");
    assert_eq!(code(&d.r, &d.r.servers[1], "choice_answer", &alex, &seen).await, "not_available");
    assert_eq!(d.chooses(&id, 'a', r#"{"decision":"d7"}"#).await, "bad_request");
    assert_eq!(service.answers.lock().unwrap().len(), 0);

    assert_eq!(d.chooses(&id, 'b', YES).await, "sent");
    assert_eq!(*service.answers.lock().unwrap(), [json!({"id": 0, "result": {"decision": "accept"}})]);
    assert_eq!((d.chooses(&id, 'b', YES).await, d.chooses(&id, 'c', YES).await), ("sent".into(), "ended".into()));
    assert_eq!(service.answers.lock().unwrap().len(), 1);
    assert!(until(|| !service.joined.load(Ordering::SeqCst)).await, "Beacon left the thread");
    d.reports("codex", "working");
    a_moment().await;
    assert_eq!(d.choices().await, Vec::<Value>::new());
    assert_eq!(service.joins.load(Ordering::SeqCst), 1, "nothing is joined while the agent works");
    let log = captured_log();
    assert!(log.contains("choice_answer from") && !log.contains("secret-") && !log.contains(&id), "{log}");
    d.end().await;
}

#[tokio::test]
async fn codexs_request_ends_with_its_prompt_and_with_its_service() {
    let d = Desk::new("codex-ends").await;
    let service = d.codex();
    d.allows(&["choices"]).await;
    let ask = async |n: u64| {
        service.asks(n, RUN, run("x"));
        d.reports("codex", "blocked");
        a_moment().await;
        let found = d.choices().await;
        found[0]["id"].as_str().unwrap().to_string()
    };
    // Answered at the computer.
    let id = ask(0).await;
    service.settle(&json!(0));
    assert!(until(|| d.open() == 0).await);
    assert_eq!(d.chooses(&id, 'a', YES).await, "ended");
    // The pane works on, and the service said nothing.
    let id = ask(1).await;
    d.reports("codex", "working");
    assert!(until(|| d.open() == 0 && !service.joined.load(Ordering::SeqCst)).await);
    assert_eq!(d.chooses(&id, 'b', YES).await, "ended");
    service.open.lock().unwrap().clear();
    // It ends while an answer is on its way.
    let id = ask(2).await;
    let joins = service.joins();
    service.mute.store(true, Ordering::SeqCst);
    let (result, ()) = tokio::join!(d.chooses(&id, 'c', YES), async {
        assert!(until(|| service.answers.lock().unwrap().len() == 1).await);
        service.out.lock().unwrap().take().unwrap().send(Value::Null).unwrap();
    });
    assert_eq!((result.as_str(), d.open()), ("unsure", 0));
    // Nobody knows what came of it. It is not offered again until the agent went on.
    assert_eq!((d.choices().await, service.joins()), (vec![], joins));
    d.reports("codex", "working");
    a_moment().await;
    // Two at once: the oldest first, each with its own answer.
    service.mute.store(false, Ordering::SeqCst);
    service.open.lock().unwrap().clear();
    service.asks(5, RUN, run("first"));
    let mut second = run("second");
    second["startedAtMs"] = json!(1_798_406_747_000_i64);
    service.asks(6, RUN, second);
    d.reports("codex", "blocked");
    a_moment().await;
    let found = d.choices().await;
    let text = |n: usize| found[n]["details"][0]["text"].as_str().unwrap();
    assert_eq!((found.len(), text(0), text(1)), (2, "/bin/bash -lc 'first'", "/bin/bash -lc 'second'"));
    assert_eq!(d.chooses(found[1]["id"].as_str().unwrap(), 'd', r#"{"decision":"d2"}"#).await, "sent");
    assert_eq!(service.answers.lock().unwrap().last(), Some(&json!({"id": 6, "result": {"decision": "cancel"}})));
    assert_eq!(d.choices().await, found[..1]);
    // The phone is allowed it no longer.
    let alex = app("a1b2c3d4", Some(ALEX));
    d.r.act(&d.r.servers[0], "revoke_agents", &json!({}), &alex).await.0.unwrap();
    assert!(until(|| d.open() == 0 && !service.joined.load(Ordering::SeqCst)).await);
    d.end().await;
}

/// Another phone looks, and two answer, while Codex has not said what came of the first answer.
#[tokio::test]
async fn a_request_is_not_found_again_while_its_answer_is_on_its_way() {
    let d = Desk::new("codex-two").await;
    let service = d.codex();
    d.allows(&["choices"]).await;
    service.asks(0, RUN, run("x"));
    d.reports("codex", "blocked");
    a_moment().await;
    let id = d.choices().await[0]["id"].as_str().unwrap().to_string();
    service.mutes(true);
    let (first, second, found) = tokio::join!(d.chooses(&id, 'a', YES), d.chooses(&id, 'b', r#"{"decision":"d2"}"#), async {
        assert!(until(|| service.answers.lock().unwrap().len() == 1).await);
        let found = d.choices().await;
        service.settle(&json!(0));
        found
    });
    assert_eq!((first.as_str(), second.as_str(), found, service.joins()), ("sent", "ended", vec![], 1));
    assert_eq!(*service.answers.lock().unwrap(), [json!({"id": 0, "result": {"decision": "accept"}})]);

    // Two requests, answered at once and settled the other way round: each gets its own.
    d.reports("codex", "working");
    service.asks(1, RUN, run("first"));
    let mut later = run("second");
    later["startedAtMs"] = json!(1_798_406_747_000_i64);
    service.asks(2, RUN, later);
    d.reports("codex", "blocked");
    a_moment().await;
    let found = d.choices().await;
    let id = |n: usize| found[n]["id"].as_str().unwrap().to_string();
    let (one, two) = (id(0), id(1));
    let (first, second, ()) = tokio::join!(d.chooses(&two, 'c', r#"{"decision":"d2"}"#), d.chooses(&one, 'd', YES), async {
        assert!(until(|| service.answers.lock().unwrap().len() == 2).await);
        service.settle(&json!(2));
        assert!(until(|| service.answers.lock().unwrap().len() == 3).await);
        service.settle(&json!(1));
    });
    assert_eq!((first.as_str(), second.as_str()), ("sent", "sent"));
    assert_eq!(service.answers.lock().unwrap()[1..], [json!({"id": 2, "result": {"decision": "cancel"}}), json!({"id": 1, "result": {"decision": "accept"}})]);
    // Settled at the computer, and an answer that crosses that: nothing is sent.
    d.reports("codex", "working");
    service.asks(3, RUN, run("x"));
    d.reports("codex", "blocked");
    a_moment().await;
    let id = d.choices().await[0]["id"].as_str().unwrap().to_string();
    let (result, ()) = tokio::join!(biased; d.chooses(&id, 'e', YES), async { service.settle(&json!(3)) });
    assert_eq!((result.as_str(), service.answers.lock().unwrap().len(), service.late.lock().unwrap().len()), ("ended", 3, 0));
    d.end().await;
}

/// The agent goes on, or is another, while Beacon asks its service or before an answer leaves.
#[tokio::test]
async fn a_request_belongs_to_the_agent_that_was_asked_about() {
    let d = Desk::new("codex-moves").await;
    let service = d.codex();
    d.allows(&["choices"]).await;
    let theirs = |command: &str| {
        let mut p = run(command);
        p["threadId"] = json!("another");
        p
    };
    service.asks(7, RUN, theirs("not-mine"));
    service.asks(0, RUN, run("mine"));
    // Another thread's comes on the same connection too.
    *service.first.lock().unwrap() = vec![json!({"id": 70, "method": RUN, "params": theirs("not-mine")})];
    let blocked = || d.reports("codex", "blocked");
    let resumes = |record: Value| *d.rex.resumes.lock().unwrap() = vec![record];
    blocked();
    a_moment().await;
    let rex = d.rex.clone();
    let working = { let mut r = blocked(); r["state"] = json!("working"); r };
    a_moment().await;
    let sense = d.sense.clone();
    let changes: [(&str, Box<dyn FnOnce() + Send>); 4] = [
        ("another thread", Box::new({ let rex = rex.clone(); move || *rex.resumes.lock().unwrap() = vec![resume(Desk::OTHER)] })),
        ("no word of one", Box::new({ let rex = rex.clone(); move || rex.resumes.lock().unwrap().clear() })),
        ("another process", Box::new(move || { sense.births.lock().unwrap().insert(4242, crate::platform::Birth { mark: "99".into(), by: 1.0 }); })),
        // Rex's list says that it waits still: only the event tells.
        ("it went on", Box::new(move || rex.tell("block:1", working))),
    ];
    for (n, (what, change)) in changes.into_iter().enumerate() {
        *service.during.lock().unwrap() = Some(change);
        assert_eq!((d.choices().await, d.open(), service.joins()), (vec![], 0, n + 1), "{what}");
        resumes(resume(THREAD));
        d.born(4242, "10.5");
        assert!(until(|| !service.joined.load(Ordering::SeqCst)).await, "{what}");
    }
    // More comes than there is room for, while a call waits for its answer.
    let flood = service.clone();
    *service.during.lock().unwrap() = Some(Box::new(move || {
        let out = flood.out.lock().unwrap().clone().unwrap();
        (0..300).for_each(|n| drop(out.send(json!({"id": 1000 + n, "method": RUN, "params": {"threadId": "another"}}))));
    }));
    assert_eq!((d.choices().await, d.open()), (vec![], 0));
    // The service goes away while it tells what is open: the next look finds it.
    service.breaks.store(true, Ordering::SeqCst);
    assert_eq!((d.choices().await, d.open()), (vec![], 0));
    let found = d.choices().await;
    assert_eq!((found.len(), &found[0]["details"][0]["text"]), (1, &json!("/bin/bash -lc 'mine'")), "and not the other thread's");
    // The pane has another thread open when the answer comes, and nothing told of it.
    resumes(resume(Desk::OTHER));
    assert_eq!(d.chooses(found[0]["id"].as_str().unwrap(), 'a', YES).await, "ended");
    assert_eq!((d.open(), service.answers.lock().unwrap().len()), (0, 0));

    // It moved to another session of Rex: it is still the same one.
    resumes(resume(THREAD));
    let id = d.choices().await[0]["id"].as_str().unwrap().to_string();
    d.rex.homes.lock().unwrap().insert("block:1".into(), "session:2".into());
    d.r.servers[0].st.lock().unwrap().homes.insert("block:1".into(), "session:2".into());
    assert_eq!(d.chooses(&id, 'b', YES).await, "sent");
    d.rex.homes.lock().unwrap().clear();
    d.r.servers[0].st.lock().unwrap().homes.insert("block:1".into(), "session:1".into());

    // One that keeps its thread to itself: the service may have the same, for somebody else.
    service.asks(1, RUN, run("again"));
    let mut apart = resume(THREAD);
    apart["command"].as_array_mut().unwrap().push(json!("--no-daemon"));
    resumes(apart);
    let joins = service.joins();
    assert_eq!((d.choices().await, service.joins()), (vec![], joins));
    // Rex goes away: what its agents did meanwhile is not known.
    resumes(resume(THREAD));
    let id = d.choices().await[0]["id"].as_str().unwrap().to_string();
    d.r.servers[0].conn.close(CloseCode::Away);
    assert!(until(|| d.open() == 0).await);
    assert!(until(|| d.r.servers[0].st.lock().unwrap().checked).await);
    d.r.servers[0].st.lock().unwrap().client_id = Some("client:helper".into());
    assert_eq!(d.chooses(&id, 'c', YES).await, "ended");
    assert!(service.answers.lock().unwrap().len() == 1 && service.late.lock().unwrap().is_empty());
    d.end().await;
}

/// A change of files is shown as it is, and no more once it became another.
#[tokio::test]
async fn a_change_of_files_that_became_another_can_not_be_allowed_any_more() {
    let d = Desk::new("codex-files").await;
    let service = d.codex();
    d.allows(&["choices"]).await;
    let changes = |text: &str| json!([{"path": "/app/a", "kind": {"type": "add"}, "diff": text}]);
    let updated = json!({"method": "item/fileChange/patchUpdated", "params": {"threadId": THREAD, "turnId": "u", "itemId": "f", "changes": changes("two\n")}});
    let started = json!({"method": "item/started", "params": {"threadId": THREAD, "turnId": "u", "item": {"type": "fileChange", "id": "f", "status": "inProgress", "changes": changes("one\n")}}});
    service.asks(0, "item/fileChange/requestApproval", json!({"turnId": "u", "itemId": "f", "startedAtMs": 1_798_406_746_000_i64}));
    *service.first.lock().unwrap() = vec![started.clone()];
    d.reports("codex", "blocked");
    a_moment().await;
    let found = d.choices().await;
    assert!(found[0]["whole"] == true && found[0]["details"][1]["text"] == "+ one\n+ ", "{}", found[0]);
    service.out.lock().unwrap().as_ref().unwrap().send(updated.clone()).unwrap();
    assert!(until(|| d.open() == 0).await);
    assert_eq!(d.chooses(found[0]["id"].as_str().unwrap(), 'a', YES).await, "ended");
    // It changed before it was asked about.
    *service.first.lock().unwrap() = vec![started, updated];
    let found = d.choices().await;
    let roles: Vec<&Value> = found[0]["decisions"].as_array().unwrap().iter().map(|d| &d["role"]).collect();
    assert_eq!((&found[0]["whole"], roles), (&json!(false), vec![&json!("deny")]));
    assert!(service.answers.lock().unwrap().is_empty());
    d.end().await;
}

/// Two agents wait in one pane: a push tells of the one it is about.
#[tokio::test]
async fn a_push_names_the_request_of_its_own_agent_only() {
    let d = Desk::new("codex-beside").await;
    let (base, seen) = serve(vec![crate::net::testing::canned(200, r#"{"status":200}"#)]).await;
    d.r.store().register(Device { push_version: 6, ..phone("a1b2c3d4", &base) }).unwrap();
    d.codex().asks(0, RUN, run("ls"));
    d.allows(&["choices"]).await;
    let mut codex = agents::recorded("codex")["status"].clone();
    (codex["state"], codex["updated_at"], codex["owner"]["pid"]) = (json!("blocked"), json!(precisely(now())), json!(4242));
    let mut other = codex.clone();
    (other["id"], other["app"], other["effective_app"], other["owner"]["name"]) = (json!("helper"), json!("aider"), json!("aider"), json!("aider"));
    d.rex.panes.lock().unwrap().insert("block:1".into(), vec![codex, other.clone()]);
    assert_eq!(d.choices().await.len(), 1);
    d.rex.tell("block:1", other);
    assert_eq!(requests(&seen, 1).await, 1);
    let sent = &bodies(&seen)[0]["payload"];
    assert!(sent.get("ask").is_none() && sent["aps"]["category"].as_str().unwrap().starts_with("AGENT_BLOCKED"), "{sent}");
    assert_eq!(d.open(), 1, "{sent}");
    d.end().await;
}

/// Of two requests nobody could tell which one the buttons are for.
#[tokio::test]
async fn a_push_has_buttons_only_for_the_one_request_of_a_pane() {
    let d = Desk::new("codex-two").await;
    let service = d.codex();
    service.asks(0, RUN, run("ls"));
    d.reports("codex", "blocked");
    d.allows(&["choices"]).await;
    let device = Device { push_version: 6, ..d.r.store().get("a1b2c3d4").unwrap().clone() };
    assert_eq!(d.offered(&device, "codex").await.unwrap().whole.as_deref(), Some("List files\n/bin/bash -lc 'ls'\nIn /app"));
    d.r.agents.choices.end_all();
    service.asks(1, RUN, run("pwd"));
    let ask = d.offered(&device, "codex").await.unwrap();
    assert_eq!((d.open(), ask.whole, ask.kind), (2, None, Some("Wants to run a command. Open to read it.")));
    d.end().await;
}

/// Another one may come between the making of a push and its way out.
#[tokio::test]
async fn a_push_loses_its_buttons_when_its_request_is_not_alone_any_more() {
    let d = Desk::new("codex-late").await;
    let (base, seen) = serve(vec![crate::net::testing::canned(200, r#"{"status":200}"#); 6]).await;
    let device = Device { push_version: 6, ..phone("a1b2c3d4", &base) };
    d.r.store().register(device).unwrap();
    d.allows(&["choices", "hooks"]).await;
    let device = d.r.store().get("a1b2c3d4").unwrap().clone();
    let (s, choices) = (&d.r.servers[0], &d.r.agents.choices);
    let ask = agents::asks::asked(agents::Agent::Qwen, "qwen-code", &shell("ls"), "/h").unwrap();
    let (to, _told) = tokio::sync::mpsc::unbounded_channel();
    let place = |block: &str| agents::choice::Place { server: s.key(), session: "session:1".into(), block: block.into(), record: String::new() };
    let add = |block: &str| choices.add(None, ask.choice.clone(), place(block), agents::choice::Tie::Working, 0, to.clone()).unwrap();
    let id = add("block:1");
    add("block:2");
    let mut m = PushMessage::compose(&PushIntent::new(PushCategory::Blocked, BlockRef { server: "desk".into(), at: String::new(), session_id: "session:1".into(), block_id: "block:1".into() }), &BlockContext::default());
    m.ask = Some(crate::push::Ask { id: id.clone(), whole: ask.choice.notice("/h"), kind: ask.choice.kind(), needed: false });
    let went = async || {
        let from = sent(&seen);
        assert!(matches!(d.r.hand_over(&m, &device).await, SendResult::Sent(_)));
        let told = d.r.tell_of(s, &place("block:1"), &id, "qwen-code").await;
        let all: Vec<(String, bool)> = bodies(&seen)[from..].iter().map(|b| (b["payload"]["aps"]["category"].as_str().unwrap().to_string(), b["payload"]["opens"] == "pane")).collect();
        (told, all)
    };
    // The second is one that only its buttons can answer: it goes with them or not at all.
    let both = || (true, vec![("AGENT_CHOICE".to_string(), false), ("AGENT_CHOICE".to_string(), true)]);
    assert_eq!(went().await, both());
    let other = add("block:1");
    assert_eq!(went().await, (false, vec![("AGENT_PICK".to_string(), false)]));
    choices.ended(&other);
    assert_eq!(went().await, both());
    d.end().await;
}

/// A request that only its notification can answer is for a phone that gets its words. Any other is not
/// even asked for at the gateway, which may take its time to say no.
#[tokio::test]
async fn a_phone_that_wants_no_words_does_not_keep_a_request_waiting() {
    let d = Desk::new("qwen-private").await;
    let slow = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    d.r.store().register(Device { push_version: 6, ..phone("a1b2c3d4", &format!("http://{}", slow.local_addr().unwrap())) }).unwrap();
    d.allows(&["choices", "hooks"]).await;
    let (s, choices) = (&d.r.servers[0], &d.r.agents.choices);
    let ask = agents::asks::asked(agents::Agent::Qwen, "qwen-code", &shell("ls"), "/h").unwrap();
    let (to, _told) = tokio::sync::mpsc::unbounded_channel();
    let place = agents::choice::Place { server: s.key(), session: "session:1".into(), block: "block:1".into(), record: String::new() };
    let id = choices.add(None, ask.choice.clone(), place.clone(), agents::choice::Tie::Working, 0, to).unwrap();
    let tells = async || tokio::time::timeout(Duration::from_secs(2), d.r.tell_of(s, &place, &id, "qwen-code")).await;
    d.r.store().set_private("a1b2c3d4", ALEX, true).unwrap();
    assert_eq!(tells().await, Ok(false));
    assert!(tokio::time::timeout(Duration::from_millis(100), slow.accept()).await.is_err(), "the gateway may take its time");
    d.r.store().set_private("a1b2c3d4", ALEX, false).unwrap();
    // Nor is one whose app gets no buttons: the agent shows its own dialog at once.
    let device = d.r.store().get("a1b2c3d4").unwrap().clone();
    let register = |version| d.r.store().register(Device { push_version: version, ..device.clone() }).unwrap();
    register(5);
    assert_eq!(tells().await, Ok(false));
    register(6);
    assert!(tells().await.is_err(), "the gateway is waited for");
    d.end().await;
}

/// Enter on Qwen Code's dialog allows it, and the push of one that Beacon let go doesn't show what. So it
/// has no buttons. One that Beacon never saw keeps them.
#[tokio::test]
async fn the_push_of_a_request_that_was_let_go_has_no_enter() {
    for (left, category) in [(false, "AGENT_BLOCKED_ACT"), (true, "AGENT_BLOCKED")] {
        let d = Desk::new(if left { "left" } else { "unseen" }).await;
        let (base, seen) = serve(vec![crate::net::testing::canned(200, r#"{"status":200}"#)]).await;
        d.r.store().register(Device { push_version: 6, ..phone("a1b2c3d4", &base) }).unwrap();
        if left {
            d.r.agents.choices.leave(&d.r.servers[0].key(), "block:1", now());
        }
        d.reports("qwen", "blocked");
        assert_eq!(requests(&seen, 1).await, 1);
        let sent = bodies(&seen)[0].clone();
        assert_eq!(gateway_problem(&sent, now() as i64), None);
        assert_eq!((&sent["payload"]["aps"]["category"], &sent["payload"]["block_id"]), (&json!(category), &json!("block:1")));
        for key in ["fp", "at"] {
            assert_eq!(sent["payload"].get(key).is_some(), !left, "{left}: {key}");
        }
        d.end().await;
    }
}

/// A question's push names the request for a phone that can answer it, and stays today's for
/// every other phone and through an older gateway.
#[tokio::test]
async fn a_questions_push_names_its_request() {
    let answers = vec![crate::net::testing::canned(400, r#"{"error":"bad_request","message":"ask"}"#), crate::net::testing::canned(200, r#"{"status":200}"#)];
    for (version, allowed, private, command, expected) in [
        (6, true, false, "ls", Some("AGENT_CHOICE")),
        (6, true, true, "ls", Some("AGENT_PICK")),
        (6, true, false, "1\n2\n3\n4\n5\n6", Some("AGENT_PICK")),
        // Something was found that is allowed in the app only.
        (6, true, false, "sudo ls", Some("AGENT_PICK")),
        (3, true, false, "ls", None),
        (6, false, false, "ls", None),
        // An app that may offer Allow Once where the request is cut.
        (5, true, false, "ls", Some("AGENT_PICK")),
        (4, true, false, "ls", Some("AGENT_PICK")),
    ] {
        let d = Desk::new(&format!("p{version}{}{}{}", u8::from(allowed), u8::from(private), command.len())).await;
        let (base, seen) = serve(answers[usize::from(expected.is_none())..].to_vec()).await;
        d.r.store().register(Device { push_version: version, ..phone("a1b2c3d4", &base) }).unwrap();
        d.r.store().set_private("a1b2c3d4", ALEX, private).unwrap();
        let service = d.codex();
        service.asks(0, RUN, run(command));
        if allowed {
            d.allows(&["choices"]).await;
        }
        d.reports("codex", "blocked");
        let Some(category) = expected else {
            assert_eq!(requests(&seen, 1).await, 1);
            let sent = &bodies(&seen)[0]["payload"];
            assert!(sent.get("ask").is_none() && sent["aps"]["category"].as_str().unwrap().starts_with("AGENT_BLOCKED"), "{sent}");
            assert_eq!(service.joins.load(Ordering::SeqCst), 0);
            d.end().await;
            continue;
        };
        assert_eq!(requests(&seen, 2).await, 2);
        let (first, second) = (&bodies(&seen)[0]["payload"], &bodies(&seen)[1]["payload"]);
        assert_eq!((&first["aps"]["category"], gateway_problem(&bodies(&seen)[0], now() as i64)), (&json!(category), None));
        assert_eq!(first["ask"], json!(d.r.agents.choices.of_pane(&d.r.servers[0].key(), "block:1")[0]));
        let body = first["aps"]["alert"]["body"].as_str().unwrap();
        let wanted = match (category, private) {
            ("AGENT_CHOICE", _) => "List files\n/bin/bash -lc 'ls'\nIn /app",
            (_, true) => "An agent needs you.",
            _ => "Wants to run a command. Open to read it.",
        };
        assert_eq!(body, wanted);
        // What the app compares it with before it answers from there.
        assert_eq!(d.choices().await[0].get("notice"), (category == "AGENT_CHOICE" || private || version < 6).then(|| json!("List files\n/bin/bash -lc 'ls'\nIn /app")).as_ref());
        // An older gateway gets the question as it was.
        assert!(second.get("ask").is_none() && second["aps"]["category"].as_str().unwrap().starts_with("AGENT_BLOCKED"), "{second}");
        assert_ne!(second["aps"]["alert"]["body"], if private { "" } else { wanted });
        assert_eq!(first["block_id"], second["block_id"]);
        d.end().await;
    }
}

#[tokio::test]
async fn the_hooks_come_and_go_with_what_phones_are_allowed() {
    let d = Desk::new("hooks").await;
    tokio::spawn(d.r.clone().hooks_watch());
    let settings = d.dir.join("home/.claude/settings.json");
    let mine = "{\"env\": {\"A\": \"1\"}}\n";
    std::fs::write(&settings, mine).unwrap();
    let read = || std::fs::read_to_string(&settings).unwrap();
    let (s, alex) = (&d.r.servers[0], app("a1b2c3d4", Some(ALEX)));
    let status = async || d.r.act(s, "helper_status", &json!({}), &alex).await.0.unwrap()["agents"].clone();
    d.allows(&["answers", "choices"]).await;
    assert_eq!((read().as_str(), &status().await["hooks"]), (mine, &json!({"claude-code": false})), "nothing without a word");
    let mut args = d.allow(&alex, &d.key, grants::testing::CODE);
    args["allow"] = json!(["answers", "hooks"]);
    assert_eq!(code(&d.r, s, "allow_agents", &alex, &args).await, "bad_request", "hooks are there for the choices");

    assert_eq!(d.allows(&["choices", "hooks"]).await, json!({"allowed": ["choices", "hooks"]}));
    assert!(read().contains("agent-event claude-code") && d.is_open().await);
    let now_there = status().await;
    assert_eq!(now_there["hooks"], json!({"claude-code": true}));
    assert!(now_there["choices"].as_array().unwrap().contains(&json!("claude-code")));
    d.r.act(s, "revoke_agents", &json!({}), &alex).await.0.unwrap();
    assert_eq!(read(), mine);
    assert!(d.door(false).await);

    // The installer is about to remove Beacon.
    d.allows(&["choices", "hooks"]).await;
    assert!(d.is_open().await && read().contains("agent-event"));
    std::fs::write(d.dir.join("hooks_off"), "").unwrap();
    assert!(d.door(false).await);
    let note = std::fs::read_to_string(d.dir.join("hooks.json")).unwrap();
    assert!(read() == mine && !d.dir.join("hooks_off").exists() && !note.contains(r#""state":"there""#) && note.contains(r#""state":"away""#), "{note}");
    d.r.hooks_over.store(false, Ordering::SeqCst);

    // Unregistering, and settings that can't be read.
    d.allows(&["choices", "hooks"]).await;
    d.r.act(s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &alex).await.0.unwrap();
    assert_eq!(read(), mine);
    d.r.store().register(phone("a1b2c3d4", GATEWAY)).unwrap();
    std::fs::write(&settings, "// mine\n{}").unwrap();
    let reply = d.allows(&["choices", "hooks"]).await;
    assert!(reply["hooks_left"]["claude-code"].as_str().unwrap().contains("nothing was changed"));
    assert_eq!(read(), "// mine\n{}");
    d.end().await;
}

#[tokio::test]
async fn claude_codes_hook_waits_for_an_answer_as_long_as_its_dialog_does() {
    let d = Desk::new("claude-hook").await;
    d.notes(Some(Desk::SESSION));
    d.allows(&["choices", "hooks"]).await;
    tokio::spawn(d.r.clone().hooks_watch());
    assert!(d.is_open().await);
    let ask = async |command: &str| {
        let io = d.hook("claude-code", &bash(command)).await;
        assert!(until(|| d.open() == 1).await);
        d.says("blocked").await;
        let found = d.choices().await;
        assert_eq!((found.len(), &found[0]["details"][0]["text"]), (1, &json!(command)));
        (io, found[0]["id"].as_str().unwrap().to_string())
    };
    let (mut io, id) = ask("ls").await;
    let (result, output) = tokio::join!(d.chooses(&id, 'a', YES), async {
        let answer = said(&mut io).await.unwrap();
        io.write_all(b"{\"printed\":true}\n").await.unwrap();
        answer
    });
    assert_eq!(result, "sent");
    let output: Value = serde_json::from_str(output["output"].as_str().unwrap()).unwrap();
    assert_eq!(output["hookSpecificOutput"]["decision"], json!({"behavior": "allow"}));

    // Answered at the computer: the hook may run on, but its request is over.
    d.says("working").await;
    let (mut io, id) = ask("two").await;
    d.says("working").await;
    assert_eq!((d.open(), said(&mut io).await), (0, None));
    assert_eq!(d.chooses(&id, 'b', YES).await, "ended");
    // Another request of the same agent: a new report, while the old hook is still there.
    let (mut old, _) = ask("three").await;
    let (new, id) = ask("four").await;
    assert_eq!(said(&mut old).await, None);
    // It is stopped by its agent.
    drop(new);
    assert!(until(|| d.open() == 0).await);
    assert_eq!(d.chooses(&id, 'c', YES).await, "ended");
    // It took the answer and was gone before it said so.
    let (mut io, id) = ask("five").await;
    let (result, ()) = tokio::join!(d.chooses(&id, 'd', YES), async {
        said(&mut io).await.unwrap();
        drop(io);
    });
    assert_eq!(result, "unsure");
    d.end().await;
}

/// Each thing that keeps a phone away does so by itself.
#[tokio::test]
async fn a_phone_is_kept_from_what_it_was_not_allowed() {
    let d = Desk::new("codex-names").await;
    let service = d.codex();
    service.asks(0, RUN, run("ls"));
    d.reports("codex", "blocked");
    let code = |r: Result<Vec<Value>, Value>| r.map_or_else(|e| e["code"].as_str().unwrap().to_string(), |v| format!("{} found", v.len()));
    let pane = |session: &str| grants::Which::Pane(session.into(), "block:1".into());
    d.allows(&["choices"]).await;
    let id = d.choices().await[0]["id"].as_str().unwrap().to_string();
    // The pane is in another session than the one that is named.
    assert_eq!(code(d.asked_for(pane("session:2")).await), "0 found");
    // `answers` is all that Beacon 0.12.0 could allow.
    d.allows(&["answers"]).await;
    assert_eq!(d.open(), 0);
    d.r.agents.look_for_choices(&d.r.servers[0].conn, d.sense.clone(), &d.r.servers[0].key(), "session:1", "block:1").await.unwrap();
    let open = d.r.agents.choices.of_pane(&d.r.servers[0].key(), "block:1")[0].clone();
    for which in [pane("session:1"), grants::Which::One(open.clone()), grants::Which::One(id)] {
        assert_eq!(code(d.asked_for(which).await), "not_allowed");
    }
    assert_eq!((d.chooses(&open, 'a', YES).await.as_str(), service.answers.lock().unwrap().len(), d.open()), ("not_allowed", 0, 1));
    // It is taken back while the agent is asked.
    d.r.agents.choices.end_all();
    d.allows(&["choices"]).await;
    let r = d.r.clone();
    *service.during.lock().unwrap() = Some(Box::new(move || assert!(r.store().allow("a1b2c3d4", None).unwrap())));
    assert_eq!(code(d.asked_for(pane("session:1")).await), "not_allowed");
    d.end().await;
}

/// Who asks has to be told by Rex or by the agent's own note, and neither may name another session.
#[tokio::test]
async fn a_hook_is_heard_when_its_session_is_known() {
    let d = Desk::new("claude-session").await;
    d.allows(&["choices", "hooks"]).await;
    tokio::spawn(d.r.clone().hooks_watch());
    assert!(d.is_open().await);
    let told = d.rex.resumes.lock().unwrap().clone();
    // By Rex's word alone, by the note alone, and by neither.
    for (rex, note, heard) in [(true, false, true), (false, true, true), (false, false, false)] {
        *d.rex.resumes.lock().unwrap() = if rex { told.clone() } else { vec![] };
        let is_there = d.dir.join("home/.claude/sessions/4242.json").exists();
        if note != is_there {
            d.notes(note.then_some(Desk::SESSION));
        }
        let mut other = bash("ls");
        other["session_id"] = json!(Desk::OTHER);
        let mut io = d.hook("claude-code", &other).await;
        assert_eq!((said(&mut io).await, d.open()), (None, 0), "{rex} {note}: another session");
        let mut io = d.hook("claude-code", &bash("ls")).await;
        if heard {
            assert!(until(|| d.open() == 1).await, "{rex} {note}");
            drop(io);
            assert!(until(|| d.open() == 0).await);
        } else {
            assert_eq!((said(&mut io).await, d.open()), (None, 0));
        }
    }
    // No phone has the name any more, and the door is still there.
    *d.rex.resumes.lock().unwrap() = told;
    let grant = d.r.store().get("a1b2c3d4").unwrap().grant.clone().unwrap();
    assert!(d.r.store().allow("a1b2c3d4", Some(grants::Grant { allows: vec!["choices".into()], ..grant })).unwrap());
    let mut io = d.hook("claude-code", &bash("ls")).await;
    assert_eq!((said(&mut io).await, d.open()), (None, 0));
    d.end().await;
}

#[tokio::test]
async fn a_hook_of_another_process_or_session_is_not_heard() {
    let d = Desk::new("claude-strange").await;
    d.notes(Some(Desk::SESSION));
    d.allows(&["choices", "hooks"]).await;
    tokio::spawn(d.r.clone().hooks_watch());
    assert!(d.is_open().await);
    let refused = async |agent: &str, input: &Value| {
        let mut io = d.hook(agent, input).await;
        said(&mut io).await.is_none() && d.open() == 0
    };
    let mut other = bash("ls");
    other["session_id"] = json!(Desk::OTHER);
    assert!(refused("claude-code", &other).await, "the pane has another session open");
    assert!(refused("another", &bash("ls")).await);
    assert!(refused("claude-code", &json!({"hook_event_name": "PermissionRequest"})).await);
    // A program that the agent did not start.
    d.hook_runs();
    d.sense.processes.lock().unwrap().get_mut(&std::process::id()).unwrap().ppid = 4200;
    let mut io = BufReader::new(crate::platform::knock(&d.dir).await.unwrap());
    io.write_all(format!("{}\n", json!({"agent": "claude-code", "block": "block:1", "input": bash("ls")})).as_bytes()).await.unwrap();
    assert_eq!((said(&mut io).await, said(&mut io).await), (Some(json!({"held": true})), None));
    d.end().await;
}

/// What hooks bring is allowed by a name of its own, and goes with it.
#[tokio::test]
async fn a_hooks_request_is_only_for_a_phone_that_was_allowed_hooks() {
    let d = Desk::new("claude-names").await;
    d.notes(Some(Desk::SESSION));
    d.allows(&["choices", "hooks"]).await;
    tokio::spawn(d.r.clone().hooks_watch());
    assert!(d.is_open().await);
    let (s, alex) = (&d.r.servers[0], app("a1b2c3d4", Some(ALEX)));
    let ask = async || {
        let io = d.hook("claude-code", &bash("ls")).await;
        assert!(until(|| d.open() == 1).await);
        d.says("blocked").await;
        (io, d.r.agents.choices.of_pane(&s.key(), "block:1")[0].clone())
    };
    let (mut io, id) = ask().await;
    assert_eq!(d.choices().await.len(), 1);
    // Another phone still has both names, so the hook stays, and this one is not told of it.
    let theirs = grants::Grant { allows: vec!["choices".into(), "hooks".into()], ..d.r.store().get("a1b2c3d4").unwrap().grant.clone().unwrap() };
    assert!(d.r.store().allow("b1b2c3d4", Some(theirs)).unwrap());
    d.allows(&["choices"]).await;
    let status = d.r.act(s, "helper_status", &json!({}), &alex).await.0.unwrap()["agents"].clone();
    assert!(!status["choices"].as_array().unwrap().contains(&json!("claude-code")) && status["hooks"] == json!({"claude-code": true}), "{status}");
    assert_eq!((d.choices().await, d.asked_for(grants::Which::One(id.clone())).await, d.open()), (vec![], Ok(vec![]), 1));
    assert_eq!(d.chooses(&id, 'a', YES).await, "not_allowed");
    for (names, named) in [(vec!["choices", "hooks"], true), (vec!["choices"], false)] {
        let grant = grants::Grant { allows: names.iter().map(|n| n.to_string()).collect(), ..d.r.store().get("a1b2c3d4").unwrap().grant.clone().unwrap() };
        let device = Device { push_version: 6, grant: Some(grant), ..phone("a1b2c3d4", GATEWAY) };
        assert_eq!(d.offered(&device, "claude-code").await.is_some_and(|a| a.id == id), named, "{names:?}");
    }
    // Nobody has the name any more, though one still has `choices`.
    assert!(d.r.store().allow("b1b2c3d4", None).unwrap());
    d.allows(&["choices"]).await;
    assert_eq!((d.open(), said(&mut io).await), (0, None));
    d.end().await;
}

/// Whose hook it is takes its time to find out, and the older of two may take longer.
#[tokio::test]
async fn an_older_hook_does_not_take_the_place_of_a_newer_one() {
    const STATUS: &str = "com.superlogical.terminal.program_status";
    let d = Desk::new("claude-order").await;
    d.notes(Some(Desk::SESSION));
    d.allows(&["choices", "hooks"]).await;
    tokio::spawn(d.r.clone().hooks_watch());
    assert!(d.is_open().await);
    a_moment().await;
    for ended in [false, true] {
        let before = d.rex.unanswered.lock().unwrap().len();
        *d.rex.silent.lock().unwrap() = Some((STATUS, "block:1"));
        let mut old = d.hook("claude-code", &bash("old")).await;
        assert!(until(|| d.rex.unanswered.lock().unwrap().len() > before).await);
        *d.rex.silent.lock().unwrap() = None;
        let new = d.hook("claude-code", &bash("new")).await;
        assert!(until(|| d.open() == 1).await);
        let id = d.r.agents.choices.of_pane(&d.r.servers[0].key(), "block:1");
        // Also when the newer one is over by then.
        let new = (!ended).then_some(new);
        assert!(until(|| d.open() == usize::from(!ended)).await);
        d.rex.resume();
        assert_eq!(said(&mut old).await, None, "it ends without a word");
        let now = d.r.agents.choices.of_pane(&d.r.servers[0].key(), "block:1");
        assert_eq!(now, if ended { vec![] } else { id });
        drop(new);
        assert!(until(|| d.open() == 0).await);
    }
    d.end().await;
}

/// The time a hook has is over when it is over, whatever is looked up or answered by then.
#[tokio::test]
async fn nothing_is_answered_after_a_hooks_time() {
    use agents::{asks::asked, choice::{Place, Tie}, door::Visit, Agent};
    let d = Desk::new("hook-time").await;
    // The phone of Qwen Code's request stays untold: this gateway doesn't answer.
    let slow = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    d.r.store().register(Device { push_version: 6, ..phone("a1b2c3d4", &format!("http://{}", slow.local_addr().unwrap())) }).unwrap();
    d.allows(&["choices", "hooks"]).await;
    let s = &d.r.servers[0];
    let place = Place { server: s.key(), session: "session:1".into(), block: "block:1".into(), record: String::new() };
    let ask = asked(Agent::Claude, "claude-code", &bash("ls"), "/h").unwrap();
    // Waits for `time` with `agent`'s hook, and gives what came of an answer and what the hook was told.
    let waits = async |agent: Agent, time: Duration, is_answered: bool| {
        let (mut hook, io) = tokio::net::UnixStream::pair().unwrap();
        hook.write_all(b"{\"agent\":\"a\",\"block\":\"b\",\"input\":1}\n").await.unwrap();
        let visit = Visit::hear(io).await.unwrap().1;
        let (to, told) = tokio::sync::mpsc::unbounded_channel();
        let choices = &d.r.agents.choices;
        let id = choices.add(None, ask.choice.clone(), place.clone(), Tie::Report(None, now()), 0, to).unwrap();
        let answer = tokio::spawn({
            let (choices, server, id) = (choices.clone(), s.key(), id.clone());
            async move { if is_answered { choices.answer(&server, "phone", &id, &id, YES, |_| None).await.ok() } else { None } }
        });
        if is_answered {
            assert!(until(|| d.open() == 0).await);
        }
        let held = crate::relay::choices::Held { s, agent, name: "a", asked: &ask, place: &place, id: &id, until: tokio::time::Instant::now() + time };
        d.r.wait_with(&held, visit, told).await;
        choices.ended(&id);
        let mut hook = BufReader::new(hook);
        assert_eq!(said(&mut hook).await, Some(json!({"held": true})));
        (answer.await.unwrap(), said(&mut hook).await)
    };
    // The answer and the end are there at once.
    for _ in 0..30 {
        assert_eq!(waits(Agent::Claude, Duration::ZERO, true).await, (Some(agents::choice::Outcome::Ended), None));
    }
    // Rex does not answer what is asked while the hook waits.
    for (agent, method, time) in [(Agent::Claude, "com.superlogical.terminal.program_status", 1300), (Agent::Qwen, "client.list", 2300)] {
        *d.rex.silent.lock().unwrap() = Some((method, ""));
        let began = Instant::now();
        assert_eq!(waits(agent, Duration::from_millis(time), false).await, (None, None));
        assert!(began.elapsed() < Duration::from_millis(time + 700), "{method}: {:?}", began.elapsed());
    }
    d.end().await;
}

/// However many come, and whatever they do, no more than so many are kept, and none for long
/// while Rex is silent.
#[tokio::test]
async fn hooks_have_a_limit_in_number_and_in_time() {
    let d = Desk::new("claude-many").await;
    d.notes(Some(Desk::SESSION));
    d.allows(&["choices", "hooks"]).await;
    tokio::spawn(d.r.clone().hooks_watch());
    assert!(d.is_open().await);
    a_moment().await;
    let mut held = vec![];
    for _ in 0..16 {
        held.push(d.hook("claude-code", &bash("ls")).await);
        assert!(until(|| d.open() == 1).await);
    }
    // Each took the place of the one before, which is let go.
    assert!(said(&mut held.remove(0)).await.is_none());
    held.clear();
    assert!(until(|| d.open() == 0).await);
    let knock = async || BufReader::new(crate::platform::knock(&d.dir).await.unwrap());
    for _ in 0..16 {
        held.push(knock().await);
    }
    a_moment().await;
    let began = Instant::now();
    assert!(said(&mut knock().await).await.is_none() && began.elapsed() < Duration::from_secs(1), "there is no room");
    held.clear();
    a_moment().await;

    *d.rex.silent.lock().unwrap() = Some(("com.superlogical.terminal.program_status", "block:1"));
    let (mut io, began) = (d.hook("claude-code", &bash("ls")).await, Instant::now());
    assert!(said(&mut io).await.is_none() && began.elapsed() < Duration::from_secs(7));
    assert_eq!(d.open(), 0);
    d.end().await;
}

/// Qwen Code shows nothing while its hook runs, so it is held only when nobody can be looking.
#[cfg(target_os = "linux")]
#[tokio::test]
async fn qwen_codes_hook_waits_only_while_nobody_can_look() {
    let d = Desk::new("qwen-hook").await;
    let note = |id: &str| {
        let folder = d.dir.join("home/.qwen/projects/-app/chats");
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir_all(&folder).unwrap();
        let note = json!({"schema_version": 1, "pid": 4242, "proc_start": "10.5", "session_id": id, "started_at": 1001.5});
        std::fs::write(folder.join(format!("{id}.runtime.json")), note.to_string()).unwrap();
    };
    note(Desk::OTHER);
    let (base, seen) = serve(vec![crate::net::testing::canned(200, r#"{"status":200}"#)]).await;
    d.r.store().register(Device { push_version: 6, ..phone("a1b2c3d4", &base) }).unwrap();
    d.allows(&["choices", "hooks"]).await;
    tokio::spawn(d.r.clone().hooks_watch());
    assert!(d.is_open().await);
    d.reports("qwen", "working");
    a_moment().await;
    let input = shell("ls");
    let mut io = d.hook("qwen-code", &input).await;
    assert_eq!((said(&mut io).await, sent(&seen)), (None, 0), "its note names another session");
    note(Desk::SESSION);
    let viewer = json!({"client_id": "client:mac", "connection_state": "connected", "info": {"kind": "app", "platform": "macos", "label": "Mac"}});
    d.rex.clients.lock().unwrap().push(viewer);
    let mut io = d.hook("qwen-code", &input).await;
    assert_eq!((said(&mut io).await, sent(&seen)), (None, 0), "a Mac shows the pane");
    *d.rex.clients.lock().unwrap() = vec![json!({"client_id": "client:job", "connection_state": "connected", "session_ids": ["session:2"], "info": {"kind": "other"}})];
    let mut unknown = input.clone();
    unknown["tool_input"] = json!({"command": ["ls"]});
    let mut io = d.hook("qwen-code", &unknown).await;
    assert_eq!((said(&mut io).await, sent(&seen)), (None, 0), "a phone could only deny what isn't whole");
    // What a notification can't answer is let go at once, and is not open anywhere.
    let edit = json!({"file_path": "/app/a", "old_string": "a", "new_string": "b"});
    for (tool, asks) in [("run_shell_command", json!({"command": "rm -rf ../x"})), ("run_shell_command", json!({"command": format!("echo{}", " aaaa".repeat(20))})), ("edit", edit), ("read_file", json!({"file_path": "/a"})), ("mcp__db__drop", json!({"to": "x"}))] {
        let mut other = input.clone();
        (other["tool_name"], other["tool_input"]) = (json!(tool), asks);
        let mut io = d.hook("qwen-code", &other).await;
        assert_eq!((said(&mut io).await, sent(&seen), d.open()), (None, 0, 0), "{other}");
    }
    // Nor is a command, when no phone can get its notification.
    d.r.store().set_private("a1b2c3d4", ALEX, true).unwrap();
    let (mut io, began) = (d.hook("qwen-code", &input).await, Instant::now());
    assert_eq!((said(&mut io).await, sent(&seen), d.open()), (None, 0, 0));
    assert!(began.elapsed() < Duration::from_secs(1));
    d.r.store().set_private("a1b2c3d4", ALEX, false).unwrap();
    let device = d.r.store().get("a1b2c3d4").unwrap().clone();
    let status = d.r.agents_status(&d.r.servers[0], &device).await;
    assert!(status["answers"].as_array().unwrap().contains(&json!("qwen-code")));
    assert!(!status["choices"].as_array().unwrap().contains(&json!("qwen-code")) && status["hooks"].get("qwen-code").is_none(), "{status}");
    let mut io = d.hook("qwen-code", &input).await;
    assert!(until(|| sent(&seen) == 1).await);
    assert_eq!((&bodies(&seen)[0]["payload"]["aps"]["category"], &bodies(&seen)[0]["payload"]["opens"]), (&json!("AGENT_CHOICE"), &json!("pane")));
    let found = d.choices().await;
    let (result, output) = tokio::join!(d.chooses(found[0]["id"].as_str().unwrap(), 'a', r#"{"decision":"d1"}"#), async {
        let answer = said(&mut io).await.unwrap();
        io.write_all(b"{\"printed\":true}\n").await.unwrap();
        answer
    });
    assert!(result == "sent" && output["output"].as_str().unwrap().contains("deny"));
    // It is held once the phone was told, over the next looks, until somebody comes.
    let mut io = d.hook("qwen-code", &input).await;
    assert!(until(|| sent(&seen) == 2).await);
    let mut line = vec![];
    assert!(tokio::time::timeout(Duration::from_secs(5), io.read_until(b'\n', &mut line)).await.is_err() && line.is_empty() && d.open() == 1);
    d.rex.clients.lock().unwrap().push(json!({"client_id": "client:tui", "connection_state": "connected", "session_ids": ["session:1"], "info": {"kind": "other"}}));
    assert_eq!(tokio::time::timeout(Duration::from_secs(5), io.read_until(b'\n', &mut line)).await.expect("it is let go in time").unwrap(), 0);
    assert!(line.is_empty() && until(|| d.open() == 0).await);
    // The gateway does not answer, and Rex does not say any more who is there.
    d.rex.clients.lock().unwrap().pop();
    let slow = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    d.r.store().register(Device { push_version: 6, ..phone("a1b2c3d4", &format!("http://{}", slow.local_addr().unwrap())) }).unwrap();
    d.allows(&["choices", "hooks"]).await;
    let mut io = d.hook("qwen-code", &input).await;
    assert!(until(|| d.open() == 1).await);
    let began = Instant::now();
    *d.rex.silent.lock().unwrap() = Some(("client.list", ""));
    assert!(said(&mut io).await.is_none() && began.elapsed() < Duration::from_secs(7));
    // The dialog of one that was let go for what it is, is known.
    let is_left = || d.r.agents.choices.is_left(&d.r.servers[0].key(), "block:1", "");
    let mut io = d.hook("qwen-code", &shell("rm -rf ../x")).await;
    assert!(said(&mut io).await.is_none() && !is_left());
    d.reports("qwen", "blocked");
    assert!(until(is_left).await);
    d.reports("qwen", "working");
    assert!(until(|| !is_left()).await);
    d.end().await;
}

/// Every file under `dir` with what is in it.
fn all_in(dir: &std::path::Path) -> std::collections::BTreeMap<PathBuf, Vec<u8>> {
    let mut found = std::collections::BTreeMap::new();
    for entry in std::fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            found.extend(all_in(&path));
        } else {
            found.insert(path.clone(), std::fs::read(&path).unwrap_or_default());
        }
    }
    found
}

/// A dry run beside an installed Beacon: that one's hooks, notes and marks are left as they are.
#[tokio::test]
async fn a_dry_run_with_the_usual_state_folder_changes_no_settings() {
    for (dry_run, usual) in [(true, true), (false, true), (true, false)] {
        let dir = temp(&format!("dry-hooks-{dry_run}-{usual}")).canonicalize().unwrap();
        let settings = dir.join("home/.claude/settings.json");
        std::fs::create_dir_all(settings.parent().unwrap()).unwrap();
        std::fs::write(&settings, "{\"env\": {\"A\": \"1\"}}\n").unwrap();
        let program = dir.join("beacon");
        std::fs::write(&program, "").unwrap();
        assert!(Hooks { home: &dir.join("home"), state_dir: &dir, program: &program, elsewhere: false }.add().is_empty());
        std::fs::write(dir.join("hooks_off"), "").unwrap();
        let mut r = relay_with(&dir, dry_run, Sender::DryRun, &[GATEWAY]);
        Arc::get_mut(&mut r).unwrap().state_is_usual = usual;
        r.store().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        let before = all_in(&dir);
        assert!(before[&settings].len() > 30 && before.contains_key(&dir.join("hooks.json")));
        // No phone may have hooks here, so a real run takes them out, and one that may puts them back.
        let watch = tokio::spawn(r.clone().hooks_watch());
        a_moment().await;
        assert!(r.hooks_allowed(&["choices".into(), "hooks".into()]).await.is_ok() && r.hooks_allowed(&["choices".into()]).await.is_ok());
        a_moment().await;
        assert_eq!(all_in(&dir) == before, dry_run && usual, "{dry_run} {usual}");
        watch.abort();
        std::fs::remove_dir_all(dir).unwrap();
    }
}

/// `fixtures/choices.json`, which the app's tests read too: what a phone signs, and requests as
/// Beacon gives them. The key and the ids are those of `fixtures/agents.json`.
#[test]
fn the_app_and_beacon_say_the_same_of_agents_choices() {
    use agents::choice::{Choices, Tie};
    let agents: Value = serde_json::from_str(include_str!("../../../fixtures/agents.json")).unwrap();
    let text = |k: &str| agents["app"][k].as_str().unwrap();
    let key = grants::testing::Phone::kept(&crate::util::base64_decode(text("phone_key")).unwrap());
    let ends = || grants::Ends { helper: text("helper"), requester: text("requester") };
    let signed = |message: String| json!({"signed": message, "signature": key.sign(&message)});
    let names = ["answers", "choices", "hooks"].map(String::from).to_vec();
    let sealed = grants::seal_message(&names, &key.key(), text("device"), ends()).unwrap();
    let answers = [r#"{"decision":"d0"}"#, r#"{"answers":[{"question":"q0","options":["o1"],"text":null},{"question":"q1","options":["o0","o1"],"text":"é 漢"}]}"#];
    let (id, action) = ("00112233445566ff", "0123456789abcdef0123456789abcdef");

    let choices = Choices::default();
    let place = agents::choice::Place { server: "s".into(), session: "session:1".into(), block: "block:1".into(), record: String::new() };
    let (to, _told) = tokio::sync::mpsc::unbounded_channel();
    let hook = |tool: &str, input: Value| {
        let input = json!({"hook_event_name": "PermissionRequest", "session_id": "x", "cwd": "/app", "tool_name": tool, "tool_input": input});
        agents::asks::asked(agents::Agent::Claude, "claude-code", &input, "/home/me").unwrap().choice
    };
    let question = |text: &str, multiple: bool| json!({"question": text, "header": "Header", "multiSelect": multiple, "options": [{"label": "A", "description": "The first"}, {"label": "B", "description": "The second"}]});
    let shown = |choice| {
        let id = choices.add(None, choice, place.clone(), Tie::Blocked, 1_798_365_600, to.clone()).unwrap();
        let mut made = choices.json("s", &id, |_| None, "/home/me").unwrap();
        made["id"] = json!("00112233445566ff");
        made
    };
    let mut long = shown(hook("Bash", json!({"command": "x".repeat(60_000)})));
    assert_eq!((&long["decisions"][0]["label"], &long["details"][1]["text"]), (&json!("Deny"), &json!("/app")));
    long["details"][0]["text"] = json!("x");
    let made = json!({
        "about": "What the app signs for an agent's requests, and the requests as Beacon gives them (Relay/README.md, step 13). Beacon's tests make this and the app's read it. The key and the ids are those of agents.json.",
        "allow": {"names": names, "signed": sealed, "seal": grants::testing::seal(text("code"), &sealed)},
        "choices": {
            "pane": signed(grants::choices_message(&grants::Which::Pane("session:1".into(), "block:1".into()), ends()).unwrap()),
            "ask": signed(grants::choices_message(&grants::Which::One(id.into()), ends()).unwrap()),
        },
        "answers": answers.map(|answer| {
            let mut one = signed(grants::choice_answer_message(id, action, answer, ends()).unwrap());
            (one["id"], one["action_id"], one["answer"]) = (json!(id), json!(action), json!(answer));
            one
        }),
        "requests": {
            "a short command": shown(hook("Bash", json!({"command": "npm test", "description": "Look around", "timeout": 5000}))),
            "a command": shown(hook("Bash", json!({"command": "rm -r build\u{202e}", "description": "Clean up"}))),
            "a change": shown(hook("Edit", json!({"file_path": "/app/a", "old_string": "one", "new_string": "two\nthree", "replace_all": true}))),
            "questions": shown(hook("AskUserQuestion", json!({"questions": [question("Which one?", false), question("Which ones?", true)]}))),
            "too long to be shown whole": long,
        },
        "results": ["sent", "ended", "unsure"],
    });
    let kept: Value = serde_json::from_str(include_str!("../../../fixtures/choices.json")).unwrap();
    assert!(kept == made, "{}", serde_json::to_string_pretty(&made).unwrap());
}
