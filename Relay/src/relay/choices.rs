//! What the relay does with the requests agents wait with (agents/choice.rs): the actions
//! `choices` and `choice_answer`, naming a request in a question's push, and the agents that are
//! answered through a hook (agents/hooks.rs, agents/door.rs).
//!
//! Claude Code shows its own dialog while the hook waits, so the hook changes nothing at the
//! computer, and waits for as long as the request is open. Qwen Code shows nothing until its hook
//! ends. There it waits for a short time only, and only when nobody can be looking at the pane and
//! a phone was told; whatever isn't known counts as somebody looking. The app in front counts too, so
//! only the buttons of a notification that shows the request whole can answer it. So it is held only for
//! a command, and only when a phone can get that notification. Everything else is let go at once.

use super::*;
use crate::agents::asks::{asked, Asked};
use crate::agents::choice::{Not, Outcome, Place, Tie, Told};
use crate::agents::door::{Request, Visit};
use crate::agents::hooks::{self, Hooks, Why};
use crate::agents::Agent;
use crate::platform::{Door, Os, Visitor};
use tokio::sync::mpsc;
use tokio::time::Instant;

/// How long an agent is asked what it waits with, for one push or one request of a phone.
const LOOK: Duration = Duration::from_secs(4);
/// How long the hook of an agent that says it waits may take to come.
const COMES: Duration = Duration::from_secs(1);
/// How long Rex has to say who is there while a hook waits.
const ASK: Duration = Duration::from_secs(2);
/// How long after its hook came an agent has to say that it waits.
const REPORTS: Duration = Duration::from_secs(10);
/// The file in the state folder with which setup.sh asks the running Beacon to take its hooks out
/// before it removes it: on Linux that script runs nothing that is installed.
const HOOKS_OFF: &str = "hooks_off";
/// How often that is looked for, while there are hooks.
const OFF_LOOK: Duration = Duration::from_secs(1);
/// The most hooks that wait at once.
const HOOKS: usize = 16;

/// A hook that waits.
pub(super) struct Held<'a> {
    pub s: &'a Server,
    pub agent: Agent,
    /// What the agent calls itself.
    pub name: &'a str,
    pub asked: &'a Asked,
    pub place: &'a Place,
    pub id: &'a str,
    /// From then on nothing is printed any more, whatever was answered.
    pub until: Instant,
}

impl Relay {
    // MARK: The phone's side

    /// `choices`: what an agent in a pane waits with, or one request by its id.
    pub(super) async fn choices(&self, s: &Server, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let (device, helper) = self.asks_about_agents(s, "choices", requester, identity)?;
        let get = |k: &str| args.str(k).filter(|v| v.len() <= 200).map(String::from);
        let which = match (get("ask"), get("session"), get("block")) {
            (Some(id), None, None) => grants::Which::One(id),
            (None, Some(session), Some(block)) => grants::Which::Pane(session, block),
            _ => return Err(error("bad_request", "An argument is missing or wrong.")),
        };
        self.may_choose(&device, grants::choices_message(&which, ends(&helper, requester)), args, &who)?;
        let ids = match &which {
            grants::Which::One(id) => vec![id.clone()],
            grants::Which::Pane(session, block) => {
                if s.st.lock().unwrap().homes.get(block).is_some_and(|home| home != session) {
                    vec![]
                } else {
                    match tokio::time::timeout(LOOK, self.open_in(s, session, block)).await {
                        Ok(ids) => ids,
                        Err(_) => return Err(error("busy", "The agent is taking too long. Try again.")),
                    }
                }
            }
        };
        // What was allowed may have ended meanwhile.
        if self.own_device(requester, identity).is_none_or(|d| d.grant != device.grant) {
            return Err(not_allowed());
        }
        let ids: Vec<String> = ids.into_iter().filter(|id| self.may_have(&device, id)).collect();
        let home = |block: &str| s.st.lock().unwrap().homes.get(block).cloned();
        let mut found: Vec<Value> = ids.iter().filter_map(|id| self.agents.choices.json(&s.key(), id, home, &self.home())).collect();
        // What Rex would not take is left for the next time, the newest first.
        let room = s.conn.max_message().saturating_sub(4096);
        let had = found.len();
        while !found.is_empty() && json!(found).to_string().len() > room {
            found.pop();
        }
        if had > 0 && found.is_empty() {
            return Err(error("not_available", "This can't be shown here. Open the pane."));
        }
        debug!("choices from {who}: {}", found.len());
        Ok(json!({"choices": found}))
    }

    /// `choice_answer`: one answer to one request.
    pub(super) async fn choice_answer(&self, s: &Server, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let (device, helper) = self.asks_about_agents(s, "choice_answer", requester, identity)?;
        let hex = |k: &str, n: usize| args.str(k).filter(|v| v.len() == n && v.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));
        let bad = || error("bad_request", "That doesn't answer this request.");
        let (Some(id), Some(action), Some(answer)) = (hex("id", 16), hex("action_id", 32), args.str("answer")) else { return Err(bad()) };
        self.may_choose(&device, grants::choice_answer_message(id, action, answer, ends(&helper, requester)), args, &who)?;
        if !self.may_have(&device, id) {
            return Err(not_allowed());
        }
        let home = |block: &str| s.st.lock().unwrap().homes.get(block).cloned();
        match self.agents.choices.answer(&s.key(), &device.device_id, id, action, answer, home).await {
            Ok(outcome) => {
                info!("choice_answer from {who}: {}", outcome.name());
                Ok(json!({"result": outcome.name()}))
            }
            Err(Not::Fits) => {
                info!("choice_answer from {who}: bad_request");
                Err(bad())
            }
            Err(Not::Now) => Err(error("busy", "This answer is on its way. Try again.")),
        }
    }

    /// Whether the phone may ask about the agents' requests, and its key signed `message`.
    fn may_choose(&self, device: &Device, message: Option<String>, args: &Value, who: &str) -> Result<(), Value> {
        let signed = |g: &grants::Grant| message.is_some_and(|m| g.signed(&m, args.str("signature").unwrap_or("")));
        if device.allows(grants::CHOICES) && device.grant.as_ref().is_some_and(signed) {
            return Ok(());
        }
        info!("refused an agent's request to {who}: not_allowed");
        Err(not_allowed())
    }

    /// Whether the phone, which may have what agents ask, may have this too: what hooks bring is
    /// allowed by a name of its own.
    fn may_have(&self, device: &Device, id: &str) -> bool {
        device.allows(grants::HOOKS) || !self.agents.choices.is_hooks(id)
    }

    /// The user's home folder as text, for `~`.
    fn home(&self) -> String {
        self.agents.home.to_string_lossy().into_owned()
    }

    /// The ids of what is open in a pane. Codex is asked, the hooks came by themselves.
    async fn open_in(&self, s: &Server, session: &str, block: &str) -> Vec<String> {
        let (choices, key) = (&self.agents.choices, s.key());
        if choices.of_pane(&key, block).is_empty() {
            let _one = choices.looking.lock().await;
            if choices.of_pane(&key, block).is_empty() {
                self.agents.look_for_choices(&s.conn, self.sense.clone(), &key, session, block).await;
            }
        }
        choices.of_pane(&key, block)
    }

    /// Whether a push to this phone may name a request. `hook`: it is one that a hook brought, which
    /// nothing at the computer shows.
    pub(super) fn may_be_asked(&self, d: &Device, hook: bool) -> bool {
        !d.paused && d.push_version >= CHOOSES && d.allows(if hook { grants::HOOKS } else { grants::CHOICES })
    }

    /// Names in a question's push the request that it is about, for a phone that may answer it and
    /// whose app can. Without one the push stays as it is.
    pub(super) async fn offer(&self, d: &Device, i: &PushIntent, m: &mut PushMessage) {
        if !self.may_be_asked(d, false) {
            return;
        }
        let Some(s) = self.server_of(&i.block).filter(|s| s.is_here()) else { return };
        let (session, block) = (m.session_id.clone(), i.block.block_id.clone());
        // The one whose word this is, and no other in the pane.
        let (Some(record), Some(agent)) = (&i.record_id, &i.agent) else { return };
        let asks = || self.agents.choices.of_agent(&s.key(), &block, record, agent);
        let look = async {
            self.open_in(&s, &session, &block).await;
            let ids = asks();
            // An agent's hook and its word that it waits come in any order.
            if !ids.is_empty() || !i.agent.as_deref().is_some_and(|a| Agent::Claude.is_named(a)) || !d.allows(grants::HOOKS) {
                return ids;
            }
            let until = Instant::now() + COMES;
            loop {
                tokio::time::sleep(Duration::from_millis(100)).await;
                let ids = asks();
                if !ids.is_empty() || Instant::now() > until {
                    return ids;
                }
            }
        };
        let ids = tokio::time::timeout(LOOK, look).await.unwrap_or_default();
        let Some(choice) = ids.first().filter(|id| self.may_have(d, id)).and_then(|id| self.agents.choices.choice(id)) else { return };
        // Which of several in the pane a button would answer can't be seen. `hand_over` looks again.
        let whole = choice.notice(&self.home()).filter(|_| self.agents.choices.is_alone(&ids[0]));
        m.ask = Some(Ask { id: ids[0].clone(), whole, kind: choice.kind(), needed: false });
    }

    /// What Rex told of a pane, for the requests that are open in it.
    pub(super) fn choices_hear(&self, server: &str, e: &RelayEvent) {
        let choices = &self.agents.choices;
        match e {
            RelayEvent::Status(b, rep) => {
                choices.heard(server, &b.block_id, &rep.record_id, &rep.state, rep.told);
                let is_its = rep.app.as_deref().is_some_and(|a| Agent::Qwen.is_named(a));
                choices.heard_left(server, &b.block_id, rep, is_its);
            }
            RelayEvent::StatusRemoved(b, ids) => choices.removed(server, &b.block_id, ids),
            RelayEvent::BlockClosed(b) => choices.closed(server, &b.block_id),
            RelayEvent::Notification(..) => {}
        }
    }

    // MARK: The hooks

    /// `helper_status.agents` for the caller's phone. `choices` and `hooks` name the agents that the app
    /// itself can answer, which Qwen Code isn't: only a notification can.
    pub(super) async fn agents_status(&self, s: &Server, d: &Device) -> Value {
        let allowed = d.grant.as_ref().map_or(&[][..], |g| &g.allows);
        let mut found = self.with_hooks(|h, _| h.found()).await.unwrap_or_default();
        found.retain(|(a, _)| *a != Agent::Qwen);
        let there: Vec<Agent> = found.iter().filter(|(_, there)| *there && d.allows(grants::HOOKS)).map(|(a, _)| *a).collect();
        let hooks: serde_json::Map<String, Value> = found.iter().map(|(a, there)| (hooks::name(*a).to_string(), json!(there))).collect();
        let revision = s.conn.revision();
        json!({"allowed": allowed, "answers": agents::supported(revision), "choices": agents::answerable(revision, &there), "hooks": hooks})
    }

    /// Does `work` with the agents' settings, on a thread of its own. It is told whether some phone
    /// is allowed them, as it is once nobody else changes them. None in a dry run with the
    /// usual state folder, which changes nothing that stays, and once Beacon is about to be removed.
    async fn with_hooks<T: Send + 'static>(&self, work: impl FnOnce(&Hooks, bool) -> T + Send + 'static) -> Option<T> {
        let usual = self.state_is_usual;
        if self.dry_run && usual {
            return None;
        }
        let _one = self.hooks.lock().await;
        if self.hooks_over.load(Ordering::SeqCst) {
            return None;
        }
        let (home, state_dir, wants) = (self.agents.home.clone(), self.state_dir.clone(), self.some_phone_may(grants::HOOKS));
        tokio::task::spawn_blocking(move || Some(work(&Hooks { home: &home, state_dir: &state_dir, program: &program()?, elsewhere: !usual }, wants))).await.ok()?
    }

    /// Whether some phone is allowed `what`.
    fn some_phone_may(&self, what: &str) -> bool {
        self.store().devices.iter().any(|d| d.allows(what))
    }

    /// The reply to `allow_agents`, once the agents' settings are as `allows` asks: which could not
    /// be changed is said, and everything else was allowed all the same.
    pub(super) async fn hooks_allowed(&self, allows: &[String]) -> Result<Value, Value> {
        let mut reply = json!({"allowed": allows});
        if allows.iter().any(|a| a == grants::HOOKS) {
            let left = self.with_hooks(|h, wants| if wants { h.add() } else { vec![] }).await.unwrap_or_default();
            log(&left);
            if !left.is_empty() {
                reply["hooks_left"] = sentences(&left);
            }
            self.hooks_look.notify_one();
            return Ok(reply);
        }
        self.then_hooks(Ok(reply)).await
    }

    /// `reply`, after a phone lost what it was allowed, once the hooks that no phone has any more
    /// are gone from the agents' settings.
    pub(super) async fn then_hooks(&self, reply: Result<Value, Value>) -> Result<Value, Value> {
        let mut reply = reply?;
        let left = self.settle_hooks().await;
        if !left.is_empty() {
            reply["hooks_left"] = sentences(&left);
        }
        self.hooks_look.notify_one();
        Ok(reply)
    }

    async fn settle_hooks(&self) -> Vec<(Agent, Why)> {
        if !self.some_phone_may(grants::CHOICES) {
            self.agents.choices.end_all();
        }
        if !self.some_phone_may(grants::HOOKS) {
            self.agents.choices.end_hooks();
        }
        let left = self.with_hooks(|h, wants| h.settle(wants)).await.unwrap_or_default();
        log(&left);
        left
    }

    /// Keeps the hooks, and the door they come to, as the phones' grants have them: at the start,
    /// and whenever those may have changed.
    pub(super) async fn hooks_watch(self: Arc<Self>) {
        let mut door: Option<JoinHandle<()>> = None;
        if self.dry_run && self.state_is_usual {
            return;
        }
        let _ = std::fs::remove_file(self.state_dir.join(HOOKS_OFF));
        while !self.stopping.load(Ordering::SeqCst) {
            self.settle_hooks().await;
            let open = self.with_hooks(|h, wants| wants && h.found().iter().any(|(_, there)| *there)).await == Some(true);
            match (&door, open) {
                (None, true) => match Door::open(&self.state_dir) {
                    Ok(d) => door = Some(tokio::spawn(self.clone().welcome(d))),
                    Err(e) => info!("can't hear the agents' hooks: {e}"),
                },
                (Some(d), false) => {
                    d.abort();
                    door = None;
                }
                _ => {}
            }
            loop {
                tokio::select! {
                    () = self.hooks_look.notified() => break,
                    () = tokio::time::sleep(OFF_LOOK), if door.is_some() => {
                        if std::fs::remove_file(self.state_dir.join(HOOKS_OFF)).is_ok() {
                            info!("the agents' hooks are taken out: this Beacon is being removed");
                            log(&self.with_hooks(|h, _| h.remove(true)).await.unwrap_or_default());
                            self.hooks_over.store(true, Ordering::SeqCst);
                            break;
                        }
                    }
                }
            }
        }
        if let Some(d) = door {
            d.abort();
        }
    }

    async fn welcome(self: Arc<Self>, mut door: Door) {
        let room = Arc::new(tokio::sync::Semaphore::new(HOOKS));
        loop {
            match door.next().await {
                // Without room the hook is let go at once, and its agent asks at the computer.
                Ok((io, pid)) => {
                    let number = self.hooks_came.fetch_add(1, Ordering::SeqCst);
                    if let Ok(place) = room.clone().try_acquire_owned() {
                        let me = self.clone();
                        tokio::spawn(async move {
                            me.visited(io, pid, number).await;
                            drop(place);
                        });
                    }
                }
                Err(e) => {
                    debug!("a hook could not come in: {e}");
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
            }
        }
    }

    /// One run of an agent's hook, the process `pid`, which came as the `number`th. When this ends without an answer the hook
    /// prints nothing, and the agent's own dialog is what counts.
    async fn visited(self: &Arc<Self>, io: Visitor, pid: u32, number: u64) -> Option<()> {
        let (began, came) = (Instant::now(), now());
        let (Request { agent, block, input }, visit) = Visit::hear(io).await?;
        let agent = hooks::named(&agent)?;
        let mut asked = asked(agent, hooks::name(agent), &input, &self.home())?;
        if agent == Agent::Qwen {
            if !asked.fits_notification(&self.home()) {
                debug!("an agent's hook ends: no notification can answer it");
                self.leaves(&block, came);
                return None;
            }
            if self.tellable().is_empty() {
                debug!("an agent's hook ends: no phone can get its notification");
                return None;
            }
        }
        let until = began + hooks::patience(agent);
        let (s, place, record) = tokio::time::timeout_at(until.min(Instant::now() + LOOK), self.whose_hook(agent, &block, pid, &asked.session)).await.ok()??;
        asked.choice.agent = record.name.clone();
        let (to, told) = mpsc::unbounded_channel();
        let choices = &self.agents.choices;
        let id = {
            // Whoever takes this back from the last phone ends what is noted by then.
            let store = self.store();
            if !store.devices.iter().any(|d| d.allows(grants::HOOKS)) {
                return None;
            }
            if !choices.is_newest(&place, number) {
                debug!("an agent's hook ends: a newer one is here");
                return None;
            }
            if agent != Agent::Qwen {
                // The agent asks again, so what it asked before is over.
                choices.removed(&place.server, &place.block, std::slice::from_ref(&place.record));
            }
            let tie = if agent == Agent::Qwen { Tie::Working } else { Tie::Report(None, came) };
            choices.add(None, asked.choice.clone(), place.clone(), tie, came as i64, to)?
        };
        choices.heard(&place.server, &place.block, &place.record, &record.state, record.told);
        debug!("an agent's hook waits");
        self.wait_with(&Held { s, agent, name: &record.name, asked: &asked, place: &place, id: &id, until }, visit, told).await;
        choices.ended(&id);
        Some(())
    }

    /// The dialog that comes now shows a request that its notification can't. So that has no Enter
    /// (`names_wait`), which would allow it unseen.
    fn leaves(&self, block: &str, came: f64) {
        for s in self.servers.iter().filter(|s| s.is_here() && s.st.lock().unwrap().homes.contains_key(block)) {
            self.agents.choices.leave(&s.key(), block, came);
        }
    }

    /// The wait that the push of a question names, for the app's Enter and Interrupt. None also for
    /// a request that was left to its agent's dialog.
    pub(super) fn names_wait(&self, s: &Server, i: &PushIntent) -> Option<Wait> {
        let is_left = i.record_id.as_deref().is_some_and(|r| self.agents.choices.is_left(&s.key(), &i.block.block_id, r));
        Wait::of(i).filter(|_| !is_left)
    }

    /// The phones that can get a notification which alone can answer a request: its text is the
    /// request, so none that wants no words.
    fn tellable(&self) -> Vec<Device> {
        let store = self.store();
        store.devices.iter().filter(|d| self.may_be_asked(d, true) && !store.is_private(&d.device_id, &d.owner)).cloned().collect()
    }

    /// Whose hook this is, and where. None also when its agent shows nothing while it runs and somebody
    /// may be looking.
    async fn whose_hook(&self, agent: Agent, block: &str, pid: u32, asked_in: &str) -> Option<(&Server, Place, agents::Hooked)> {
        for s in self.servers.iter().filter(|s| s.is_here() && s.conn.is_connected()) {
            let Some(session) = s.st.lock().unwrap().homes.get(block).cloned() else { continue };
            let Some(record) = self.agents.hook_of(&s.conn, self.sense.clone(), &session, block, agent, pid, asked_in).await else { continue };
            let place = Place { server: s.key(), session, block: block.into(), record: record.record.clone() };
            if agent == Agent::Qwen && (!self.agents.choices.of_pane(&place.server, block).is_empty() || !self.nobody_looks(s, &place.session).await) {
                return None;
            }
            return Some((s, place, record));
        }
        None
    }

    /// Lets the hook wait until its request is answered or over. Of one whose agent shows nothing
    /// meanwhile the phones are told.
    pub(super) async fn wait_with(self: &Arc<Self>, held: &Held<'_>, mut visit: Visit<Visitor>, mut told: mpsc::UnboundedReceiver<Told>) {
        let (began, choices) = (Instant::now(), &self.agents.choices);
        let mut looks = 0u32;
        let silent = held.agent == Agent::Qwen;
        let telling = self.tell_of(held.s, held.place, held.id, held.name);
        tokio::pin!(telling);
        let mut is_told = !silent;
        loop {
            tokio::select! {
                t = told.recv() => {
                    let Some(t) = t else { return };
                    // It may have waited here while something was looked up.
                    let output = held.asked.output(&t.given).filter(|_| Instant::now() < held.until);
                    let outcome = match output {
                        None => Outcome::Ended,
                        Some(output) => match visit.give(&output).await {
                            Some(true) => Outcome::Sent,
                            Some(false) => Outcome::Ended,
                            None => Outcome::Unsure,
                        },
                    };
                    let _ = t.back.send(outcome);
                    return;
                }
                () = visit.gone() => return,
                () = tokio::time::sleep_until(held.until) => return,
                some = &mut telling, if !is_told => {
                    if !some {
                        return;
                    }
                    is_told = true;
                }
                () = tokio::time::sleep(Duration::from_secs(1)) => {
                    looks += 1;
                    if began.elapsed() >= REPORTS && choices.unreported(held.id) {
                        return;
                    }
                    if silent {
                        let looked = async { !looks.is_multiple_of(2) || self.nobody_looks(held.s, &held.place.session).await };
                        // Not known in time is not certain.
                        if tokio::time::timeout_at(held.until, looked).await != Ok(true) {
                            info!("an agent's hook ends: someone may be looking at its pane");
                            return;
                        }
                    } else if choices.unreported(held.id) {
                        // Its report may have come before the request was noted.
                        let Place { server, session, block, record } = held.place;
                        if let Ok(Some(r)) = tokio::time::timeout_at(held.until.min(Instant::now() + ASK), self.agents.record(&held.s.conn, session, block, record)).await {
                            choices.heard(server, block, record, &r.state, r.told);
                        }
                    }
                }
            }
        }
    }

    /// Whether it is certain that nobody looks at the panes of `session`. They are seen through Rex's
    /// own clients: each app has to be a phone's that isn't in front, or this computer's while
    /// everything known of this desk says that it is empty. Any other client may be a program, as
    /// Beacon is one, or show panes under no name Rex knows; that one is attached to the session.
    async fn nobody_looks(&self, s: &Server, session: &str) -> bool {
        let Ok(Ok(reply)) = tokio::time::timeout(ASK, s.conn.call("client.list", json!({}))).await else { return false };
        let Some(all) = reply.get("clients").and_then(Value::as_array) else { return false };
        let clients: Vec<ClientSnapshot> = all.iter().filter_map(ClientSnapshot::parse).collect();
        if clients.len() != all.len() {
            return false;
        }
        let claims = self.claims(&clients);
        let at = Moment::now();
        let reading = self.sense.read();
        let empty = reading.idle.is_some() && reading.session.is_some() && reading.display_asleep.is_some() && reading.away(self.away_after).is_some();
        let uid = crate::platform::user_id();
        let is_attached = |c: &Value| c.get("session_ids").and_then(Value::as_array).is_some_and(|ids| ids.iter().any(|id| id.as_str() == Some(session)));
        clients.iter().zip(all).filter(|(c, _)| c.connection_state.as_deref() != Some("lost")).all(|(c, raw)| match (c.kind.as_deref(), c.platform.as_deref()) {
            (Some("other" | "cli"), _) => !is_attached(raw),
            (Some("app"), Some("ios")) => claims.get(&c.client_id).is_none_or(|claim| claim.elapsed_to(&at) >= crate::desk::CLAIM_LIFE),
            _ => empty && is_local_desktop_app(c, uid, &|pid| self.sense.process(pid)),
        })
    }

    /// Tells the phones that may answer of a request that the pane doesn't show. True: one was
    /// told. A gateway that knows no such push, a person at a desk elsewhere, or a phone that wants no
    /// words in its notifications means that none was.
    pub(super) async fn tell_of(self: &Arc<Self>, s: &Server, place: &Place, id: &str, name: &str) -> bool {
        let devices = self.tellable();
        let Some(whole) = self.agents.choices.choice(id).and_then(|c| c.notice(&self.home())).filter(|_| !devices.is_empty()) else { return false };
        let (server, at) = { let st = s.st.lock().unwrap(); (st.name.clone(), st.at()) };
        let block = BlockRef { server, at, session_id: place.session.clone(), block_id: place.block.clone() };
        let mut intent = PushIntent::new(PushCategory::Blocked, block);
        (intent.state, intent.record_id, intent.agent) = (Some("blocked".into()), Some(place.record.clone()), Some(name.into()));
        intent.blocked_kind = Some("permission".into());
        let mut m = PushMessage::compose(&intent, &context(s, &intent.block).await).stacked();
        m.wait = None;
        m.ask = Some(Ask { id: id.into(), whole: Some(whole), kind: None, needed: true });
        let on_server = app_clients(s).await.unwrap_or_default();
        let mut told = false;
        for d in devices {
            let t = now();
            if !self.limiter.lock().unwrap().allow(&d.device_id, t) {
                continue;
            }
            m.hold_if_desk = Self::hold_for(&d, SendKind::Fresh, &on_server);
            let result = self.hand_over(&m, &d).await;
            self.settle(&d, &result, t);
            let sent = matches!(result, SendResult::Sent(_));
            match result {
                SendResult::Sent(_) => {
                    told = true;
                    self.holds.lock().unwrap().sent(&d.device_id, &intent, m.collapse_id.as_deref(), t);
                }
                _ => self.limiter.lock().unwrap().refund(&d.device_id),
            }
            info!("push of an agent's request to {}: {}", d.who(), if sent { "sent" } else { "not sent" });
        }
        told
    }
}

fn ends<'a>(helper: &'a str, requester: &'a Requester) -> grants::Ends<'a> {
    grants::Ends { helper, requester: &requester.client_id }
}

fn not_allowed() -> Value {
    error("not_allowed", "This iPhone isn't allowed to answer agents on this computer.")
}

fn log(left: &[(Agent, Why)]) {
    for (agent, why) in left {
        info!("the hook of {}: {why:?}", hooks::name(*agent));
    }
}

fn sentences(left: &[(Agent, Why)]) -> Value {
    left.iter().map(|(a, why)| (hooks::name(*a).to_string(), json!(why.words()))).collect::<serde_json::Map<_, _>>().into()
}

/// The program that agents are to run: this one, or on Windows the one beside it that has a
/// console.
fn program() -> Option<PathBuf> {
    let me = crate::platform::strip_verbatim(std::env::current_exe().ok()?);
    let program = if crate::platform::OS == Os::Windows { me.with_file_name("rex-duo-helper.exe") } else { me };
    program.is_file().then_some(program)
}
