//! The relay: watches the Rex server (found automatically, or the ones in the config), turns
//! agent and notification events into pushes, and serves the client actions the iOS app calls:
//! `helper_identity`, `register_push`, `unregister_push`, `push_presence`, `set_push_paused`,
//! `set_push_private`, `set_keep_awake`, `helper_status`, `update_helper`, `send_test`,
//! `port_share`, `port_owner`, `git_changes`, `git_diff`, `allow_agents`, `revoke_agents`,
//! `last_answer`, `choices`, `choice_answer`, and on Linux `root_ask`, `root_answer`, `root_pair`.
//!
//! Any client of the Rex server can call these actions, so each one first asks who the server
//! says the caller is (`auth::Requester`) and what that identity may do.

mod choices;
mod root;

use crate::agents::{self, grants, Agents};
use crate::auth::{is_device_id, Gateways, Requester};
use crate::awake::{self, Awake};
use crate::brand::{APP, BEACON};
use crate::changes::{self, Changes};
use crate::desk::{is_local_desktop_app, Desk, Edge, Moment, NOTICE_MEMORY, NOTICE_WAIT, POLL, SLEEP_GRACE};
use crate::devices::{is_app_claimed, secret_hash, ClientSnapshot, Device, DeviceStore, Strikes};
use crate::discovery::{self, Endpoint};
use crate::gateway::{describe, Gets, Loss, SendResult, Sender};
use crate::hold::{Holds, Parked, SendKind, Verdict, KEEP};
use crate::identity::HelperKey;
use crate::idle::{Power, Sense, Supply};
use crate::load::{self, Meter};
use crate::notice;
use crate::policy::{BlockRef, Decision, PushCategory, PushIntent, PushPolicy, RateLimiter, RelayEvent, StatusReport};
use crate::presence::{hold_tags, shows_desk, LeaseAnswer, Leases, PresenceKey};
use crate::push::{Ask, BlockContext, PushMessage, Wait, CHOOSES, FINISH_REPLIES, ROOTS, SHOWS_WHOLE};
use crate::rex::{self, Conn, Identity};
use crate::seen::Seen;
use crate::share::{self, Refusal, Shares};
use crate::update::{Asset, Plan, Restart, Updater};
use crate::util::{now, now_iso, Json};
use crate::{debug, info};
use futures_util::StreamExt;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};
use tokio::task::JoinHandle;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// The port share's name in the release list's `disabled`.
pub const PORT_SHARE: &str = "port_share";

/// What a phone that still registers with an APNs token is told.
pub const NEEDS_NEWER_APP: &str = concat!("This ", crate::beacon_name!(), " needs a newer ", crate::app_name!(), " app.");

/// The least time between two updates asked for through `update_helper`, whoever asks. Each
/// one makes the helper download from GitHub, so a client must not be able to make it do that
/// in a loop. The helper's own timer does not count.
pub const UPDATE_COOLDOWN: Duration = Duration::from_secs(600);

/// The least time between two test notifications to one phone (`send_test`).
pub const TEST_INTERVAL: Duration = Duration::from_secs(10);

/// The seconds until `update_helper` may be used again, or None when it may be used now.
fn cooldown_left(last: Option<Instant>, now: Instant) -> Option<u64> {
    let since = now.saturating_duration_since(last?);
    (since < UPDATE_COOLDOWN).then(|| (UPDATE_COOLDOWN - since).as_secs().max(1))
}

/// The actions the helper answers. Only one of these names is repeated in a log line.
const KNOWN_ACTIONS: [&str; 22] = [
    "register_push", "unregister_push", "push_presence", "set_push_paused", "set_push_private", "set_keep_awake", "helper_identity", "helper_status", "update_helper", "send_test", "port_share", "port_owner", "git_changes",
    "git_diff", "allow_agents", "revoke_agents", "last_answer", "choices", "choice_answer", "root_ask", "root_answer", "root_pair",
];

fn error(code: &str, message: &str) -> Value {
    json!({"code": code, "message": message})
}

/// The answer to a request whose change could not be written to devices.json. Nothing changed.
fn not_saved() -> Value {
    error("not_saved", concat!(crate::beacon_name!(), " couldn't save that. Try again."))
}

/// What Rex's word that it left out an event (`event_dropped`) means for Beacon.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Missed {
    /// One that is read here and tells of something Rex can be asked for again, or it isn't said
    /// which one it was.
    Read,
    Notification,
    Other,
}

/// Every event that `handle` and `handle_session_event` read, with what it means when it is
/// dropped. They pass over any that is not listed, so a new one can't be left out here.
const EVENTS: [(&str, Missed); 12] = [
    ("session_created", Missed::Read),
    ("session_destroyed", Missed::Read),
    ("client_left", Missed::Read),
    ("tailscale_status_changed", Missed::Read),
    ("session_view_changed", Missed::Read),
    ("session_label_changed", Missed::Read),
    ("block_created", Missed::Read),
    ("block_closed", Missed::Read),
    // Those of a pane have names of their own: `BLOCK_EVENTS`.
    ("block_event", Missed::Read),
    // Rex refuses the call to its caller instead.
    ("client_perform_requested", Missed::Other),
    // The words around another event.
    ("session_event", Missed::Other),
    ("event_dropped", Missed::Other),
];
const BLOCK_EVENTS: [(&str, Missed); 4] = [
    ("program_status_changed", Missed::Read),
    ("program_status_removed", Missed::Read),
    ("ports_changed", Missed::Read),
    ("desktop_notification", Missed::Notification),
];

/// What `events` has for `name`. None: it isn't read here.
fn listed(events: &[(&str, Missed)], name: &str) -> Option<Missed> {
    events.iter().find(|(n, _)| *n == name).map(|(_, missed)| *missed)
}

impl Missed {
    fn of(p: &Value) -> Missed {
        let kind = p.text("event_type");
        let (events, name) = if kind.as_deref() == Some("block_event") { (&BLOCK_EVENTS[..], p.text("block_event_name")) } else { (&EVENTS[..], kind) };
        name.map_or(Missed::Read, |n| listed(events, &n).unwrap_or(Missed::Other))
    }
}

/// Actions the relay offers to other Rex clients (declared with `client.keymap`).
/// The server checks `client.perform` args against these schemas. Nothing is `required` in
/// them and the old `token` stays listed, so a call from an app that predates the push gateway
/// still reaches the helper, which answers it in words that app can show. `roots`: this computer
/// can have the root program (relay/root.rs).
pub fn actions(roots: bool) -> Value {
    let [git_changes, git_diff] = changes::declared();
    let [allow_agents, revoke_agents, last_answer, choices, choice_answer] = agents::declared();
    let mut all = json!([
        {
            "name": "register_push", "kind": "client", "category": BEACON,
            "title": concat!("Register for ", crate::app_name!(), " Pushes"),
            "description": "Send push notifications for this server's agents to an iPhone.",
            "args": {
                "type": "object",
                "properties": {
                    "gateway": {"type": "string", "description": "Base URL of the push gateway the phone registered with."},
                    "push_secret": {"type": "string", "description": "The secret the gateway gave the phone for pushes to it."},
                    "environment": {"type": "string", "enum": ["sandbox", "production"]},
                    "device_name": {"type": "string"},
                    "device_id": {"type": "string", "description": "Short id the app also puts in its client label as \"#<id>\"."},
                    "paused": {"type": "boolean", "description": "Pause (true) or resume (false) notifications to this phone with this registration. Left out, a registration with the secret the helper already holds keeps its value and any other starts resumed."},
                    "private": {"type": "boolean", "description": "Keep names and words out of the notifications to this phone (true) or not (false), as set_push_private does. Left out, it stays as it is."},
                    "setup_seal": {"type": "string", "description": concat!("From the ", crate::app_name!(), " setup that installed this helper: base64 of 32 bytes, made from its setup code for this registration.")},
                    "push_version": {"type": "integer", "description": "What the phone's app can take in a push. Left out: an app from before this."},
                    "known_as": {"type": "string", "description": "What the notifications to this phone call this server, in place of its address. Left out: its address."},
                    "token": {"type": "string", "description": "No longer used."}
                }
            }
        },
        {
            "name": "helper_identity", "kind": "client", "category": BEACON,
            "title": concat!(crate::beacon_name!(), " Identity"),
            "description": "Prove which helper this is: its public key, and a signature over the caller's challenge.",
            "args": {"type": "object", "properties": {
                "challenge": {"type": "string", "description": "32 random bytes, base64url."},
                "device_id": {"type": "string"},
                "setup_challenge": {"type": "string", "description": concat!("32 random bytes, base64url, from the ", crate::app_name!(), " setup that installed this helper.")}
            }}
        },
        {
            "name": "unregister_push", "kind": "client", "category": BEACON,
            "title": concat!("Unregister from ", crate::app_name!(), " Pushes"),
            "description": "Stop sending pushes to an iPhone.",
            "args": {"type": "object", "properties": {
                "device_id": {"type": "string"},
                "token": {"type": "string", "description": "No longer used."}
            }}
        },
        {
            "name": "push_presence", "kind": "client", "category": BEACON,
            "title": concat!(crate::app_name!(), " Presence"),
            "description": concat!("Tell the relay whether the calling ", crate::app_name!(), " app is in the foreground."),
            "args": {"type": "object", "properties": {"active": {"type": "boolean"}}, "required": ["active"]}
        },
        {
            "name": "set_push_paused", "kind": "client", "category": BEACON,
            "title": "Pause or Resume Notifications",
            "description": "Pause or resume notifications from this computer to the calling iPhone. Its registration stays as it is.",
            "args": {"type": "object", "properties": {"paused": {"type": "boolean"}}, "required": ["paused"]}
        },
        {
            "name": "set_push_private", "kind": "client", "category": BEACON,
            "title": "Keep Words Out of Notifications",
            "description": "Send the calling iPhone notifications that only say that an agent waits or finished, without names or what it said.",
            "args": {"type": "object", "properties": {"private": {"type": "boolean"}}, "required": ["private"]}
        },
        {
            "name": "set_keep_awake", "kind": "client", "category": BEACON,
            "title": "Keep Awake While Agents Work",
            "description": "Keep this computer from going to sleep by itself while an agent works on it and it is plugged in, or stop that.",
            "args": {"type": "object", "properties": {"on": {"type": "boolean"}}, "required": ["on"]}
        },
        {
            "name": "helper_status", "kind": "client", "category": BEACON,
            "title": concat!(crate::beacon_name!(), " Status"),
            "description": "The helper's version, whether a newer one is available, and what this computer still asks of its user.",
            "args": {"type": "object", "properties": {}}
        },
        {
            "name": "update_helper", "kind": "client", "category": BEACON,
            "title": concat!("Update ", crate::beacon_name!()),
            "description": "Look for a newer helper now and install it.",
            "args": {"type": "object", "properties": {}}
        },
        {
            "name": "send_test", "kind": "client", "category": BEACON,
            "title": "Send a Test Notification",
            "description": "Send one notification to the calling iPhone, to show that notifications from this computer arrive.",
            "args": {"type": "object", "properties": {}}
        },
        {
            "name": "port_share", "kind": "client", "category": BEACON,
            "title": "Open a Port in the iPhone's Browser",
            "description": "Let the calling iPhone's browsers reach a web server that listens on this computer, over Tailscale, for as long as it is used.",
            "args": {"type": "object", "properties": {
                "block": {"type": "string", "description": "The pane the server runs in."},
                "port": {"type": "integer", "description": "The port the server listens on, on this computer."},
                "phone_ip": {"type": "string", "description": "The calling iPhone's own Tailscale address: the only one that may connect."}
            }}
        },
        {
            "name": "port_owner", "kind": "client", "category": BEACON,
            "title": "Who Holds a Port",
            "description": "The process that listens on a port of this computer: its process group, the group in the foreground of its terminal, and the processes that started it.",
            "args": {"type": "object", "properties": {
                "pid": {"type": "integer", "description": "The process that listens, as Rex names it for the port."},
                "port": {"type": "integer", "description": "The port, when the process is not known."}
            }}
        },
        git_changes,
        git_diff,
        allow_agents,
        revoke_agents,
        last_answer,
        choices,
        choice_answer
    ]);
    if let Some(all) = all.as_array_mut().filter(|_| roots) {
        all.extend(root::declared());
    }
    all
}

#[derive(Default)]
struct SessionView {
    revision: i64,
    blocks: HashMap<String, BlockContext>,
}

/// How long a pane that closed may take to turn up in another session. Rex tells of a pane that
/// moves as of one that closes in one session and one that opens in another, with the same id.
const MOVE_WAIT: Duration = Duration::from_secs(2);
/// How long Rex may take to say whether an agent is still finished. After that the push goes as
/// one without an answer, so that no other phone waits long for its own.
const FINISH_CHECK: Duration = Duration::from_secs(3);
/// How often a pane that arrived is read before Beacon gives up on it, when no question of it
/// waits.
const ARRIVAL_READS: u32 = 5;

/// How long Rex is left alone after it could not answer for the `n`th time: a second at first,
/// twice as long each time, about a minute at most.
fn ask_again_after(n: u32) -> Duration {
    Duration::from_millis(if cfg!(test) { 10 } else { 1000 }) * (1 << n.saturating_sub(1).min(6))
}

/// Who a client of `s` is among the clients of all the servers Beacon watches. A user's number says who it is
/// on its own computer alone, so that of another computer goes with where its server is.
fn identity_at(s: &Server, identity: &str) -> String {
    if identity.starts_with("peer:") && !s.is_here() {
        return format!("{identity}@{}", s.at());
    }
    identity.into()
}

/// Whether `old` is the registration that this very client of another computer made before its identity said
/// so (`identity_at`): the same number, and the phone's own secret, which nobody else has.
fn made_before(old: &Device, identity: &str, secret: &str) -> bool {
    !old.placed && old.push_secret == secret && identity.split_once('@').is_some_and(|(number, _)| number.starts_with("peer:") && number == old.owner)
}

/// Whether `identity`, a client of `s`, is the very user Beacon runs as, on this computer. It may replace or
/// remove anyone's registration, as it can with `forget`: a phone that came through Tailscale has this
/// identity once it comes through SSH.
fn is_own_user(s: &Server, identity: &str) -> bool {
    cfg!(unix) && s.is_here() && identity == format!("peer:{}", crate::platform::user_id())
}

#[derive(Default)]
struct ServerState {
    /// The server's address as the app knows it (its Tailscale HTTPS URL), sent in payloads.
    /// Set through `Relay::adopt_name`.
    name: String,
    /// What it was called before, for a push that was under way when the name changed.
    old_names: Vec<String>,
    /// Short name for log lines.
    host: String,
    endpoint: Option<Endpoint>,
    /// Set up and watching events.
    ready: bool,
    /// Counts the connections that ended, so work begun on an earlier one ends without a trace.
    connection: u64,
    /// Every session was read since the last connect, so a pane that opens now is new.
    checked: bool,
    /// Pane -> the session it is in, as this connection's events and views say.
    homes: HashMap<String, String>,
    /// Panes that closed and may only be moving, each with the number of that close: for
    /// `MOVE_WAIT`, and while a question of it waits until Rex said where it is.
    closing: HashMap<String, u64>,
    /// The panes being read (`read_pane`), by the read's number, each with the records an event
    /// came for meanwhile: those are newer than what is read.
    reads: HashMap<u64, (String, HashSet<String>)>,
    /// The last number given to a close or a read.
    counter: u64,
    /// Counts the reads of the server's address, so only the newest one's answer is taken.
    name_reads: u64,
    /// The helper's own client id on this server, from the welcome. It goes into what
    /// `helper_identity` signs.
    client_id: Option<String>,
    sessions: HashMap<String, String>,
    views: HashMap<String, SessionView>,
    latest_revision: HashMap<String, i64>,
    /// App clients that said they went to the background (`push_presence {active: false}`).
    backgrounded: HashSet<String>,
    /// App clients that said they are in front (`push_presence {active: true}`), and when.
    /// The phone app counts as open only while its claim is live (`devices::is_app_claimed`).
    claims: HashMap<String, Moment>,
    /// Pane -> when it last lost an OSC 7501 record (`desk::mono`), kept
    /// `desk::NOTICE_MEMORY`: its desktop notifications still count as a status pane's.
    status_removed_at: HashMap<String, f64>,
}

pub struct Server {
    conn: Arc<Conn>,
    /// From the config or `--server`; None means discover the local server each attempt.
    fixed: Option<Endpoint>,
    st: Mutex<ServerState>,
}

impl ServerState {
    fn number(&mut self) -> u64 {
        self.counter += 1;
        self.counter
    }
}

impl ServerState {
    /// `Server::at`.
    fn at(&self) -> String {
        self.endpoint.as_ref().map(|e| e.to_string()).unwrap_or_default()
    }
}

impl Server {
    /// Names this connection among the relay's, for what belongs to one server (port shares).
    fn key(&self) -> String {
        format!("{:p}", self as *const Server)
    }

    /// The address it is reached at, which stays the same while Tailscale comes and goes. Empty before the
    /// first connection.
    fn at(&self) -> String {
        self.st.lock().unwrap().at()
    }

    /// Whether it is reached through this computer's own socket. One behind an address can be
    /// on any computer.
    fn is_here(&self) -> bool {
        matches!(self.st.lock().unwrap().endpoint, Some(Endpoint::Unix(_) | Endpoint::Pipe(_)))
    }

    fn host(&self) -> String {
        let h = self.st.lock().unwrap().host.clone();
        if h.is_empty() { "rex".into() } else { h }
    }
}

pub struct Options {
    pub dry_run: bool,
    pub label: Option<String>,
    /// The client name to connect under instead of `rex-push-relay` (a dry run only).
    pub name: Option<String>,
    pub debounce: f64,
    pub burst: f64,
    pub per_minute: f64,
    pub status_path: PathBuf,
    /// The gateways pushes may go through.
    pub gateways: Gateways,
    /// False: the port share is off on this computer (`port_share: false` in config.json).
    pub port_share: bool,
    /// The helper's identity key, or None when it could not be read or made.
    pub key: Option<HelperKey>,
    /// The state folder, where `install` leaves a setup code.
    pub state_dir: PathBuf,
    /// The user's home folder, where the agents keep their sessions.
    pub home: PathBuf,
    /// This computer's system as `helper_status` names it (`host::os`), read once at start.
    pub os: String,
    /// Idle time, lock, display and processes, for desk presence (`idle::System`).
    pub sense: Arc<dyn Sense>,
    /// Away after this long without input (`desk::AWAY_AFTER`; shorter in a dry run, to try it).
    pub away_after: f64,
    /// `--session` (a dry run only): attach to these sessions alone, so a test run sees no
    /// other session's events. Empty: every session, as the helper always does.
    pub sessions: Vec<String>,
    /// `--hold-cap` (a dry run only): hold a question this long at most instead of
    /// `desk::HOLD_CAP`.
    pub hold_cap: Option<f64>,
}

/// How long an answer about this computer (notification permission, lingering) is reused.
/// Each one costs starting a program, and a phone asks `helper_status` every few seconds
/// while its user decides.
const FACTS_TTL: Duration = Duration::from_secs(5);

/// What `helper_status` says about this computer besides the helper itself.
#[derive(Clone, Debug, Default, PartialEq)]
struct HostFacts {
    /// macOS: `allowed`, `denied` or `undetermined`.
    notices: Option<&'static str>,
    /// Linux: whether the helper keeps running after logout.
    linger: Option<bool>,
}

/// The facts read last and when, reused for `FACTS_TTL`.
#[derive(Default)]
struct FactsCache(Option<(Instant, HostFacts)>);

impl FactsCache {
    fn fresh(&self, now: Instant) -> Option<HostFacts> {
        let (read, facts) = self.0.as_ref()?;
        (now.saturating_duration_since(*read) < FACTS_TTL).then(|| facts.clone())
    }

    fn keep(&mut self, now: Instant, facts: HostFacts) {
        self.0 = Some((now, facts));
    }
}

pub struct Relay {
    servers: Vec<Arc<Server>>,
    policy: Mutex<PushPolicy>,
    limiter: Mutex<RateLimiter>,
    store: Mutex<DeviceStore>,
    notices: Mutex<notice::NoticeLimiter>,
    sender: Sender,
    updater: Arc<Updater>,
    gateways: Gateways,
    key: Option<HelperKey>,
    /// The gateway's `401` answers so far, per secret.
    strikes: Mutex<Strikes>,
    /// When `update_helper` last made the helper look for an update.
    asked_update: Mutex<Option<Instant>>,
    facts: Mutex<FactsCache>,
    /// Per device id: who owned the registration, and the unix time, when the gateway last
    /// accepted a notification for that phone. Since this helper started; not stored.
    last_push: Mutex<HashMap<String, (String, i64)>>,
    /// Per device id, when `send_test` last sent to that phone, kept for `TEST_INTERVAL`.
    tests: Mutex<HashMap<String, Instant>>,
    os: String,
    state_dir: PathBuf,
    /// Whether that is the state folder of an installed Beacon.
    state_is_usual: bool,
    dry_run: bool,
    identity: Identity,
    due_task: Mutex<Option<JoinHandle<()>>>,
    status_path: PathBuf,
    stopping: AtomicBool,
    /// The ports a phone's browsers reach over the tailnet (share.rs).
    shares: Arc<Shares>,
    /// Whether the port share is on. Off: `port_share` answers `not_available`,
    /// `share_possible` is false, and no share is open (`set_sharing`). It is on only while
    /// neither this computer's config nor the release list turns it off (`follow_switches`).
    sharing: AtomicBool,
    /// False: this computer's config.json turns the port share off.
    share_allowed: bool,
    /// The git changes of a pane's folder (changes.rs).
    changes: Changes,
    /// The agents' last answers (agents/). Nothing else is locked while its turns are.
    agents: Agents,
    /// The agents' hooks were taken out because Beacon is about to be removed.
    hooks_over: AtomicBool,
    /// How many hooks came to the door.
    hooks_came: std::sync::atomic::AtomicU64,
    /// Held while the agents' hooks are changed (relay/choices.rs).
    hooks: tokio::sync::Mutex<()>,
    /// Asks for a look at which hooks there are to be, and at the door for them.
    hooks_look: tokio::sync::Notify,
    /// Root commands (relay/root.rs).
    root: root::Root,
    /// Keep Awake While Agents Work (awake.rs). Nothing else is locked while this is.
    awake: Mutex<Awake>,
    /// Asks for a look at it now (`awake_watch`).
    awake_look: tokio::sync::Notify,
    /// Whether this system has a way to stay awake, once that was looked up (`can_keep_awake`).
    awake_can: tokio::sync::OnceCell<bool>,
    /// How busy the computer is (load.rs).
    meter: Mutex<Meter>,
    /// Desk presence (desk.rs, hold.rs, presence.rs).
    desk: Mutex<Desk>,
    holds: Mutex<Holds>,
    /// The questions that came to Beacon, whatever became of them (seen.rs).
    seen: Mutex<Seen>,
    /// This computer's desk leases at each phone's gateway.
    leases: Mutex<Leases>,
    /// The look for leases runs (`lease_watch`).
    lease_running: AtomicBool,
    sessions: Vec<String>,
    sense: Arc<dyn Sense>,
    away_after: f64,
    /// The look at the desk every `hold_poll` (`POLL`) runs, while a question is held.
    hold_running: Mutex<bool>,
    hold_poll: Mutex<Duration>,
    /// Asks for that look now.
    look: tokio::sync::Notify,
    /// The questions on their way: phone, pane and wait (`Going`).
    going: Mutex<HashSet<(String, String, u64)>>,
    /// Sleep and wake are watched, from the start.
    power_watched: AtomicBool,
    /// Whether a desk shows a server, as a test has it (no Rex to ask).
    #[cfg(test)]
    shown_in_test: Mutex<Option<bool>>,
    /// No server has an address, as in a test without a Rex: every question still waits.
    #[cfg(test)]
    no_rex_in_test: bool,
    /// The labels of the desktop apps that run here, as a test has them (no Rex to ask).
    #[cfg(test)]
    labels_in_test: Mutex<Option<Vec<String>>>,
}

/// While this lives, no one else sends this question to this phone.
struct Going {
    relay: Arc<Relay>,
    question: (String, String, u64),
}

impl Going {
    /// None: it is on its way already.
    fn start(relay: &Arc<Relay>, d: &Device, i: &PushIntent) -> Option<Going> {
        let question = (d.device_id.clone(), i.block.block_id.clone(), i.wait);
        let first = relay.going.lock().unwrap().insert(question.clone());
        first.then(|| Going { relay: relay.clone(), question })
    }
}

impl Drop for Going {
    fn drop(&mut self) {
        self.relay.going.lock().unwrap().remove(&self.question);
    }
}

impl Relay {
    /// One connection per entry of `watch`; None is the server discovery finds.
    pub fn new(watch: Vec<Option<Endpoint>>, mut store: DeviceStore, sender: Sender, updater: Arc<Updater>, o: Options) -> Arc<Relay> {
        // A gateway that was taken out of config.json gets no more pushes.
        let gone = store.keep_gateways(|g| o.gateways.accept(g).is_some());
        if gone > 0 {
            info!("dropped {gone} registration(s) whose gateway is no longer allowed");
        }
        let mut identity = Identity::default();
        if let Some(l) = o.label.filter(|l| !l.is_empty()) {
            identity.label = l;
        }
        if let Some(n) = o.name.filter(|n| !n.is_empty()) {
            identity.name = n;
        }
        // A dry run holds in memory only, so it never touches what the real helper holds.
        let mut holds = Holds::load((!o.dry_run).then_some(o.state_dir.as_path()));
        if let Some(cap) = o.hold_cap {
            holds.set_cap(cap);
        }
        let mut policy = PushPolicy::new(o.debounce);
        policy.restore(holds.oldest_first());
        Arc::new(Relay {
            #[cfg(test)]
            no_rex_in_test: watch.iter().all(Option::is_none),
            servers: watch
                .into_iter()
                .map(|f| Arc::new(Server { conn: Arc::default(), fixed: f, st: Mutex::new(ServerState::default()) }))
                .collect(),
            policy: Mutex::new(policy),
            limiter: Mutex::new(RateLimiter::new(o.burst, o.per_minute)),
            store: Mutex::new(store),
            notices: Mutex::new(notice::NoticeLimiter::default()),
            sender,
            sharing: AtomicBool::new(o.port_share && !updater.disabled(PORT_SHARE)),
            share_allowed: o.port_share,
            updater,
            gateways: o.gateways,
            key: o.key,
            strikes: Mutex::new(Strikes::default()),
            asked_update: Mutex::new(None),
            facts: Mutex::new(FactsCache::default()),
            last_push: Mutex::new(HashMap::new()),
            tests: Mutex::new(HashMap::new()),
            os: o.os,
            state_dir: o.state_dir.clone(),
            state_is_usual: o.state_dir == crate::config::default_state_dir(),
            dry_run: o.dry_run,
            identity,
            due_task: Mutex::new(None),
            status_path: o.status_path,
            stopping: AtomicBool::new(false),
            #[cfg(not(test))]
            shares: Shares::new(share::Net::tailnet()),
            // No test asks the real Tailscale client: loopback stands in for the tailnet.
            #[cfg(test)]
            shares: Shares::new(share::Net::testing()),
            changes: Changes::new(&o.state_dir),
            agents: Agents::new(o.home),
            hooks_over: AtomicBool::new(false),
            hooks_came: Default::default(),
            hooks: tokio::sync::Mutex::new(()),
            hooks_look: tokio::sync::Notify::new(),
            root: root::Root::new(&o.state_dir),
            awake: Mutex::new(Awake::load((!o.dry_run).then_some(o.state_dir.as_path()))),
            awake_look: tokio::sync::Notify::new(),
            awake_can: tokio::sync::OnceCell::new(),
            meter: Mutex::new(Meter::default()),
            desk: Mutex::new(Desk::default()),
            holds: Mutex::new(holds),
            seen: Mutex::new(Seen::load((!o.dry_run).then_some(o.state_dir.as_path()))),
            leases: Mutex::new(Leases::default()),
            lease_running: AtomicBool::new(false),
            sessions: o.sessions,
            sense: o.sense,
            away_after: o.away_after,
            hold_running: Mutex::new(false),
            hold_poll: Mutex::new(POLL),
            look: tokio::sync::Notify::new(),
            going: Mutex::new(HashSet::new()),
            power_watched: AtomicBool::new(false),
            #[cfg(test)]
            shown_in_test: Mutex::new(None),
            #[cfg(test)]
            labels_in_test: Mutex::new(None),
        })
    }

    /// The registrations, as devices.json has them now (`rex-duo-helper forget` may have
    /// changed the file).
    fn store(&self) -> MutexGuard<'_, DeviceStore> {
        let mut store = self.store.lock().unwrap();
        // A phone that left the file since has no share any more.
        if store.sync() {
            self.shares.keep_devices(|id| store.get(id).is_some());
            // It may have been the last one of who keeps the computer awake.
            self.awake_look.notify_one();
            self.hooks_look.notify_one();
        }
        store
    }

    /// From now on a share asks, before it takes a connection, whether its phone is still
    /// registered, so one that `forget` removed is not served even when nothing else has
    /// made Beacon read the file again. Weak, so the two don't keep each other alive.
    fn watch_shares(self: &Arc<Self>) {
        let relay = Arc::downgrade(self);
        self.shares.watch_registrations(move |id| relay.upgrade().is_none_or(|r| r.store().get(id).is_some()));
    }

    /// From now on what the updater learns is acted on as it learns it: status.json
    /// follows it, and so does what the release list turns off. Weak, so the two don't keep
    /// each other alive.
    fn follow_updater(self: &Arc<Self>) {
        let relay = Arc::downgrade(self);
        self.updater.set_on_change(move || {
            if let Some(r) = relay.upgrade() {
                if !r.stopping.load(Ordering::SeqCst) {
                    r.follow_switches();
                    r.write_status();
                }
            }
        });
    }

    /// Turns the port share off when this computer's config or the release list says so,
    /// and on again when neither does. Called after every update check, so a list that
    /// turns it off closes every share within that check, and one that turns it back on
    /// needs no restart.
    fn follow_switches(&self) {
        let on = self.share_allowed && !self.updater.disabled(PORT_SHARE);
        if on != self.sharing.load(Ordering::SeqCst) {
            info!("the port share is turned {}", if on { "on again" } else { "off by the release list" });
            self.set_sharing(on);
        }
    }

    pub fn start(self: &Arc<Self>) {
        let n = self.store().devices.len();
        let mode = if self.dry_run { "dry run, no pushes are sent" } else { "pushes go through the gateway" };
        info!("{BEACON} {VERSION} starting; {n} registered device(s); {mode}");
        // status.json follows what the updater learns. Weak, so the two don't keep each other alive.
        self.follow_updater();
        self.write_status();
        self.watch_shares();
        self.changes.sweep();
        self.watch_power();
        self.watch_restored();
        self.lease_watch();
        tokio::spawn(self.clone().awake_watch());
        tokio::spawn(self.clone().hooks_watch());
        // Before Rex is told of the actions.
        self.root_start();
        tokio::spawn(self.updater.clone().run_timer());
        // A setup code is gone 30 minutes after `install` stored it, asked for or not, and one of
        // `allow-agents` after 10, or once another Beacon started. A dry run leaves that one.
        let (state_dir, started, dry_run) = (self.state_dir.clone(), self.agents.started, self.dry_run);
        tokio::spawn(async move {
            loop {
                let state_dir = state_dir.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    crate::setup::sweep(&state_dir, now() as i64);
                    if !dry_run {
                        grants::sweep(&state_dir, started, crate::platform::since_boot());
                    }
                })
                .await;
                tokio::time::sleep(Duration::from_secs(60)).await;
            }
        });
        for s in &self.servers {
            tokio::spawn(self.clone().run_server(s.clone()));
        }
    }

    /// Closes every connection with a close frame, so Rex drops this client at once
    /// instead of listing it as `lost` for a minute.
    pub fn stop(&self) {
        self.stopping.store(true, Ordering::SeqCst);
        // A Beacon that stops shares nothing, and keeps no computer awake.
        self.shares.close_all();
        self.awake.lock().unwrap().release();
        self.awake_look.notify_one();
        self.hooks_look.notify_one();
        self.agents.choices.end_all();
        self.root.close();
        for s in &self.servers {
            s.conn.close(CloseCode::Normal);
        }
        let _ = std::fs::remove_file(&self.status_path);
    }

    /// status.json, read by `rex-duo-helper status` and the Mac app's dialog.
    fn write_status(&self) {
        let ready: Vec<String> =
            self.servers.iter().filter_map(|s| { let st = s.st.lock().unwrap(); st.ready.then(|| st.name.clone()) }).collect();
        // The updater's fields (`version`, `latest_version`, `update_available`, `checked_at`,
        // `updating`, `can_update`, `last_error`, `failing_since`), then the relay's own.
        let mut v = self.updater.status();
        v["pid"] = json!(std::process::id());
        v["helper_version"] = json!(VERSION);
        v["connected"] = json!(!ready.is_empty());
        v["servers"] = json!(ready);
        v["dry_run"] = json!(self.dry_run);
        let exe = std::env::current_exe().ok();
        v["exe"] = json!(exe.as_ref().map(|p| p.to_string_lossy()));
        v["exe_mtime"] = json!(exe.map(|p| crate::service::mtime(&p)).unwrap_or(0));
        // The launchd job this helper runs as (src/label.rs).
        #[cfg(target_os = "macos")]
        {
            v["label"] = json!(crate::service::own_label());
        }
        // When this process was created, so that `stop` tells it from a later process given
        // the same id once this one has ended (`logon::wrote_status`). Readers that don't
        // know the field pass it by.
        #[cfg(windows)]
        {
            v["process_created"] = json!(crate::platform::own_creation_time());
        }
        v["updated_at"] = json!(now_iso());
        let tmp = self.status_path.with_extension("json.tmp");
        if std::fs::write(&tmp, v.to_string()).is_ok() {
            let _ = std::fs::rename(&tmp, &self.status_path);
        }
    }

    // MARK: Connection loop

    async fn run_server(self: Arc<Self>, s: Arc<Server>) {
        let mut delay: f64 = 1.0;
        let mut last_reason = String::new();
        let mut token: Option<String> = None;
        while !self.stopping.load(Ordering::SeqCst) {
            let began = Instant::now();
            let ep = match &s.fixed {
                Some(e) => Some(e.clone()),
                // A server the config also names has its own connection; a second one would
                // show up in Rex as a second helper.
                None => discovery::find().await.filter(|found| !self.watched_by_name(found)),
            };
            let mut was_connected = false;
            let reason = match ep {
                None => "no Rex server found".to_string(),
                Some(ep) => {
                    {
                        let mut st = s.st.lock().unwrap();
                        st.host = ep.short();
                        st.endpoint = Some(ep.clone());
                    }
                    // Connect, upgrade, hello and welcome must all finish within 8 s.
                    match tokio::time::timeout(Duration::from_secs(8), rex::open(&ep, &self.identity, token.as_deref())).await {
                        Err(_) => "timed out connecting".to_string(),
                        Ok(Err(e)) => e,
                        Ok(Ok((ws, welcome))) => {
                            if welcome.reconnect_token.is_some() {
                                token = welcome.reconnect_token.clone();
                            }
                            info!(
                                "[{}] connected to {ep} as {}{}",
                                s.host(),
                                welcome.client_id.as_deref().unwrap_or("?"),
                                if welcome.resumed { " (resumed)" } else { "" }
                            );
                            was_connected = true;
                            let connection = {
                                let mut st = s.st.lock().unwrap();
                                st.client_id = welcome.client_id.clone();
                                st.connection
                            };
                            let attached = s.conn.attach(ws, welcome.max_message, welcome.revision);
                            let (relay, srv) = (self.clone(), s.clone());
                            tokio::spawn(async move {
                                match relay.set_up(&srv).await {
                                    Ok(()) => {
                                        srv.st.lock().unwrap().ready = true;
                                        relay.write_status();
                                        relay.catch_up(&srv, connection).await;
                                        // What Rex could not be asked about may go now.
                                        relay.look.notify_one();
                                    }
                                    Err(e) => {
                                        info!("[{}] setup failed: {e}", srv.host());
                                        srv.conn.close(CloseCode::Away);
                                    }
                                }
                            });
                            // Rex pings every 120 s; a remote server that vanished goes quiet.
                            let idle = matches!(ep, Endpoint::Url { .. }).then(|| Duration::from_secs(330));
                            let relay = self.clone();
                            let srv = s.clone();
                            s.conn.serve(attached, idle, move |ev| relay.handle(&srv, ev)).await
                        }
                    }
                }
            };
            if was_connected {
                {
                    let mut st = s.st.lock().unwrap();
                    st.ready = false;
                    st.checked = false;
                    // Panes may move or close unheard now: the next connection tells anew.
                    st.connection += 1;
                    st.homes.clear();
                    st.closing.clear();
                    st.reads.clear();
                }
                self.agents_work(|a| a.lost(&s.key(), Moment::now()));
                self.agents.turns.lock().unwrap().lost(&s.key());
                self.agents.choices.lost(&s.key());
                if !self.stopping.load(Ordering::SeqCst) {
                    self.write_status();
                }
            }
            if self.stopping.load(Ordering::SeqCst) {
                break;
            }
            // A connection that stayed up a while starts the backoff over.
            if began.elapsed() > Duration::from_secs(60) {
                delay = 1.0;
            }
            // While Rex is down this repeats every minute; say it once.
            if reason != last_reason || was_connected {
                info!("[{}] disconnected ({reason}); retrying with backoff up to 60s", s.host());
            }
            last_reason = reason;
            tokio::time::sleep(Duration::from_secs_f64(delay * jitter())).await;
            delay = (delay * 2.0).min(60.0);
        }
    }

    /// True when `found` is one of the servers the config names.
    fn watched_by_name(&self, found: &Endpoint) -> bool {
        self.servers.iter().any(|s| s.fixed.as_ref().is_some_and(|fixed| fixed.same(found)))
    }

    async fn set_up(&self, s: &Server) -> Result<(), rex::RexError> {
        let boot = if self.sessions.is_empty() {
            s.conn.call("session.bootstrap", json!({"event_scope": "all", "attach_session_ids": []})).await?
        } else {
            // `--session` (a dry run only): these sessions alone. No `attach_all`, so no other
            // session's events reach this run.
            for id in &self.sessions {
                s.conn.call("session.attach", json!({"session_id": id})).await?;
            }
            let status = s.conn.call("server.status", json!({})).await.unwrap_or(Value::Null);
            let sessions: Vec<Value> = self.sessions.iter().map(|id| json!({"session_id": id})).collect();
            json!({"server_status": status, "attach_all": {"sessions": sessions}})
        };
        // Payloads name the server by its Tailscale URL, which is how the phone app knows it.
        // Without one (Tailscale is off, or not up yet) it keeps the name it last had.
        let at = s.st.lock().unwrap().endpoint.as_ref().map(|e| e.to_string()).unwrap_or_default();
        let url = boot.obj("server_status").and_then(tailscale_url).or_else(|| self.seen.lock().unwrap().name(&at)).unwrap_or_else(|| at.trim_matches('/').to_string());
        self.adopt_name(s, &url);
        {
            let mut st = s.st.lock().unwrap();
            st.sessions.clear();
            if let Some(all) = boot.obj("attach_all") {
                for sess in all.arr("sessions") {
                    if let Some(id) = sess.str("session_id") {
                        st.sessions.insert(id.into(), sess.str("label").unwrap_or("").into());
                    }
                }
            }
            st.views.clear();
            st.latest_revision.clear();
        }
        s.conn.call("client.keymap", json!({"actions": actions(self.root.is_open()), "server_actions": "none"})).await?;
        let live: HashSet<String> = app_clients(s).await?.into_iter().map(|c| c.client_id).collect();
        let st = &mut *s.st.lock().unwrap();
        st.backgrounded.retain(|c| live.contains(c));
        st.claims.retain(|c, _| live.contains(c));
        info!("[{}] watching {} session(s) as {}; offering its actions to {APP}", st.host, st.sessions.len(), st.name);
        Ok(())
    }

    /// The server is called `name` from now on, in payloads and in all that Beacon keeps by it.
    fn adopt_name(&self, s: &Server, name: &str) {
        let at = s.st.lock().unwrap().endpoint.as_ref().map(|e| e.to_string()).unwrap_or_default();
        let kept = {
            let mut seen = self.seen.lock().unwrap();
            let kept = seen.name(&at);
            // Only a Tailscale address is worth keeping: the other is known without a file.
            if name.starts_with("https://") {
                seen.set_name(&at, name);
            }
            kept
        };
        // Held throughout, so that no question is looked for under a name the policy doesn't
        // have (`known`).
        let mut policy = self.policy.lock().unwrap();
        let (old_names, news) = {
            let mut st = s.st.lock().unwrap();
            let old = std::mem::replace(&mut st.name, name.to_string());
            let news = st.ready && old != name;
            for before in [Some(old), Some(at.trim_matches('/').to_string()), kept].into_iter().flatten() {
                if !before.is_empty() && !st.old_names.contains(&before) {
                    st.old_names.push(before);
                }
            }
            st.old_names.retain(|n| n != name);
            (st.old_names.clone(), news)
        };
        for before in &old_names {
            self.holds.lock().unwrap().rename_server(before, name);
            policy.rename_server(before, name);
        }
        drop(policy);
        if news {
            info!("[{}] now known as {name}", s.host());
            self.write_status();
        }
    }

    // MARK: Events

    fn handle(self: &Arc<Self>, s: &Arc<Server>, ev: Value) {
        let p = ev.obj("payload").cloned().unwrap_or(Value::Null);
        match ev.str("type").filter(|t| listed(&EVENTS, t).is_some()) {
            Some("session_created") => {
                if let Some(sess) = p.obj("session") {
                    if let Some(id) = sess.str("session_id") {
                        let label = sess.str("label").unwrap_or("").to_string();
                        debug!("[{}] session created: {}", s.host(), if label.is_empty() { id } else { &label });
                        s.st.lock().unwrap().sessions.insert(id.into(), label);
                        // One that was closed and is back brings agents that say nothing new.
                        if s.is_here() && self.keeps_awake() {
                            let (relay, s, id) = (self.clone(), s.clone(), id.to_string());
                            tokio::spawn(async move { relay.read_session(&s, &id).await });
                        }
                    }
                }
            }
            Some("session_destroyed") => {
                if let Some(id) = p.str("session_id") {
                    let panes: Vec<String> = {
                        let mut st = s.st.lock().unwrap();
                        st.sessions.remove(id);
                        st.views.remove(id);
                        st.latest_revision.remove(id);
                        st.homes.iter().filter(|(_, home)| *home == id).map(|(b, _)| b.clone()).collect()
                    };
                    // One that can be brought back sends no `block_closed`.
                    for b in panes {
                        self.pane_closed(s, id, &b);
                    }
                }
            }
            Some("client_left") => {
                if let Some(id) = p.str("client_id") {
                    let mut st = s.st.lock().unwrap();
                    st.backgrounded.remove(id);
                    st.claims.remove(id);
                }
            }
            // The event's own fields are not needed: `server.status` has the address where
            // `set_up` read it. One event follows each change, so the last read is current.
            Some("tailscale_status_changed") => {
                let (relay, srv) = (self.clone(), s.clone());
                let read = {
                    let mut st = s.st.lock().unwrap();
                    st.name_reads += 1;
                    (st.connection, st.name_reads)
                };
                tokio::spawn(async move {
                    let url = srv.conn.call("server.status", json!({})).await.ok().as_ref().and_then(tailscale_url);
                    let newest = {
                        let st = srv.st.lock().unwrap();
                        (st.connection, st.name_reads) == read
                    };
                    if let Some(url) = url.filter(|_| newest) {
                        relay.adopt_name(&srv, &url);
                    }
                });
            }
            Some("client_perform_requested") => {
                let (relay, srv) = (self.clone(), s.clone());
                tokio::spawn(async move { relay.perform(&srv, p).await });
            }
            Some("event_dropped") => self.missed(s, &p),
            Some("session_event") => {
                if let (Some(sid), Some(inner)) = (p.str("session_id"), p.obj("event")) {
                    self.handle_session_event(s, sid, inner);
                }
            }
            _ => {}
        }
    }

    /// Rex left out an event that was too large to send: from revision 19 it says so and stays,
    /// where it ended the connection before. What was in it isn't known, a question perhaps, so
    /// for one that is read here Beacon connects again and reads everything, as it did then. A
    /// plugin may send others without end, and those change nothing here.
    fn missed(&self, s: &Server, p: &Value) {
        match Missed::of(p) {
            Missed::Read => {
                info!("[{}] an event was too large to send; connecting again", s.host());
                s.conn.close(CloseCode::Away);
            }
            // It is no state that could be read again.
            Missed::Notification => info!("[{}] a notification was too large to send", s.host()),
            Missed::Other => debug!("[{}] an event that isn't read here was too large to send", s.host()),
        }
    }

    fn handle_session_event(self: &Arc<Self>, s: &Arc<Server>, sid: &str, ev: &Value) {
        let p = ev.obj("payload").cloned().unwrap_or(Value::Null);
        match ev.str("type").filter(|t| listed(&EVENTS, t).is_some()) {
            Some("event_dropped") => self.missed(s, &p),
            Some("session_view_changed") => {
                if let Some(r) = p.int("revision") {
                    let mut st = s.st.lock().unwrap();
                    let e = st.latest_revision.entry(sid.into()).or_insert(0);
                    *e = (*e).max(r);
                }
            }
            Some("session_label_changed") => {
                if let Some(l) = p.str("label") {
                    s.st.lock().unwrap().sessions.insert(sid.into(), l.into());
                }
            }
            Some("block_closed") => {
                if let Some(b) = p.str("block_id") {
                    self.pane_closing(s, sid, b);
                }
            }
            Some("block_created") => {
                if let Some(b) = p.str("block_id") {
                    self.pane_arrived(s, sid, b);
                }
            }
            Some("block_event") => {
                let name = p.str("name").filter(|n| listed(&BLOCK_EVENTS, n).is_some());
                let (Some(b), Some(name)) = (p.str("block_id"), name) else { return };
                let r = self.block_ref(s, sid, b);
                let e = p.obj("payload").cloned().unwrap_or(Value::Null);
                match name {
                    "program_status_changed" => {
                        let Some(rep) = StatusReport::from_event(&e) else { return };
                        {
                            let mut st = s.st.lock().unwrap();
                            if !st.closing.contains_key(b) {
                                st.homes.entry(b.into()).or_insert_with(|| sid.into());
                            }
                        }
                        // The agent's words, and any other text a program chose, stay out.
                        let line = format!(
                            "[{}] status {} -> {}{}",
                            s.host(),
                            short(b),
                            plain_word(&rep.state).unwrap_or("?"),
                            rep.app.as_deref().and_then(plain_word).map(|a| format!(" ({a})")).unwrap_or_default(),
                        );
                        if ["blocked", "done", "error"].contains(&rep.state.as_str()) {
                            info!("{line}");
                        } else {
                            debug!("{line}");
                        }
                        self.heard(s, RelayEvent::Status(r, rep));
                    }
                    "program_status_removed" => {
                        let ids = e
                            .get("ids")
                            .and_then(|v| v.as_array())
                            .map(|a| a.iter().filter_map(|i| i.as_str().map(String::from)).collect())
                            .unwrap_or_default();
                        {
                            // Any record, the installer's too: an agent's pane stays one for a while.
                            let mut st = s.st.lock().unwrap();
                            let now = crate::desk::mono();
                            st.status_removed_at.retain(|_, at| now - *at < NOTICE_MEMORY);
                            st.status_removed_at.insert(b.into(), now);
                            // It may be only a session's word for a pane that leaves it. The pane
                            // is read where it arrives.
                            if st.closing.contains_key(b) || st.homes.get(b).is_some_and(|home| home != sid) {
                                return;
                            }
                        }
                        self.heard(s, RelayEvent::StatusRemoved(r, ids));
                    }
                    "desktop_notification" => {
                        let body = e.str("body").unwrap_or("").to_string();
                        let title = e.text("title");
                        info!("[{}] notification {}", s.host(), short(b));
                        self.decide(RelayEvent::Notification(r, title, body));
                    }
                    // The pane's whole list of ports: a shared one that left it waits, and
                    // one that is back is piped again.
                    "ports_changed" => self.shares.ports_changed(&s.key(), b, &e),
                    _ => {}
                }
            }
            _ => {}
        }
    }

    /// The pane `b` that session `sid` told of, in the session it is in as far as is known.
    fn block_ref(&self, s: &Server, sid: &str, b: &str) -> BlockRef {
        let st = s.st.lock().unwrap();
        BlockRef { server: st.name.clone(), at: st.at(), session_id: st.homes.get(b).map_or(sid, String::as_str).into(), block_id: b.into() }
    }

    /// A pane closed in session `sid`. The new session may have told of it first: then it has
    /// moved already. If none does within `MOVE_WAIT`, it closed for good; but when a question of
    /// it waits, Rex is asked first whether a session has it, again and again until that is told.
    /// The pane counts as closing all that time.
    fn pane_closing(self: &Arc<Self>, s: &Arc<Server>, sid: &str, b: &str) {
        let close = {
            let mut st = s.st.lock().unwrap();
            if st.homes.get(b).is_some_and(|home| home != sid) {
                return;
            }
            st.homes.remove(b);
            let close = st.number();
            st.closing.insert(b.into(), close);
            close
        };
        let (relay, s, r) = (self.clone(), s.clone(), self.block_ref(s, sid, b));
        tokio::spawn(async move {
            tokio::time::sleep(MOVE_WAIT).await;
            for n in 1.. {
                let asks = relay.policy.lock().unwrap().waits_in(&r);
                {
                    let mut st = s.st.lock().unwrap();
                    if st.closing.get(&r.block_id) != Some(&close) {
                        return;
                    }
                    // Its agent went on since, so it may be there: that is no close.
                    if !asks && n > 1 {
                        st.closing.remove(&r.block_id);
                        return;
                    }
                }
                if !asks {
                    return relay.pane_closed(&s, &r.session_id, &r.block_id);
                }
                match relay.find(&s, &r, Some(close)).await {
                    Some(true) => {
                        let home = relay.block_ref(&s, &r.session_id, &r.block_id).session_id;
                        return relay.pane_arrived(&s, &home, &r.block_id);
                    }
                    Some(false) => return,
                    None => tokio::time::sleep(ask_again_after(n)).await,
                }
            }
        });
    }

    /// Looks through the sessions for a pane no event of this connection told of. True: `homes`
    /// has it now. False: every session was read and none has it, so it closed. None: that can't
    /// be told now, or the pane is closing and `close` is not the number of that close.
    async fn find(self: &Arc<Self>, s: &Arc<Server>, r: &BlockRef, close: Option<u64>) -> Option<bool> {
        let connection = {
            let st = s.st.lock().unwrap();
            // Before `ready` the sessions are not known.
            (st.ready && st.closing.get(&r.block_id) == close.as_ref()).then_some(st.connection)?
        };
        let (panes, failed) = self.survey(s, connection).await?;
        {
            let mut st = s.st.lock().unwrap();
            if st.homes.contains_key(&r.block_id) {
                return Some(true);
            }
            if st.connection != connection || st.closing.get(&r.block_id) != close.as_ref() {
                return None;
            }
            // `survey` gives a closing pane no home. These views are newer than the close.
            if let Some((sid, _)) = panes.into_iter().find(|(_, b)| *b == r.block_id) {
                st.homes.insert(r.block_id.clone(), sid);
                return Some(true);
            }
            if !failed.is_empty() {
                return None;
            }
        }
        self.pane_closed(s, &r.session_id, &r.block_id);
        Some(false)
    }

    /// A pane closed for good: nothing of it is held or remembered.
    fn pane_closed(self: &Arc<Self>, s: &Arc<Server>, sid: &str, b: &str) {
        {
            let mut st = s.st.lock().unwrap();
            st.homes.remove(b);
            st.closing.remove(b);
            st.status_removed_at.remove(b);
        }
        self.shares.block_closed(&s.key(), b);
        let r = self.block_ref(s, sid, b);
        self.heard(s, RelayEvent::BlockClosed(r));
    }

    /// A pane opened in session `sid`. One that comes from another session, or that opened while
    /// the sessions were read and may be in none of the views, is read here, and so is one with a
    /// question that waits: until that works, since what became of it may have gone unheard.
    fn pane_arrived(self: &Arc<Self>, s: &Arc<Server>, sid: &str, b: &str) {
        let r = BlockRef { session_id: sid.into(), ..self.block_ref(s, sid, b) };
        let asks = self.policy.lock().unwrap().waits_in(&r);
        let connection = {
            let mut st = s.st.lock().unwrap();
            st.views.remove(sid);
            let left = st.closing.remove(b).is_some();
            let moved = st.homes.insert(b.into(), sid.into()).is_some_and(|home| home != sid);
            if !left && !moved && !asks && st.checked {
                drop(st);
                // A pane that was closed and is back has an agent that says nothing new.
                if s.is_here() && self.keeps_awake() {
                    let (relay, s, sid, b) = (self.clone(), s.clone(), sid.to_string(), b.to_string());
                    tokio::spawn(async move { relay.read_work(&s, &sid, &b).await });
                }
                return;
            }
            st.connection
        };
        self.holds.lock().unwrap().retold(&r, |_| {});
        // A question of it that could not be asked about may go.
        self.look.notify_one();
        let (relay, s, sid, b) = (self.clone(), s.clone(), sid.to_string(), b.to_string());
        tokio::spawn(async move {
            for n in 1.. {
                if relay.read_pane(&s, connection, &sid, &b).await.is_ok() || (n >= ARRIVAL_READS && !relay.policy.lock().unwrap().waits_in(&r)) {
                    break;
                }
                tokio::time::sleep(ask_again_after(n)).await;
            }
        });
    }

    /// An event about a pane's agents, as Rex sent it: noted in `seen`, then decided. A question
    /// that was noted before this Beacon started is the same one reported again.
    fn heard(self: &Arc<Self>, s: &Arc<Server>, e: RelayEvent) {
        if s.is_here() {
            let (key, at) = (s.key(), Moment::now());
            self.agents_work(|a| match &e {
                RelayEvent::Status(b, rep) => a.report(&key, &b.block_id, rep, at),
                RelayEvent::StatusRemoved(b, ids) => a.removed(&key, &b.block_id, ids, at),
                RelayEvent::BlockClosed(b) => a.closed(&key, &b.block_id, at),
                RelayEvent::Notification(..) => false,
            });
            self.choices_hear(&key, &e);
            let turns = || self.agents.turns.lock().unwrap();
            match &e {
                RelayEvent::Status(b, rep) => {
                    let look = turns().heard(&key, &b.block_id, rep, agents::Clock::now());
                    if let Some(number) = look {
                        self.look_at_agent(s, b, rep, number);
                    }
                }
                RelayEvent::StatusRemoved(b, ids) => turns().removed(&key, &b.block_id, ids),
                RelayEvent::BlockClosed(b) => turns().closed(&key, &b.block_id),
                RelayEvent::Notification(..) => {}
            }
        }
        let at = {
            let mut st = s.st.lock().unwrap();
            let mut touch = |b: &BlockRef, ids: &[String]| {
                for (_, records) in st.reads.values_mut().filter(|(pane, _)| *pane == b.block_id) {
                    records.extend(ids.iter().cloned());
                }
            };
            match &e {
                RelayEvent::Status(b, rep) => touch(b, std::slice::from_ref(&rep.record_id)),
                RelayEvent::StatusRemoved(b, ids) => touch(b, ids),
                // `homes` has the pane.
                RelayEvent::BlockClosed(_) | RelayEvent::Notification(..) => {}
            }
            st.endpoint.as_ref().map(|e| e.to_string()).unwrap_or_default()
        };
        {
            let mut seen = self.seen.lock().unwrap();
            match &e {
                RelayEvent::Status(b, rep) => match rep.question() {
                    Some(fp) => {
                        let known = seen.has(&at, &b.block_id, &rep.record_id, fp, rep.words());
                        seen.saw(&at, &b.block_id, &rep.record_id, fp, rep.words());
                        let mut policy = self.policy.lock().unwrap();
                        if known && !policy.knows(b, &rep.record_id) && !policy.is_retitled(b, rep) {
                            policy.note(b, rep);
                            self.holds.lock().unwrap().retold(b, |i| policy.retell(i));
                            return;
                        }
                    }
                    None => seen.left(&at, &b.block_id, Some(&rep.record_id)),
                },
                RelayEvent::StatusRemoved(b, ids) => ids.iter().for_each(|id| seen.left(&at, &b.block_id, Some(id))),
                RelayEvent::BlockClosed(b) => seen.left(&at, &b.block_id, None),
                RelayEvent::Notification(..) => {}
            }
        }
        self.decide(e);
    }

    /// Has what there is of an agent taken down (`Turns::heard`), while a phone may ask for its
    /// answer. Otherwise it is noted that nobody looked.
    fn look_at_agent(self: &Arc<Self>, s: &Arc<Server>, b: &BlockRef, rep: &StatusReport, number: u64) {
        if !self.store().devices.iter().any(|d| d.allows(grants::ANSWERS)) {
            self.agents.turns.lock().unwrap().seen(&s.key(), &b.block_id, &rep.record_id, number, None);
            return;
        }
        let at = rep.at.clone().filter(|_| rep.state == "done").unwrap_or_default();
        let ask = agents::Ask { session: b.session_id.clone(), block: b.block_id.clone(), record: rep.record_id.clone(), at };
        let (relay, s) = (self.clone(), s.clone());
        tokio::spawn(async move { relay.agents.look(&s.conn, relay.sense.clone(), &s.key(), &ask, number).await });
    }

    /// Asks Rex for the view of every session, and takes from them which session each pane is in.
    /// What an event said is newer. Returns each pane the views have, after its session, and why
    /// a session that is there could not be read. None: the connection ended.
    async fn survey(&self, s: &Server, connection: u64) -> Option<(Vec<(String, String)>, Vec<rex::RexError>)> {
        let sessions: Vec<String> = s.st.lock().unwrap().sessions.keys().cloned().collect();
        let (mut panes, mut failed) = (vec![], vec![]);
        for sid in sessions {
            let answer = s.conn.call("session.view", json!({"session_id": sid})).await;
            let mut st = s.st.lock().unwrap();
            if st.connection != connection {
                return None;
            }
            match answer {
                Ok(v) => {
                    for b in parse_view(&v).blocks.into_keys() {
                        if !st.closing.contains_key(&b) {
                            st.homes.entry(b.clone()).or_insert_with(|| sid.clone());
                        }
                        panes.push((sid.clone(), b));
                    }
                }
                Err(e) if e.is_missing() => {}
                Err(e) => failed.push(e),
            }
        }
        for (sid, b) in &panes {
            let r = self.block_ref(s, sid, b);
            self.holds.lock().unwrap().retold(&r, |_| {});
        }
        Some((panes, failed))
    }

    /// Once after each connect: reads which agents wait (`read_pane`), and lets the questions
    /// through that were asked while Beacon was not watching. A pane that changes its session
    /// meanwhile is read where it arrives.
    async fn catch_up(self: &Arc<Self>, s: &Arc<Server>, connection: u64) {
        let at = s.st.lock().unwrap().endpoint.as_ref().map(|e| e.to_string()).unwrap_or_default();
        let Some((panes, failed)) = self.survey(s, connection).await else { return };
        // False once a call got no answer: the rest can't be told from what was never read.
        let mut whole = !failed.iter().any(rex::RexError::is_local);
        let reads = futures_util::stream::iter(panes.into_iter().map(|(sid, b)| async move { self.read_pane(s, connection, &sid, &b).await }));
        let answers: Vec<_> = reads.buffer_unordered(8).collect().await;
        whole &= !answers.iter().any(|a| a.as_ref().is_err_and(|e| e.is_local()));
        let news: usize = answers.into_iter().flatten().sum();
        {
            // With `seen` held no question of a pane that opens now is noted in between.
            let mut seen = self.seen.lock().unwrap();
            let mut st = s.st.lock().unwrap();
            if st.connection != connection {
                return;
            }
            st.checked = failed.is_empty();
            if whole {
                let there: HashSet<String> = st.homes.keys().chain(st.closing.keys()).cloned().collect();
                seen.read_all(&at, st.checked.then_some(&there));
                if st.checked {
                    self.awake.lock().unwrap().keep_panes(&s.key(), &there);
                }
            }
        }
        if news > 0 {
            info!("[{}] {news} question(s) were asked while Beacon was not connected", s.host());
        }
    }

    /// Reads the agents of a pane in session `sid`. A question that is noted in `seen` was dealt
    /// with before and stays silent, and so does everything on a server never read whole before;
    /// any other is let through, and one that is held but waits no more is dropped. A record an
    /// event came for meanwhile is left alone, and so is a pane that left the session. Returns
    /// how many questions were new.
    async fn read_pane(self: &Arc<Self>, s: &Server, connection: u64, sid: &str, block: &str) -> Result<usize, rex::RexError> {
        let (at, read) = {
            let mut st = s.st.lock().unwrap();
            let read = st.number();
            st.reads.insert(read, (block.into(), HashSet::new()));
            (st.endpoint.as_ref().map(|e| e.to_string()).unwrap_or_default(), read)
        };
        let answer = agents(s, sid, block).await;
        let r = self.block_ref(s, sid, block);
        let mut ask = vec![];
        // With `seen` held no event about this pane is decided in between (`heard`).
        let mut seen = self.seen.lock().unwrap();
        let newer = {
            let mut st = s.st.lock().unwrap();
            let newer = st.reads.remove(&read);
            if st.connection != connection || st.homes.get(block).is_none_or(|home| home != sid) {
                return Ok(0);
            }
            newer.map(|(_, records)| records).unwrap_or_default()
        };
        let reports = answer?;
        self.work_read(s, block, &reports, &newer);
        let reports: Vec<StatusReport> = reports.into_iter().filter(|rep| !newer.contains(&rep.record_id)).collect();
        let newer = || newer.iter().map(String::as_str);
        {
            let known = seen.was_read(&at);
            let mut policy = self.policy.lock().unwrap();
            policy.keep_records(&r, &reports.iter().map(|rep| rep.record_id.as_str()).chain(newer()).collect::<Vec<_>>());
            let before: Vec<bool> = reports.iter().map(|rep| rep.question().is_some_and(|fp| seen.has(&at, block, &rep.record_id, fp, rep.words()))).collect();
            let waiting: Vec<&str> = reports.iter().filter(|rep| rep.question().is_some()).map(|rep| rep.record_id.as_str()).chain(newer()).collect();
            seen.keep(&at, block, &waiting);
            let gone = self.holds.lock().unwrap().recheck(&r.server, |p| (p.intent.block.block_id == block).then(|| waiting.contains(&p.record())));
            if gone > 0 {
                info!("no longer holding {gone} question(s): the agent no longer waits");
            }
            for (rep, dealt_with) in reports.into_iter().zip(before) {
                let Some(fp) = rep.question() else {
                    policy.note(&r, &rep);
                    continue;
                };
                seen.saw(&at, block, &rep.record_id, fp, rep.words());
                if (dealt_with && !policy.is_retitled(&r, &rep)) || !known {
                    policy.note(&r, &rep);
                } else {
                    ask.push(rep);
                }
            }
            self.holds.lock().unwrap().retold(&r, |i| policy.retell(i));
        }
        let news = ask.len();
        for rep in ask {
            self.decide(RelayEvent::Status(r.clone(), rep));
        }
        Ok(news)
    }

    fn decide(self: &Arc<Self>, e: RelayEvent) {
        self.unhold(&e);
        let asking = match &e {
            RelayEvent::Status(b, rep) if rep.question().is_some() => Some(b.clone()),
            _ => None,
        };
        let d = {
            let mut policy = self.policy.lock().unwrap();
            let d = policy.decide(e, now());
            // The same question told again: where it is held, it names this report.
            if let Some(b) = asking {
                self.holds.lock().unwrap().retold(&b, |i| policy.retell(i));
            }
            d
        };
        match d {
            Decision::Push(i) => {
                tokio::spawn(self.clone().dispatch(i));
            }
            Decision::Deferred(until) => {
                info!("blocked again within the debounce window; holding for {:.0}s", (until - now()).max(0.0));
                self.schedule_due();
            }
            Decision::Drop(why) => debug!("no push: {why}"),
        }
    }

    fn schedule_due(self: &Arc<Self>) {
        let mut task = self.due_task.lock().unwrap();
        if let Some(t) = task.take() {
            t.abort();
        }
        let Some(next) = self.policy.lock().unwrap().next_due() else { return };
        let relay = self.clone();
        *task = Some(tokio::spawn(async move {
            let wait = (next - now()).max(0.0) + 0.05;
            tokio::time::sleep(Duration::from_secs_f64(wait)).await;
            let due = relay.policy.lock().unwrap().due(now());
            // Their own tasks, so a later reschedule (which aborts this one) can't cut them off.
            for i in due {
                tokio::spawn(relay.clone().dispatch(i));
            }
            relay.due_task.lock().unwrap().take();
            relay.schedule_due();
        }));
    }

    // MARK: Sending

    async fn dispatch(self: Arc<Self>, intent: PushIntent) {
        let Some(s) = self.server_of(&intent.block) else { return };
        let intent = self.renamed(intent);
        // With every registered phone paused there is nobody to compose a notification for.
        if self.all_paused() {
            debug!("no push: notifications are paused on every registered phone");
            return;
        }
        if intent.category == PushCategory::Notice && !self.notice_worth_a_push(&s, &intent).await {
            return;
        }
        let ctx = context(&s, &intent.block).await;
        let msg = PushMessage::compose(&intent, &ctx);
        // The words of a push stay out of the log; a dry run shows them, that is what it is for.
        if self.dry_run && !self.any_private() {
            info!("push {} [{}] \"{}\": {}", msg.category.as_str(), msg.interruption_level, msg.title, msg.body);
        } else {
            info!("push {} [{}]", msg.category.as_str(), msg.interruption_level);
        }
        let devices = self.store().devices.clone();
        if devices.is_empty() {
            if self.dry_run {
                info!("DRY-RUN push -> (no registered devices) {}", describe(&msg));
            }
            return;
        }
        let clients = self.presence_snapshot().await;
        // The app clients of the agent's own server: whether someone is at this computer's desk
        // that shows it, and which desks elsewhere do (`hold_if_desk`).
        let on_server = app_clients(&s).await.unwrap_or_default();
        let here = self.desk_here(&on_server);
        self.deliver(&intent, &msg, devices, &clients, &on_server, here, Moment::now()).await;
    }

    /// True when a registered phone wants no names and words.
    fn any_private(&self) -> bool {
        let store = self.store();
        store.devices.iter().any(|d| store.is_private(&d.device_id, &d.owner))
    }

    /// True when phones are registered and each of them is paused.
    fn all_paused(&self) -> bool {
        let store = self.store();
        !store.devices.is_empty() && store.devices.iter().all(|d| d.paused)
    }

    /// What the gateway's answer to one notification, at time `t`, means for the phone it
    /// was for: an accepted one is remembered for `last_push_at`, and a phone the gateway
    /// has dropped (`410`), or whose secret it refused twice a minute apart (`401`), is
    /// unregistered and its secret remembered as refused. The phone learns of it from
    /// `registered: false` in its next `push_presence` or `helper_status`, and registers again.
    /// A push the gateway held is neither: nothing reached the phone (`send_one`).
    fn settle(&self, d: &Device, result: &SendResult, t: f64) {
        let who = d.who();
        let hash = secret_hash(&d.push_secret);
        match result {
            SendResult::Sent(id) => {
                self.strikes.lock().unwrap().clear(&hash);
                // A dry run's sender asks no gateway, so there is nothing to remember.
                if self.sender.asks() {
                    self.last_push.lock().unwrap().insert(d.device_id.clone(), (d.owner.clone(), t as i64));
                }
                if !self.dry_run {
                    info!("sent to {who}{}", id.as_ref().map(|i| format!(" (apns-id {i})")).unwrap_or_default());
                }
            }
            SendResult::Gone(why) => {
                info!("the gateway no longer has {who} ({why}); unregistering it until the phone registers again");
                self.strikes.lock().unwrap().clear(&hash);
                self.store().drop_secret(&d.device_id, &d.push_secret);
                self.hooks_look.notify_one();
                self.shares.device_gone(&d.device_id);
                self.awake_check();
            }
            SendResult::Unauthorized => {
                if self.strikes.lock().unwrap().refused(&hash, t) {
                    info!("the gateway refused {who}'s secret again; unregistering it until the phone registers again");
                    self.store().drop_secret(&d.device_id, &d.push_secret);
                    self.hooks_look.notify_one();
                    self.shares.device_gone(&d.device_id);
                    self.awake_check();
                } else {
                    info!("the gateway refused {who}'s secret; this push is dropped, the registration stays unless it happens again in a minute or more");
                }
            }
            SendResult::Held(_) | SendResult::Unnamed => {}
            SendResult::Unregistered => info!("nothing sent to {who}: it is not registered with that secret any more"),
            SendResult::Limited(why, _) | SendResult::Failed(why) | SendResult::Lost(Loss { why, .. }) => info!("push to {who} failed: {why}"),
        }
    }

    /// Asks every connected server who's connected right now. Pushes are rare, so this stays exact.
    async fn presence_snapshot(&self) -> Vec<ClientSnapshot> {
        let mut clients = vec![];
        for s in &self.servers {
            if !s.conn.is_connected() {
                continue;
            }
            if let Ok(c) = app_clients(s).await {
                clients.extend(c);
            }
        }
        clients
    }

    // MARK: Client actions

    async fn perform(&self, s: &Server, p: Value) {
        let Some(call_id) = p.str("call_id") else { return };
        let empty = json!({});
        let args = p.obj("args").unwrap_or(&empty);
        let requester = Requester::parse(p.obj("requester").unwrap_or(&empty));
        let (outcome, after) = self.act(s, p.str("action").unwrap_or(""), args, &requester).await;
        let mut reply = json!({"call_id": call_id});
        match outcome {
            Ok(result) => reply["result"] = result,
            Err(error) => reply["error"] = error,
        }
        if let Err(e) = s.conn.call("client.reply", reply).await {
            info!("client.reply failed: {e}");
        }
        // Rex has answered `client.reply`, so the app has its result before anything restarts.
        if let Some((version, asset)) = after {
            let _ = self.updater.install(&version, &asset, Restart::Detached).await;
        }
    }

    /// Decides one client action: its result or error, and what to start once the reply is on
    /// its way (an update restarts this process).
    async fn act(&self, s: &Server, action: &str, args: &Value, requester: &Requester) -> (Result<Value, Value>, Option<(String, Asset)>) {
        let who = requester.who();
        // A client the server could not name can't own a registration, and nothing here is
        // for someone who may be anyone.
        let identity = requester.identity.as_deref().map(|i| identity_at(s, i));
        let Some(identity) = identity.as_deref() else {
            // The action's name is the caller's text: only a name the helper knows is repeated.
            let known = KNOWN_ACTIONS.contains(&action);
            info!("refused {} from {who}: the Rex server did not identify it", if known { action } else { "an unknown action" });
            return (Err(error("refused", concat!(crate::beacon_name!(), " only answers clients the Rex server has identified."))), None);
        };
        let mut after = None;
        let outcome = match action {
            "register_push" => self.register(s, args, requester, identity).inspect(|_| {
                // A registration that carries the setup's seal is the one the setup was for:
                // its code has done its work. Any other registration is only a registration.
                let (secret, device_id) = (args.str("push_secret").unwrap_or(""), args.str("device_id").unwrap_or(""));
                if crate::setup::registered(&self.state_dir, identity, secret, device_id, args.str("setup_seal"), now() as i64) {
                    info!("the {APP} setup that installed this helper is complete, for {who}");
                }
            }),
            "unregister_push" => self.then_hooks(self.unregister(s, args, requester, identity)).await,
            "push_presence" => {
                let background = args.bool("active") == Some(false);
                if !requester.client_id.is_empty() {
                    let mut st = s.st.lock().unwrap();
                    let id = requester.client_id.clone();
                    // The app renews its claim every minute: no news, so only a change is logged.
                    let renewal = !background && !st.backgrounded.contains(&id) && st.claims.contains_key(&id);
                    if background {
                        st.backgrounded.insert(id.clone());
                        st.claims.remove(&id);
                    } else {
                        st.backgrounded.remove(&id);
                        st.claims.insert(id, Moment::now());
                    }
                    let line = format!("presence from {who}: {}", if background { "background" } else { "foreground" });
                    if renewal {
                        debug!("{line}");
                    } else {
                        info!("{line}");
                    }
                }
                Ok(json!({"registered": self.registered(requester, identity)}))
            }
            "set_push_paused" => self.set_paused(args, requester, identity),
            "set_push_private" => self.set_private(args, requester, identity),
            "set_keep_awake" => self.set_keep_awake(s, args, &who, identity).await,
            "helper_identity" => self.identify(s, args, requester, identity),
            "helper_status" => {
                // A check the command line ran since the last look is part of the answer.
                self.updater.take_command_result();
                let mut status = self.updater.status();
                let own = self.own_device(requester, identity);
                if let Some(d) = own.as_ref().filter(|_| s.is_here()) {
                    status["agents"] = self.agents_status(s, d).await;
                    if self.root.is_open() && !requester.tagged && self.root_push(d, s).is_some() {
                        status["root"] = json!(std::env::consts::ARCH);
                    }
                }
                status["registered"] = json!(own.is_some());
                status["paused"] = json!(own.as_ref().is_some_and(|d| d.paused));
                status["private"] = json!(own.is_some_and(|d| self.store().is_private(&d.device_id, &d.owner)));
                // What the computer does is for those it already sends its agents' news. A server
                // on another computer is not what these two are about.
                let theirs = s.is_here() && self.store().owns_any(identity);
                let computer = async { if theirs { Some(tokio::join!(self.keep_awake(), self.busy())) } else { None } };
                let (facts, computer) = tokio::join!(self.host_facts(), computer);
                if let Some((awake, busy)) = computer {
                    status["keep_awake"] = awake;
                    if let Some(busy) = busy {
                        status["load"] = json!({"busy": busy});
                    }
                }
                status["notices"] = json!(facts.notices);
                status["linger"] = json!(facts.linger);
                status["os"] = json!(self.os);
                let (all, others) = {
                    let store = self.store();
                    (store.devices.len(), store.devices.iter().filter(|d| d.owner != identity).count())
                };
                status["devices"] = json!(all);
                status["other_phones"] = json!(others);
                status["last_push_at"] = json!(self.last_push_at(requester, identity));
                // Off: no, and the Tailscale client is not asked.
                status["share_possible"] = json!(self.sharing.load(Ordering::SeqCst) && self.shares.possible().await);
                status["changes_possible"] = json!(s.is_here() && self.changes.possible());
                Ok(status)
            }
            "send_test" => self.send_test(s, requester, identity).await,
            "port_share" => self.share_port(s, args, requester, identity).await,
            "port_owner" => self.port_owner(args, requester, identity).await,
            "git_changes" | "git_diff" => self.git(s, action, args, requester, identity).await,
            "allow_agents" => self.allow_agents(s, args, requester, identity).await,
            "revoke_agents" => self.then_hooks(self.revoke_agents(requester, identity)).await,
            "last_answer" => self.last_answer(s, args, requester, identity).await,
            "choices" => self.choices(s, args, requester, identity).await,
            "choice_answer" => self.choice_answer(s, args, requester, identity).await,
            "root_ask" | "root_answer" | "root_pair" if self.root.is_open() => self.root(s, action, args, requester, identity).await,
            "update_helper" => self.begin_update(&who, identity).await.map(|(result, start)| {
                after = start;
                result
            }),
            _ => Err(error("not_supported", concat!(crate::beacon_name!(), " has no such action."))),
        };
        (outcome, after)
    }

    /// True when the requester's phone (the device id at the end of its label) has a
    /// registration here that the requester's identity made. False tells the app to register
    /// again: this helper never had its secret, or the gateway refused it.
    fn registered(&self, requester: &Requester, identity: &str) -> bool {
        self.own_device(requester, identity).is_some()
    }

    /// The requester's phone, when the requester's identity registered it here.
    fn own_device(&self, requester: &Requester, identity: &str) -> Option<Device> {
        let id = requester.device_id()?;
        self.store().get(id).filter(|d| d.owner == identity).cloned()
    }

    /// `set_push_paused`: pauses or resumes the requester's own phone, for the identity that
    /// registered it, as `push_presence` tells them apart. The registration and its secret
    /// stay; while it is paused the helper sends that phone nothing.
    fn set_paused(&self, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let Some(paused) = args.bool("paused") else { return Err(error("bad_request", "paused must be true or false")) };
        let known = requester.device_id().map_or(Ok(false), |id| {
            let mut store = self.store();
            if store.get(id).is_some_and(|d| d.owner == identity) { store.set_paused(id, paused) } else { Ok(false) }
        });
        let Ok(known) = known else {
            info!("no pause or resume for {who}: it could not be saved");
            return Err(not_saved());
        };
        if !known {
            info!("no pause or resume for {who}: no phone of theirs is registered here under that id");
            return Err(error("not_registered", "This phone is not set up for notifications from this computer."));
        }
        info!("notifications {} by {who}", if paused { "paused" } else { "resumed" });
        Ok(json!({"paused": paused, "registered": true}))
    }

    /// `set_push_private`: whether the requester's own phone gets notifications without names and
    /// words (`PushMessage::private`), for the identity that registered it, as `set_paused`. It
    /// counts from now on for every push, one that is held or under way too (`hand_over`). When it
    /// can't be saved the phone gets no words, whatever it asked for.
    fn set_private(&self, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let Some(private) = args.bool("private") else { return Err(error("bad_request", "private must be true or false")) };
        let known = requester.device_id().map_or(Ok(false), |id| {
            let mut store = self.store();
            if store.get(id).is_some_and(|d| d.owner == identity) { store.set_private(id, identity, private).map(|()| true) } else { Ok(false) }
        });
        let Ok(known) = known else {
            info!("notifications for {who} go without names and words: what it asked for could not be saved");
            return Err(not_saved());
        };
        if !known {
            info!("no change of the notifications for {who}: no phone of theirs is registered here under that id");
            return Err(error("not_registered", "This phone is not set up for notifications from this computer."));
        }
        info!("notifications {} names and words, by {who}", if private { "without" } else { "with" });
        Ok(json!({"private": private, "registered": true}))
    }

    /// When the gateway last accepted a notification from this helper for the requester's
    /// phone, in unix seconds. None before the first one since the helper started, and for
    /// a phone that was someone else's then.
    fn last_push_at(&self, requester: &Requester, identity: &str) -> Option<i64> {
        let last = self.last_push.lock().unwrap();
        last.get(requester.device_id()?).filter(|(owner, _)| owner == identity).map(|(_, at)| *at)
    }

    /// Takes the phone's one test of these ten seconds, or says to wait.
    fn take_test_slot(&self, device_id: &str, now: Instant) -> Result<(), Value> {
        let mut tests = self.tests.lock().unwrap();
        tests.retain(|_, at| now.saturating_duration_since(*at) < TEST_INTERVAL);
        if tests.contains_key(device_id) {
            return Err(error("test_too_soon", "A test notification was sent a moment ago. Try again in a few seconds."));
        }
        tests.insert(device_id.to_string(), now);
        Ok(())
    }

    /// `send_test`: one notification to the requester's own phone, through the gateway, now.
    /// Only for the identity that registered that phone, as `push_presence` tells them
    /// apart. Whether the phone app is open on the phone plays no part, and neither does the
    /// allowance of agent pushes: a test has its own, one per phone every `TEST_INTERVAL`,
    /// which an attempt uses up whatever comes of it. A paused phone gets no test: the
    /// answer is `paused`, and neither the gateway nor the phone's test allowance is touched.
    async fn send_test(&self, s: &Server, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let Some(d) = self.own_device(requester, identity) else {
            info!("no test notification for {who}: no phone of theirs is registered here under that id");
            return Err(error("not_registered", "This phone is not set up for notifications from this computer."));
        };
        if d.paused {
            info!("no test notification for {who}: notifications are paused on that phone");
            return Err(error("paused", "Notifications from this computer are paused on this phone."));
        }
        self.take_test_slot(&d.device_id, Instant::now())?;
        let server = s.st.lock().unwrap().name.clone();
        let msg = PushMessage::test(&server, &s.at());
        info!("test notification asked for by {who}");
        let result = self.hand_over(&msg, &d).await;
        self.settle(&d, &result, now());
        match result {
            SendResult::Sent(_) => Ok(json!({"sent": true})),
            // The gateway does not know this phone, or not by what this helper holds for it.
            // Either way the phone has to set notifications up again.
            SendResult::Gone(_) | SendResult::Unauthorized => {
                Err(error("phone_gone", "This phone's notification address is no longer valid. Set up notifications on it again."))
            }
            SendResult::Unregistered => Err(error("not_registered", "This phone is not set up for notifications from this computer.")),
            SendResult::Limited(..) => Err(error("limit_reached", "The notification service has sent as many notifications as it allows for now. Try again later.")),
            // A test carries no `hold_if_desk`, so no gateway holds it; one that did reached no phone.
            SendResult::Failed(_) | SendResult::Lost(_) | SendResult::Held(_) | SendResult::Unnamed => Err(error("no_connection", "The notification service could not be reached.")),
        }
    }

    /// The notification permission and lingering, read now or within the last `FACTS_TTL`.
    async fn host_facts(&self) -> HostFacts {
        let now = Instant::now();
        if let Some(facts) = self.facts.lock().unwrap().fresh(now) {
            return facts;
        }
        let facts = HostFacts { notices: notice::status().await, linger: crate::service::linger_state().await };
        self.facts.lock().unwrap().keep(now, facts.clone());
        facts
    }

    /// `helper_identity`: signs the caller's challenge with the helper's key, bound to both
    /// client ids (identity.rs says why). With a `setup_challenge`, and while the helper holds
    /// the code of the setup that installed it, the answer also carries a `setup_proof` made
    /// from that code (setup.rs), up to three for one identity and ten in all. The code is
    /// read from the state folder on each call, so a helper that was running before `install`
    /// stored it answers too.
    fn identify(&self, s: &Server, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let Some(key) = &self.key else { return Err(error("internal", concat!("This ", crate::beacon_name!(), " has no identity key."))) };
        let Some(own) = s.st.lock().unwrap().client_id.clone() else {
            return Err(error("internal", concat!("This ", crate::beacon_name!(), " does not know its own client id on this server.")));
        };
        let setup_challenge = match args.get("setup_challenge") {
            None | Some(Value::Null) => None,
            Some(c) => Some(c.as_str().filter(|c| crate::identity::is_challenge(c)).ok_or_else(|| error("bad_request", "setup_challenge must be the base64url of 32 bytes"))?),
        };
        let mut answer =
            key.answer(args.str("challenge").unwrap_or(""), &own, &requester.client_id, args.str("device_id").unwrap_or("")).map_err(|m| error("bad_request", m))?;
        if let Some(challenge) = setup_challenge {
            if let Some(proof) = crate::setup::take_proof(&self.state_dir, challenge, &own, &requester.client_id, identity, now() as i64) {
                info!("answered the {APP} setup that installed this helper, for {}", requester.who());
                answer["setup_proof"] = json!(proof);
            }
        }
        Ok(answer)
    }

    /// `register_push`: stores the phone's gateway and secret under its device id, for the
    /// identity that asked. A phone registering the secret the helper already holds for it
    /// stays paused or not as it was; a new secret starts it resumed; `paused` among the args
    /// sets the value either way. A `setup_seal` among the args plays no part here: `act` reads it
    /// once the registration is made. `known_as` counts for the server it came through alone: the phone
    /// has one registration here, and knows each server by another name.
    fn register(&self, s: &Server, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let bad = |m: &str| Err(error("bad_request", m));
        let secret = args.str("push_secret").unwrap_or("");
        if secret.is_empty() && args.get("token").is_some() {
            info!("{who} registered the old way (an APNs token); it needs a newer {APP}");
            return Err(error("not_supported", NEEDS_NEWER_APP));
        }
        let env = args.str("environment").unwrap_or("");
        let dev_id = args.str("device_id").unwrap_or("");
        // The helper sends the secret wherever this says, so it must be a gateway the helper
        // already knows, not one the caller picked.
        let Some(gateway) = args.str("gateway").and_then(|g| self.gateways.accept(g)) else {
            info!("refused a registration from {who}: its gateway is not one this helper pushes through");
            return bad(concat!("gateway is not one this ", crate::beacon_name!(), " pushes through (the built-in one, or one listed in its config.json)"));
        };
        if !Device::is_valid_secret(secret) {
            return bad("push_secret must be the secret the gateway gave this phone");
        }
        if env != "sandbox" && env != "production" {
            return bad("environment must be sandbox or production");
        }
        if !is_device_id(dev_id) {
            return bad("device_id must be 8 lowercase hex digits");
        }
        // The label is the caller's own word, so this proves nothing about who it is. It
        // keeps an honest client from registering under an id that pushes would then be
        // skipped or sent for by mistake: the helper finds a phone's app by this suffix.
        if requester.device_id() != Some(dev_id) {
            return bad("device_id must be the id at the end of this client's label");
        }
        let paused = match args.get("paused") {
            None | Some(Value::Null) => None,
            Some(Value::Bool(p)) => Some(*p),
            Some(_) => return bad("paused must be true or false"),
        };
        let private = match args.get("private") {
            None | Some(Value::Null) => None,
            Some(Value::Bool(p)) => Some(*p),
            Some(_) => return bad("private must be true or false"),
        };
        let mut d = Device::new(dev_id, &gateway, secret, env, identity);
        d.device_name = args.text("device_name");
        // Not a number from 0: as an app that sends none.
        d.push_version = args.get("push_version").and_then(Value::as_u64).unwrap_or(0);
        // Only a phone that confirmed this computer as its owner's own sends one; without it
        // the phone is pushed to as before. One that isn't a key is left out, never logged.
        d.presence_key = match args.str("presence_key") {
            Some(k) if PresenceKey::parse(k).is_some() => Some(k.to_string()),
            Some(_) => {
                info!("the presence key from {who} is not 32 bytes as base64url; that phone gets no desk presence across computers");
                None
            }
            None => None,
        };
        let known_as = args.get("known_as").filter(|n| !n.is_null()).and_then(|n| {
            let name = n.as_str().filter(|n| Device::is_valid_name(n));
            if name.is_none() {
                info!("the name {who} has for this server is not 1 to 128 visible ASCII characters; its notifications name the server as others do");
            }
            name.map(String::from)
        });
        let (at, own_user) = (s.at(), is_own_user(s, identity));
        let (d, count, new) = {
            let mut store = self.store();
            if store.is_dropped(secret) {
                info!("refused a registration from {who}: the gateway has already refused that secret");
                return Err(error("secret_dropped", "The push gateway no longer accepts that secret. The phone needs a new one."));
            }
            // A phone belongs to whoever registered it first. Anyone else would be taking
            // over where its pushes go, or cutting them off (but see `is_own_user`).
            let before = store.get(dev_id).filter(|old| made_before(old, identity, secret)).map(|old| old.owner.clone());
            if store.get(dev_id).is_some_and(|old| old.owner != identity && !own_user && before.is_none()) {
                info!("refused a registration from {who}: #{dev_id} is registered to someone else");
                return Err(error(
                    "not_your_device",
                    "That phone is registered to someone else on this computer. To clear it, run there: rex-duo-helper forget <device id>",
                ));
            }
            d.paused = paused.unwrap_or_else(|| store.get(dev_id).is_some_and(|old| old.paused && old.push_secret == secret));
            d.known_as = store.get(dev_id).map(|old| old.known_as.clone()).unwrap_or_default();
            match known_as {
                Some(name) => d.known_as.insert(at, name),
                None => d.known_as.remove(&at),
            };
            // Left out, what the phone said last stands, also after its registration was gone, and under the
            // identity it had before.
            let private = private.or_else(|| before.filter(|old| store.is_private(dev_id, old)).map(|_| true));
            if private.is_some_and(|private| store.set_private(dev_id, identity, private).is_err()) {
                info!("no registration for {who}: what it asked for could not be saved");
                return Err(not_saved());
            }
            let new = store.first_sight(dev_id);
            let Ok(d) = store.register(d) else {
                info!("no registration for {who}: it could not be saved");
                return Err(not_saved());
            };
            (d, store.devices.len(), new)
        };
        self.leases.lock().unwrap().registered(dev_id);
        // With another secret it lost what it was allowed.
        self.hooks_look.notify_one();
        info!(
            "registered {} [{env}] #{} from {who}{}{}",
            d.device_name.as_deref().unwrap_or("device"),
            d.device_id,
            if d.presence_key.is_some() { ", with desk presence" } else { "" },
            if d.paused { ", paused" } else { "" }
        );
        if new && self.notices.lock().unwrap().allow(Instant::now()) {
            notice::post(&notice::body(d.device_name.as_deref()), self.dry_run);
        } else if new {
            info!(
                "holding back the desktop notice: more than {} new devices in {} s",
                notice::NOTICE_LIMIT,
                notice::NOTICE_WINDOW.as_secs()
            );
        }
        Ok(json!({"registered": true, "devices": count, "push_enabled": !self.dry_run, "helper_version": VERSION}))
    }

    /// `unregister_push`: by device id, and only for the identity that registered it, or for
    /// Beacon's own user (`is_own_user`). An old app's `token` alone removes nothing.
    fn unregister(&self, s: &Server, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let own_user = is_own_user(s, identity);
        let removed = args.str("device_id").map_or(Ok(false), |id| {
            let mut store = self.store();
            let Some(secret) = store.get(id).filter(|d| d.owner == identity || own_user).map(|d| d.push_secret.clone()) else { return Ok(false) };
            let removed = store.remove(id);
            if removed.is_ok() {
                self.strikes.lock().unwrap().clear(&secret_hash(&secret));
                self.leases.lock().unwrap().forget(id);
                self.shares.device_gone(id);
            }
            removed
        });
        let Ok(removed) = removed else {
            info!("unregister from {}: it could not be saved, so the phone is still registered", requester.who());
            return Err(not_saved());
        };
        self.awake_check();
        info!("unregister from {}: {}", requester.who(), if removed { "removed" } else { "nothing of theirs to remove" });
        Ok(json!({"removed": removed}))
    }

    /// `port_share`: lets the requester's own registered phone reach one port of this
    /// computer's loopback from its browsers, over the tailnet (share.rs). The answer is the
    /// address to open. Asking again for a port that is shared gives the same address.
    /// Turns the port share on or off. Turned off, every open share ends with its
    /// connections and its listener, and none is made until it is on again.
    fn set_sharing(&self, on: bool) {
        self.sharing.store(on, Ordering::SeqCst);
        if on {
            self.shares.turn_on();
        } else {
            self.shares.close_all();
        }
    }

    async fn share_port(&self, s: &Server, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let Some(device) = self.own_device(requester, identity) else {
            info!("port_share from {who}: refused, no phone of theirs is registered here under that id");
            return Err(error("not_registered", concat!("Only an iPhone registered with this ", crate::beacon_name!(), " can open a page this way.")));
        };
        // The release list may have turned the port share off since the last update check:
        // it is looked at again first when that was a while ago, and obeyed before this goes on.
        self.updater.look_at_switches().await;
        if !self.sharing.load(Ordering::SeqCst) {
            info!("port_share from {who}: it is turned off");
            return Err(error("not_available", "Opening pages in this iPhone's browser is turned off on this computer."));
        }
        let bad = |m: &str| Err(error("bad_request", m));
        let Some(port) = args.int("port").and_then(|p| u16::try_from(p).ok()).filter(|p| *p > 0) else { return bad("port must be a port number") };
        let Some(phone) = args.str("phone_ip").and_then(|a| a.parse::<std::net::IpAddr>().ok()).map(|ip| ip.to_canonical()) else { return bad("phone_ip must be the iPhone's Tailscale address") };
        // A pane's name is only held to tell its events from another's.
        let block = args.str("block").unwrap_or("");
        if block.len() > 200 {
            return bad("block must be a pane's id");
        }
        if share::is_refused_port(port) {
            info!("port_share from {who}: refused, port {port} never opens in a browser");
            return Err(error("refused", "That port doesn't open in a browser."));
        }
        let ask = share::Ask { server: s.key(), block: block.into(), port, device: device.device_id.clone(), phone };
        match self.shares.open(ask).await {
            Ok(opened) => Ok(json!({
                "url": opened.url,
                "ip_url": opened.ip_url,
                "port": opened.port,
                "same_port": opened.same_port,
                "idle_seconds": share::IDLE.as_secs(),
                "waiting_seconds": share::WAITING.as_secs(),
            })),
            Err(refusal) => {
                let (code, message) = match refusal {
                    Refusal::NotAvailable => ("not_available", "This computer doesn't run Tailscale, so its pages can't open in this iPhone's browser."),
                    Refusal::BadPhone => ("bad_request", "phone_ip must be the iPhone's Tailscale address"),
                    Refusal::NotListening => ("not_listening", "Nothing listens on that port right now."),
                    Refusal::Full => ("busy", "Too many pages are open this way. Close one and try again."),
                    Refusal::NoPort => ("failed", "This computer couldn't listen for this iPhone."),
                    Refusal::NotYourPhone => ("not_your_phone", "Tailscale doesn't say that this iPhone is a device of this computer's own user."),
                    Refusal::NotYourPort => ("refused", "That port doesn't open in a browser."),
                };
                info!("port_share from {who}: no share of port {port} ({code})");
                Err(error(code, message))
            }
        }
    }

    /// `port_owner`: the process behind a listening port and what started it (owner.rs), for
    /// someone with a phone registered here. With `pid` it is that process; with `port`
    /// alone, the one the system says listens there. Nothing is ever signalled.
    async fn port_owner(&self, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        if self.own_device(requester, identity).is_none() {
            info!("port_owner from {}: refused, no phone of theirs is registered here under that id", requester.who());
            return Err(error("not_registered", concat!("Only an iPhone registered with this ", crate::beacon_name!(), " can ask that.")));
        }
        // The same answer for a process that is not there and one of another user. Nothing
        // read about a process (its arguments least of all) goes into an error or the log.
        let missing = || error("not_available", "That process can't be read: it has ended, or it is not this user's.");
        let pid = match (args.int("pid"), args.int("port")) {
            (Some(pid), _) => u32::try_from(pid).ok().filter(|p| *p > 1).ok_or_else(|| error("bad_request", "pid must be a process id"))?,
            (None, Some(port)) => {
                let port = u16::try_from(port).ok().filter(|p| *p > 0).ok_or_else(|| error("bad_request", "port must be a port number"))?;
                crate::owner::listener(port).await.ok_or_else(missing)?
            }
            (None, None) => return Err(error("bad_request", "pid or port is needed")),
        };
        let me = crate::platform::user_id();
        let read = |pid: u32| self.sense.process(pid);
        crate::owner::owner(pid, me, &read, &|pid| self.sense.invocation(pid)).map(|o| o.counted(me, &read, &|pgid| self.sense.group(pgid)).json()).ok_or_else(missing)
    }

    /// `git_changes` and `git_diff` (changes.rs), for someone with a phone registered here. The
    /// log says that it was asked and how it ended, never a path, a branch or a line.
    async fn git(&self, s: &Server, action: &str, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        if self.own_device(requester, identity).is_none() {
            info!("{action} from {who}: refused, no phone of theirs is registered here under that id");
            return Err(error("not_registered", concat!("Only an iPhone registered with this ", crate::beacon_name!(), " can ask that.")));
        }
        // A server on another computer tells of its own panes, and says itself who asks.
        let answer = if s.is_here() {
            let who = json!([identity, requester.device_id(), s.key()]).to_string();
            self.changes.answer(action, args, &s.conn, &*self.sense, who).await
        } else {
            Err(changes::Refusal::NoFolder)
        };
        let (code, message) = answer.as_ref().map_or_else(|refusal| refusal.words(), |_| ("answered", ""));
        info!("{action} from {who}: {code}");
        answer.map_err(|_| error(code, message))
    }

    /// The requester's own phone for a request about the agents' sessions, and the two clients the
    /// request goes between.
    fn asks_about_agents(&self, s: &Server, action: &str, requester: &Requester, identity: &str) -> Result<(Device, String), Value> {
        let refused = |code: &str, message: &str| {
            info!("{action} from {}: {code}", requester.who());
            Err(error(code, message))
        };
        let Some(device) = self.own_device(requester, identity) else {
            return refused("not_registered", concat!("Only an iPhone registered with this ", crate::beacon_name!(), " can ask that."));
        };
        if requester.tagged {
            return refused("not_allowed", "A tagged device of the tailnet can't be allowed this.");
        }
        // A server behind an address says itself who asks, and its panes may be elsewhere.
        let helper = s.st.lock().unwrap().client_id.clone();
        let Some(helper) = helper.filter(|_| s.is_here()) else {
            return refused("not_available", "This isn't available for this computer.");
        };
        Ok((device, helper))
    }

    /// `allow_agents` (agents/grants.rs): what the holder of a code from this computer allows
    /// the calling phone.
    async fn allow_agents(&self, s: &Server, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let (device, helper) = self.asks_about_agents(s, "allow_agents", requester, identity)?;
        let bad = |m: &str| Err(error("bad_request", m));
        let allows: Option<Vec<String>> = args.get("allow").and_then(Value::as_array).map(|a| a.iter().filter_map(|n| n.as_str().map(String::from)).collect());
        let Some(allows) = allows.filter(|a| !a.is_empty() && a.len() <= grants::NAMES.len() && a.iter().all(|n| grants::NAMES.contains(&n.as_str())) && (a.iter().any(|n| n == grants::CHOICES) || a.iter().all(|n| n != grants::HOOKS))) else {
            return bad("allow must be a list of what to allow");
        };
        let Some(key) = args.str("key").filter(|k| grants::is_key(k)) else { return bad("key must be the base64 of 32 bytes") };
        let ends = grants::Ends { helper: &helper, requester: &requester.client_id };
        let sealed = grants::seal_message(&allows, key, &device.device_id, ends);
        let (state_dir, seal, started) = (self.state_dir.clone(), args.str("seal").unwrap_or("").to_string(), self.agents.started);
        let opened = tokio::task::spawn_blocking(move || sealed.is_some_and(|m| grants::unseal(&state_dir, &m, &seal, started, crate::platform::since_boot()))).await;
        let allowed = {
            let mut store = self.store();
            // Not for a phone that was registered, unregistered or taken its grant meanwhile.
            let same = opened.unwrap_or(false) && store.get(&device.device_id).is_some_and(|d| d.change == device.change);
            same && store.allow(&device.device_id, Some(grants::Grant::new(key, allows.clone()))).map_err(|_| not_saved())?
        };
        if !allowed {
            info!("allow_agents from {who}: not_allowed");
            return Err(error("not_allowed", "The code from this computer didn't match, or it is too old. Try again."));
        }
        info!("{who} may now ask for: {}", allows.join(", "));
        self.hooks_allowed(&allows).await
    }

    /// `revoke_agents`: takes all of it back. It needs no signature: a phone that lost its key
    /// can still end what it has.
    fn revoke_agents(&self, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let Some(device) = self.own_device(requester, identity) else {
            return Err(error("not_registered", concat!("Only an iPhone registered with this ", crate::beacon_name!(), " can ask that.")));
        };
        self.store().allow(&device.device_id, None).map_err(|_| not_saved())?;
        info!("{} may not ask about the agents any more", requester.who());
        Ok(json!({"allowed": []}))
    }

    /// `last_answer` (agents/mod.rs), for a phone that was allowed it and signs the request. The
    /// log says that it was asked and how it ended, never a word of an agent, a session or a file.
    async fn last_answer(&self, s: &Server, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let who = requester.who();
        let (device, helper) = self.asks_about_agents(s, "last_answer", requester, identity)?;
        let Some(ask) = agents::Ask::parse(args) else { return Err(error("bad_request", "An argument is missing or wrong.")) };
        let not_allowed = || {
            info!("last_answer from {who}: not_allowed");
            error("not_allowed", "This iPhone isn't allowed to read answers on this computer.")
        };
        let message = grants::answer_message(&ask, grants::Ends { helper: &helper, requester: &requester.client_id });
        let signed = |g: &&grants::Grant| message.is_some_and(|m| g.signed(&m, args.str("signature").unwrap_or("")));
        let Some(grant) = device.grant.as_ref().filter(|_| device.allows(grants::ANSWERS)).filter(signed) else {
            return Err(not_allowed());
        };
        let connection = s.st.lock().unwrap().connection;
        let mut answer = self.agents.answer(&s.conn, self.sense.clone(), &s.key(), &ask, grant.since).await;
        // What was allowed, and what Beacon saw, may have ended while the file was read.
        match self.own_device(requester, identity) {
            Some(d) if d.grant == device.grant => {}
            // Allowed anew, or read from the file again: from now on.
            Some(d) if d.allows(grants::ANSWERS) => answer = Err(agents::Refusal::NotAvailable),
            _ => return Err(not_allowed()),
        }
        if answer.is_ok() && s.st.lock().unwrap().connection != connection {
            answer = Err(agents::Refusal::NotAvailable);
        }
        let (code, message) = answer.as_ref().map_or_else(|refusal| refusal.words(), |_| ("answered", ""));
        info!("last_answer from {who}: {code}");
        answer.map_err(|_| error(code, message))
    }

    /// Takes the one `update_helper` slot of this ten minutes, or says how long is left.
    fn take_update_slot(&self, now: Instant) -> Result<(), Value> {
        let mut asked = self.asked_update.lock().unwrap();
        if let Some(left) = cooldown_left(*asked, now) {
            return Err(error("update_cooldown", &format!("An update was asked for a moment ago. Try again in {left} s.")));
        }
        *asked = Some(now);
        Ok(())
    }

    /// `update_helper`: looks for a newer version now. Returns the action's result, and what to
    /// install once that result has been sent. Only for someone who has a phone registered
    /// here: replacing the program is not for every client that can reach Rex.
    async fn begin_update(&self, who: &str, identity: &str) -> Result<(Value, Option<(String, Asset)>), Value> {
        if !self.store().owns_any(identity) {
            info!("refused an update asked for by {who}: no phone of theirs is registered here");
            return Err(error("refused", concat!("Only someone with a phone registered on this ", crate::beacon_name!(), " can update it.")));
        }
        info!("update asked for by {who}");
        if let Some(version) = self.updater.updating() {
            return Ok((json!({"started": true, "version": version}), None));
        }
        // The app gets one of a few fixed sentences. What exactly went wrong is in the log.
        let failed = |f: crate::update::Fault| error("update_failed", f.problem.sentence());
        if let Some(why) = self.updater.blocker() {
            return Err(failed(why));
        }
        self.take_update_slot(Instant::now())?;
        match self.updater.check().await.map_err(failed)? {
            Plan::UpToDate => Ok((json!({"started": false, "version": VERSION}), None)),
            Plan::Update { version, asset } => Ok((json!({"started": true, "version": version.clone()}), Some((version, asset)))),
        }
    }
}

// MARK: Keep Awake While Agents Work (awake.rs), and how busy the computer is (load.rs)

/// How long Rex may take to say whether the agents that were quiet for long still work.
const QUIET_CHECK: Duration = Duration::from_secs(20);

impl Relay {
    /// Notes what `change` says of the agents, and looks at the hold when that asks for it.
    fn agents_work(&self, change: impl FnOnce(&mut Awake) -> bool) {
        if change(&mut self.awake.lock().unwrap()) {
            self.awake_look.notify_one();
        }
    }

    /// What Rex gave for the agents of a pane when it was asked.
    fn work_read(&self, s: &Server, block: &str, reports: &[StatusReport], newer: &HashSet<String>) {
        if s.is_here() {
            self.agents_work(|a| a.read(&s.key(), block, reports, newer, Moment::now()));
        }
    }

    /// Whether it is switched on. While it is off Rex is asked nothing for it.
    fn keeps_awake(&self) -> bool {
        self.awake.lock().unwrap().by().is_some()
    }

    /// Reads which agents work in every session there is, as `read_session`.
    async fn read_sessions(&self) {
        for s in self.servers.iter().filter(|s| s.is_here()) {
            let sessions: Vec<String> = s.st.lock().unwrap().sessions.keys().cloned().collect();
            for sid in sessions {
                self.read_session(s, &sid).await;
            }
        }
    }

    /// Reads which agents of a session work that Rex told of anew. Its questions are left alone:
    /// they come by their events, as ever.
    async fn read_session(&self, s: &Server, sid: &str) {
        let connection = s.st.lock().unwrap().connection;
        let Ok(view) = s.conn.call("session.view", json!({"session_id": sid})).await else { return };
        let panes: Vec<String> = parse_view(&view).blocks.into_keys().collect();
        {
            let mut st = s.st.lock().unwrap();
            if st.connection != connection || !st.sessions.contains_key(sid) {
                return;
            }
            for b in &panes {
                if !st.closing.contains_key(b) {
                    st.homes.entry(b.clone()).or_insert_with(|| sid.into());
                }
            }
        }
        for b in panes {
            self.read_work(s, sid, &b).await;
        }
    }

    /// Reads which agents of a pane work, and nothing else (`read_pane` reads all there is).
    async fn read_work(&self, s: &Server, sid: &str, block: &str) {
        let (connection, read) = {
            let mut st = s.st.lock().unwrap();
            let read = st.number();
            st.reads.insert(read, (block.into(), HashSet::new()));
            (st.connection, read)
        };
        let answer = agents(s, sid, block).await;
        let newer = {
            let mut st = s.st.lock().unwrap();
            let newer = st.reads.remove(&read);
            if st.connection != connection || st.homes.get(block).is_none_or(|home| home != sid) {
                return;
            }
            newer.map(|(_, records)| records).unwrap_or_default()
        };
        if let Ok(reports) = answer {
            self.work_read(s, block, &reports, &newer);
        }
    }

    /// Looks at the hold whenever something asks for it, and once a minute while an agent works.
    /// Otherwise, and while it is switched off, it waits without a timer.
    async fn awake_watch(self: Arc<Self>) {
        while !self.stopping.load(Ordering::SeqCst) {
            match self.awake_tick().await {
                Some(wait) => drop(tokio::time::timeout(wait, self.awake_look.notified()).await),
                None => self.awake_look.notified().await,
            }
        }
    }

    /// One look: asks Rex about the agents that were quiet for long, reads the power, and takes,
    /// renews or lets go of the hold. Returns when to look again (`Awake::settle`).
    async fn awake_tick(&self) -> Option<Duration> {
        self.awake_check();
        let unread = self.awake.lock().unwrap().take_unread();
        if unread {
            let _ = tokio::time::timeout(QUIET_CHECK, self.read_sessions()).await;
        }
        let quiet = self.awake.lock().unwrap().quiet(Moment::now());
        if !quiet.is_empty() {
            let asks = futures_util::future::join_all(quiet.into_iter().map(|q| async move {
                // Without an answer it does not count: the computer may sleep.
                let works = tokio::time::timeout(QUIET_CHECK, self.still_works(&q)).await.unwrap_or(false);
                self.awake.lock().unwrap().answered(q, works, Moment::now());
            }));
            asks.await;
        }
        let (at, sleeps) = {
            let (mut a, now) = (self.awake.lock().unwrap(), Moment::now());
            if !a.may_hold(now) {
                return None;
            }
            (now, a.sleeps())
        };
        // Both may take a while: a battery that answers late, a program that has to start.
        let sense = self.sense.clone();
        let read = tokio::task::spawn_blocking(move || {
            let supply = sense.supply();
            (supply, if supply == Supply::Mains { sense.hold_awake() } else { None })
        });
        let (supply, new) = read.await.unwrap_or((Supply::Unknown, None));
        // Whoever it is on for may be gone since.
        self.awake_check();
        if self.stopping.load(Ordering::SeqCst) {
            return None;
        }
        let (mut a, now) = (self.awake.lock().unwrap(), Moment::now());
        if a.sleeps() != sleeps {
            // The power may be another since: once more.
            return Some(Duration::ZERO);
        }
        let before = a.holding(now);
        let wait = a.settle(supply, new.map(|hold| (hold, at)), now);
        let holds = a.holding(now);
        if holds != before {
            info!("{}", if holds { "keeping this computer awake: an agent works" } else { "no longer keeping this computer awake" });
        }
        wait
    }

    /// Lets go of the hold when nobody wants it any more: whoever switched it on has no phone left
    /// here, or no agent works.
    fn awake_check(&self) {
        let by = self.awake.lock().unwrap().by().map(String::from);
        let left = by.is_some_and(|by| !self.store().owns_any(&by));
        let (mut a, now) = (self.awake.lock().unwrap(), Moment::now());
        let before = a.holding(now);
        if left {
            info!("keeping this computer awake is off: whoever switched it on has no phone here any more");
            a.nobody();
        }
        if !a.may_hold(now) && before {
            info!("no longer keeping this computer awake");
        }
    }

    /// Whether an agent that said nothing for long still works: its record says so, and the pane
    /// runs something else than its shell.
    async fn still_works(&self, q: &awake::Quiet) -> bool {
        let Some(s) = self.servers.iter().find(|s| s.key() == q.server) else { return false };
        let Some(sid) = s.st.lock().unwrap().homes.get(&q.pane).cloned() else { return false };
        let says = agents(s, &sid, &q.pane).await.is_ok_and(|all| all.iter().any(|rep| rep.record_id == q.record && rep.state == "working"));
        let args = json!({"session_id": sid, "block_id": q.pane, "args": {}});
        says && s.conn.call("com.superlogical.terminal.process", args).await.is_ok_and(|p| awake::runs_something(&p))
    }

    /// `set_keep_awake`: for anyone with a phone registered here. It is one switch for the
    /// computer, whoever turns it, and goes off with the last phone of whoever switched it on.
    async fn set_keep_awake(&self, s: &Server, args: &Value, who: &str, identity: &str) -> Result<Value, Value> {
        let Some(on) = args.bool("on") else { return Err(error("bad_request", "on must be true or false")) };
        let can = !on || self.can_keep_awake().await;
        if !self.store().owns_any(identity) {
            info!("set_keep_awake from {who}: refused, no phone of theirs is registered here");
            return Err(error("not_registered", concat!("Only someone with a phone registered on this ", crate::beacon_name!(), " can change that.")));
        }
        // A server behind an address may be on another computer than this one.
        if !s.is_here() || !can {
            info!("set_keep_awake from {who}: not on this computer");
            return Err(error("not_available", "This computer can't be kept awake."));
        }
        // Who may have switched it on and has no phone here any more doesn't count.
        self.awake_check();
        let saved = {
            let mut a = self.awake.lock().unwrap();
            // On already: it stays with whoever switched it on.
            if on && a.by().is_some() { Ok(()) } else { a.set(on.then_some(identity)) }
        };
        if saved.is_err() {
            info!("set_keep_awake from {who}: it could not be saved");
            return Err(not_saved());
        }
        info!("keeping this computer awake while agents work is {} by {who}", if on { "switched on" } else { "switched off" });
        self.awake_look.notify_one();
        Ok(json!({"on": on}))
    }

    /// Whether this system has a way to stay awake: looked up once.
    async fn can_keep_awake(&self) -> bool {
        let look = || {
            let sense = self.sense.clone();
            async { tokio::task::spawn_blocking(move || sense.can_hold_awake()).await.unwrap_or(false) }
        };
        *self.awake_can.get_or_init(look).await
    }

    /// `helper_status.keep_awake`.
    async fn keep_awake(&self) -> Value {
        let can = self.can_keep_awake().await;
        let (mut a, now) = (self.awake.lock().unwrap(), Moment::now());
        json!({"can": can && !a.failed(now), "on": a.by().is_some(), "holding": a.holding(now), "why": a.why(now).as_str()})
    }

    /// Whether this computer is short of processor or memory now. None: that can't be told, also
    /// not with a second reading.
    async fn busy(&self) -> Option<bool> {
        for wait in [None, Some(load::SPAN)] {
            if let Some(wait) = wait {
                tokio::time::sleep(wait).await;
            }
            let sense = self.sense.clone();
            let (sample, at) = tokio::task::spawn_blocking(move || (sense.load(), Instant::now())).await.ok()?;
            if let load::Reading::Is(busy) = self.meter.lock().unwrap().read(sample, at) {
                return busy;
            }
        }
        None
    }
}

// MARK: Desk presence (desk.rs, hold.rs, idle.rs, presence.rs)

impl Relay {
    /// Someone is at this computer, as the readings say now. Logs when that changes, without
    /// naming anything.
    fn desk_present(&self) -> bool {
        let reading = self.sense.read();
        let mut desk = self.desk.lock().unwrap();
        match desk.observe(&reading, self.away_after) {
            Some(Edge::Arrived) => info!("desk present"),
            Some(Edge::Left(why)) => info!("desk away ({why})"),
            None => {}
        }
        debug!("desk: {reading:?}");
        desk.present()
    }

    /// Someone is at this computer, at a Rex desktop app among `clients` (the app clients of
    /// one server) that runs here for this user.
    fn desk_here(&self, clients: &[ClientSnapshot]) -> bool {
        let present = self.desk_present();
        let uid = crate::platform::user_id();
        let app_here = clients.iter().any(|c| is_local_desktop_app(c, uid, &|pid| self.sense.process(pid)));
        debug!("desk: a desktop app here shows this server: {app_here}");
        present && app_here
    }

    /// Whether a desk shows server `s` now. A server that can't be asked shows none.
    async fn here(&self, s: &Server) -> bool {
        #[cfg(test)]
        if let Some(shown) = *self.shown_in_test.lock().unwrap() {
            return shown;
        }
        match app_clients(s).await {
            Ok(clients) => self.desk_here(&clients),
            Err(_) => false,
        }
    }

    /// The live in-front claims of every server at dispatch time. A claim of a client the list
    /// shows as lost is removed.
    fn claims(&self, clients: &[ClientSnapshot]) -> HashMap<String, Moment> {
        let lost: HashSet<&str> = clients.iter().filter(|c| c.connection_state.as_deref() == Some("lost")).map(|c| c.client_id.as_str()).collect();
        let mut all = HashMap::new();
        for s in &self.servers {
            let mut st = s.st.lock().unwrap();
            st.claims.retain(|id, _| !lost.contains(id.as_str()));
            all.extend(st.claims.iter().map(|(k, v)| (k.clone(), *v)));
        }
        all
    }

    /// One push to every phone that should get it. A paused phone gets none, and neither does
    /// one whose app is in front (a live claim among `clients`). Each phone's push goes
    /// through the rules of hold.rs (`here`: someone is at this computer's desk, which shows
    /// the event's server); one that is sent and may be held names the desks among
    /// `on_server` (the event server's clients) for the gateway to hold it for.
    #[allow(clippy::too_many_arguments)]
    async fn deliver(self: &Arc<Self>, intent: &PushIntent, msg: &PushMessage, mut devices: Vec<Device>, clients: &[ClientSnapshot], on_server: &[ClientSnapshot], here: bool, at: Moment) {
        let msg = msg.clone().stacked();
        let claims = self.claims(clients);
        if intent.category == PushCategory::Done {
            // The others don't wait for what Rex is asked for these.
            devices.sort_by_key(|d| d.push_version >= FINISH_REPLIES);
        }
        for d in devices {
            let who = d.who();
            if d.paused {
                debug!("skip {who}: paused");
                continue;
            }
            if is_app_claimed(&d, clients, &claims, at) {
                info!("skip {who}: {APP} is open");
                // The phone may have lost its network without anyone knowing yet. Once the app
                // is not in front any more, a question that still waits goes.
                self.keep(&d, intent, false, at);
                continue;
            }
            let (intent, waits) = &self.known(intent);
            // An app that can't answer a finish gets it as it always did.
            if !waits && (intent.category == PushCategory::Blocked || d.push_version >= FINISH_REPLIES) {
                info!("no {} to {who}: the agent no longer waits with it", msg.category.as_str());
                continue;
            }
            let verdict = self.holds.lock().unwrap().decide(&d.device_id, intent, here, at);
            match verdict {
                Verdict::Send(kind, collapse) => {
                    let mut m = msg.clone();
                    if collapse.is_some() {
                        m.collapse_id = collapse;
                    }
                    self.send_one(&d, intent, &m, kind, on_server, at).await;
                }
                Verdict::Park => {
                    info!("holding {} for {who}: at the desk", msg.category.as_str());
                    self.hold_watch();
                }
                Verdict::Updated => info!("holding {} for {who}: new words, the same wait", msg.category.as_str()),
                Verdict::Drop(why) => info!("no {} to {who}: {why}", msg.category.as_str()),
            }
        }
    }

    /// `hold_if_desk` for one phone and a send of `kind`: the desks among `on_server` under the
    /// phone's presence key. None for a send that may not be held, a phone without a key, or a
    /// server no desk shows.
    fn hold_for(d: &Device, kind: SendKind, on_server: &[ClientSnapshot]) -> Option<Vec<String>> {
        if !kind.may_hold() {
            return None;
        }
        let key = PresenceKey::parse(d.presence_key.as_deref()?)?;
        let tags = hold_tags(&key, on_server);
        (!tags.is_empty()).then_some(tags)
    }

    /// Keeps a question that could not go to this phone now, if its agent still waits with it.
    /// Any other push is not kept. False: there is no room for it.
    fn keep(self: &Arc<Self>, d: &Device, intent: &PushIntent, maybe: bool, at: Moment) -> bool {
        if intent.category != PushCategory::Blocked {
            return true;
        }
        // The answer may have come while the push was under way, or the server got its name.
        let (intent, waits) = self.known(intent);
        if !waits {
            return true;
        }
        let kept = self.holds.lock().unwrap().park_later(&d.device_id, &intent, maybe, at);
        if kept {
            info!("holding blocked for {}: it goes later if the agent still waits", d.who());
            self.hold_watch();
        } else {
            info!("can't hold blocked for {}: too many questions held", d.who());
        }
        kept
    }

    /// The one check of a question right before it leaves, whatever sends it: Rex is asked for the
    /// pane's agents in the session the pane is in now. True: this very question waits, and `m`
    /// names that session and the report Rex has. False: it doesn't, or its pane is in no session.
    /// None: that can't be told now (no connection, no answer, a pane between two sessions).
    ///
    /// The same for a finish the phone can answer. True: the agent did not go on, and `m` names the
    /// report only when Rex has the very one the push shows.
    async fn still_waits(self: &Arc<Self>, intent: &PushIntent, m: &mut PushMessage) -> Option<bool> {
        #[cfg(test)]
        if self.no_rex_in_test {
            let (asked, waits) = self.known(intent);
            m.wait = Wait::of(&asked);
            return Some(waits);
        }
        let s = self.server_of(&intent.block)?;
        let home = |b: &BlockRef| s.st.lock().unwrap().homes.get(&b.block_id).cloned();
        let mut surveyed = false;
        loop {
            let (before, waits) = self.known(intent);
            if !waits {
                return Some(false);
            }
            let b = &before.block;
            let Some(sid) = home(b) else {
                if surveyed || self.find(&s, b, None).await.is_none() {
                    return None;
                }
                surveyed = true;
                continue;
            };
            if m.session_id != sid {
                let there = PushMessage::compose(&before, &context(&s, b).await).stacked();
                *m = PushMessage { sound: m.sound, collapse_id: m.collapse_id.take(), hold_if_desk: m.hold_if_desk.take(), ..there };
            }
            let answer = agents(&s, &sid, &b.block_id).await;
            let (mut asked, waits) = self.known(intent);
            if !waits {
                return Some(false);
            }
            if home(b).as_ref() != Some(&sid) {
                continue; // It moved or closed meanwhile.
            }
            let reports = match answer {
                Ok(reports) => reports,
                Err(e) if e.is_missing() && !surveyed => {
                    s.st.lock().unwrap().homes.remove(&b.block_id);
                    continue;
                }
                Err(_) => return None,
            };
            if asked.category == PushCategory::Done {
                // Another agent of the pane waits, heard of or not: its question keeps its place.
                if reports.iter().any(|rep| rep.question().is_some()) {
                    return Some(false);
                }
                let rep = reports.iter().find(|rep| Some(&rep.record_id) == asked.record_id.as_ref());
                if rep.is_some_and(|rep| Some(&rep.state) != asked.state.as_ref()) {
                    return Some(false);
                }
                let exact = rep.is_some_and(|rep| rep.words() == asked.words() && rep.fp == asked.fp && rep.at == asked.at);
                m.wait = Wait::of(&asked).filter(|_| exact);
                return Some(true);
            }
            let same = |rep: &StatusReport| rep.question().is_some() && Some(&rep.record_id) == asked.record_id.as_ref() && rep.words() == asked.words();
            let Some(rep) = reports.into_iter().find(same) else { return Some(false) };
            // Read back after a restart, and its record was not read since: with another
            // fingerprint it may be a new question, which goes by itself once it was (`read_pane`).
            if asked.fp.is_some() && asked.fp != rep.fp && !self.policy.lock().unwrap().knows(&asked.block, &rep.record_id) {
                return None;
            }
            // An event that came meanwhile says more than an answer that may be older.
            if asked.at == before.at && asked.fp == before.fp {
                (asked.fp, asked.at) = (rep.fp, rep.at);
            }
            m.wait = self.names_wait(&s, &asked);
            return Some(true);
        }
    }

    /// `still_waits` for a question that is not held: one that can't be told of now is held from
    /// here on (`keep`). While there is no room for it, Rex is asked again, for `KEEP` at most.
    async fn waits_or_kept(self: &Arc<Self>, d: &Device, intent: &PushIntent, m: &mut PushMessage, at: Moment) -> Option<bool> {
        for n in 1.. {
            let waits = self.still_waits(intent, m).await;
            if waits.is_some() || self.keep(d, intent, false, at) || at.elapsed_to(&Moment::now()) > KEEP {
                return waits;
            }
            tokio::time::sleep(ask_again_after(n)).await;
        }
        None
    }

    /// Whether a finish may go to a phone that can answer it: `still_waits`, for `FINISH_CHECK` at
    /// most. When Rex can't tell, it goes without the offer, as to an older app.
    async fn still_finished(self: &Arc<Self>, d: &Device, intent: &PushIntent, m: &mut PushMessage) -> bool {
        let stands = match tokio::time::timeout(FINISH_CHECK, self.still_waits(intent, m)).await.ok().flatten() {
            Some(stands) => stands,
            None => {
                m.wait = None;
                self.known(intent).1
            }
        };
        if !stands {
            info!("no {} to {}: the agent went on", m.category.as_str(), d.who());
        }
        stands
    }

    /// The last step of every push, a test's too. Whether the phone wants names and words in it,
    /// whether it may still answer the request it is about, and with buttons, is read here for each single request, from
    /// its registration as it is then. Without one that has this secret nothing is sent.
    /// Here too the server gets the name this phone has for it: everything before goes by Beacon's own. It
    /// is found by where the push came from, since a server's name can become another one's.
    async fn hand_over(&self, m: &PushMessage, d: &Device) -> SendResult {
        let at = if m.at.is_empty() { self.server_named(&m.server).map(|s| s.at()) } else { Some(m.at.clone()) };
        let last = || {
            let store = self.store();
            let now = store.get(&d.device_id).filter(|now| now.push_secret == d.push_secret)?;
            let choices = &self.agents.choices;
            let answers = if m.root.is_some() {
                self.takes_root(now, m)
            } else {
                m.ask.as_ref().is_some_and(|ask| self.may_be_asked(now, choices.is_hooks(&ask.id)) && choices.choice(&ask.id).is_some())
            };
            let buttons = now.push_version >= SHOWS_WHOLE && m.ask.as_ref().is_some_and(|ask| choices.is_alone(&ask.id));
            Some(Gets { private: store.is_private(&now.device_id, &now.owner), answers, buttons, known_as: at.as_ref().and_then(|at| now.known_as.get(at)).cloned() })
        };
        self.sender.send(m, d, &last).await
    }

    /// A push that goes now or not at all, through the phone's allowance: nothing is held, and
    /// nothing is sent again. Whether the phone gets it.
    async fn send_now(&self, d: &Device, m: &PushMessage) -> bool {
        let t = now();
        if !self.limiter.lock().unwrap().allow(&d.device_id, t) {
            return false;
        }
        let result = self.hand_over(m, d).await;
        self.settle(d, &result, t);
        let sent = matches!(result, SendResult::Sent(_));
        if !sent {
            self.limiter.lock().unwrap().refund(&d.device_id);
        }
        sent
    }

    /// One push to one phone at `at`, through the rate limiter. This is the one place a push for
    /// a pane goes out from, so a question is checked with Rex here (`still_waits`): one that
    /// can't be is held, and one that waits no more is dropped. None then. A finish that would
    /// offer an answer is checked too (`still_finished`), but never held. A fresh question that
    /// does not get through is kept (`keep`), and the phone's held ones wait (`Holds::failed`). When the gateway takes it, the
    /// phone shows it and a question of that pane is no longer held. When the gateway holds it
    /// for a desk elsewhere (`202`), a question waits (`Holds::park_remote`) and anything else
    /// is dropped, as at a desk here; the rate limit's token is given back, since nothing
    /// reached the phone.
    async fn send_one(self: &Arc<Self>, d: &Device, intent: &PushIntent, m: &PushMessage, kind: SendKind, on_server: &[ClientSnapshot], at: Moment) -> Option<SendResult> {
        let who = d.who();
        let t = at.wall;
        let fresh = kind == SendKind::Fresh;
        let question = intent.category == PushCategory::Blocked;
        let going = question.then(|| Going::start(self, d, intent));
        if matches!(going, Some(None)) {
            debug!("no second blocked to {who}: it is on its way");
            return None;
        }
        // Another look may have sent it just before.
        if question && !fresh && !self.holds.lock().unwrap().parked().iter().any(|p| p.device_id == d.device_id && p.intent.same(intent)) {
            return None;
        }
        if fresh && intent.category == PushCategory::Blocked && self.holds.lock().unwrap().limited(&d.device_id, Moment::now()) {
            self.keep(d, intent, false, at);
            return Some(SendResult::Limited("an allowance is used up".into(), None));
        }
        let mut m = m.clone();
        // A finish this phone can answer.
        if intent.category == PushCategory::Done && m.for_version(d.push_version).wait.is_some() && !self.still_finished(d, intent, &mut m).await {
            return None;
        }
        if question {
            let waits = if fresh { self.waits_or_kept(d, intent, &mut m, at).await } else { self.still_waits(intent, &mut m).await };
            match waits {
                Some(true) => {}
                Some(false) => {
                    let over = self.retold(intent);
                    self.holds.lock().unwrap().refused(&d.device_id, &over);
                    info!("no blocked to {who}: the agent no longer waits with it");
                    return None;
                }
                None => {
                    debug!("no blocked to {who} yet: its pane can't be asked about");
                    return None;
                }
            }
        }
        if question {
            self.offer(d, intent, &mut m).await;
        }
        if !self.limiter.lock().unwrap().allow(&d.device_id, t) {
            info!("skip {who}: rate limited");
            let token = 60.0 / self.limiter.lock().unwrap().per_minute.max(0.1);
            self.holds.lock().unwrap().failed(&d.device_id, Moment::now(), Some(token), true, 0.0);
            if fresh {
                self.keep(d, intent, false, at);
            }
            return Some(SendResult::Limited("rate limited here".into(), None));
        }
        if !kind.may_hold() {
            info!("push {} to {who}: {}", m.category.as_str(), kind.as_str());
        }
        m.hold_if_desk = Self::hold_for(d, kind, on_server);
        let mut result = self.hand_over(&m, d).await;
        if result == SendResult::Unnamed {
            if !self.still_finished(d, intent, &mut m).await {
                self.limiter.lock().unwrap().refund(&d.device_id);
                return None;
            }
            m.wait = None;
            result = self.hand_over(&m, d).await;
        }
        // Meanwhile the server may have got its name, and the question another report.
        let intent = &self.retold(intent);
        self.settle(d, &result, t);
        match &result {
            SendResult::Unregistered => {
                self.limiter.lock().unwrap().refund(&d.device_id);
                return None;
            }
            SendResult::Sent(_) | SendResult::Held(_) => self.holds.lock().unwrap().reached(&d.device_id, Moment::now()),
            SendResult::Lost(_) | SendResult::Limited(..) => {
                let (maybe, after, limited) = match &result {
                    SendResult::Lost(l) => (l.maybe, l.after, false),
                    SendResult::Limited(_, after) => (false, *after, true),
                    _ => unreachable!("matched above"),
                };
                self.holds.lock().unwrap().failed(&d.device_id, Moment::now(), after.map(f64::from), limited, spread());
                if fresh {
                    self.keep(d, intent, maybe, at);
                } else if maybe {
                    self.holds.lock().unwrap().maybe_sent(&d.device_id, intent);
                }
                return Some(result);
            }
            // Nothing more for a phone whose secret the gateway does not know.
            SendResult::Unauthorized | SendResult::Gone(_) => self.holds.lock().unwrap().keep_devices(|id| id != d.device_id),
            SendResult::Failed(_) | SendResult::Unnamed => self.holds.lock().unwrap().refused(&d.device_id, intent),
        }
        if let SendResult::Held(_) = result {
            self.limiter.lock().unwrap().refund(&d.device_id);
            if intent.category != PushCategory::Blocked {
                info!("no {} to {who}: at a desk elsewhere", m.category.as_str());
                return Some(result);
            }
            if self.holds.lock().unwrap().park_remote(&d.device_id, intent, at) {
                if kind == SendKind::Probe {
                    debug!("still holding blocked for {who}: at a desk elsewhere");
                } else {
                    info!("holding blocked for {who}: at a desk elsewhere");
                }
                self.hold_watch();
                return Some(result);
            }
            // No more may be held: it goes now, and nowhere may hold it.
            info!("push blocked to {who}: too many questions held");
            if self.waits_or_kept(d, intent, &mut m, at).await != Some(true) {
                return Some(result);
            }
            m.hold_if_desk = None;
            result = self.hand_over(&m, d).await;
            self.settle(d, &result, t);
        }
        if matches!(result, SendResult::Sent(_)) {
            if kind == SendKind::Probe {
                info!("push blocked to {who}: {}", kind.as_str());
            }
            let went = self.renamed(intent.clone());
            self.holds.lock().unwrap().sent(&d.device_id, &went, m.collapse_id.as_deref(), t);
        }
        Some(result)
    }

    /// Starts the look at the desk every `POLL`, unless it runs. It ends when nothing is held.
    /// Whether it runs is decided under one lock, here and where it ends (`hold_watch_ends`),
    /// so a question held just as the last look found nothing either keeps it going or starts
    /// a new one.
    fn hold_watch(self: &Arc<Self>) {
        {
            let mut running = self.hold_running.lock().unwrap();
            if *running {
                return;
            }
            *running = true;
        }
        let relay = self.clone();
        tokio::spawn(async move {
            loop {
                let poll = *relay.hold_poll.lock().unwrap();
                // Sooner when a phone's wait after a failed push ends sooner.
                let next = relay.holds.lock().unwrap().next_try(Moment::now()).map(|s| Duration::from_secs_f64(s + 0.05));
                let _ = tokio::time::timeout(next.map_or(poll, |n| n.min(poll)), relay.look.notified()).await;
                if relay.stopping.load(Ordering::SeqCst) {
                    *relay.hold_running.lock().unwrap() = false;
                    break;
                }
                if !relay.release(None).await && relay.hold_watch_ends() {
                    break;
                }
            }
        });
    }

    /// At start: questions held before a restart (parked.json) are watched from now, whether
    /// or not Rex is back.
    fn watch_restored(self: &Arc<Self>) {
        if !self.holds.lock().unwrap().parked().is_empty() {
            self.hold_watch();
        }
    }

    /// The last look found nothing held: the watch ends, unless a question was held since.
    fn hold_watch_ends(&self) -> bool {
        let mut running = self.hold_running.lock().unwrap();
        if !self.holds.lock().unwrap().parked().is_empty() {
            return false;
        }
        *running = false;
        true
    }

    /// Sends the held questions that are due: with `force`, all of them, for that reason
    /// (sleep); else those held the cap and those whose desk here went away, and then asks the
    /// gateway again about those it holds for a desk elsewhere (`probe_held`). One that could
    /// not be sent stays held and is tried at the next look. Returns whether anything is still
    /// held.
    async fn release(self: &Arc<Self>, force: Option<SendKind>) -> bool {
        {
            // A phone that was unregistered or paused meanwhile is sent nothing.
            let store = self.store();
            self.holds.lock().unwrap().keep_devices(|id| store.get(id).is_some_and(|d| !d.paused));
        }
        let old = self.holds.lock().unwrap().expire(Moment::now());
        if old > 0 {
            info!("no longer holding {old} question(s): asked too long ago");
        }
        let held: Vec<Parked> = self.holds.lock().unwrap().parked().to_vec();
        if held.is_empty() {
            return false;
        }
        let due = match force {
            Some(kind) => held.into_iter().map(|p| (p, kind)).collect(),
            None => {
                let mut away: HashSet<String> = HashSet::new();
                let places: HashMap<(&str, &str), &BlockRef> = held.iter().filter(|p| !p.remote).map(|p| &p.intent.block).map(|b| ((b.server.as_str(), b.at.as_str()), b)).collect();
                for b in places.into_values() {
                    let shown = match self.server_of(b) {
                        Some(s) => self.here(&s).await,
                        None => false,
                    };
                    if !shown {
                        away.insert(b.server.clone());
                    }
                }
                self.holds.lock().unwrap().due(Moment::now(), |server| away.contains(server))
            }
        };
        let clients = self.presence_snapshot().await;
        self.send_held(due, &clients).await;
        if force.is_none() {
            self.probe_held(&clients).await;
        }
        // Sleep waits also for those another look sends.
        while force.is_some() && !self.going.lock().unwrap().is_empty() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        !self.holds.lock().unwrap().parked().is_empty()
    }

    /// Sends held questions, each composed afresh with its pane's names, so that nowhere may
    /// hold them. A phone whose app is in front now (a live claim among `clients`) shows the
    /// question itself: it stays held, and goes out once the app has left the front, if it
    /// still waits then.
    async fn send_held(self: &Arc<Self>, due: Vec<(Parked, SendKind)>, clients: &[ClientSnapshot]) {
        let claims = self.claims(clients);
        let at = Moment::now();
        for (p, kind) in due {
            let Some(d) = self.store().get(&p.device_id).cloned() else { continue };
            // After one push that did not get through, the phone's others wait with it.
            if self.holds.lock().unwrap().waits(&d.device_id, Moment::now()).is_some() {
                continue;
            }
            let server = self.server_of(&p.intent.block);
            if is_app_claimed(&d, clients, &claims, at) {
                debug!("still holding for {}: {APP} is open", d.who());
                continue;
            }
            let (ctx, on_server) = match server {
                Some(s) if kind.may_hold() => (context(&s, &p.intent.block).await, app_clients(&s).await.unwrap_or_default()),
                Some(s) => (context(&s, &p.intent.block).await, vec![]),
                None => (BlockContext::default(), vec![]),
            };
            // An answer that came while the others went out took it off the list.
            let Some(p) = self.holds.lock().unwrap().held(&p) else { continue };
            let m = again(&p, &ctx);
            self.send_one(&d, &p.intent, &m, kind, &on_server, at).await;
        }
    }

    /// Asks the gateway again about the questions it holds for a desk elsewhere: per phone and
    /// server, one each `presence::PROBE_EVERY`, the push itself with `hold_if_desk` once more.
    /// Held again, it waits on (its cap still counts from when it was first held); sent, nobody
    /// is at that desk now, and the phone's other questions of that server go too.
    async fn probe_held(self: &Arc<Self>, clients: &[ClientSnapshot]) {
        let probes = self.holds.lock().unwrap().probes(Moment::now());
        if probes.is_empty() {
            return;
        }
        let claims = self.claims(clients);
        for p in probes {
            let at = Moment::now();
            let server = p.intent.block.server.clone();
            self.holds.lock().unwrap().asked(&p.device_id, &server, at);
            let Some(d) = self.store().get(&p.device_id).cloned() else { continue };
            if self.holds.lock().unwrap().waits(&d.device_id, at).is_some() {
                continue;
            }
            if is_app_claimed(&d, clients, &claims, at) {
                debug!("still holding for {}: {APP} is open", d.who());
                continue;
            }
            let asked_on = self.server_of(&p.intent.block);
            let on_server = match &asked_on {
                Some(s) => app_clients(s).await.unwrap_or_default(),
                None => vec![],
            };
            // The oldest that may go asks for all of them: one whose pane can't be read stays
            // held and does not keep the others waiting.
            let others = self.holds.lock().unwrap().remote_of(&p.device_id, &server);
            for q in std::iter::once(p.clone()).chain(others.into_iter().filter(|q| !q.intent.same(&p.intent))) {
                let ctx = match &asked_on {
                    Some(s) => context(s, &q.intent.block).await,
                    None => BlockContext::default(),
                };
                let Some(q) = self.holds.lock().unwrap().held(&q) else { continue };
                let Some(result) = self.send_one(&d, &q.intent, &again(&q, &ctx), SendKind::Probe, &on_server, at).await else { continue };
                if let SendResult::Sent(_) = result {
                    let rest = self.holds.lock().unwrap().remote_of(&p.device_id, &server);
                    self.send_held(rest.into_iter().map(|q| (q, SendKind::Away)).collect(), clients).await;
                }
                break;
            }
        }
    }

    /// A desktop notification (OSC 9 / 777) is pushed unless it is an OSC 9;4 progress report
    /// an older Rex passed on, or its pane has an OSC 7501 record now or lost one
    /// `desk::NOTICE_MEMORY` ago at most: that agent alerts through its status already. Rex is
    /// asked after `desk::NOTICE_WAIT`, so a status that follows the notice counts. A pane that
    /// runs an agent but reports no status, and a pane Rex can't tell about, push as before.
    async fn notice_worth_a_push(&self, s: &Server, intent: &PushIntent) -> bool {
        if intent.text.as_deref().is_some_and(|t| t.starts_with("4;")) {
            debug!("no push: a progress report, not a notification");
            return false;
        }
        tokio::time::sleep(NOTICE_WAIT).await;
        // A pane that moved is asked about where it is now.
        let b = self.renamed(intent.clone()).block;
        let recent = s.st.lock().unwrap().status_removed_at.get(&b.block_id).is_some_and(|at| crate::desk::mono() - at < NOTICE_MEMORY);
        let has_status = recent || {
            let args = json!({"session_id": b.session_id, "block_id": b.block_id, "args": {}});
            s.conn.call("com.superlogical.terminal.program_status", args).await.is_ok_and(|r| !r.arr("records").is_empty())
        };
        if has_status {
            info!("no push: a notification from a pane that alerts through its status");
        }
        !has_status
    }

    /// The server a pane is on. None: Beacon isn't connected to one there, or can't tell which it is.
    fn server_of(&self, b: &BlockRef) -> Option<Arc<Server>> {
        if b.at.is_empty() {
            return self.server_named(&b.server);
        }
        self.servers.iter().find(|s| s.at() == b.at).cloned()
    }

    /// The one server that has this name or had it, for a question held by a version that kept no more of
    /// its server (`BlockRef::at`). None when two could be meant.
    fn server_named(&self, name: &str) -> Option<Arc<Server>> {
        let mut meant = self.servers.iter().filter(|s| {
            let st = s.st.lock().unwrap();
            st.name == name || st.old_names.iter().any(|n| n == name)
        });
        meant.next().filter(|_| meant.next().is_none()).cloned()
    }

    /// The intent with its server's name and its pane's session as they are now.
    fn renamed(&self, mut i: PushIntent) -> PushIntent {
        if let Some(s) = self.server_of(&i.block) {
            let st = s.st.lock().unwrap();
            i.block.server = st.name.clone();
            if let Some(home) = st.homes.get(&i.block.block_id) {
                i.block.session_id = home.clone();
            }
        }
        i
    }

    /// A push as it is sent or kept now: under its server's name, and a question with the newest
    /// report of its wait.
    fn retold(&self, i: &PushIntent) -> PushIntent {
        self.known(i).0
    }

    /// `retold`, and whether the agent still waits with it as far as Beacon heard
    /// (`PushPolicy::waits`), or is still finished. True for a notice.
    fn known(&self, i: &PushIntent) -> (PushIntent, bool) {
        let policy = self.policy.lock().unwrap();
        let mut i = self.renamed(i.clone());
        policy.retell(&mut i);
        let waits = i.category == PushCategory::Notice || policy.waits(&i);
        (i, waits)
    }

    /// What an event says about held questions: an agent that left `blocked` (working, idle,
    /// done, error), records removed, a pane closed. None of it waits any more.
    fn unhold(&self, e: &RelayEvent) {
        let mut holds = self.holds.lock().unwrap();
        let gone = match e {
            RelayEvent::Status(b, rep) if rep.state != "blocked" => holds.moved_on(b, Some(&rep.record_id)),
            RelayEvent::StatusRemoved(b, ids) => holds.records_gone(b, ids),
            RelayEvent::BlockClosed(b) => {
                holds.closed(b);
                0
            }
            _ => 0,
        };
        if gone > 0 {
            info!("no longer holding {gone} question(s): the agent moved on");
        }
    }

    /// Watches the computer's sleep and wake, once. On "will sleep" the desk is away: what is
    /// held goes out, and this computer's leases are removed, before sleep is allowed,
    /// `SLEEP_GRACE` at most. On wake the desk is looked at again. The computer is no longer kept
    /// awake from either on, until the power was read again.
    fn watch_power(self: &Arc<Self>) {
        if self.power_watched.swap(true, Ordering::SeqCst) {
            return;
        }
        let Some(mut events) = self.sense.watch_power() else { return };
        let relay = Arc::downgrade(self);
        tokio::spawn(async move {
            while let Some(event) = events.recv().await {
                let Some(r) = relay.upgrade() else { break };
                match event {
                    Power::WillSleep(done) => {
                        r.awake.lock().unwrap().slept();
                        if let Some(Edge::Left(why)) = r.desk.lock().unwrap().will_sleep() {
                            info!("desk away ({why})");
                        }
                        // A release cut off here, after the gateway took a push but before
                        // `sent` unparked it, sends that question again after wake. The copy has
                        // the same collapse id, so it replaces the first on the phone: a
                        // duplicate request, not a duplicate notification. A removal cut off
                        // is sent again at the next look after wake, and the lease ends within
                        // `presence::LEASE_TTL` anyway.
                        let _ = tokio::time::timeout(SLEEP_GRACE, async { tokio::join!(r.release(Some(SendKind::Away)), r.lease_tick(true)) }).await;
                        let _ = done.try_send(());
                    }
                    Power::PoweredOn => {
                        // A hold that was taken since is of no use either: the plug may be out.
                        r.awake.lock().unwrap().slept();
                        r.awake_look.notify_one();
                        r.desk.lock().unwrap().powered_on();
                        if !r.holds.lock().unwrap().parked().is_empty() {
                            r.hold_watch();
                        }
                    }
                }
            }
        });
    }

    /// Starts the look for leases every `POLL`, once. It costs nothing while no phone has a
    /// presence key, and reads the computer only while a Rex desktop app runs here.
    fn lease_watch(self: &Arc<Self>) {
        if self.lease_running.swap(true, Ordering::SeqCst) {
            return;
        }
        let relay = Arc::downgrade(self);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(POLL).await;
                let Some(r) = relay.upgrade() else { break };
                if r.stopping.load(Ordering::SeqCst) {
                    break;
                }
                r.lease_tick(false).await;
            }
        });
    }

    /// The desks of this computer: the labels of the Rex desktop apps that run here for this
    /// user, on any server watched, while someone is at the computer. None while nobody is, it
    /// sleeps, or no such app runs (then the computer is not even read).
    async fn desk_labels(&self) -> Vec<String> {
        let uid = crate::platform::user_id();
        let mut labels: Vec<String> = vec![];
        #[cfg(test)]
        if let Some(l) = self.labels_in_test.lock().unwrap().clone() {
            labels = l;
        }
        for s in &self.servers {
            if !s.conn.is_connected() {
                continue;
            }
            let Ok(clients) = app_clients(s).await else { continue };
            for c in clients {
                if shows_desk(&c) && is_local_desktop_app(&c, uid, &|pid| self.sense.process(pid)) {
                    labels.extend(c.label.clone());
                }
            }
        }
        labels.sort();
        labels.dedup();
        if labels.is_empty() || !self.desk_present() {
            return vec![];
        }
        labels
    }

    /// Writes this computer's desk leases at each phone's gateway, renews them, and removes
    /// those of a desk nobody is at any more (`presence::Leases`). `away`: nobody is here, whatever
    /// the readings say (the computer goes to sleep). The requests go out together, so the 3 s
    /// before sleep cover every phone.
    async fn lease_tick(&self, away: bool) {
        let devices: Vec<Device> = self.store().devices.clone();
        let tracked = self.leases.lock().unwrap().phones();
        let keyed = devices.iter().any(|d| d.presence_key.is_some());
        if !keyed && tracked.is_empty() {
            return;
        }
        let labels = if away || !keyed { vec![] } else { self.desk_labels().await };
        let t = now();
        let mut puts = vec![];
        {
            let mut leases = self.leases.lock().unwrap();
            for id in tracked.iter().filter(|id| !devices.iter().any(|d| &d.device_id == *id)) {
                leases.forget(id);
            }
            for d in &devices {
                let want: Vec<String> = match d.presence_key.as_deref().and_then(PresenceKey::parse) {
                    Some(key) => labels.iter().map(|l| key.tag(l)).collect(),
                    None => vec![],
                };
                if want.is_empty() && !tracked.contains(&d.device_id) {
                    continue;
                }
                for p in leases.plan(&d.device_id, &want, t) {
                    let held = leases.holds(&d.device_id, &p.tag);
                    puts.push((p, d.clone(), held));
                }
            }
        }
        let sends = puts.into_iter().map(|(p, d, held)| async move {
            let answer = self.sender.lease(&d, &p.tag, p.ttl).await;
            (p, d, held, answer)
        });
        for (p, d, held, answer) in futures_util::future::join_all(sends).await {
            let who = d.who();
            match &answer {
                LeaseAnswer::Stored if p.ttl == 0 => info!("desk lease for {who}: removed"),
                LeaseAnswer::Stored if !held => info!("desk lease for {who}: present"),
                LeaseAnswer::Stored => debug!("desk lease for {who}: renewed"),
                LeaseAnswer::NotStored => {
                    info!("the gateway takes no desk lease for {who}: it doesn't count this computer as the phone owner's; none until the phone registers again")
                }
                LeaseAnswer::Absent => info!("the gateway of {who} has no desk presence; asking again in a day"),
                LeaseAnswer::Limited(wait) => info!("desk lease for {who}: rate limited, waiting {wait:.0} s"),
                LeaseAnswer::Unauthorized => self.settle(&d, &SendResult::Unauthorized, t),
                LeaseAnswer::Gone(why) => self.settle(&d, &SendResult::Gone(why.clone()), t),
                LeaseAnswer::Retry(why) => debug!("desk lease for {who} not written, tried again at the next look: {why}"),
            }
            self.leases.lock().unwrap().answer(&p, &answer, now());
        }
    }
}

async fn app_clients(s: &Server) -> Result<Vec<ClientSnapshot>, rex::RexError> {
    let r = s.conn.call("client.list", json!({"kinds": ["app"]})).await?;
    Ok(r.arr("clients").into_iter().filter_map(ClientSnapshot::parse).collect())
}

/// What the agents of a pane in session `sid` report now.
async fn agents(s: &Server, sid: &str, block: &str) -> Result<Vec<StatusReport>, rex::RexError> {
    let r = s.conn.call("com.superlogical.terminal.program_status", json!({"session_id": sid, "block_id": block, "args": {}})).await?;
    Ok(r.arr("records").into_iter().filter_map(|rec| StatusReport::from_event(&json!({"id": rec.str("id").unwrap_or(""), "record": rec}))).collect())
}

async fn context(s: &Server, r: &BlockRef) -> BlockContext {
    let sid = &r.session_id;
    let stale = {
        let st = s.st.lock().unwrap();
        match st.views.get(sid) {
            None => true,
            Some(v) => v.revision < st.latest_revision.get(sid).copied().unwrap_or(0),
        }
    };
    if stale {
        if let Ok(v) = s.conn.call("session.view", json!({"session_id": sid})).await {
            let mut st = s.st.lock().unwrap();
            st.views.insert(sid.clone(), parse_view(&v));
            if let Some(l) = v.str("label") {
                st.sessions.insert(sid.clone(), l.into());
            }
        }
    }
    let st = s.st.lock().unwrap();
    let mut c = st.views.get(sid).and_then(|v| v.blocks.get(&r.block_id)).cloned().unwrap_or_default();
    c.session_label = st.sessions.get(sid).filter(|l| !l.is_empty()).cloned();
    c
}

fn parse_view(v: &Value) -> SessionView {
    let mut blocks = HashMap::new();
    for w in v.arr("windows") {
        for layer in w.arr("layers") {
            for b in layer.arr("blocks") {
                let Some(id) = b.str("block_id") else { continue };
                blocks.insert(
                    id.to_string(),
                    BlockContext {
                        window_id: w.str("window_id").map(String::from),
                        tab_label: w.text("label"),
                        block_label: b.text("label"),
                        session_label: None,
                    },
                );
            }
        }
    }
    SessionView { revision: v.int("revision").unwrap_or(0), blocks }
}

fn short(id: &str) -> &str {
    let n = id.len();
    id.get(n.saturating_sub(6)..).unwrap_or(id)
}

/// A held question composed afresh. When the phone may have it already, it takes that one's
/// place there without a second sound.
fn again(p: &Parked, ctx: &BlockContext) -> PushMessage {
    let mut m = PushMessage::compose(&p.intent, ctx).stacked();
    m.sound &= !p.maybe;
    m
}

/// The server's Tailscale address in what `server.status` answers.
fn tailscale_url(status: &Value) -> Option<String> {
    let url = status.obj("tailscale")?.obj("https")?.text("url")?;
    let url = url.trim_matches('/');
    (!url.is_empty()).then(|| url.to_string())
}

/// A program's word for the log: only one that is a plain name, never text.
fn plain_word(s: &str) -> Option<&str> {
    ((1..=32).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))).then_some(s)
}

/// 0 to 1, at random.
fn spread() -> f64 {
    let mut b = [0u8; 2];
    match ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut b) {
        Ok(()) => f64::from(u16::from_le_bytes(b)) / 65535.0,
        Err(_) => 0.5,
    }
}

/// 0.8 to 1.2, so helpers on many machines don't retry in lockstep.
fn jitter() -> f64 {
    let n = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
    0.8 + f64::from(n % 1000) / 2500.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    mod choices;
    #[cfg(unix)]
    mod root;
    mod known_as;

    #[test]
    fn parses_session_view() {
        let v = json!({"revision": 7, "label": "work", "windows": [
            {"window_id": "window:w1", "label": " api ", "layers": [
                {"blocks": [{"block_id": "block:b1", "label": "claude"}, {"block_id": "block:b2"}]}]}]});
        let view = parse_view(&v);
        assert_eq!(view.revision, 7);
        let b1 = &view.blocks["block:b1"];
        assert_eq!(b1.window_id.as_deref(), Some("window:w1"));
        assert_eq!(b1.tab_label.as_deref(), Some("api"));
        assert_eq!(b1.block_label.as_deref(), Some("claude"));
        assert_eq!(view.blocks["block:b2"].block_label, None);
    }

    #[test]
    fn actions_declare_the_contract() {
        let a = actions(true);
        let names: Vec<&str> = a.as_array().unwrap().iter().map(|x| x["name"].as_str().unwrap()).collect();
        assert_eq!(names, ["register_push", "helper_identity", "unregister_push", "push_presence", "set_push_paused", "set_push_private", "set_keep_awake", "helper_status", "update_helper", "send_test", "port_share", "port_owner", "git_changes", "git_diff", "allow_agents", "revoke_agents", "last_answer", "choices", "choice_answer", "root_ask", "root_answer", "root_pair"]);
        let args = |i: usize| a[i]["args"]["properties"].as_object().unwrap().keys().map(String::as_str).collect::<Vec<_>>();
        assert_eq!((args(10), args(11)), (vec!["block", "phone_ip", "port"], vec!["pid", "port"]));
        assert!(a[10]["args"].get("required").is_none() && a[11]["args"].get("required").is_none());
        assert_eq!((args(12), args(13)), (vec!["block", "list", "offset", "scope", "session"], vec!["comparison", "old_path", "path", "root", "scope"]));
        assert_eq!((args(14), args(15), args(16)), (vec!["allow", "key", "seal"], vec![], vec!["at", "block", "record", "session", "signature"]));
        assert_eq!((args(17), args(18)), (vec!["ask", "block", "session", "signature"], vec!["action_id", "answer", "id", "signature"]));
        assert_eq!((args(19), args(20), args(21)), (vec!["message"], vec!["message"], vec!["message"]));
        assert_eq!(a[4], json!({"name": "set_push_paused", "kind": "client", "category": BEACON, "title": "Pause or Resume Notifications",
            "description": "Pause or resume notifications from this computer to the calling iPhone. Its registration stays as it is.",
            "args": {"type": "object", "properties": {"paused": {"type": "boolean"}}, "required": ["paused"]}}));
        assert_eq!((&a[5]["args"], &a[6]["args"]), (&json!({"type": "object", "properties": {"private": {"type": "boolean"}}, "required": ["private"]}), &json!({"type": "object", "properties": {"on": {"type": "boolean"}}, "required": ["on"]})));
        assert_eq!(a[9], json!({"name": "send_test", "kind": "client", "category": BEACON, "title": "Send a Test Notification",
            "description": "Send one notification to the calling iPhone, to show that notifications from this computer arrive.",
            "args": {"type": "object", "properties": {}}}));
        // Every declared action is one the helper answers, and the other way round.
        let mut known = KNOWN_ACTIONS.to_vec();
        known.sort_unstable();
        let mut declared = names.clone();
        declared.sort_unstable();
        assert_eq!(known, declared);
        let args: Vec<&str> = a[0]["args"]["properties"].as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(args, ["device_id", "device_name", "environment", "gateway", "known_as", "paused", "private", "push_secret", "push_version", "setup_seal", "token"]);
        assert_eq!(a[0]["args"]["properties"]["paused"]["type"], "boolean");
        let args: Vec<&str> = a[1]["args"]["properties"].as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(args, ["challenge", "device_id", "setup_challenge"]);
        // Nothing required: a call from an old app must reach the helper to get its answer.
        assert!(a[0]["args"].get("required").is_none());
        assert!(a[2]["args"].get("required").is_none());
    }

    use crate::net::testing::{canned, serve, NOWHERE};
    use crate::policy::PushCategory;
    use crate::update::Env;
    use crate::util::testing::{capture_log, captured_log};

    const SECRET: &str = "S3cr3tS3cr3tS3cr3tS3cr3tS3cr3tS3cr3tS3cr3t0";
    const NEW_SECRET: &str = "N3wS3cr3tN3wS3cr3tN3wS3cr3tN3wS3cr3tN3wS3c0";
    /// A gateway the tests' config.json lists. Nothing is ever sent to it.
    const GATEWAY: &str = "https://push.example.com";
    /// Two people on the tailnet, and what the server says about them.
    const ALEX: &str = "tailscale:12345";
    const SAM: &str = "tailscale:777";
    /// The system the tests' helper says it runs on.
    const OS: &str = "macOS 15.5";

    fn temp(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("relay-{tag}-{}-{}", std::process::id(), now()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A relay with no server. Only a relay with `dry_run` may be asked to `register`: it
    /// logs the desktop notice instead of posting it. `sender` says whether pushes go out
    /// (to a server in the test) or are logged.
    fn relay_with(dir: &std::path::Path, dry_run: bool, sender: Sender, gateways: &[&str]) -> Arc<Relay> {
        relay_watching(vec![], dir, dry_run, sender, gateways)
    }

    /// The computer as a test has it: what a reading gives, and the processes there are.
    #[derive(Default)]
    struct TestSense {
        reading: Mutex<crate::desk::Reading>,
        processes: Mutex<HashMap<u32, crate::desk::Process>>,
        /// How those processes were started.
        invocations: Mutex<HashMap<u32, crate::platform::Invocation>>,
        /// When they did, as the system keeps it.
        births: Mutex<HashMap<u32, crate::platform::Birth>>,
        /// The sleep and wake events the test sends, taken by the first watcher.
        power: Mutex<Option<tokio::sync::mpsc::UnboundedReceiver<Power>>>,
        /// None: mains.
        supply: Mutex<Option<Supply>>,
        /// This system has no way to stay awake.
        sleeps: AtomicBool,
        /// How many holds there are now.
        holds: Arc<std::sync::atomic::AtomicUsize>,
        load: Mutex<load::Sample>,
        /// How often the supply and the load were read.
        supplies: std::sync::atomic::AtomicUsize,
        loads: std::sync::atomic::AtomicUsize,
        /// The next reading of the supply waits for this.
        slow: Mutex<Option<std::sync::mpsc::Receiver<()>>>,
        /// Beacon's thread, where nothing that may block is to run.
        beacon: Mutex<Option<std::thread::ThreadId>>,
    }

    impl TestSense {
        fn may_block(&self) {
            assert_ne!(*self.beacon.lock().unwrap(), Some(std::thread::current().id()), "on Beacon's thread");
        }
    }

    struct TestHold(Arc<std::sync::atomic::AtomicUsize>);

    impl crate::idle::Held for TestHold {}

    impl Drop for TestHold {
        fn drop(&mut self) {
            self.0.fetch_sub(1, Ordering::SeqCst);
        }
    }

    impl Sense for TestSense {
        fn read(&self) -> crate::desk::Reading {
            *self.reading.lock().unwrap()
        }

        fn process(&self, pid: u32) -> Option<crate::desk::Process> {
            self.processes.lock().unwrap().get(&pid).cloned()
        }

        fn invocation(&self, pid: u32) -> Option<crate::platform::Invocation> {
            self.invocations.lock().unwrap().get(&pid).cloned()
        }

        fn birth(&self, pid: u32) -> Option<crate::platform::Birth> {
            self.may_block();
            self.births.lock().unwrap().get(&pid).cloned()
        }

        fn group(&self, pgid: u32) -> Option<Vec<u32>> {
            let mut pids: Vec<u32> = self.processes.lock().unwrap().iter().filter(|(_, p)| p.pgid == pgid).map(|(pid, _)| *pid).collect();
            pids.sort_unstable();
            (!pids.is_empty()).then_some(pids)
        }

        fn watch_power(&self) -> Option<tokio::sync::mpsc::UnboundedReceiver<Power>> {
            self.power.lock().unwrap().take()
        }

        fn supply(&self) -> Supply {
            self.may_block();
            let supply = self.supply.lock().unwrap().unwrap_or(Supply::Mains);
            let slow = self.slow.lock().unwrap().take();
            self.supplies.fetch_add(1, Ordering::SeqCst);
            if let Some(slow) = slow {
                slow.recv().unwrap();
            }
            supply
        }

        fn can_hold_awake(&self) -> bool {
            self.may_block();
            !self.sleeps.load(Ordering::SeqCst)
        }

        fn hold_awake(&self) -> Option<Box<dyn crate::idle::Held>> {
            self.may_block();
            self.holds.fetch_add(1, Ordering::SeqCst);
            Some(Box::new(TestHold(self.holds.clone())))
        }

        fn load(&self) -> load::Sample {
            self.may_block();
            self.loads.fetch_add(1, Ordering::SeqCst);
            *self.load.lock().unwrap()
        }
    }

    /// `relay_with`, and one connection (never opened) per entry of `watch`.
    fn relay_watching(watch: Vec<Option<Endpoint>>, dir: &std::path::Path, dry_run: bool, sender: Sender, gateways: &[&str]) -> Arc<Relay> {
        relay_sensing(watch, dir, dry_run, sender, gateways, Arc::new(TestSense::default()))
    }

    /// The options of `relay_sensing`.
    fn options(dir: &std::path::Path, dry_run: bool, gateways: &[&str], sense: Arc<dyn Sense>) -> Options {
        let config: Vec<String> = gateways.iter().map(|g| g.to_string()).collect();
        Options {
            dry_run,
            label: None,
            debounce: 30.0,
            burst: 10.0,
            per_minute: 10.0,
            status_path: dir.join("status.json"),
            gateways: Gateways::new(&config).0,
            port_share: true,
            key: Some(HelperKey::load_or_create(&dir.join("identity.key")).unwrap()),
            state_dir: dir.to_path_buf(),
            home: dir.join("home"),
            os: OS.into(),
            name: None,
            sense,
            away_after: crate::desk::AWAY_AFTER,
            sessions: vec![],
            hold_cap: None,
        }
    }

    /// `relay_watching` on a computer the test controls.
    fn relay_sensing(watch: Vec<Option<Endpoint>>, dir: &std::path::Path, dry_run: bool, sender: Sender, gateways: &[&str], sense: Arc<dyn Sense>) -> Arc<Relay> {
        let env = Env { dry_run, debug_build: true, keys: Ok(vec![[7u8; 32]]), place: Err("test".into()), service: false, writable: false };
        Relay::new(
            watch,
            DeviceStore::open(dir.join("devices.json")),
            sender,
            Updater::with_env(env, false, dir),
            options(dir, dry_run, gateways, sense),
        )
    }

    fn relay(dir: &std::path::Path, dry_run: bool) -> Arc<Relay> {
        relay_with(dir, dry_run, if dry_run { Sender::DryRun } else { Sender::Gateway }, &[GATEWAY])
    }

    /// The server the helper is connected to, where it is `client:helper`.
    fn server() -> Server {
        Server { conn: Arc::default(), fixed: None, st: Mutex::new(ServerState { client_id: Some("client:helper".into()), ..Default::default() }) }
    }

    /// The phone app on a phone with this device id, as the server reports the caller.
    fn app(device_id: &str, identity: Option<&str>) -> Requester {
        Requester { client_id: format!("client:{device_id}"), label: format!("Alex's iPhone #{device_id}"), identity: identity.map(String::from), tagged: false }
    }

    fn register_args() -> Value {
        json!({"gateway": "https://push.example.com/", "push_secret": SECRET, "environment": "production",
            "device_name": "Alex's iPhone", "device_id": "a1b2c3d4"})
    }

    fn register(r: &Relay, args: &Value, identity: &str) -> Result<Value, Value> {
        r.register(&server(), args, &app(args["device_id"].as_str().unwrap_or(""), Some(identity)), identity)
    }

    fn devices(r: &Relay) -> Vec<Device> {
        r.store.lock().unwrap().devices.clone()
    }

    #[test]
    fn register_stores_gateway_and_secret_by_device_id() {
        let dir = temp("register");
        let r = relay(&dir, true);
        let result = register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(result, json!({"registered": true, "devices": 1, "push_enabled": false, "helper_version": VERSION}));
        let d = devices(&r)[0].clone();
        assert_eq!((d.device_id.as_str(), d.gateway.as_str(), d.push_secret.as_str()), ("a1b2c3d4", GATEWAY, SECRET));
        assert_eq!((d.environment.as_str(), d.device_name.as_deref(), d.owner.as_str()), ("production", Some("Alex's iPhone"), ALEX));
        // The same phone with a new secret replaces its entry.
        let mut again = register_args();
        again["push_secret"] = json!(NEW_SECRET);
        assert_eq!(register(&r, &again, ALEX).unwrap()["devices"], 1);
        assert_eq!(devices(&r)[0].push_secret, NEW_SECRET);
        // The built-in gateway needs no config.
        let mut builtin = register_args();
        builtin["gateway"] = json!(crate::auth::DEFAULT_GATEWAY);
        builtin["device_id"] = json!("ffff0000");
        assert_eq!(register(&r, &builtin, ALEX).unwrap()["devices"], 2);
        assert_eq!(devices(&r)[1].gateway, "https://rexduo-push.keptday.workers.dev");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn register_refuses_what_it_cannot_use() {
        let dir = temp("refuse");
        let r = relay(&dir, true);
        let with = |k: &str, v: Value| {
            let mut a = register_args();
            a[k] = v;
            r.register(&server(), &a, &app("a1b2c3d4", Some(ALEX)), ALEX).unwrap_err()
        };
        for (key, value) in [
            // Not on the allowlist, however well formed.
            ("gateway", json!("https://evil.example.com")),
            ("gateway", json!("https://push.example.com.evil.example.com")),
            ("gateway", json!("https://push.example.com:8443")),
            ("gateway", json!("https://push.example.com/base")),
            ("gateway", json!("http://push.example.com")),
            ("gateway", json!("http://127.0.0.1:8787")),
            ("gateway", json!("http://localhost:8787")),
            ("gateway", json!("https://10.0.0.5")),
            ("gateway", json!("push.example.com")),
            ("gateway", json!("https://user@push.example.com")),
            ("gateway", Value::Null),
            ("push_secret", json!("short")),
            ("push_secret", json!(format!("{SECRET}\r\nX-Evil: 1"))),
            ("environment", json!("staging")),
            ("device_id", json!("not-an-id")),
            ("device_id", json!("A1B2C3D4")),
            ("device_id", Value::Null),
            // A real id, but not the one this client carries in its label.
            ("device_id", json!("ffff0000")),
        ] {
            assert_eq!(with(key, value.clone())["code"], "bad_request", "{key} = {value}");
        }
        // A client whose label names no device can't register one.
        for label in ["Alex's iPhone", "rex", "Alex's iPhone #A1B2C3D4", "a1b2c3d4"] {
            let bare = Requester { client_id: "client:9".into(), label: label.into(), identity: Some(ALEX.into()), tagged: false };
            assert_eq!(r.register(&server(), &register_args(), &bare, ALEX).unwrap_err()["code"], "bad_request", "{label}");
        }
        assert!(devices(&r).is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn plain_http_is_only_for_a_gateway_on_this_machine_that_the_config_lists() {
        let dir = temp("http");
        let r = relay_with(&dir, true, Sender::DryRun, &["http://127.0.0.1:8787", "http://push.example.com"]);
        let with = |gateway: &str| {
            let mut a = register_args();
            a["gateway"] = json!(gateway);
            register(&r, &a, ALEX)
        };
        assert!(with("http://127.0.0.1:8787").is_ok());
        assert_eq!(devices(&r)[0].gateway, "http://127.0.0.1:8787");
        assert!(with("http://127.0.0.1:8788").is_err(), "another port is another gateway");
        assert!(with("http://localhost:8787").is_err());
        assert!(with("http://push.example.com").is_err(), "the config can't allow plain http to another machine");
        assert!(with(GATEWAY).is_err(), "not in this config");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_gateway_taken_out_of_the_config_gets_no_more_pushes() {
        let dir = temp("delisted");
        let r = relay(&dir, true);
        register(&r, &register_args(), ALEX).unwrap();
        let mut builtin = register_args();
        builtin["gateway"] = json!(crate::auth::DEFAULT_GATEWAY);
        builtin["device_id"] = json!("ffff0000");
        register(&r, &builtin, ALEX).unwrap();
        drop(r);
        // The next start has no `gateways` in its config.
        let r = relay_with(&dir, false, Sender::Gateway, &[]);
        let left: Vec<String> = devices(&r).into_iter().map(|d| d.device_id).collect();
        assert_eq!(left, ["ffff0000"]);
        assert_eq!(DeviceStore::open(dir.join("devices.json")).devices.len(), 1);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_legacy_registration_is_told_to_update_the_app() {
        let dir = temp("legacy");
        let r = relay(&dir, true);
        let old = json!({"token": "ab".repeat(32), "environment": "sandbox", "device_name": "iPhone", "device_id": "a1b2c3d4"});
        let e = register(&r, &old, ALEX).unwrap_err();
        assert_eq!(e["message"], concat!("This ", crate::beacon_name!(), " needs a newer ", crate::app_name!(), " app."));
        assert!(devices(&r).is_empty());
        // A token beside a secret is ignored: that is a new app.
        let mut both = register_args();
        both["token"] = json!("ab".repeat(32));
        assert!(register(&r, &both, ALEX).is_ok());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_client_the_server_did_not_identify_gets_nothing() {
        let dir = temp("anonymous");
        let r = relay(&dir, true);
        let s = server();
        register(&r, &register_args(), ALEX).unwrap();
        let nobody = app("a1b2c3d4", None);
        let challenge = crate::util::base64url(&[9u8; 32]);
        for (action, args) in [
            ("register_push", register_args()),
            ("unregister_push", json!({"device_id": "a1b2c3d4"})),
            ("push_presence", json!({"active": false})),
            ("set_push_paused", json!({"paused": true})),
            ("set_push_private", json!({"private": true})),
            ("set_keep_awake", json!({"on": true})),
            ("helper_identity", json!({"challenge": challenge, "device_id": "a1b2c3d4"})),
            ("helper_status", json!({})),
            ("update_helper", json!({})),
            ("send_test", json!({})),
            ("anything_else", json!({})),
        ] {
            let (outcome, after) = r.act(&s, action, &args, &nobody).await;
            assert_eq!(outcome.unwrap_err()["code"], "refused", "{action}");
            assert!(after.is_none());
        }
        // Nothing changed: the phone is still registered, not paused, and was not marked as in
        // the background.
        assert_eq!(devices(&r).len(), 1);
        assert!(!devices(&r)[0].paused);
        assert!(s.st.lock().unwrap().backgrounded.is_empty());
        // The same refusal for a requester parsed from what an unidentified connection looks like.
        let parsed = Requester::parse(&json!({"client_id": "client:5", "info": {"label": "Alex's iPhone #a1b2c3d4"},
            "principal": {"kind": "anonymous", "transport": "tcp", "display": "anonymous"}}));
        assert_eq!(r.act(&s, "helper_status", &json!({}), &parsed).await.0.unwrap_err()["code"], "refused");
        // An identified client asking for something the helper doesn't offer is told so.
        assert_eq!(r.act(&s, "anything_else", &json!({}), &app("a1b2c3d4", Some(ALEX))).await.0.unwrap_err()["code"], "not_supported");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_registration_belongs_to_the_identity_that_made_it() {
        let dir = temp("owner");
        let r = relay(&dir, true);
        let s = server();
        register(&r, &register_args(), ALEX).unwrap();
        // Someone else, with a client that carries the same device id in its label, can't
        // replace it, with the same secret or another.
        let mut theirs = register_args();
        theirs["push_secret"] = json!(NEW_SECRET);
        for args in [&register_args(), &theirs] {
            let e = register(&r, args, SAM).unwrap_err();
            assert_eq!(e["code"], "not_your_device");
            assert!(e["message"].as_str().unwrap().contains("rex-duo-helper forget"));
        }
        // A local user of the same number is not the tailnet user.
        assert_eq!(register(&r, &theirs, "peer:12345").unwrap_err()["code"], "not_your_device");
        assert_eq!((devices(&r).len(), devices(&r)[0].push_secret.as_str(), devices(&r)[0].owner.as_str()), (1, SECRET, ALEX));

        // Nor remove it. The owner can, from any of their clients.
        let sam = app("a1b2c3d4", Some(SAM));
        assert_eq!(r.act(&s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &sam).await.0.unwrap(), json!({"removed": false}));
        assert_eq!(devices(&r).len(), 1);
        // An old app's token alone removes nothing, and neither does an id nobody registered.
        let alex = app("a1b2c3d4", Some(ALEX));
        for args in [json!({"token": "ab".repeat(32)}), json!({}), json!({"device_id": "ffff0000"}), json!({"device_id": "A1B2C3D4"})] {
            assert_eq!(r.unregister(&server(), &args, &alex, ALEX), Ok(json!({"removed": false})), "{args}");
        }
        let other_client = Requester { client_id: "client:mac".into(), label: "rex".into(), identity: Some(ALEX.into()), tagged: false };
        assert_eq!(r.unregister(&server(), &json!({"device_id": "a1b2c3d4", "token": "ab".repeat(32)}), &other_client, ALEX), Ok(json!({"removed": true})));
        assert!(devices(&r).is_empty());

        // Once it is gone the id is free again, for whoever registers first.
        register(&r, &theirs, SAM).unwrap();
        assert_eq!(register(&r, &register_args(), ALEX).unwrap_err()["code"], "not_your_device");
        // The way out on the computer itself: forget it there, and the running helper sees it.
        assert_eq!(crate::devices::forget(&dir.join("devices.json"), "a1b2c3d4"), Ok(true));
        register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(devices(&r)[0].owner, ALEX);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn presence_and_status_say_whether_the_callers_phone_is_registered() {
        let dir = temp("registered");
        let r = relay(&dir, true);
        let s = server();
        let alex = app("a1b2c3d4", Some(ALEX));
        let presence = |who: &Requester, active: bool| {
            let (r, s, who) = (r.clone(), &s, who.clone());
            async move { r.act(s, "push_presence", &json!({"active": active}), &who).await.0.unwrap() }
        };
        assert_eq!(presence(&alex, true).await, json!({"registered": false}));
        register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(presence(&alex, false).await, json!({"registered": true}));
        assert!(s.st.lock().unwrap().backgrounded.contains("client:a1b2c3d4"));
        assert_eq!(presence(&alex, true).await, json!({"registered": true}));
        assert!(s.st.lock().unwrap().backgrounded.is_empty());

        let status = r.act(&s, "helper_status", &json!({}), &alex).await.0.unwrap();
        let keys: Vec<&str> = status.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(
            keys,
            ["can_update", "changes_possible", "checked_at", "devices", "failing_since", "last_error", "last_push_at", "latest_version", "linger", "manifest_expires_at", "min_version", "notices", "os",
                "other_phones", "paused", "private", "registered", "share_possible", "update_available", "update_required", "updating", "version"]
        );
        assert_eq!((status["registered"].as_bool(), status["version"].as_str()), (Some(true), Some(VERSION)));

        // Another phone of the same person, someone else's client with this phone's id in its
        // label, and a client with no device id: not registered.
        for other in [app("ffff0000", Some(ALEX)), app("a1b2c3d4", Some(SAM)), Requester { client_id: "client:mac".into(), label: "rex".into(), identity: Some(ALEX.into()), tagged: false }] {
            assert_eq!(presence(&other, true).await, json!({"registered": false}), "{other:?}");
            assert_eq!(r.act(&s, "helper_status", &json!({}), &other).await.0.unwrap()["registered"], false);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn helper_identity_signs_for_this_requester_on_this_server() {
        let dir = temp("identity");
        let r = relay(&dir, true);
        let s = server();
        let alex = app("a1b2c3d4", Some(ALEX));
        let challenge = crate::util::base64url(&[9u8; 32]);
        let args = json!({"challenge": challenge, "device_id": "a1b2c3d4"});
        let answer = r.act(&s, "helper_identity", &args, &alex).await.0.unwrap();
        assert_eq!(answer["client_id"], "client:helper");
        let public = crate::util::base64_decode(answer["public_key"].as_str().unwrap()).unwrap();
        let signature = crate::util::base64_decode(answer["signature"].as_str().unwrap()).unwrap();
        assert_eq!(public, r.key.as_ref().unwrap().public_key());
        let verifies = |message: String| ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, &public).verify(message.as_bytes(), &signature).is_ok();
        // The helper's client id from the welcome, then the caller's as the server gave it.
        assert!(verifies(format!("rexduo-helper-identity-v1\n{challenge}\nclient:helper\nclient:a1b2c3d4\na1b2c3d4")));
        // A client in the middle that passes the phone's challenge on gets a signature that
        // names itself, which the phone refuses.
        let relayed = r.act(&s, "helper_identity", &args, &app("ffff0000", Some(SAM))).await.0.unwrap();
        assert_ne!(relayed["signature"], answer["signature"]);
        assert!(!verifies(format!("rexduo-helper-identity-v1\n{challenge}\nclient:helper\nclient:ffff0000\na1b2c3d4")));
        // The key is the same after a restart.
        assert_eq!(relay(&dir, true).key.as_ref().unwrap().public_key(), public[..]);

        for bad in [json!({"challenge": "AAAA", "device_id": "a1b2c3d4"}), json!({"device_id": "a1b2c3d4"}), json!({"challenge": challenge}), json!({"challenge": challenge, "device_id": "A1B2C3D4"})] {
            assert_eq!(r.act(&s, "helper_identity", &bad, &alex).await.0.unwrap_err()["code"], "bad_request", "{bad}");
        }
        // Before the welcome told the helper who it is on this server, it signs nothing.
        let early = Server { conn: Arc::default(), fixed: None, st: Mutex::new(ServerState::default()) };
        assert_eq!(r.act(&early, "helper_identity", &args, &alex).await.0.unwrap_err()["code"], "internal");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn only_someone_with_a_phone_here_may_update_and_not_in_a_loop() {
        let dir = temp("update");
        let r = relay(&dir, true);
        let s = server();
        let (alex, sam) = (app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(SAM)));
        // Nobody is registered: nobody may.
        assert_eq!(r.act(&s, "update_helper", &json!({}), &alex).await.0.unwrap_err()["code"], "refused");
        register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(r.act(&s, "update_helper", &json!({}), &sam).await.0.unwrap_err()["code"], "refused");
        // The owner may. This helper can't update (a dry run), and says so in a fixed
        // sentence: the reason with its paths is for the log.
        let (outcome, after) = r.act(&s, "update_helper", &json!({}), &alex).await;
        assert_eq!(outcome.unwrap_err(), json!({"code": "update_failed", "message": concat!("This copy of ", crate::beacon_name!(), " can't update itself.")}));
        assert!(after.is_none());
        // Refusals use up no slot.
        assert!(r.asked_update.lock().unwrap().is_none());

        // One attempt per ten minutes, whoever asks.
        let t = Instant::now();
        assert_eq!(r.take_update_slot(t), Ok(()));
        let e = r.take_update_slot(t + Duration::from_secs(1)).unwrap_err();
        assert_eq!(e, json!({"code": "update_cooldown", "message": "An update was asked for a moment ago. Try again in 599 s."}));
        assert_eq!(r.take_update_slot(t + Duration::from_secs(599)).unwrap_err()["code"], "update_cooldown");
        assert_eq!(r.take_update_slot(t + Duration::from_secs(600)), Ok(()));
        // A refused attempt does not push the next one further out.
        assert_eq!(r.take_update_slot(t + Duration::from_secs(1199)).unwrap_err()["message"], "An update was asked for a moment ago. Try again in 1 s.");
        assert_eq!(r.take_update_slot(t + Duration::from_secs(1200)), Ok(()));

        assert_eq!(cooldown_left(None, t), None);
        assert_eq!(cooldown_left(Some(t), t), Some(600));
        assert_eq!(cooldown_left(Some(t), t + Duration::from_millis(599_500)), Some(1));
        assert_eq!(cooldown_left(Some(t), t + UPDATE_COOLDOWN), None);
        // A clock that reads earlier than the last attempt never frees the slot early.
        assert_eq!(cooldown_left(Some(t + Duration::from_secs(5)), t), Some(600));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn helper_status_and_status_file() {
        let dir = temp("status");
        let r = relay(&dir, true);
        let s = r.updater.status();
        let keys: Vec<&str> = s.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(
            keys,
            ["can_update", "checked_at", "failing_since", "last_error", "latest_version", "manifest_expires_at", "min_version", "update_available", "update_required", "updating", "version"]
        );
        assert_eq!((s["version"].as_str(), s["can_update"].as_bool(), s["updating"].as_bool()), (Some(VERSION), Some(false), Some(false)));
        // status.json carries the same fields and the relay's own.
        r.write_status();
        let file: Value = serde_json::from_slice(&std::fs::read(dir.join("status.json")).unwrap()).unwrap();
        assert_eq!(file["helper_version"], VERSION);
        assert_eq!(file["version"], VERSION);
        assert_eq!(file["pid"], std::process::id());
        for key in ["latest_version", "min_version", "update_required", "checked_at", "last_error", "connected", "servers", "dry_run", "can_update"] {
            assert!(file.get(key).is_some(), "{key}");
        }
        assert!(file.get("push_enabled").is_none());
        // The action adds who is asking and what this computer says. Neither probe has
        // anything to ask here: the tests don't run from the Mac app, and a Mac has no lingering.
        let answer = r.act(&server(), "helper_status", &json!({}), &app("a1b2c3d4", Some(ALEX))).await.0.unwrap();
        assert!(answer.get("notices").is_some() && answer.get("linger").is_some());
        assert_eq!(answer["notices"], Value::Null);
        assert_eq!(answer["manifest_expires_at"], Value::Null);
        if cfg!(target_os = "macos") {
            assert_eq!(answer["linger"], Value::Null);
        }
        // status.json has neither: they are read when a phone asks.
        assert!(file.get("notices").is_none() && file.get("linger").is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn facts_about_this_computer_are_reused_for_a_few_seconds() {
        let start = Instant::now();
        let mut cache = FactsCache::default();
        assert_eq!(cache.fresh(start), None);
        let facts = HostFacts { notices: Some("undetermined"), linger: None };
        cache.keep(start, facts.clone());
        assert_eq!(cache.fresh(start + Duration::from_secs(4)), Some(facts));
        assert_eq!(cache.fresh(start + FACTS_TTL), None);
        // An answer of "can't say" is kept as well, so asking again starts nothing either.
        cache.keep(start, HostFacts::default());
        assert_eq!(cache.fresh(start + Duration::from_secs(1)), Some(HostFacts::default()));
        assert_eq!(FACTS_TTL, Duration::from_secs(5));
    }

    #[tokio::test]
    async fn a_setup_code_makes_proofs_and_ends_with_the_sealed_registration() {
        const NONCE: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
        const SETUP_CHALLENGE: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
        const PROOF: &str = "4Cn9RKo/LEB9ftm6bCl+5ddooucq97kzOtl8tIHNkvo=";
        // The seal the code makes for `register_args()`.
        const SEAL: &str = "uFBNieeZhse8TXl8fRQiixoD7UCeYMg3k+hrGw9CICM=";
        let dir = temp("setup-proof");
        let code = dir.join("setup_nonce.json");
        // The helper is running before any setup stores a code.
        let r = relay(&dir, true);
        let s = server();
        let phone = Requester { client_id: "client:phone".into(), label: "Alex's iPhone #a1b2c3d4".into(), identity: Some(ALEX.into()), tagged: false };
        let sam = app("b2c3d4e5", Some(SAM));
        let plain = json!({"challenge": crate::util::base64url(&[5; 32]), "device_id": "a1b2c3d4"});
        let mut with_setup = plain.clone();
        with_setup["setup_challenge"] = json!(SETUP_CHALLENGE);
        let sams = json!({"challenge": crate::util::base64url(&[5; 32]), "device_id": "b2c3d4e5", "setup_challenge": SETUP_CHALLENGE});
        let keys = |v: &Value| v.as_object().unwrap().keys().cloned().collect::<Vec<_>>();

        // No code: the usual answer, without the field.
        let answer = r.act(&s, "helper_identity", &with_setup, &phone).await.0.unwrap();
        assert_eq!(keys(&answer), ["client_id", "public_key", "signature"]);

        capture_log();
        // `install` stores a code while the helper runs; the helper is not restarted.
        crate::setup::store_nonce(&dir, NONCE, now() as i64).unwrap();
        // A call without a setup challenge, a bad one, or one whose own challenge is refused
        // leaves the code as it is.
        assert_eq!(keys(&r.act(&s, "helper_identity", &plain, &phone).await.0.unwrap()), ["client_id", "public_key", "signature"]);
        for bad in [json!("AAAA"), json!(7), json!(format!("{SETUP_CHALLENGE}\nx"))] {
            let mut args = with_setup.clone();
            args["setup_challenge"] = bad;
            assert_eq!(r.act(&s, "helper_identity", &args, &phone).await.0.unwrap_err()["code"], "bad_request");
        }
        let mut refused = with_setup.clone();
        refused["challenge"] = json!("AAAA");
        assert_eq!(r.act(&s, "helper_identity", &refused, &phone).await.0.unwrap_err()["code"], "bad_request");
        // So does a sealed registration by someone no proof went to.
        let sams_phone = json!({"gateway": GATEWAY, "push_secret": NEW_SECRET, "environment": "production", "device_id": "b2c3d4e5",
            "setup_seal": crate::setup::seal(NONCE, NEW_SECRET, "b2c3d4e5").unwrap()});
        r.act(&s, "register_push", &sams_phone, &sam).await.0.unwrap();
        assert!(code.exists());

        // The proof is the contract's vector; the signature is there as always.
        let answer = r.act(&s, "helper_identity", &with_setup, &phone).await.0.unwrap();
        assert_eq!(keys(&answer), ["client_id", "public_key", "setup_proof", "signature"]);
        assert_eq!(answer["setup_proof"], PROOF);
        // The same code answers that identity twice more, then no more.
        assert_eq!(r.act(&s, "helper_identity", &with_setup, &phone).await.0.unwrap()["setup_proof"], PROOF);
        assert_eq!(r.act(&s, "helper_identity", &with_setup, &phone).await.0.unwrap()["setup_proof"], PROOF);
        let fourth = r.act(&s, "helper_identity", &with_setup, &phone).await.0.unwrap();
        assert_eq!(keys(&fourth), ["client_id", "public_key", "signature"]);

        // A registration that is refused ends nothing, with the seal or without.
        let mut sealed = register_args();
        sealed["setup_seal"] = json!(SEAL);
        let mut bad_registration = sealed.clone();
        bad_registration["environment"] = json!("staging");
        assert!(r.act(&s, "register_push", &bad_registration, &phone).await.0.is_err());
        assert!(code.exists());
        // A registration with no seal, or with one the code does not make for it, is a
        // registration like any other: it succeeds with the usual result and the code stays.
        let usual = json!({"registered": true, "devices": 2, "push_enabled": false, "helper_version": VERSION});
        let sams_seal = sams_phone["setup_seal"].clone();
        for seal in [None, Some(json!("")), Some(json!("AAAA")), Some(json!("not base64!")), Some(json!(PROOF)), Some(sams_seal), Some(json!(7))] {
            let mut args = register_args();
            if let Some(seal) = &seal {
                args["setup_seal"] = seal.clone();
            }
            assert_eq!(r.act(&s, "register_push", &args, &phone).await.0.unwrap(), usual, "{seal:?}");
            assert!(code.exists(), "{seal:?}");
        }
        // The code still answers other identities, each up to three times.
        let sams_proof = r.act(&s, "helper_identity", &sams, &sam).await.0.unwrap()["setup_proof"].clone();
        assert!(sams_proof.is_string() && sams_proof != PROOF);
        // The phone that was answered registers with the seal: the setup is complete, the
        // answer is the usual one, and the code is gone.
        assert_eq!(r.act(&s, "register_push", &sealed, &phone).await.0.unwrap(), usual);
        assert!(!code.exists());
        // No more proofs after that, for anyone, and a seal sent again changes nothing.
        for (args, requester) in [(&with_setup, &phone), (&sams, &sam)] {
            let after = r.act(&s, "helper_identity", args, requester).await.0.unwrap();
            assert_eq!(keys(&after), ["client_id", "public_key", "signature"]);
        }
        assert_eq!(r.act(&s, "register_push", &sealed, &phone).await.0.unwrap(), usual);
        assert_eq!(devices(&r).len(), 2);

        // A second setup's code is picked up the same way, by the same running helper.
        crate::setup::store_nonce(&dir, NONCE, now() as i64).unwrap();
        assert_eq!(r.act(&s, "helper_identity", &with_setup, &phone).await.0.unwrap()["setup_proof"], PROOF);

        // A code past its 30 minutes makes no proof and is removed.
        crate::setup::store_nonce(&dir, NONCE, now() as i64 - crate::setup::NONCE_LIFETIME - 1).unwrap();
        let late = r.act(&s, "helper_identity", &with_setup, &phone).await.0.unwrap();
        assert_eq!(keys(&late), ["client_id", "public_key", "signature"]);
        assert!(!code.exists());

        // Neither the code nor a proof is logged or written to status.json.
        r.write_status();
        let status = std::fs::read_to_string(dir.join("status.json")).unwrap();
        let log = captured_log();
        assert!(log.contains(concat!("answered the ", crate::app_name!(), " setup")));
        assert!(log.contains("setup that installed this helper is complete"));
        assert_eq!(log.matches("setup that installed this helper is complete").count(), 1);
        let sams_proof = sams_proof.as_str().unwrap();
        for secret in [NONCE, "4Cn9RKo", &sams_proof[..8], SETUP_CHALLENGE, "uFBNiee", "setup_seal"] {
            assert!(!log.contains(secret) && !status.contains(secret), "{secret}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_server_the_config_names_is_not_watched_twice() {
        let dir = temp("watch");
        let env = Env { dry_run: true, debug_build: true, keys: Ok(vec![[7u8; 32]]), place: Err("test".into()), service: false, writable: false };
        let named = Endpoint::parse("unix:///run/user/1000/rex-b/server.sock").unwrap();
        let r = Relay::new(
            vec![None, Some(named.clone())],
            DeviceStore::open_dry_run(dir.join("devices.json")),
            Sender::DryRun,
            Updater::with_env(env, false, &dir),
            Options {
                dry_run: true,
                label: None,
                name: None,
                debounce: 30.0,
                burst: 10.0,
                per_minute: 10.0,
                status_path: dir.join("status.json"),
                gateways: Gateways::default(),
                port_share: true,
                key: None,
                state_dir: dir.clone(),
                home: dir.join("home"),
                os: OS.into(),
                sense: Arc::new(TestSense::default()),
                away_after: crate::desk::AWAY_AFTER,
                sessions: vec![],
                hold_cap: None,
            },
        );
        assert_eq!(r.servers.len(), 2);
        assert!(r.servers[0].fixed.is_none() && r.servers[1].fixed.as_ref() == Some(&named));
        assert!(r.watched_by_name(&named));
        assert!(r.watched_by_name(&Endpoint::parse("unix:///run/user/1000/rex%2Db/server.sock").unwrap()));
        assert!(!r.watched_by_name(&Endpoint::parse("unix:///run/user/1000/rex/server.sock").unwrap()));
        std::fs::remove_dir_all(dir).unwrap();
    }

    fn message(text: &str) -> PushMessage {
        let mut i = PushIntent::new(PushCategory::Notice, BlockRef { server: "s".into(), at: String::new(), session_id: "session:1".into(), block_id: "block:1".into() });
        i.headline = Some("Deploy".into());
        i.text = Some(text.into());
        PushMessage::compose(&i, &BlockContext::default())
    }

    /// One push of `m` to `devices` at time `t`, nobody at a desk, as `dispatch` sends it.
    async fn push_at(r: &Arc<Relay>, m: &PushMessage, devices: Vec<Device>, clients: &[ClientSnapshot], t: f64) {
        let intent = PushIntent::new(m.category, BlockRef { server: m.server.clone(), at: String::new(), session_id: m.session_id.clone(), block_id: m.block_id.clone() });
        r.deliver(&intent, m, devices, clients, &[], false, Moment { wall: t, mono: None }).await;
    }

    fn phone(id: &str, gateway: &str) -> Device {
        Device::new(id, gateway, &format!("{SECRET}{id}"), "sandbox", ALEX)
    }

    const UNAUTHORIZED: &str = r#"{"error":"unauthorized","message":"unknown secret"}"#;

    #[tokio::test]
    async fn the_gateways_answer_decides_what_happens_to_the_registration() {
        let dir = temp("deliver");
        // What the helper logs while it delivers, to check that no secret or message is in it.
        capture_log();
        let (base, seen) = serve(vec![
            canned(200, r#"{"apns_id":"11111111-2222-3333-4444-555555555555"}"#),
            canned(401, UNAUTHORIZED),
            canned(410, r#"{"error":"unregistered","message":"gone","reason":"Unregistered"}"#),
            canned(429, r#"{"error":"rate_limited","message":"slow down"}"#),
            canned(500, "boom"),
        ])
        .await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        let ids = ["00000200", "00000401", "00000410", "00000429", "00000500"];
        for id in ids {
            r.store.lock().unwrap().register(phone(id, &base)).unwrap();
        }
        push_at(&r, &message("A very private message"), devices(&r), &[], 1000.0).await;

        // One request per phone, each with that phone's secret: nothing was sent twice.
        let seen = seen.lock().unwrap().clone();
        assert_eq!(seen.len(), 5);
        for (q, id) in seen.iter().zip(ids) {
            assert_eq!(q.path, "/v1/push");
            assert_eq!(q.header("authorization"), Some(format!("Bearer {SECRET}{id}").as_str()));
        }
        // Only 410 unregisters the phone at once. One 401 is a warning; 200, 429 and 500
        // leave it alone.
        let left: Vec<String> = devices(&r).iter().map(|d| d.device_id.clone()).collect();
        assert_eq!(left, ["00000200", "00000401", "00000429", "00000500"]);
        let reopened = DeviceStore::open(dir.join("devices.json"));
        assert_eq!(reopened.devices.len(), 4);
        // The secret Apple's answer killed is remembered; the one refused once is not yet.
        assert!(reopened.is_dropped(&format!("{SECRET}00000410")));
        assert!(!reopened.is_dropped(&format!("{SECRET}00000401")));

        let text = captured_log();
        for line in ["sent to #00000200 (apns-id 11111111-2222-3333-4444-555555555555)", "refused #00000401's secret; this push is dropped", "no longer has #00000410 (Unregistered)", "push to #00000429 failed", "push to #00000500 failed"] {
            assert!(text.contains(line), "missing {line:?} in {text}");
        }
        assert!(!text.contains(SECRET), "a secret was logged");
        assert!(!text.contains("A very private message"), "the message was logged");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_secret_is_given_up_on_the_second_401_a_minute_after_the_first() {
        let dir = temp("strikes");
        let (base, seen) = serve(vec![
            canned(401, UNAUTHORIZED),
            canned(401, UNAUTHORIZED),
            // The gateway takes it again: a fault that passed.
            canned(200, "{}"),
            canned(401, UNAUTHORIZED),
            // Not the gateway's words: a proxy or a sign-in page in between.
            canned(401, "<html>Sign in</html>"),
            canned(401, r#"{"error":"Unauthorized"}"#),
            canned(401, UNAUTHORIZED),
        ])
        .await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let secret = format!("{SECRET}a1b2c3d4");
        let push = |t: f64| {
            let r = r.clone();
            async move { push_at(&r, &message("Hello"), devices(&r), &[], t).await }
        };
        let registered = || devices(&r).len() == 1;

        push(1000.0).await;
        assert!(registered(), "the first 401 keeps the registration");
        push(1030.0).await;
        assert!(registered(), "a second within the minute too");
        push(1070.0).await;
        assert!(registered());
        // The 200 in between cleared the count, so this 401 is a first one again.
        push(1100.0).await;
        assert!(registered());
        // 401s that are not the gateway's own never count, however far apart.
        push(1200.0).await;
        push(1300.0).await;
        assert!(registered());
        assert!(!r.store.lock().unwrap().is_dropped(&secret));
        // The gateway's own 401 again, well over a minute after the one at 1100: gone.
        push(1400.0).await;
        assert!(!registered());
        assert!(r.store.lock().unwrap().is_dropped(&secret));
        assert_eq!(seen.lock().unwrap().len(), 7, "one request per push, no retry");
        // The phone is told the next time it speaks, and its old secret is not taken back.
        let s = server();
        let alex = app("a1b2c3d4", Some(ALEX));
        assert_eq!(r.act(&s, "push_presence", &json!({"active": true}), &alex).await.0.unwrap(), json!({"registered": false}));
        assert_eq!(r.act(&s, "helper_status", &json!({}), &alex).await.0.unwrap()["registered"], false);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_dropped_secret_cannot_be_registered_again_but_a_new_one_can() {
        let dir = temp("dropped");
        let (base, _) = serve(vec![canned(410, r#"{"error":"unregistered","reason":"BadDeviceToken"}"#)]).await;
        // A dry-run relay, so `register` posts no desktop notice, with a sender that does send.
        let r = relay_with(&dir, true, Sender::Gateway, &[&base]);
        let mut args = register_args();
        args["gateway"] = json!(base);
        register(&r, &args, ALEX).unwrap();
        push_at(&r, &message("Hello"), devices(&r), &[], 1000.0).await;
        assert!(devices(&r).is_empty());

        let e = register(&r, &args, ALEX).unwrap_err();
        assert_eq!(e["code"], "secret_dropped");
        assert!(devices(&r).is_empty());
        // Also after a restart, and whoever asks.
        drop(r);
        let r = relay_with(&dir, true, Sender::Gateway, &[&base]);
        assert_eq!(register(&r, &args, ALEX).unwrap_err()["code"], "secret_dropped");
        assert_eq!(register(&r, &args, SAM).unwrap_err()["code"], "secret_dropped");
        // The phone mints a new secret and is back.
        args["push_secret"] = json!(NEW_SECRET);
        assert_eq!(register(&r, &args, ALEX).unwrap()["registered"], true);
        assert_eq!(devices(&r).len(), 1);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_dry_run_sends_nothing() {
        // (An open app gets no request: `only_a_live_claim_counts_as_open`.)
        let dir = temp("skip");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let dry_dir = temp("skipdry");
        push_at(&relay(&dry_dir, true), &message("Hello"), devices(&r), &[], 1000.0).await;
        assert!(seen.lock().unwrap().is_empty());
        std::fs::remove_dir_all(dir).unwrap();
        std::fs::remove_dir_all(dry_dir).unwrap();
    }

    #[tokio::test]
    async fn a_phone_that_registered_again_meanwhile_is_kept() {
        let dir = temp("rereg");
        let answered = Arc::new(tokio::sync::Notify::new());
        let gone = crate::net::testing::Canned { after: Some(answered.clone()), ..canned(410, r#"{"error":"unregistered"}"#) };
        let (base, seen) = serve(vec![gone]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        let old = phone("a1b2c3d4", &base);
        r.store.lock().unwrap().register(old.clone()).unwrap();
        // The store already holds the phone's new secret when the old one is refused.
        let again = async {
            assert!(until(|| sent(&seen) == 1).await);
            r.store.lock().unwrap().register(Device::new("a1b2c3d4", &base, NEW_SECRET, "sandbox", ALEX)).unwrap();
            answered.notify_one();
        };
        let hello = message("Hello");
        tokio::join!(push_at(&r, &hello, vec![old.clone()], &[], 1000.0), again);
        assert_eq!(devices(&r).len(), 1);
        assert_eq!(devices(&r)[0].push_secret, NEW_SECRET);
        assert!(r.store.lock().unwrap().is_dropped(&old.push_secret));
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// Every run of `n` characters of `secret`.
    fn pieces(secret: &str, n: usize) -> Vec<&str> {
        (0..=secret.len() - n).map(|i| &secret[i..i + n]).collect()
    }

    /// No reply and no log line may carry a push secret, or enough of one to help guess it.
    /// The check does not know how long a secret is: it looks for every 12 characters of it.
    #[tokio::test]
    async fn no_reply_and_no_log_line_carries_any_part_of_a_secret() {
        // No character repeats within 12, so every piece is its own string.
        let first = "Zx9Qm2Lk7Vb4Nc1Jh8Gf5Ds3Ap6Yt0WeRuIoPlMnBvC";
        let second = "q7W-e2R_t5Y8u1I4o0P3a6S9d2F5g8H1j4K7l0ZxCvB";
        let dir = temp("leak");
        capture_log();
        // A gateway that echoes the secret in every field it can, as a hostile or broken one might.
        let echo = |status: u16, error: &str, secret: &str| canned(status, &format!(r#"{{"error":"{error}","message":"{secret}","reason":"{secret}","apns_id":"{secret}"}}"#));
        let (base, seen) = serve(vec![
            echo(200, "ok", first),
            echo(500, first, first),
            echo(401, "unauthorized", first),
            echo(401, "unauthorized", first),
            echo(410, "unregistered", second),
        ])
        .await;
        let r = relay_with(&dir, true, Sender::Gateway, &[&base]);
        let s = server();
        let (alex, sam) = (app("a1b2c3d4", Some(ALEX)), app("a1b2c3d4", Some(SAM)));
        let mut replies: Vec<String> = vec![];
        let mut ask = |outcome: Result<Value, Value>| replies.push(match outcome {
            Ok(v) => v.to_string(),
            Err(v) => v.to_string(),
        });
        let registration = |secret: &str| json!({"gateway": base, "push_secret": secret, "environment": "sandbox", "device_name": "Alex's iPhone", "device_id": "a1b2c3d4"});
        let challenge = json!({"challenge": crate::util::base64url(&[9u8; 32]), "device_id": "a1b2c3d4"});

        // Everything a client can ask, by the owner, by someone else and by nobody, with the
        // secret in play, and with it where it doesn't belong.
        ask(r.act(&s, "register_push", &registration(first), &alex).await.0);
        ask(r.act(&s, "register_push", &registration(first), &sam).await.0);
        ask(r.act(&s, "register_push", &registration(first), &app("a1b2c3d4", None)).await.0);
        ask(r.act(&s, "register_push", &registration(&format!("{first} oops")), &alex).await.0);
        ask(r.act(&s, "register_push", &json!({"gateway": format!("https://{first}.example.com"), "push_secret": first, "environment": "sandbox", "device_id": "a1b2c3d4"}), &alex).await.0);
        ask(r.act(&s, "register_push", &json!({"gateway": base, "push_secret": first, "environment": first, "device_id": first}), &alex).await.0);
        for who in [&alex, &sam] {
            ask(r.act(&s, "helper_identity", &challenge, who).await.0);
            ask(r.act(&s, "helper_identity", &json!({"challenge": first, "device_id": first}), who).await.0);
            ask(r.act(&s, "helper_status", &json!({}), who).await.0);
            ask(r.act(&s, "push_presence", &json!({"active": false}), who).await.0);
            ask(r.act(&s, "set_push_paused", &json!({"paused": true}), who).await.0);
            ask(r.act(&s, "set_push_paused", &json!({"paused": false}), who).await.0);
            ask(r.act(&s, "update_helper", &json!({}), who).await.0);
            ask(r.act(&s, first, &json!({}), who).await.0);
        }
        ask(r.act(&s, "unregister_push", &json!({"device_id": first}), &alex).await.0);
        ask(r.act(&s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &sam).await.0);

        // Pushes: sent, failed, refused once, refused for good.
        for t in [1000.0, 1010.0, 1020.0, 1100.0] {
            push_at(&r, &message("Hello"), devices(&r), &[], t).await;
        }
        assert!(devices(&r).is_empty(), "the second 401 dropped it");
        ask(r.act(&s, "register_push", &registration(first), &alex).await.0);
        ask(r.act(&s, "push_presence", &json!({"active": true}), &alex).await.0);
        // A new secret, which Apple's answer then kills.
        ask(r.act(&s, "register_push", &registration(second), &alex).await.0);
        push_at(&r, &message("Hello"), devices(&r), &[], 1200.0).await;
        ask(r.act(&s, "register_push", &registration(second), &alex).await.0);
        ask(r.act(&s, "helper_status", &json!({}), &alex).await.0);
        ask(r.act(&s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &alex).await.0);
        r.write_status();

        // The test did what it meant to: the secrets went to the gateway and nowhere else.
        assert_eq!(seen.lock().unwrap().len(), 5);
        assert_eq!(seen.lock().unwrap()[0].header("authorization"), Some(format!("Bearer {first}").as_str()));
        let codes: Vec<String> = replies.iter().filter_map(|r| serde_json::from_str::<Value>(r).ok()?.str("code").map(String::from)).collect();
        for code in ["not_your_device", "refused", "bad_request", "secret_dropped", "update_failed", "not_supported"] {
            assert!(codes.iter().any(|c| c == code), "no reply with {code}: {codes:?}");
        }
        let log = captured_log();
        for line in ["registered Alex's iPhone", "push to Alex's iPhone failed", "secret; this push is dropped", "secret again; unregistering", "no longer has Alex's iPhone"] {
            assert!(log.contains(line), "missing {line:?} in the log");
        }

        // Everything the helper said, and every file it wrote except the one that is the
        // secrets' home.
        let mut said = replies;
        said.push(log);
        said.push(format!("{:?}", Device::new("a1b2c3d4", &base, first, "sandbox", ALEX)));
        for name in ["status.json", "dropped_secrets.json", "seen_devices.json"] {
            said.push(std::fs::read_to_string(dir.join(name)).unwrap_or_else(|e| panic!("{name}: {e}")));
        }
        for secret in [first, second] {
            for piece in pieces(secret, 12) {
                for text in &said {
                    assert!(!text.contains(piece), "{piece:?} of a secret is in: {text}");
                }
            }
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A server the helper watches under this name, which is what a push carries as `server`.
    fn named_server(name: &str) -> Server {
        let s = server();
        s.st.lock().unwrap().name = name.into();
        s
    }

    async fn status(r: &Relay, who: &Requester) -> Value {
        r.act(&server(), "helper_status", &json!({}), who).await.0.unwrap()
    }

    async fn send_test(r: &Relay, s: &Server, who: &Requester) -> Result<Value, Value> {
        let (outcome, after) = r.act(s, "send_test", &json!({}), who).await;
        assert!(after.is_none());
        outcome
    }

    #[tokio::test]
    async fn helper_status_names_the_system_and_counts_the_phones() {
        let dir = temp("status-fields");
        let r = relay(&dir, true);
        let alex = app("a1b2c3d4", Some(ALEX));
        let first = status(&r, &alex).await;
        assert_eq!((&first["os"], &first["devices"], &first["last_push_at"]), (&json!(OS), &json!(0), &Value::Null));
        // Whether "Open in Browser" can work here: this computer is on a tailnet (in a
        // test, loopback stands in for one).
        assert_eq!(first["share_possible"], true);
        // A reader that knows only the earlier fields reads the answer as before.
        #[derive(serde::Deserialize)]
        struct Earlier {
            version: String,
            registered: bool,
            devices: u64,
            os: String,
        }
        let earlier: Earlier = serde_json::from_value(first.clone()).unwrap();
        assert_eq!((earlier.version.as_str(), earlier.registered, earlier.devices, earlier.os.as_str()), (VERSION, false, 0, OS));
        register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(status(&r, &alex).await["devices"], 1);
        // Every phone on this helper counts, whoever registered it and whoever asks.
        let mut sams = register_args();
        sams["device_id"] = json!("ffff0000");
        sams["push_secret"] = json!(NEW_SECRET);
        register(&r, &sams, SAM).unwrap();
        for who in [&alex, &app("ffff0000", Some(SAM)), &app("00000000", Some("tailscale:1"))] {
            let answer = status(&r, who).await;
            assert_eq!((&answer["os"], &answer["devices"]), (&json!(OS), &json!(2)), "{who:?}");
        }
        // The same phone again is still one, and a phone that left is gone from the count.
        register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(status(&r, &alex).await["devices"], 2);
        assert_eq!(r.unregister(&server(), &json!({"device_id": "ffff0000"}), &app("ffff0000", Some(SAM)), SAM), Ok(json!({"removed": true})));
        assert_eq!(status(&r, &alex).await["devices"], 1);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn last_push_at_is_the_callers_phones_last_accepted_notification() {
        let dir = temp("last-push");
        let (base, seen) = serve(vec![canned(200, "{}"), canned(500, "boom"), canned(200, "{}")]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        for id in ["a1b2c3d4", "ffff0000"] {
            r.store.lock().unwrap().register(phone(id, &base)).unwrap();
        }
        let (alex, other, sam) = (app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(ALEX)), app("a1b2c3d4", Some(SAM)));
        let no_phone = Requester { client_id: "client:mac".into(), label: "rex".into(), identity: Some(ALEX.into()), tagged: false };
        for who in [&alex, &other, &sam, &no_phone] {
            assert_eq!(status(&r, who).await["last_push_at"], Value::Null, "{who:?}");
        }
        let one = |id: &str| vec![r.store.lock().unwrap().get(id).unwrap().clone()];
        push_at(&r, &message("Hello"), one("a1b2c3d4"), &[], 1234.9).await;
        assert_eq!(status(&r, &alex).await["last_push_at"], 1234);
        // Only for that phone, and only for the identity it is registered to.
        for who in [&other, &sam, &no_phone] {
            assert_eq!(status(&r, who).await["last_push_at"], Value::Null, "{who:?}");
        }
        // A notification the gateway did not accept changes nothing; the next accepted one does.
        push_at(&r, &message("Hello"), one("a1b2c3d4"), &[], 2000.0).await;
        assert_eq!(status(&r, &alex).await["last_push_at"], 1234);
        push_at(&r, &message("Hello"), one("a1b2c3d4"), &[], 3000.0).await;
        assert_eq!(status(&r, &alex).await["last_push_at"], 3000);
        assert_eq!(seen.lock().unwrap().len(), 3);
        // It is kept in memory only: a helper that starts again knows of none.
        r.write_status();
        assert!(!std::fs::read_to_string(dir.join("status.json")).unwrap().contains("last_push_at"));
        drop(r);
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        assert_eq!(status(&r, &alex).await["last_push_at"], Value::Null);
        // A dry run asks no gateway, so it has nothing to report either.
        let dry_dir = temp("last-push-dry");
        let dry = relay(&dry_dir, true);
        register(&dry, &register_args(), ALEX).unwrap();
        push_at(&dry, &message("Hello"), devices(&dry), &[], 1000.0).await;
        assert_eq!(send_test(&dry, &server(), &alex).await, Ok(json!({"sent": true})));
        assert_eq!(status(&dry, &alex).await["last_push_at"], Value::Null);
        std::fs::remove_dir_all(dir).unwrap();
        std::fs::remove_dir_all(dry_dir).unwrap();
    }

    /// What a payload field may hold by the gateway's rules (`Gateway/src/validate.ts`): a
    /// string of at most this many characters, one of these words, or a string of this form.
    enum Rule {
        Max(usize),
        OneOf(&'static [&'static str]),
        Form(fn(&str) -> bool),
    }

    /// `record`: 1 to 128 characters, none a control character (`\p{Cc}`).
    fn record_form(text: &str) -> bool {
        (1..=128).contains(&text.chars().count()) && !text.chars().any(char::is_control)
    }

    /// `fp`: 16 lowercase hex characters.
    fn fp_form(text: &str) -> bool {
        text.len() == 16 && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }

    const PAYLOAD_FIELDS: [(&str, Rule); 9] = [
        ("server", Rule::Max(512)),
        ("session_id", Rule::Max(256)),
        ("window_id", Rule::Max(256)),
        ("block_id", Rule::Max(256)),
        ("record", Rule::Form(record_form)),
        ("fp", Rule::Form(fp_form)),
        ("at", Rule::Form(crate::policy::is_report_time)),
        ("ask", Rule::Form(fp_form)),
        ("opens", Rule::OneOf(&["pane"])),
    ];
    const APS_FIELDS: [(&str, Rule); 4] = [
        ("sound", Rule::OneOf(&["default"])),
        ("thread-id", Rule::Max(256)),
        ("category", Rule::OneOf(&["AGENT_BLOCKED", "AGENT_BLOCKED_ACT", "AGENT_DONE", "AGENT_DONE_ACT", "NOTICE", crate::push::CHOICE, crate::push::PICK, "QUESTION"])),
        ("interruption-level", Rule::OneOf(&["passive", "active", "time-sensitive"])),
    ];
    const ALERT_FIELDS: [(&str, Rule); 3] = [("title", Rule::Max(120)), ("subtitle", Rule::Max(256)), ("body", Rule::Max(1000))];

    /// `fieldsProblem` of validate.ts: every key but `nested` is a listed one and holds a
    /// string its rule allows.
    fn fields_problem(object: &Value, rules: &[(&str, Rule)], nested: Option<&str>) -> Option<String> {
        for (key, value) in object.as_object()? {
            if Some(key.as_str()) == nested {
                continue;
            }
            let Some((_, rule)) = rules.iter().find(|(name, _)| name == key) else { return Some(format!("{key} is not a field the gateway passes on")) };
            let Some(text) = value.as_str() else { return Some(format!("{key} is not a string")) };
            let allowed = match rule {
                Rule::Max(most) => text.chars().count() <= *most,
                Rule::OneOf(words) => words.contains(&text),
                Rule::Form(holds) => holds(text),
            };
            if !allowed {
                return Some(format!("{key} holds a value the gateway refuses"));
            }
        }
        None
    }

    /// `parsePush` of validate.ts for the body of one `POST /v1/push`, at the gateway's time
    /// `now`: what the gateway would refuse it for, or None.
    fn gateway_problem(body: &Value, now: i64) -> Option<String> {
        let payload = body.get("payload").filter(|p| p.is_object())?;
        if payload.to_string().len() > 4096 {
            return Some("payload is larger than 4096 bytes".into());
        }
        if payload["aps"]["category"] == crate::push::ROOT_REQUEST {
            return root_problem(body, payload);
        }
        let (aps, alert) = (&payload["aps"], &payload["aps"]["alert"]);
        if !aps.is_object() || !alert.is_object() || !alert["title"].is_string() || !alert["body"].is_string() {
            return Some("payload.aps.alert needs a title and a body".into());
        }
        let fields = fields_problem(payload, &PAYLOAD_FIELDS, Some("aps")).or_else(|| fields_problem(aps, &APS_FIELDS, Some("alert"))).or_else(|| fields_problem(alert, &ALERT_FIELDS, None));
        if fields.is_some() {
            return fields;
        }
        let asks = [crate::push::CHOICE, crate::push::PICK, "QUESTION"].contains(&aps.str("category").unwrap_or(""));
        if asks != payload.get("ask").is_some() {
            return Some("ask and its categories go together".into());
        }
        if payload.get("opens").is_some() && aps.str("category") != Some(crate::push::CHOICE) {
            return Some("opens goes with a request that has buttons".into());
        }
        if body.get("push_type").is_some_and(|t| t != "alert") {
            return Some("push_type must be alert".into());
        }
        if body.get("priority").is_some_and(|p| p != 5 && p != 10) {
            return Some("priority must be 5 or 10".into());
        }
        if let Some(id) = body.get("collapse_id") {
            if !id.as_str().is_some_and(|id| (1..=64).contains(&id.len()) && id.bytes().all(|b| (0x21..=0x7e).contains(&b))) {
                return Some("collapse_id must be 1 to 64 visible ASCII characters".into());
            }
        }
        if let Some(at) = body.get("expiration") {
            if !at.as_i64().is_some_and(|at| (now - 60..=now + 3600 + 60).contains(&at)) {
                return Some("expiration is not within the hour".into());
            }
        }
        None
    }

    /// `parseRootRequest` of validate.ts.
    fn root_problem(body: &Value, payload: &Value) -> Option<String> {
        for (object, known) in [(body, &["payload", "push_type", "priority", "expiration", "private"][..]), (payload, &["aps", "server"]), (&payload["aps"], &["category"])] {
            if let Some(key) = object.as_object()?.keys().find(|k| !known.contains(&k.as_str())) {
                return Some(format!("{key} does not go with a root request"));
            }
        }
        let server = payload.str("server").is_some_and(|s| (1..=512).contains(&s.chars().count()) && !s.chars().any(char::is_control));
        let time = body.get("expiration").and_then(Value::as_i64).is_some();
        let rest = body.get("push_type").is_none_or(|t| t == "alert") && body.get("priority").is_none_or(|p| p == 10) && body.get("private").is_none_or(Value::is_boolean);
        (!(server && time && rest)).then(|| "a value the gateway refuses".into())
    }

    #[test]
    fn the_gateways_rules_as_the_tests_mirror_them() {
        let body = |payload: Value| json!({"payload": payload, "push_type": "alert", "priority": 10});
        let good = json!({"aps": {"alert": {"title": "t", "body": "b"}, "category": "NOTICE"}, "server": "s"});
        assert_eq!(gateway_problem(&body(good.clone()), 0), None);
        let with = |path: &[&str], value: Value| {
            let mut p = good.clone();
            let mut at = &mut p;
            for key in path {
                at = &mut at[*key];
            }
            *at = value;
            gateway_problem(&body(p), 0)
        };
        assert!(with(&["badge"], json!("1")).is_some());
        assert!(with(&["server"], json!(7)).is_some());
        assert!(with(&["aps", "badge"], json!("1")).is_some());
        assert!(with(&["aps", "category"], json!("OTHER")).is_some());
        assert!(with(&["aps", "sound"], json!("loud")).is_some());
        assert!(with(&["aps", "interruption-level"], json!("critical")).is_some());
        assert!(with(&["aps", "alert", "title"], json!("x".repeat(121))).is_some());
        assert!(with(&["aps", "alert", "title"], Value::Null).is_some());
        assert!(with(&["aps", "alert", "action"], json!("x")).is_some());
        assert_eq!(with(&["aps", "category"], json!("AGENT_BLOCKED_ACT")), None);
        assert_eq!(with(&["record"], json!("claude")), None);
        assert_eq!(with(&["fp"], json!("d110a7daf17e741b")), None);
        assert_eq!(with(&["at"], json!("2026-12-26T10:00:00Z")), None);
        assert!(with(&["at"], json!("now")).is_some());
        assert!(with(&["ask"], json!("d110a7daf17e741b")).is_some() && with(&["aps", "category"], json!("AGENT_CHOICE")).is_some());
        assert!(with(&["opens"], json!("pane")).is_some());
        for record in [json!(""), json!("r".repeat(129)), json!("cla\nude"), json!(7)] {
            assert!(with(&["record"], record.clone()).is_some(), "{record}");
        }
        for fp in [json!(""), json!("a5beb1b22ff48d5"), json!("d110a7daf17e741b0"), json!("A5BEB1B22FF48D5D"), json!("g5beb1b22ff48d5d")] {
            assert!(with(&["fp"], fp.clone()).is_some(), "{fp}");
        }
        let mut late = body(good.clone());
        late["expiration"] = json!(3661);
        assert!(gateway_problem(&late, 0).is_some());
        late["expiration"] = json!(3660);
        assert_eq!(gateway_problem(&late, 0), None);
    }

    #[tokio::test]
    async fn send_test_sends_one_notification_the_gateway_accepts() {
        let dir = temp("test-payload");
        let (base, seen) = serve(vec![canned(200, r#"{"apns_id":"11111111-2222"}"#)]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let alex = app("a1b2c3d4", Some(ALEX));
        let s = named_server("https://rex.example.ts.net");
        let before = now() as i64;
        assert_eq!(send_test(&r, &s, &alex).await, Ok(json!({"sent": true})));
        let after = now() as i64;

        let seen = seen.lock().unwrap().clone();
        assert_eq!(seen.len(), 1);
        let q = &seen[0];
        assert_eq!((q.method.as_str(), q.path.as_str()), ("POST", "/v1/push"));
        assert_eq!(q.header("authorization"), Some(format!("Bearer {SECRET}a1b2c3d4").as_str()));
        let mut body: Value = serde_json::from_slice(&q.body).unwrap();
        assert_eq!(gateway_problem(&body, after), None);
        // The time it is kept for is the one field that differs from run to run.
        let expiration = body.as_object_mut().unwrap().remove("expiration").unwrap().as_i64().unwrap();
        assert!((before + 3600..=after + 3600).contains(&expiration), "{expiration}");
        assert_eq!(
            body,
            json!({
                "payload": {
                    "aps": {
                        "alert": {"title": crate::app_name!(), "body": "Test notification from rex"},
                        "sound": "default",
                        "category": "NOTICE",
                        "thread-id": "rexduo-test",
                        "interruption-level": "active",
                    },
                    "server": "https://rex.example.ts.net",
                },
                "push_type": "alert",
                "priority": 10,
            })
        );
        // The gateway accepted it, so it is this phone's last notification.
        let at = status(&r, &alex).await["last_push_at"].as_i64().unwrap();
        assert!((before..=after).contains(&at), "{at}");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn send_test_is_only_for_the_identity_that_registered_the_phone() {
        let dir = temp("test-owner");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        let s = named_server("https://rex.example.ts.net");
        let alex = app("a1b2c3d4", Some(ALEX));
        let not_registered = json!({"code": "not_registered", "message": "This phone is not set up for notifications from this computer."});
        // Nobody is registered.
        assert_eq!(send_test(&r, &s, &alex).await, Err(not_registered.clone()));
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        // Someone else's client with this phone's id in its label, another phone of the
        // owner, and a client with no device id: the ones `push_presence` answers
        // `registered: false`.
        let others = [app("a1b2c3d4", Some(SAM)), app("a1b2c3d4", Some("peer:12345")), app("ffff0000", Some(ALEX)), Requester { client_id: "client:mac".into(), label: "rex".into(), identity: Some(ALEX.into()), tagged: false }];
        for other in &others {
            assert_eq!(r.act(&s, "push_presence", &json!({"active": false}), other).await.0.unwrap(), json!({"registered": false}), "{other:?}");
            assert_eq!(send_test(&r, &s, other).await, Err(not_registered.clone()), "{other:?}");
        }
        // A client the server did not identify is refused before that.
        assert_eq!(send_test(&r, &s, &app("a1b2c3d4", None)).await.unwrap_err()["code"], "refused");
        // None of them sent anything or used up the owner's test.
        assert!(seen.lock().unwrap().is_empty());
        assert!(r.tests.lock().unwrap().is_empty());
        assert_eq!(send_test(&r, &s, &alex).await, Ok(json!({"sent": true})));
        assert_eq!(seen.lock().unwrap().len(), 1);
        for other in &others {
            assert_eq!(status(&r, other).await["last_push_at"], Value::Null, "{other:?}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_phone_gets_one_test_every_ten_seconds() {
        let dir = temp("test-soon");
        let (base, seen) = serve(vec![canned(200, "{}"), canned(200, "{}")]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        let s = named_server("https://rex.example.ts.net");
        for id in ["a1b2c3d4", "ffff0000"] {
            r.store.lock().unwrap().register(phone(id, &base)).unwrap();
        }
        let (alex, other) = (app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(ALEX)));
        let too_soon = json!({"code": "test_too_soon", "message": "A test notification was sent a moment ago. Try again in a few seconds."});
        assert_eq!(send_test(&r, &s, &alex).await, Ok(json!({"sent": true})));
        assert_eq!(send_test(&r, &s, &alex).await, Err(too_soon.clone()));
        assert_eq!(seen.lock().unwrap().len(), 1, "the second one asked the gateway nothing");
        // Each phone has its own.
        assert_eq!(send_test(&r, &s, &other).await, Ok(json!({"sent": true})));
        assert_eq!(send_test(&r, &s, &other).await, Err(too_soon.clone()));
        assert_eq!(seen.lock().unwrap().len(), 2);

        assert_eq!(TEST_INTERVAL, Duration::from_secs(10));
        let t = Instant::now() + Duration::from_secs(60);
        assert_eq!(r.take_test_slot("00000001", t), Ok(()));
        assert_eq!(r.take_test_slot("00000001", t + Duration::from_millis(9_999)), Err(too_soon.clone()));
        assert_eq!(r.take_test_slot("00000002", t + Duration::from_secs(5)), Ok(()));
        // A refused one does not move the next one further out.
        assert_eq!(r.take_test_slot("00000001", t + Duration::from_secs(10)), Ok(()));
        assert_eq!(r.take_test_slot("00000002", t + Duration::from_secs(14)), Err(too_soon.clone()));
        assert_eq!(r.take_test_slot("00000002", t + Duration::from_secs(15)), Ok(()));
        // A clock that reads earlier than the last test never frees the slot early.
        assert_eq!(r.take_test_slot("00000002", t), Err(too_soon));
        // Nothing older than ten seconds is kept.
        assert_eq!(r.take_test_slot("00000003", t + Duration::from_secs(600)), Ok(()));
        assert_eq!(r.tests.lock().unwrap().len(), 1);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn each_answer_of_the_gateway_to_a_test_has_its_error() {
        let dir = temp("test-outcomes");
        capture_log();
        let (base, seen) = serve(vec![
            canned(200, r#"{"apns_id":"11111111-2222"}"#),
            canned(410, r#"{"error":"unregistered","reason":"Unregistered"}"#),
            canned(429, r#"{"error":"rate_limited","message":"slow down"}"#),
            canned(500, "boom"),
            canned(502, r#"{"error":"apns_unreachable"}"#),
            canned(503, ""),
            canned(401, UNAUTHORIZED),
            canned(400, r#"{"error":"bad_request"}"#),
        ])
        .await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        let s = named_server("https://rex.example.ts.net");
        // One phone per answer, in the order the gateway gives them.
        let cases = [
            ("00000200", None),
            ("00000410", Some("phone_gone")),
            ("00000429", Some("limit_reached")),
            ("00000500", Some("no_connection")),
            ("00000502", Some("no_connection")),
            ("00000503", Some("no_connection")),
            ("00000401", Some("phone_gone")),
            ("00000400", Some("no_connection")),
        ];
        for (id, _) in cases {
            r.store.lock().unwrap().register(phone(id, &base)).unwrap();
        }
        let mut replies = vec![];
        for (id, code) in cases {
            let outcome = send_test(&r, &s, &app(id, Some(ALEX))).await;
            match code {
                None => assert_eq!(outcome, Ok(json!({"sent": true})), "{id}"),
                Some(code) => assert_eq!(outcome.as_ref().unwrap_err()["code"], code, "{id}"),
            }
            replies.push(outcome.map_or_else(|e| e.to_string(), |v| v.to_string()));
        }
        assert_eq!(seen.lock().unwrap().len(), 8, "one request per test, no retry");
        // The sentences an app may show.
        let message = |code: &str| replies.iter().filter_map(|r| serde_json::from_str::<Value>(r).ok()).find(|v| v["code"] == code).unwrap()["message"].as_str().unwrap().to_string();
        assert_eq!(message("phone_gone"), "This phone's notification address is no longer valid. Set up notifications on it again.");
        assert_eq!(message("limit_reached"), "The notification service has sent as many notifications as it allows for now. Try again later.");
        assert_eq!(message("no_connection"), "The notification service could not be reached.");
        // The registrations fare as after any push: the phone the gateway dropped is gone,
        // and one refusal of a secret is not yet the end of it.
        let left: Vec<String> = devices(&r).iter().map(|d| d.device_id.clone()).collect();
        assert_eq!(left, ["00000200", "00000429", "00000500", "00000502", "00000503", "00000401", "00000400"]);
        // Only the accepted one counts as a notification that was sent.
        for (id, code) in cases {
            assert_eq!(status(&r, &app(id, Some(ALEX))).await["last_push_at"].is_null(), code.is_some(), "{id}");
        }
        // Neither a reply nor the log holds a secret or free text from the other end.
        let log = captured_log();
        assert!(log.contains("test notification asked for by Alex's iPhone #00000200"));
        for text in replies.iter().chain([&log]) {
            assert!(!text.contains(SECRET) && !text.contains("slow down") && !text.contains("boom"), "{text}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_gateway_that_is_not_there_is_no_connection() {
        let dir = temp("test-unreachable");
        let base = format!("http://{NOWHERE}");
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let alex = app("a1b2c3d4", Some(ALEX));
        let e = send_test(&r, &named_server("https://rex.example.ts.net"), &alex).await.unwrap_err();
        assert_eq!(e, json!({"code": "no_connection", "message": "The notification service could not be reached."}));
        assert_eq!(devices(&r).len(), 1);
        assert_eq!(status(&r, &alex).await["last_push_at"], Value::Null);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_test_is_sent_while_pteron_is_open_on_the_phone() {
        let dir = temp("test-foreground");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let s = named_server("https://rex.example.ts.net");
        let alex = app("a1b2c3d4", Some(ALEX));
        // The app says it is in the foreground.
        assert_eq!(r.act(&s, "push_presence", &json!({"active": true}), &alex).await.0.unwrap(), json!({"registered": true}));
        assert!(s.st.lock().unwrap().backgrounded.is_empty());
        // An agent's push that used up its allowance is held back.
        while r.limiter.lock().unwrap().allow("a1b2c3d4", 1000.0) {}
        push_at(&r, &message("Hello"), devices(&r), &[], 1000.0).await;
        assert!(seen.lock().unwrap().is_empty());
        // The test goes out all the same.
        assert_eq!(send_test(&r, &s, &alex).await, Ok(json!({"sent": true})));
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        let body: Value = serde_json::from_slice(&seen[0].body).unwrap();
        assert_eq!(body["payload"]["aps"]["thread-id"], "rexduo-test");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_test_to_a_phone_the_gateway_dropped_ends_its_registration() {
        let dir = temp("test-gone");
        let (base, seen) = serve(vec![canned(410, r#"{"error":"unregistered","reason":"BadDeviceToken"}"#)]).await;
        // A dry-run relay, so `register` posts no desktop notice, with a sender that does send.
        let r = relay_with(&dir, true, Sender::Gateway, &[&base]);
        let s = named_server("https://rex.example.ts.net");
        let alex = app("a1b2c3d4", Some(ALEX));
        let mut args = register_args();
        args["gateway"] = json!(base);
        register(&r, &args, ALEX).unwrap();
        assert_eq!(send_test(&r, &s, &alex).await.unwrap_err()["code"], "phone_gone");
        // As after any push the gateway answers that way: the phone is unregistered, here
        // and in devices.json, it is told so the next time it asks, and that secret is not
        // taken again.
        assert!(devices(&r).is_empty());
        assert!(DeviceStore::open(dir.join("devices.json")).devices.is_empty());
        let answer = status(&r, &alex).await;
        assert_eq!((&answer["registered"], &answer["devices"], &answer["last_push_at"]), (&json!(false), &json!(0), &Value::Null));
        assert_eq!(register(&r, &args, ALEX).unwrap_err()["code"], "secret_dropped");
        // The next test finds no registration; the gateway is not asked.
        r.tests.lock().unwrap().clear();
        assert_eq!(send_test(&r, &s, &alex).await.unwrap_err()["code"], "not_registered");
        assert_eq!(seen.lock().unwrap().len(), 1);
        // With a new secret the phone is back.
        args["push_secret"] = json!(NEW_SECRET);
        assert_eq!(register(&r, &args, ALEX).unwrap()["registered"], true);
        std::fs::remove_dir_all(dir).unwrap();
    }

    async fn set_paused(r: &Relay, who: &Requester, paused: bool) -> Result<Value, Value> {
        let (outcome, after) = r.act(&server(), "set_push_paused", &json!({"paused": paused}), who).await;
        assert!(after.is_none());
        outcome
    }

    fn paused(r: &Relay, id: &str) -> bool {
        r.store.lock().unwrap().get(id).unwrap().paused
    }

    /// An agent's notification about a pane of the server named `server`.
    fn agent_event(server: &str) -> PushIntent {
        let mut i = PushIntent::new(PushCategory::Notice, BlockRef { server: server.into(), at: String::new(), session_id: "session:1".into(), block_id: "block:1".into() });
        i.headline = Some("Deploy".into());
        i.text = Some("Hello".into());
        i
    }

    #[tokio::test]
    async fn a_paused_phone_gets_nothing_and_resumes_with_the_secret_the_helper_holds() {
        const NAME: &str = "https://rex.example.ts.net";
        let dir = temp("pause");
        capture_log();
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        // One watched server, which is where the agent's event comes from.
        let r = relay_watching(vec![None], &dir, false, Sender::Gateway, &[&base]);
        r.servers[0].st.lock().unwrap().name = NAME.into();
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let alex = app("a1b2c3d4", Some(ALEX));
        let before = devices(&r)[0].clone();

        assert_eq!(set_paused(&r, &alex, true).await, Ok(json!({"paused": true, "registered": true})));
        // The registration is as it was but for the pause: same secret, gateway and owner.
        let now_paused = devices(&r)[0].clone();
        assert!(now_paused.paused);
        assert_eq!((&now_paused.push_secret, &now_paused.gateway, &now_paused.owner, &now_paused.registered_at), (&before.push_secret, &before.gateway, &before.owner, &before.registered_at));
        // An agent's event, from the event to the gateway and at the last step alone: no
        // notification is composed and the gateway gets no request.
        r.clone().dispatch(agent_event(NAME)).await;
        push_at(&r, &message("Hello"), devices(&r), &[], 1000.0).await;
        assert!(seen.lock().unwrap().is_empty());
        assert!(!captured_log().contains("push NOTICE"));
        assert_eq!(status(&r, &alex).await["last_push_at"], Value::Null);
        // Presence is still taken, and says the phone is registered.
        let s = server();
        assert_eq!(r.act(&s, "push_presence", &json!({"active": false}), &alex).await.0.unwrap(), json!({"registered": true}));
        assert!(s.st.lock().unwrap().backgrounded.contains("client:a1b2c3d4"));
        // Pausing a paused phone is the same answer.
        assert_eq!(set_paused(&r, &alex, true).await, Ok(json!({"paused": true, "registered": true})));

        // Resumed: the next event goes out, with the secret the helper held all along.
        assert_eq!(set_paused(&r, &alex, false).await, Ok(json!({"paused": false, "registered": true})));
        r.clone().dispatch(agent_event(NAME)).await;
        let seen = seen.lock().unwrap().clone();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].path, "/v1/push");
        assert_eq!(seen[0].header("authorization"), Some(format!("Bearer {SECRET}a1b2c3d4").as_str()));
        let log = captured_log();
        assert!(log.contains("push NOTICE") && log.contains("notifications paused by") && log.contains("notifications resumed by"), "{log}");
        assert!(!log.contains(SECRET));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_pause_survives_a_restart_of_the_helper() {
        let dir = temp("pause-restart");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let alex = app("a1b2c3d4", Some(ALEX));
        set_paused(&r, &alex, true).await.unwrap();
        drop(r);
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        assert!(paused(&r, "a1b2c3d4"));
        assert_eq!(status(&r, &alex).await["paused"], true);
        push_at(&r, &message("Hello"), devices(&r), &[], 1000.0).await;
        assert!(seen.lock().unwrap().is_empty());
        set_paused(&r, &alex, false).await.unwrap();
        drop(r);
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        assert!(!paused(&r, "a1b2c3d4"));
        push_at(&r, &message("Hello"), devices(&r), &[], 1000.0).await;
        assert_eq!(seen.lock().unwrap().len(), 1);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn pausing_is_only_for_the_identity_that_registered_the_phone() {
        let dir = temp("pause-owner");
        let r = relay(&dir, true);
        let s = server();
        let alex = app("a1b2c3d4", Some(ALEX));
        let not_registered = json!({"code": "not_registered", "message": "This phone is not set up for notifications from this computer."});
        // Nobody is registered.
        assert_eq!(set_paused(&r, &alex, true).await, Err(not_registered.clone()));
        register(&r, &register_args(), ALEX).unwrap();
        // Someone else's client with this phone's id in its label, another phone of the
        // owner, and a client with no device id: the ones `push_presence` answers
        // `registered: false`. None of them pauses the phone.
        let others = [app("a1b2c3d4", Some(SAM)), app("a1b2c3d4", Some("peer:12345")), app("ffff0000", Some(ALEX)), Requester { client_id: "client:mac".into(), label: "rex".into(), identity: Some(ALEX.into()), tagged: false }];
        for other in &others {
            assert_eq!(r.act(&s, "push_presence", &json!({"active": false}), other).await.0.unwrap(), json!({"registered": false}), "{other:?}");
            assert_eq!(set_paused(&r, other, true).await, Err(not_registered.clone()), "{other:?}");
            assert!(!paused(&r, "a1b2c3d4"), "{other:?}");
        }
        // A client the server did not identify is refused before that.
        assert_eq!(set_paused(&r, &app("a1b2c3d4", None), true).await.unwrap_err()["code"], "refused");
        // Nor do they resume a phone its owner paused.
        assert_eq!(set_paused(&r, &alex, true).await, Ok(json!({"paused": true, "registered": true})));
        for other in &others {
            assert_eq!(set_paused(&r, other, false).await, Err(not_registered.clone()), "{other:?}");
        }
        assert!(paused(&r, "a1b2c3d4"));
        // The argument is a boolean and it is required.
        for args in [json!({}), json!({"paused": "true"}), json!({"paused": 1}), json!({"paused": null})] {
            assert_eq!(r.act(&s, "set_push_paused", &args, &alex).await.0.unwrap_err()["code"], "bad_request", "{args}");
        }
        assert!(paused(&r, "a1b2c3d4"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_paused_phone_gets_no_test_notification() {
        let dir = temp("pause-test");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let r = relay_with(&dir, false, Sender::Gateway, &[&base]);
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let s = named_server("https://rex.example.ts.net");
        let alex = app("a1b2c3d4", Some(ALEX));
        set_paused(&r, &alex, true).await.unwrap();
        let e = send_test(&r, &s, &alex).await.unwrap_err();
        assert_eq!(e, json!({"code": "paused", "message": "Notifications from this computer are paused on this phone."}));
        // The gateway was not asked, and the phone's one test of these ten seconds is unused.
        assert!(seen.lock().unwrap().is_empty());
        assert!(r.tests.lock().unwrap().is_empty());
        set_paused(&r, &alex, false).await.unwrap();
        assert_eq!(send_test(&r, &s, &alex).await, Ok(json!({"sent": true})));
        assert_eq!(seen.lock().unwrap().len(), 1);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn registering_again_keeps_a_pause_for_the_same_secret_and_ends_it_for_a_new_one() {
        let dir = temp("pause-register");
        let r = relay(&dir, true);
        let alex = app("a1b2c3d4", Some(ALEX));
        let with = |secret: &str, paused: Option<bool>| {
            let mut args = register_args();
            args["push_secret"] = json!(secret);
            if let Some(p) = paused {
                args["paused"] = json!(p);
            }
            args
        };
        let usual = json!({"registered": true, "devices": 1, "push_enabled": false, "helper_version": VERSION});
        // A first registration is not paused.
        assert_eq!(register(&r, &with(SECRET, None), ALEX).unwrap(), usual);
        assert!(!paused(&r, "a1b2c3d4"));
        // The same secret again, as the app sends it after every connect: the pause stays.
        set_paused(&r, &alex, true).await.unwrap();
        assert_eq!(register(&r, &with(SECRET, None), ALEX).unwrap(), usual);
        assert!(paused(&r, "a1b2c3d4"));
        assert_eq!(devices(&r)[0].push_secret, SECRET);
        // A new secret is stored and the phone is resumed.
        assert_eq!(register(&r, &with(NEW_SECRET, None), ALEX).unwrap(), usual);
        assert!(!paused(&r, "a1b2c3d4"));
        assert_eq!(devices(&r)[0].push_secret, NEW_SECRET);
        // `paused` in the call sets the value at once: with the same secret, with a new
        // one, and for a phone that was not registered.
        assert_eq!(register(&r, &with(NEW_SECRET, Some(true)), ALEX).unwrap(), usual);
        assert!(paused(&r, "a1b2c3d4"));
        assert_eq!(register(&r, &with(NEW_SECRET, Some(false)), ALEX).unwrap(), usual);
        assert!(!paused(&r, "a1b2c3d4"));
        assert_eq!(register(&r, &with(SECRET, Some(true)), ALEX).unwrap(), usual);
        assert!(paused(&r, "a1b2c3d4"));
        assert_eq!(devices(&r)[0].push_secret, SECRET);
        assert_eq!(r.unregister(&server(), &json!({"device_id": "a1b2c3d4"}), &alex, ALEX), Ok(json!({"removed": true})));
        assert_eq!(register(&r, &with(SECRET, Some(true)), ALEX).unwrap(), usual);
        assert!(paused(&r, "a1b2c3d4"));
        // A registration after an unregister starts resumed, like a first one.
        assert_eq!(r.unregister(&server(), &json!({"device_id": "a1b2c3d4"}), &alex, ALEX), Ok(json!({"removed": true})));
        assert_eq!(register(&r, &with(SECRET, None), ALEX).unwrap(), usual);
        assert!(!paused(&r, "a1b2c3d4"));
        // The value is on disk each time, and anything but a boolean is refused whole.
        set_paused(&r, &alex, true).await.unwrap();
        assert!(DeviceStore::open(dir.join("devices.json")).devices[0].paused);
        let mut bad = with(NEW_SECRET, None);
        bad["paused"] = json!("yes");
        assert_eq!(register(&r, &bad, ALEX).unwrap_err()["code"], "bad_request");
        assert_eq!((devices(&r)[0].push_secret.as_str(), paused(&r, "a1b2c3d4")), (SECRET, true));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn helper_status_says_whether_the_callers_phone_is_paused() {
        let dir = temp("pause-status");
        let r = relay(&dir, true);
        let (alex, other, sam) = (app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(ALEX)), app("a1b2c3d4", Some(SAM)));
        let no_phone = Requester { client_id: "client:mac".into(), label: "rex".into(), identity: Some(ALEX.into()), tagged: false };
        // No registration: not paused.
        assert_eq!(status(&r, &alex).await["paused"], false);
        register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(status(&r, &alex).await["paused"], false);
        set_paused(&r, &alex, true).await.unwrap();
        let answer = status(&r, &alex).await;
        assert_eq!((&answer["paused"], &answer["registered"], &answer["devices"]), (&json!(true), &json!(true), &json!(1)));
        // Only for that phone, and only for the identity it is registered to.
        for who in [&other, &sam, &no_phone] {
            let answer = status(&r, who).await;
            assert_eq!((&answer["paused"], &answer["registered"]), (&json!(false), &json!(false)), "{who:?}");
        }
        set_paused(&r, &alex, false).await.unwrap();
        assert_eq!(status(&r, &alex).await["paused"], false);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn pausing_one_phone_leaves_the_others_on_the_helper_receiving() {
        const NAME: &str = "https://rex.example.ts.net";
        let dir = temp("pause-other");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let r = relay_watching(vec![None], &dir, false, Sender::Gateway, &[&base]);
        r.servers[0].st.lock().unwrap().name = NAME.into();
        for id in ["a1b2c3d4", "ffff0000"] {
            r.store.lock().unwrap().register(phone(id, &base)).unwrap();
        }
        let (alex, other) = (app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(ALEX)));
        set_paused(&r, &alex, true).await.unwrap();
        assert_eq!((paused(&r, "a1b2c3d4"), paused(&r, "ffff0000")), (true, false));
        r.clone().dispatch(agent_event(NAME)).await;
        // One request, with the other phone's secret.
        {
            let seen = seen.lock().unwrap();
            assert_eq!(seen.len(), 1);
            assert_eq!(seen[0].header("authorization"), Some(format!("Bearer {SECRET}ffff0000").as_str()));
        }
        assert_eq!(status(&r, &alex).await["last_push_at"], Value::Null);
        assert!(status(&r, &other).await["last_push_at"].is_i64());
        assert_eq!(status(&r, &other).await["paused"], false);
        // The other phone's test goes out as well; the paused one's does not.
        let s = named_server(NAME);
        assert_eq!(send_test(&r, &s, &other).await, Ok(json!({"sent": true})));
        assert_eq!(send_test(&r, &s, &alex).await.unwrap_err()["code"], "paused");
        assert_eq!(seen.lock().unwrap().len(), 2);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn each_phone_is_notified_with_its_own_secret_only() {
        const NAME: &str = "https://rex.example.ts.net";
        let dir = temp("own-secret");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let r = relay_watching(vec![None], &dir, false, Sender::Gateway, &[&base]);
        r.servers[0].st.lock().unwrap().name = NAME.into();
        let (first, second) = (Device::new("a1b2c3d4", &base, SECRET, "sandbox", ALEX), Device::new("ffff0000", &base, NEW_SECRET, "sandbox", SAM));
        for d in [&first, &second] {
            r.store.lock().unwrap().register(d.clone()).unwrap();
        }
        let bearers = || -> Vec<String> { seen.lock().unwrap().iter().map(|q| q.header("authorization").unwrap().to_string()).collect() };

        // One agent event: one request per phone, each with the secret that phone registered.
        r.clone().dispatch(agent_event(NAME)).await;
        assert_eq!(bearers(), [format!("Bearer {}", first.push_secret), format!("Bearer {}", second.push_secret)]);
        for (q, (own, other)) in seen.lock().unwrap().iter().zip([(&first, &second), (&second, &first)]) {
            let sent = format!("{:?}{}", q.headers, String::from_utf8_lossy(&q.body));
            assert!(sent.contains(&own.push_secret) && !sent.contains(&other.push_secret), "the request for #{}", own.device_id);
        }

        // With the first phone paused, the next event is one request, with the second's secret.
        set_paused(&r, &app("a1b2c3d4", Some(ALEX)), true).await.unwrap();
        r.clone().dispatch(agent_event(NAME)).await;
        let all = bearers();
        assert_eq!(all.len(), 3);
        assert_eq!(all[2], format!("Bearer {}", second.push_secret));
        let last = seen.lock().unwrap()[2].clone();
        assert!(!format!("{:?}{}", last.headers, String::from_utf8_lossy(&last.body)).contains(&first.push_secret));
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// devices.json in a state folder that can't be written: no change is answered as made,
    /// and the helper keeps the registrations the file has.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_change_that_could_not_be_saved_is_refused_and_nothing_changes() {
        use std::os::unix::fs::PermissionsExt;
        let dir = temp("not-saved");
        let r = relay(&dir, true);
        let alex = app("a1b2c3d4", Some(ALEX));
        register(&r, &register_args(), ALEX).unwrap();
        let file = dir.join("devices.json");
        let on_disk = || std::fs::read(&file).unwrap();
        let before = on_disk();
        let lock = |mode: u32| std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(mode)).unwrap();
        let not_saved = json!({"code": "not_saved", "message": concat!(crate::beacon_name!(), " couldn't save that. Try again.")});

        lock(0o500);
        // A pause.
        assert_eq!(set_paused(&r, &alex, true).await, Err(not_saved.clone()));
        assert!(!paused(&r, "a1b2c3d4"));
        assert_eq!(status(&r, &alex).await["paused"], false);
        // A registration that sets the pause, and one of a second phone.
        let mut pausing = register_args();
        pausing["paused"] = json!(true);
        assert_eq!(register(&r, &pausing, ALEX), Err(not_saved.clone()));
        assert!(!paused(&r, "a1b2c3d4"));
        let mut second = register_args();
        second["device_id"] = json!("ffff0000");
        second["push_secret"] = json!(NEW_SECRET);
        assert_eq!(r.register(&server(), &second, &app("ffff0000", Some(ALEX)), ALEX), Err(not_saved.clone()));
        assert_eq!(devices(&r).len(), 1);
        // Taking the phone out.
        assert_eq!(r.unregister(&server(), &json!({"device_id": "a1b2c3d4"}), &alex, ALEX), Err(not_saved.clone()));
        assert_eq!(devices(&r).len(), 1);
        assert_eq!(on_disk(), before);

        // Writable again: the same requests go through.
        lock(0o700);
        assert_eq!(set_paused(&r, &alex, true).await, Ok(json!({"paused": true, "registered": true})));
        assert!(paused(&r, "a1b2c3d4"));
        assert_ne!(on_disk(), before);
        assert_eq!(r.unregister(&server(), &json!({"device_id": "a1b2c3d4"}), &alex, ALEX), Ok(json!({"removed": true})));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn helper_status_counts_the_phones_someone_else_registered() {
        let dir = temp("other-phones");
        let r = relay(&dir, true);
        let (alex, sam) = (app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(SAM)));
        assert_eq!(status(&r, &alex).await["other_phones"], 0);
        // Alex registers two phones, Sam one.
        let phone = |id: &str, secret: &str| {
            let mut args = register_args();
            args["device_id"] = json!(id);
            args["push_secret"] = json!(secret);
            args
        };
        register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(r.register(&server(), &phone("0000aaaa", &"B".repeat(43)), &app("0000aaaa", Some(ALEX)), ALEX).map(|v| v["devices"].clone()), Ok(json!(2)));
        assert_eq!(r.register(&server(), &phone("ffff0000", NEW_SECRET), &sam, SAM).map(|v| v["devices"].clone()), Ok(json!(3)));
        // Each sees the phones that are not theirs; someone with none sees all of them.
        for (who, others) in [(&alex, 1), (&sam, 2), (&app("00000000", Some("tailscale:1")), 3)] {
            let answer = status(&r, who).await;
            assert_eq!((&answer["devices"], &answer["other_phones"]), (&json!(3), &json!(others)), "{who:?}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    // MARK: Desk presence

    const DESK_SERVER: &str = "https://rex.example.ts.net";
    const T0: f64 = 1_800_000_000.0;
    /// Thirty-two bytes 0..32, as base64url: Alex's phone's presence key.
    const PRESENCE_KEY: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
    type SeenLog = Arc<Mutex<Vec<crate::net::testing::Seen>>>;

    fn moment(s: f64) -> Moment {
        Moment { wall: T0 + s, mono: Some(s) }
    }

    /// A relay that watches one server, `DESK_SERVER`, with Alex's phone registered at a test
    /// gateway that answers `answers`, and a computer the test controls.
    async fn desk_relay(tag: &str, answers: Vec<crate::net::testing::Canned>) -> (Arc<Relay>, Arc<TestSense>, SeenLog, PathBuf) {
        let dir = temp(tag);
        let (base, seen) = serve(answers).await;
        let sense = Arc::new(TestSense::default());
        let r = relay_sensing(vec![None], &dir, false, Sender::Gateway, &[&base], sense.clone());
        r.servers[0].st.lock().unwrap().name = DESK_SERVER.into();
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        (r, sense, seen, dir)
    }

    /// `desk_relay`, with Alex's phone holding its presence key.
    async fn keyed_relay(tag: &str, answers: Vec<crate::net::testing::Canned>) -> (Arc<Relay>, Arc<TestSense>, SeenLog, PathBuf) {
        let (r, sense, seen, dir) = desk_relay(tag, answers).await;
        let mut d = devices(&r)[0].clone();
        d.presence_key = Some(PRESENCE_KEY.into());
        r.store.lock().unwrap().register(d).unwrap();
        (r, sense, seen, dir)
    }

    /// The same helper started again on the same folder, as after a restart.
    fn restarted(dir: &std::path::Path, base: &str) -> Arc<Relay> {
        let r = relay_sensing(vec![None], dir, false, Sender::Gateway, &[base], Arc::new(TestSense::default()));
        r.servers[0].st.lock().unwrap().name = DESK_SERVER.into();
        r
    }

    fn desk_event(category: PushCategory, record: &str) -> PushIntent {
        let mut i = PushIntent::new(category, BlockRef { server: DESK_SERVER.into(), at: String::new(), session_id: "session:1".into(), block_id: "block:b1".into() });
        i.agent = Some("claude".into());
        i.text = Some("Which database?".into());
        if category != PushCategory::Notice {
            i.record_id = Some(record.into());
            i.state = Some(if category == PushCategory::Blocked { "blocked" } else { "done" }.into());
        }
        i
    }

    /// The agent's server as it lists its app clients: the MacBook's Rex app (bridged here
    /// through SSH, so not this computer's desk) and Alex's phone.
    fn desk_clients() -> Vec<ClientSnapshot> {
        vec![
            ClientSnapshot {
                client_id: "client:mac".into(),
                kind: Some("app".into()),
                platform: Some("macos".into()),
                label: Some("MBP_M4MAX".into()),
                connection_state: Some("connected".into()),
                pid: Some(4242),
                ..Default::default()
            },
            ClientSnapshot {
                client_id: "client:a1b2c3d4".into(),
                kind: Some("app".into()),
                platform: Some("ios".into()),
                label: Some("Alex's iPhone #a1b2c3d4".into()),
                connection_state: Some("connected".into()),
                ..Default::default()
            },
        ]
    }

    fn mac_tag() -> String {
        PresenceKey::parse(PRESENCE_KEY).unwrap().tag("MBP_M4MAX")
    }

    async fn desk_push(r: &Arc<Relay>, i: &PushIntent, here: bool, clients: &[ClientSnapshot], at: Moment) {
        desk_push_on(r, i, here, clients, &[], at).await;
    }

    /// `desk_push`, for an event whose server lists `on_server`.
    async fn desk_push_on(r: &Arc<Relay>, i: &PushIntent, here: bool, clients: &[ClientSnapshot], on_server: &[ClientSnapshot], at: Moment) {
        let msg = PushMessage::compose(i, &BlockContext::default());
        r.deliver(i, &msg, devices(r), clients, on_server, here, at).await;
    }

    fn bodies(seen: &SeenLog) -> Vec<Value> {
        seen.lock().unwrap().iter().map(|q| serde_json::from_slice(&q.body).unwrap()).collect()
    }

    fn held(r: &Relay) -> usize {
        r.holds.lock().unwrap().parked().len()
    }

    /// Waits for `n` requests, five seconds at most.
    async fn requests(seen: &SeenLog, n: usize) -> usize {
        for _ in 0..500 {
            if seen.lock().unwrap().len() >= n {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        seen.lock().unwrap().len()
    }

    const HELD: &str = r#"{"held":true,"retry_after":60}"#;

    #[tokio::test]
    async fn without_a_presence_key_a_push_names_no_desk_and_is_stacked_per_server() {
        let (r, _, seen, dir) = desk_relay("desk-no-key", vec![canned(200, "{}")]).await;
        // What a phone app that sends no presence key gets, whatever desks show the server.
        desk_push_on(&r, &desk_event(PushCategory::Blocked, ""), false, &[], &desk_clients(), moment(0.0)).await;
        desk_push_on(&r, &desk_event(PushCategory::Notice, ""), false, &[], &desk_clients(), moment(1.0)).await;
        let sent = bodies(&seen);
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[0]["payload"]["aps"]["thread-id"], DESK_SERVER);
        assert_eq!(sent[1]["collapse_id"], "b1-n");
        for b in &sent {
            assert!(b.get("hold_if_desk").is_none());
            let mut keys: Vec<&str> = b.as_object().unwrap().keys().map(String::as_str).collect();
            keys.sort();
            assert_eq!(keys, ["collapse_id", "expiration", "payload", "priority", "push_type"]);
        }
        // No lease is written for it either, and nothing of the desk switch is left.
        r.lease_tick(false).await;
        assert_eq!(seen.lock().unwrap().len(), 2);
        assert!(!dir.join("desk.json").exists());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_fresh_push_names_the_desks_that_show_its_server_under_the_phones_key() {
        let (r, _, seen, dir) = keyed_relay("desk-tags", vec![canned(200, "{}")]).await;
        desk_push_on(&r, &desk_event(PushCategory::Blocked, "r1"), false, &[], &desk_clients(), moment(0.0)).await;
        let sent = bodies(&seen);
        assert_eq!(sent[0]["hold_if_desk"], json!([mac_tag()]));
        // A server no desk shows: no field.
        desk_push_on(&r, &desk_event(PushCategory::Notice, ""), false, &[], &desk_clients()[1..], moment(1.0)).await;
        assert!(bodies(&seen)[1].get("hold_if_desk").is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_the_gateway_holds_waits_takes_no_rate_limit_and_goes_when_a_probe_is_sent() {
        let mut answers: Vec<_> = (0..12).map(|_| canned(202, HELD)).collect();
        answers.extend([canned(200, "{}"), canned(200, "{}")]);
        let (r, _, seen, dir) = keyed_relay("desk-remote", answers).await;
        // Twelve questions, more than the burst of ten: holding uses up no allowance.
        for n in 0..12 {
            let mut q = desk_event(PushCategory::Blocked, "r1");
            q.block.block_id = format!("block:{n}");
            desk_push_on(&r, &q, false, &[], &desk_clients(), Moment::now()).await;
        }
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (12, 12));
        assert!(r.holds.lock().unwrap().parked().iter().all(|p| p.remote));
        assert!(r.limiter.lock().unwrap().allow("a1b2c3d4", now()), "the tokens were given back");
        // This computer's desk plays no part, and nothing is due before its cap.
        assert!(r.holds.lock().unwrap().due(Moment::now(), |_| true).is_empty());
        // A minute on, the oldest is asked about again. Its server can't be asked here, so it
        // names no desk and goes; then the phone's other questions of that server go too.
        let minute_ago = Moment { wall: now() - 61.0, mono: Some(crate::desk::mono() - 61.0) };
        r.holds.lock().unwrap().asked("a1b2c3d4", DESK_SERVER, minute_ago);
        r.probe_held(&[]).await;
        let sent = bodies(&seen);
        // The probe, then the others as far as the allowance goes (the test took one token
        // above): the three left wait for the next look.
        assert_eq!(sent.len(), 12 + 9);
        assert!(sent[12..].iter().all(|b| b.get("hold_if_desk").is_none()));
        assert_eq!(held(&r), 3);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_probe_held_again_keeps_the_question_and_its_wait() {
        let (r, _, seen, dir) = keyed_relay("desk-probe", vec![canned(202, HELD), canned(202, HELD), canned(200, "{}")]).await;
        let q = desk_event(PushCategory::Blocked, "r1");
        let first = Moment::now();
        desk_push_on(&r, &q, false, &[], &desk_clients(), first).await;
        assert_eq!(held(&r), 1);
        let d = devices(&r)[0].clone();
        let m = PushMessage::compose(&q, &BlockContext::default()).stacked();
        let again = r.send_one(&d, &q, &m, SendKind::Probe, &desk_clients(), Moment::now()).await;
        assert_eq!(again, Some(SendResult::Held(60)));
        assert_eq!(bodies(&seen)[1]["hold_if_desk"], json!([mac_tag()]), "a probe names the desk again");
        assert_eq!((held(&r), r.holds.lock().unwrap().parked()[0].parked_at), (1, first.wall));
        // Sent: nobody is at that desk now.
        assert!(matches!(r.send_one(&d, &q, &m, SendKind::Probe, &desk_clients(), Moment::now()).await, Some(SendResult::Sent(_))));
        assert_eq!(held(&r), 0);
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A question as the policy makes it from a report: it names its wait.
    fn desk_question(record: &str, text: &str) -> PushIntent {
        let mut q = desk_event(PushCategory::Blocked, record);
        q.text = Some(text.into());
        q.fp = Some(crate::policy::fingerprint("blocked", None, Some(text)));
        q
    }

    #[tokio::test]
    async fn a_question_held_at_the_desk_goes_later_with_the_wait_it_is_about() {
        let (r, _, seen, dir) = keyed_relay("desk-wait-kept", vec![canned(200, "{}")]).await;
        let q = desk_question("claude", "Which database?");
        desk_push_on(&r, &q, true, &[], &desk_clients(), moment(0.0)).await;
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (0, 1));
        // The helper restarts meanwhile: the question is read back from parked.json.
        *r.holds.lock().unwrap() = crate::hold::Holds::load(Some(&dir));
        let due = r.holds.lock().unwrap().due(moment(HOLD_CAP_TEST), |_| false);
        assert_eq!(due.len(), 1);
        r.send_held(due, &[]).await;
        let sent = bodies(&seen);
        assert_eq!(sent.len(), 1);
        assert_eq!(gateway_problem(&sent[0], now() as i64), None);
        let p = &sent[0]["payload"];
        assert_eq!((&p["aps"]["category"], &p["record"], &p["fp"]), (&json!("AGENT_BLOCKED_ACT"), &json!("claude"), &json!(q.fp)));
        assert_eq!(p["aps"]["alert"]["body"], "Which database?");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_the_gateway_held_goes_on_a_probe_with_the_wait_it_is_about() {
        let (r, _, seen, dir) = keyed_relay("desk-wait-probe", vec![canned(202, HELD), canned(200, "{}"), canned(200, "{}")]).await;
        let first = desk_question("claude", "Which database?");
        let mut second = desk_question("codex", "Run it?");
        second.block.block_id = "block:b2".into();
        desk_push_on(&r, &first, false, &[], &desk_clients(), Moment::now()).await;
        // The second is parked beside it without a request of its own.
        assert!(r.holds.lock().unwrap().park_remote("a1b2c3d4", &second, Moment::now()));
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (1, 2));
        let minute_ago = Moment { wall: now() - 61.0, mono: Some(crate::desk::mono() - 61.0) };
        r.holds.lock().unwrap().asked("a1b2c3d4", DESK_SERVER, minute_ago);
        // The probe goes (this server can't be asked, so it names no desk), then the other.
        r.probe_held(&[]).await;
        let sent = bodies(&seen);
        assert_eq!((sent.len(), held(&r)), (3, 0));
        let mut waits: Vec<(String, String)> = sent.iter().map(|b| (b["payload"]["record"].as_str().unwrap_or("").to_string(), b["payload"]["fp"].as_str().unwrap_or("").to_string())).collect();
        assert_eq!(waits[0], ("claude".to_string(), first.fp.clone().unwrap()), "the first send named it too");
        waits.remove(0);
        waits.sort();
        assert_eq!(waits, [("claude".to_string(), first.fp.clone().unwrap()), ("codex".to_string(), second.fp.clone().unwrap())]);
        for b in &sent {
            assert_eq!(b["payload"]["aps"]["category"], "AGENT_BLOCKED_ACT");
            assert_eq!(gateway_problem(b, now() as i64), None);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// Every field at the most the gateway takes, in characters of four bytes where a field
    /// holds text: the payload stays within Apple's limit, and only the body gives way.
    #[test]
    fn the_largest_question_fits_the_limit_and_the_gateway_takes_it() {
        let mut q = PushIntent::new(PushCategory::Blocked, BlockRef { server: format!("https://{}", "h".repeat(504)), at: String::new(), session_id: format!("session:{}", "s".repeat(248)), block_id: format!("block:{}", "b".repeat(250)) });
        q.state = Some("blocked".into());
        q.record_id = Some("r".repeat(128));
        q.agent = Some("🦖".repeat(200));
        q.text = Some("🦖".repeat(5000));
        q.fp = Some(crate::policy::fingerprint("blocked", None, q.text.as_deref()));
        q.at = Some("2026-12-06T03:41:07.516589412-05:00".into());
        let ctx = BlockContext { window_id: Some(format!("window:{}", "w".repeat(249))), tab_label: Some("🦖".repeat(200)), block_label: None, session_label: Some("🦖".repeat(256)) };
        let size = |m: &PushMessage| m.payload().to_string().len();
        let mut largest = 0;
        for body in ["🦖".repeat(5000), "\u{1}".repeat(5000), "\"".repeat(5000), "x".repeat(5000), "é".repeat(999)] {
            q.text = Some(body);
            for m in [PushMessage::compose(&q, &ctx), PushMessage::compose(&q, &ctx).stacked()] {
                let p = m.payload();
                assert!(size(&m) <= crate::push::MAX_PAYLOAD_BYTES, "{}", size(&m));
                largest = largest.max(size(&m));
                assert_eq!(gateway_problem(&crate::gateway::push_body(&m, 1000.0), 1000), None);
                assert_eq!((p["server"].as_str().unwrap().len(), p["session_id"].as_str().unwrap().len(), p["window_id"].as_str().unwrap().len(), p["block_id"].as_str().unwrap().len()), (512, 256, 256, 256));
                assert_eq!((p["aps"]["alert"]["title"].as_str().unwrap().chars().count(), p["aps"]["alert"]["subtitle"].as_str().unwrap().chars().count()), (120, 256));
                assert_eq!(p["at"].as_str().unwrap().len(), 35);
                assert_eq!((p["record"].as_str().unwrap().len(), p["fp"].as_str().unwrap().len(), &p["aps"]["category"]), (128, 16, &json!("AGENT_BLOCKED_ACT")));
                assert!(!p["aps"]["alert"]["body"].as_str().unwrap().is_empty());
            }
        }
        // The fields beside the body leave it room, and the cut uses the room there is.
        assert!(largest > crate::push::MAX_PAYLOAD_BYTES - 8, "{largest}");
        println!("largest payload: {largest} bytes");
    }

    #[tokio::test]
    async fn the_cap_send_of_a_question_held_elsewhere_names_no_desk() {
        let (r, _, seen, dir) = keyed_relay("desk-remote-cap", vec![canned(202, HELD), canned(200, "{}")]).await;
        desk_push_on(&r, &desk_event(PushCategory::Blocked, "r1"), false, &[], &desk_clients(), short_of_cap(0.0)).await;
        let due = r.holds.lock().unwrap().due(Moment::now(), |_| false);
        assert_eq!(due.iter().map(|(_, k)| *k).collect::<Vec<_>>(), [SendKind::Cap]);
        r.send_held(due, &[]).await;
        let sent = bodies(&seen);
        assert_eq!(sent.len(), 2);
        assert!(sent[1].get("hold_if_desk").is_none());
        assert_eq!(held(&r), 0);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_done_or_notice_held_elsewhere_is_dropped_and_a_done_replacing_a_question_is_never_held() {
        let (r, _, seen, dir) = keyed_relay("desk-remote-drop", vec![canned(202, HELD), canned(202, HELD), canned(200, "{}"), canned(200, "{}")]).await;
        capture_log();
        desk_push_on(&r, &desk_event(PushCategory::Done, "r0"), false, &[], &desk_clients(), moment(0.0)).await;
        desk_push_on(&r, &desk_event(PushCategory::Notice, ""), false, &[], &desk_clients(), moment(1.0)).await;
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (2, 0));
        assert!(captured_log().contains("no AGENT_DONE to #a1b2c3d4: at a desk elsewhere"), "{}", captured_log());
        // The question goes (nobody at a desk then); the done that follows at a desk elsewhere
        // replaces it under its collapse id and names no desk.
        desk_push_on(&r, &desk_event(PushCategory::Blocked, "r1"), false, &[], &desk_clients(), moment(2.0)).await;
        let question = bodies(&seen)[2]["collapse_id"].clone();
        assert!(bodies(&seen)[2].get("hold_if_desk").is_some());
        desk_push_on(&r, &desk_event(PushCategory::Done, "r1"), false, &[], &desk_clients(), moment(3.0)).await;
        let sent = bodies(&seen);
        assert_eq!(sent.len(), 4);
        assert_eq!((&sent[3]["collapse_id"], &sent[3]["payload"]["aps"]["category"]), (&question, &json!("AGENT_DONE")));
        assert!(sent[3].get("hold_if_desk").is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn an_old_gateway_ignores_the_field_and_every_push_goes_as_before() {
        // A gateway from before presence answers 200 whatever the body holds.
        let (r, _, seen, dir) = keyed_relay("desk-old-gateway", vec![canned(200, r#"{"apns_id":"x"}"#)]).await;
        desk_push_on(&r, &desk_event(PushCategory::Blocked, "r1"), false, &[], &desk_clients(), moment(0.0)).await;
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (1, 0));
        std::fs::remove_dir_all(dir).unwrap();
    }

    fn at_the_desk() -> crate::desk::Reading {
        crate::desk::Reading { idle: Some(3.0), session: Some(crate::desk::Session { locked: false, on_console: true }), display_asleep: Some(false) }
    }

    fn lease_bodies(seen: &SeenLog) -> Vec<(String, Value)> {
        seen.lock().unwrap().iter().filter(|q| q.path == "/v1/presence").map(|q| (q.method.clone(), serde_json::from_slice(&q.body).unwrap())).collect()
    }

    #[tokio::test]
    async fn a_desk_here_is_leased_while_someone_is_at_it_and_removed_on_leaving_or_sleep() {
        let stored = || canned(200, r#"{"stored":true}"#);
        let (r, sense, seen, dir) = keyed_relay("desk-leases", vec![stored(), stored(), stored(), stored()]).await;
        capture_log();
        // Nobody here yet, or no desktop app here: nothing is read or written.
        *r.labels_in_test.lock().unwrap() = Some(vec!["MBP_M4MAX".into()]);
        r.lease_tick(false).await;
        assert!(seen.lock().unwrap().is_empty());
        // At the desk: one lease, of this desk, for ten minutes.
        *sense.reading.lock().unwrap() = at_the_desk();
        r.lease_tick(false).await;
        assert_eq!(lease_bodies(&seen), [("PUT".to_string(), json!({"desk": mac_tag(), "ttl": 600}))]);
        // The next looks, within five minutes: nothing new.
        r.lease_tick(false).await;
        assert_eq!(seen.lock().unwrap().len(), 1);
        // Locked: removed at once.
        *sense.reading.lock().unwrap() = crate::desk::Reading { session: Some(crate::desk::Session { locked: true, on_console: true }), ..at_the_desk() };
        r.lease_tick(false).await;
        assert_eq!(lease_bodies(&seen)[1].1, json!({"desk": mac_tag(), "ttl": 0}));
        // Back, then the computer goes to sleep: removed before sleep is allowed.
        *sense.reading.lock().unwrap() = at_the_desk();
        r.lease_tick(false).await;
        r.lease_tick(true).await;
        let all = lease_bodies(&seen);
        assert_eq!((all.len(), all[3].1["ttl"].clone()), (4, json!(0)));
        let log = captured_log();
        assert!(log.contains("desk lease for #a1b2c3d4: present") && log.contains("desk lease for #a1b2c3d4: removed"), "{log}");
        assert!(!log.contains(PRESENCE_KEY) && !log.contains(&mac_tag()) && !log.contains("MBP_M4MAX"), "{log}");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_gateway_that_takes_no_lease_or_has_no_presence_is_left_alone() {
        let (r, sense, seen, dir) = keyed_relay("desk-lease-refused", vec![canned(200, r#"{"stored":false}"#), canned(404, r#"{"error":"not_found"}"#)]).await;
        *r.labels_in_test.lock().unwrap() = Some(vec!["MBP_M4MAX".into()]);
        *sense.reading.lock().unwrap() = at_the_desk();
        r.lease_tick(false).await;
        r.lease_tick(false).await;
        assert_eq!(seen.lock().unwrap().len(), 1, "not stored: no more until the phone registers again");
        // It registers again (the app calls register_push), and is asked once more: a 404.
        r.leases.lock().unwrap().registered("a1b2c3d4");
        r.lease_tick(false).await;
        r.lease_tick(false).await;
        assert_eq!(seen.lock().unwrap().len(), 2, "no presence at that gateway: asked again in a day");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_registration_keeps_a_presence_key_only_when_it_is_one_and_never_logs_it() {
        let dir = temp("presence-key");
        capture_log();
        let r = relay(&dir, false);
        let mut args = register_args();
        args["presence_key"] = json!(PRESENCE_KEY);
        register(&r, &args, ALEX).unwrap();
        assert_eq!(devices(&r)[0].presence_key.as_deref(), Some(PRESENCE_KEY));
        assert!(std::fs::read_to_string(dir.join("devices.json")).unwrap().contains(PRESENCE_KEY));
        // An app that sends none (an old one, or a computer it doesn't count as its owner's).
        register(&r, &register_args(), ALEX).unwrap();
        assert_eq!(devices(&r)[0].presence_key, None);
        // So does what its app can take in a push.
        assert_eq!(devices(&r)[0].push_version, 0);
        for (sent, kept) in [(json!(2), 2), (json!("2"), 0), (json!(-1), 0)] {
            let mut args = register_args();
            args["push_version"] = sent;
            register(&r, &args, ALEX).unwrap();
            assert_eq!(devices(&r)[0].push_version, kept);
        }
        for bad in [json!("short"), json!(42), json!(format!("{PRESENCE_KEY}A"))] {
            let mut args = register_args();
            args["presence_key"] = bad.clone();
            assert_eq!(register(&r, &args, ALEX).unwrap()["registered"], true, "{bad}");
            assert_eq!(devices(&r)[0].presence_key, None, "{bad}");
        }
        let log = captured_log();
        assert!(log.contains("with desk presence"), "{log}");
        assert!(!log.contains(PRESENCE_KEY) && !format!("{:?}", devices(&r)).contains("presence_key"), "{log}");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn at_the_desk_a_question_waits_for_the_cap_and_the_cap_send_is_never_holdable() {
        let (r, _, seen, dir) = keyed_relay("desk-cap", vec![canned(200, "{}")]).await;
        let q = desk_event(PushCategory::Blocked, "");
        desk_push_on(&r, &q, true, &[], &desk_clients(), moment(0.0)).await;
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (0, 1));
        // Still there at the desk: nothing yet.
        assert!(r.holds.lock().unwrap().due(moment(HOLD_CAP_TEST - 1.0), |_| false).is_empty());
        let due = r.holds.lock().unwrap().due(moment(HOLD_CAP_TEST), |_| false);
        assert_eq!(due.iter().map(|(_, k)| *k).collect::<Vec<_>>(), [SendKind::Cap]);
        r.send_held(due, &[]).await;
        let sent = bodies(&seen);
        assert_eq!(sent.len(), 1);
        // The request carries what any push carries, and nothing that could hold it again.
        let mut keys: Vec<&str> = sent[0].as_object().unwrap().keys().map(String::as_str).collect();
        keys.sort();
        assert_eq!(keys, ["collapse_id", "expiration", "payload", "priority", "push_type"]);
        assert_eq!(sent[0]["payload"]["aps"]["category"], "AGENT_BLOCKED");
        assert_eq!(sent[0]["payload"]["aps"]["thread-id"], DESK_SERVER);
        // Once per episode.
        assert_eq!(held(&r), 0);
        assert!(r.holds.lock().unwrap().due(moment(HOLD_CAP_TEST * 4.0), |_| true).is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }

    const HOLD_CAP_TEST: f64 = crate::desk::HOLD_CAP;

    #[tokio::test]
    async fn when_the_desk_goes_a_held_question_goes_and_one_that_failed_is_tried_again() {
        let (r, _, seen, dir) = desk_relay("desk-away", vec![canned(500, "boom"), canned(200, "{}")]).await;
        desk_push(&r, &desk_event(PushCategory::Blocked, ""), true, &[], moment(0.0)).await;
        // The release looks the server's desk up; this one can't be asked, so it is away.
        assert!(r.release(None).await, "the send failed, so it is still held");
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (1, 1));
        // Not at once: the phone's held questions wait after a push that failed.
        assert!(r.release(None).await);
        assert_eq!(seen.lock().unwrap().len(), 1);
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert!(!r.release(None).await);
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (2, 0));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn holding_takes_no_rate_limit_and_a_limited_release_stays_held() {
        let (r, _, seen, dir) = desk_relay("desk-limit", vec![canned(200, "{}")]).await;
        for n in 0..12 {
            let mut q = desk_event(PushCategory::Blocked, "");
            q.block.block_id = format!("block:{n}");
            desk_push(&r, &q, true, &[], moment(0.0)).await;
        }
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (0, 12));
        let due = r.holds.lock().unwrap().due(moment(HOLD_CAP_TEST), |_| false);
        r.send_held(due, &[]).await;
        // Ten go now (the burst); the other two wait for the next look rather than being lost.
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (10, 2));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn done_at_the_desk_replaces_the_question_the_phone_shows_even_after_a_restart() {
        let (r, _, seen, dir) = desk_relay("desk-replace", vec![canned(200, "{}")]).await;
        let base = r.store.lock().unwrap().devices[0].gateway.clone();
        // Away: the question goes, under its record's collapse id.
        desk_push(&r, &desk_event(PushCategory::Blocked, "r1"), false, &[], moment(0.0)).await;
        let question = bodies(&seen)[0]["collapse_id"].clone();
        assert!(question.is_string());
        // Beacon updates itself and starts again; the person answers at the desk.
        let r = restarted(&dir, &base);
        desk_push(&r, &desk_event(PushCategory::Done, "r2"), true, &[], moment(60.0)).await;
        let sent = bodies(&seen);
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[1]["collapse_id"], question);
        assert_eq!(sent[1]["payload"]["aps"]["interruption-level"], "passive");
        assert_eq!(sent[1]["payload"]["aps"]["category"], "AGENT_DONE");
        // The phone shows "Finished" now: the next done at the desk adds nothing.
        desk_push(&r, &desk_event(PushCategory::Done, "r2"), true, &[], moment(120.0)).await;
        assert_eq!(seen.lock().unwrap().len(), 2);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn at_the_desk_notices_and_a_done_are_dropped_and_away_they_go_in_one_stack() {
        let (r, _, seen, dir) = desk_relay("desk-drop", vec![canned(200, "{}")]).await;
        desk_push(&r, &desk_event(PushCategory::Notice, ""), true, &[], moment(0.0)).await;
        desk_push(&r, &desk_event(PushCategory::Done, ""), true, &[], moment(1.0)).await;
        assert_eq!(seen.lock().unwrap().len(), 0);
        desk_push(&r, &desk_event(PushCategory::Notice, ""), false, &[], moment(2.0)).await;
        let sent = bodies(&seen);
        assert_eq!(sent[0]["payload"]["aps"]["thread-id"], DESK_SERVER);
        assert_eq!(sent[0]["collapse_id"], "b1-n");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn only_a_live_claim_counts_as_open() {
        let (r, _, seen, dir) = desk_relay("desk-claims", vec![canned(200, "{}")]).await;
        let ios = |state: &str| ClientSnapshot {
            client_id: "client:a1b2c3d4".into(),
            kind: Some("app".into()),
            platform: Some("ios".into()),
            label: Some("Alex's iPhone #a1b2c3d4".into()),
            connection_state: Some(state.into()),
            ..Default::default()
        };
        let alex = app("a1b2c3d4", Some(ALEX));
        let notice = desk_event(PushCategory::Notice, "");
        // Connected but never claimed (a phone in a pocket, a Beacon that restarted): pushed.
        desk_push(&r, &notice, false, &[ios("connected")], Moment::now()).await;
        assert_eq!(seen.lock().unwrap().len(), 1);
        let presence = |active: bool| {
            let (r, alex) = (r.clone(), alex.clone());
            async move { r.act(&r.servers[0], "push_presence", &json!({"active": active}), &alex).await }
        };
        assert_eq!(presence(true).await.0.unwrap(), json!({"registered": true}));
        desk_push(&r, &notice, false, &[ios("connected")], Moment::now()).await;
        assert_eq!(seen.lock().unwrap().len(), 1, "claimed: open");
        // (A claim's three minutes: devices.rs tests it, with the clock in hand.)
        // `active: false` ends it.
        presence(false).await.0.unwrap();
        desk_push(&r, &notice, false, &[ios("connected")], Moment::now()).await;
        assert_eq!(seen.lock().unwrap().len(), 2);
        // Seen lost at dispatch: removed, not only skipped.
        presence(true).await.0.unwrap();
        desk_push(&r, &notice, false, &[ios("lost")], Moment::now()).await;
        assert!(r.servers[0].st.lock().unwrap().claims.is_empty());
        desk_push(&r, &notice, false, &[ios("connected")], Moment::now()).await;
        assert_eq!(seen.lock().unwrap().len(), 4);
        // The client left.
        presence(true).await.0.unwrap();
        r.handle(&r.servers[0], json!({"type": "client_left", "payload": {"client_id": "client:a1b2c3d4"}}));
        assert!(r.servers[0].st.lock().unwrap().claims.is_empty());
        // A restart starts with no claim.
        presence(true).await.0.unwrap();
        let base = r.store.lock().unwrap().devices[0].gateway.clone();
        assert!(restarted(&dir, &base).servers[0].st.lock().unwrap().claims.is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn claims_and_their_renewals_leave_what_the_phone_shows_so_a_done_still_replaces_it() {
        let (r, _, seen, dir) = desk_relay("desk-renewed", vec![canned(200, "{}")]).await;
        capture_log();
        desk_push(&r, &desk_event(PushCategory::Blocked, ""), false, &[], moment(0.0)).await;
        let question = bodies(&seen)[0]["collapse_id"].clone();
        let alex = app("a1b2c3d4", Some(ALEX));
        for _ in 0..3 {
            r.act(&r.servers[0], "push_presence", &json!({"active": true}), &alex).await.0.unwrap();
        }
        r.act(&r.servers[0], "push_presence", &json!({"active": false}), &alex).await.0.unwrap();
        desk_push(&r, &desk_event(PushCategory::Done, ""), true, &[], moment(60.0)).await;
        let sent = bodies(&seen);
        assert_eq!(sent.len(), 2);
        assert_eq!((&sent[1]["collapse_id"], &sent[1]["payload"]["aps"]["category"]), (&question, &json!("AGENT_DONE")));
        // A renewal is no news: one line for the claim, one for the background.
        assert_eq!(captured_log().matches("presence from").count(), 2, "{}", captured_log());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn helper_status_says_nothing_of_a_desk_switch() {
        let (r, _, _, dir) = desk_relay("desk-status", vec![canned(200, "{}")]).await;
        for who in [app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(ALEX)), app("a1b2c3d4", Some(SAM))] {
            assert!(status(&r, &who).await.get("desk").is_none(), "{who:?}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn an_agent_that_moves_on_holds_nothing_and_a_paused_phone_is_never_held_for() {
        let (r, _, seen, dir) = desk_relay("desk-moved-on", vec![canned(200, "{}")]).await;
        desk_push(&r, &desk_event(PushCategory::Blocked, "r1"), true, &[], moment(0.0)).await;
        let b = desk_event(PushCategory::Blocked, "r1").block;
        r.decide(RelayEvent::Status(b.clone(), StatusReport { record_id: "r1".into(), state: "working".into(), ..Default::default() }));
        assert_eq!(held(&r), 0);
        desk_push(&r, &desk_event(PushCategory::Blocked, "r1"), true, &[], moment(1.0)).await;
        r.decide(RelayEvent::StatusRemoved(b.clone(), vec!["r1".into()]));
        assert_eq!(held(&r), 0);
        desk_push(&r, &desk_event(PushCategory::Blocked, "r1"), true, &[], moment(2.0)).await;
        r.decide(RelayEvent::BlockClosed(b));
        assert_eq!(held(&r), 0);
        // Paused, at the desk or not: nothing composed, nothing held.
        let alex = app("a1b2c3d4", Some(ALEX));
        set_paused(&r, &alex, true).await.unwrap();
        desk_push(&r, &desk_event(PushCategory::Blocked, "r1"), true, &[], moment(3.0)).await;
        desk_push(&r, &desk_event(PushCategory::Blocked, "r2"), false, &[], moment(3.0)).await;
        assert_eq!((held(&r), seen.lock().unwrap().len()), (0, 0));
        // Held, then paused: the release drops it rather than send it.
        set_paused(&r, &alex, false).await.unwrap();
        desk_push(&r, &desk_event(PushCategory::Blocked, "r1"), true, &[], moment(4.0)).await;
        set_paused(&r, &alex, true).await.unwrap();
        assert!(!r.release(Some(SendKind::Away)).await);
        assert_eq!((held(&r), seen.lock().unwrap().len()), (0, 0));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn the_desk_counts_only_with_a_person_there_and_a_desktop_app_of_theirs_running_here() {
        let (r, sense, _, dir) = desk_relay("desk-here", vec![canned(200, "{}")]).await;
        capture_log();
        let me = crate::platform::user_id();
        sense.processes.lock().unwrap().extend([
            (100, crate::desk::Process { path: "/Applications/Rex.app/Contents/MacOS/Rex".into(), uid: me, ppid: 1, ..Default::default() }),
            (200, crate::desk::Process { path: "/Applications/Rex.app/Contents/MacOS/Rex".into(), uid: me, ppid: 4242, ..Default::default() }),
        ]);
        let mac = |pid: u32| ClientSnapshot {
            client_id: format!("client:{pid}"),
            kind: Some("app".into()),
            platform: Some("macos".into()),
            connection_state: Some("connected".into()),
            pid: Some(pid),
            ..Default::default()
        };
        // Nothing read yet: every reading unknown, away.
        assert!(!r.desk_here(&[mac(100)]));
        *sense.reading.lock().unwrap() = at_the_desk();
        assert!(r.desk_here(&[mac(100)]));
        assert!(!r.desk_here(&[mac(200)]), "a Mac app reaching this server over SSH");
        assert!(!r.desk_here(&[]), "no desktop app shows this server");
        *sense.reading.lock().unwrap() = crate::desk::Reading { session: Some(crate::desk::Session { locked: true, on_console: true }), ..at_the_desk() };
        assert!(!r.desk_here(&[mac(100)]));
        let log = captured_log();
        assert!(log.contains("desk present") && log.contains("desk away (screen locked)"), "{log}");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn before_sleep_what_is_held_goes_out_the_leases_are_removed_and_sleep_is_then_allowed() {
        let stored = || canned(200, r#"{"stored":true}"#);
        let (r, sense, seen, dir) = keyed_relay("desk-sleep", vec![stored(), canned(200, "{}"), stored()]).await;
        *r.labels_in_test.lock().unwrap() = Some(vec!["MBP_M4MAX".into()]);
        *sense.reading.lock().unwrap() = at_the_desk();
        r.lease_tick(false).await;
        let (power, events) = tokio::sync::mpsc::unbounded_channel();
        *sense.power.lock().unwrap() = Some(events);
        r.watch_power();
        desk_push(&r, &desk_event(PushCategory::Blocked, ""), true, &[], moment(0.0)).await;
        let (done, allowed) = std::sync::mpsc::sync_channel(1);
        power.send(Power::WillSleep(done)).unwrap();
        let allowed = tokio::task::spawn_blocking(move || allowed.recv_timeout(Duration::from_secs(5))).await.unwrap();
        assert!(allowed.is_ok(), "sleep is allowed");
        assert_eq!(held(&r), 0);
        let leases = lease_bodies(&seen);
        assert_eq!(leases.iter().map(|(_, b)| b["ttl"].as_u64().unwrap()).collect::<Vec<_>>(), [600, 0]);
        assert_eq!(seen.lock().unwrap().len(), 3);
        // Woken: nobody is at the desk until a reading says so.
        power.send(Power::PoweredOn).unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert!(!r.desk.lock().unwrap().present());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_status_panes_notification_and_a_progress_report_are_not_pushed() {
        let (r, _, seen, dir) = desk_relay("desk-notices", vec![canned(200, "{}")]).await;
        let notice = |text: &str| {
            let mut i = desk_event(PushCategory::Notice, "");
            i.text = Some(text.into());
            i
        };
        // The pane lost its OSC 7501 record a moment ago (Claude's reminder after its turn).
        r.handle_session_event(&r.servers[0], "session:1", &json!({"type": "block_event", "payload": {"block_id": "block:b1", "name": "program_status_removed", "payload": {"ids": [""]}}}));
        r.clone().dispatch(notice("Claude is waiting for your input")).await;
        // An OSC 9;4 progress report an older Rex passed on as a notification.
        r.clone().dispatch(notice("4;1;42")).await;
        assert_eq!(seen.lock().unwrap().len(), 0);
        // Another pane with no status record (an agent that reports none, or a pane Rex can't
        // tell about here): pushed, after the wait.
        let mut other = notice("Build finished");
        other.block.block_id = "block:b2".into();
        let began = Instant::now();
        r.clone().dispatch(other).await;
        assert!(began.elapsed() >= NOTICE_WAIT);
        assert_eq!(seen.lock().unwrap().len(), 1);
        // The pane closed: what it was is forgotten.
        r.handle_session_event(&r.servers[0], "session:1", &json!({"type": "block_closed", "payload": {"block_id": "block:b1"}}));
        assert!(until(|| r.servers[0].st.lock().unwrap().status_removed_at.is_empty()).await);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_held_question_waits_while_the_app_is_in_front() {
        let (r, _, seen, dir) = desk_relay("desk-in-front", vec![canned(200, "{}")]).await;
        let ios = ClientSnapshot {
            client_id: "client:a1b2c3d4".into(),
            kind: Some("app".into()),
            platform: Some("ios".into()),
            label: Some("Alex's iPhone #a1b2c3d4".into()),
            connection_state: Some("connected".into()),
            ..Default::default()
        };
        desk_push(&r, &desk_event(PushCategory::Blocked, ""), true, &[], Moment::now()).await;
        r.act(&r.servers[0], "push_presence", &json!({"active": true}), &app("a1b2c3d4", Some(ALEX))).await.0.unwrap();
        let due = r.holds.lock().unwrap().due(Moment::now(), |_| true);
        r.send_held(due, std::slice::from_ref(&ios)).await;
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (0, 1), "the app shows it");
        // Once the app has left the front, it goes.
        r.act(&r.servers[0], "push_presence", &json!({"active": false}), &app("a1b2c3d4", Some(ALEX))).await.0.unwrap();
        let due = r.holds.lock().unwrap().due(Moment::now(), |_| true);
        r.send_held(due, std::slice::from_ref(&ios)).await;
        assert_eq!((seen.lock().unwrap().len(), held(&r)), (1, 0));
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A moment `left` seconds short of a question's cap, for one held now.
    fn short_of_cap(left: f64) -> Moment {
        Moment { wall: now() - crate::desk::HOLD_CAP + left, mono: Some(crate::desk::mono() - crate::desk::HOLD_CAP + left) }
    }

    async fn until(what: impl Fn() -> bool) -> bool {
        for _ in 0..1000 {
            if what() {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        what()
    }

    #[tokio::test]
    async fn the_watch_ends_when_nothing_is_held_and_a_question_held_at_its_end_still_gets_its_cap() {
        let (r, _, seen, dir) = desk_relay("desk-watch", vec![canned(200, "{}")]).await;
        *r.hold_poll.lock().unwrap() = Duration::from_millis(20);
        // At the desk all along: only the cap releases a question.
        *r.shown_in_test.lock().unwrap() = Some(true);
        let running = |r: &Relay| *r.hold_running.lock().unwrap();
        let mut second = desk_event(PushCategory::Blocked, "");
        second.block.block_id = "block:b2".into();

        desk_push(&r, &desk_event(PushCategory::Blocked, ""), true, &[], short_of_cap(0.2)).await;
        assert!(running(&r));
        assert_eq!(requests(&seen, 1).await, 1, "the cap");
        assert!(until(|| !running(&r)).await, "nothing held: the watch ends");

        // The gap: a watch that found nothing and has not ended yet when a question is held.
        // Holding sees it running and starts none; ending sees the question and goes on.
        *r.hold_running.lock().unwrap() = true;
        desk_push(&r, &second, true, &[], short_of_cap(0.2)).await;
        assert!(!r.hold_watch_ends(), "a question was held meanwhile: the watch goes on");
        assert!(running(&r));
        // (That watch was only pretended; let a real one take over from here.)
        *r.hold_running.lock().unwrap() = false;
        r.hold_watch();
        assert_eq!(requests(&seen, 2).await, 2, "the second question's cap still fires");
        assert!(until(|| !running(&r)).await);
        assert_eq!(held(&r), 0);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_held_at_a_desk_before_a_restart_goes_at_its_cap_once_rex_says_it_waits() {
        for state in ["blocked", "working"] {
            let dir = temp("desk-restored");
            let (base, seen) = serve(vec![canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            hold_at_the_desk(&dir, &at, &base, &["block:1"]).await;
            rex.set("block:1", state, "Which database?");
            // Started again, and Rex is not back yet when the question's cap is over.
            let r = started(&dir, &at, &base);
            r.release(Some(SendKind::Cap)).await;
            assert_eq!((held(&r), sent(&seen)), (1, 0), "neither sent unseen nor dropped");
            connected(&r).await;
            r.release(Some(SendKind::Cap)).await;
            assert_eq!((held(&r), sent(&seen)), (0, usize::from(state == "blocked")));
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    // MARK: Notifications without names and words

    #[tokio::test]
    async fn a_private_phone_gets_no_words_in_any_push_and_the_others_get_theirs() {
        let (r, _, seen, dir) = desk_relay("private", vec![canned(200, "{}")]).await;
        let base = devices(&r)[0].gateway.clone();
        r.store.lock().unwrap().register(phone("b1b2c3d4", &base)).unwrap();
        let (s, alex) = (r.servers[0].clone(), app("a1b2c3d4", Some(ALEX)));
        capture_log();
        for bad in [json!({}), json!({"private": "yes"})] {
            assert_eq!(r.act(&s, "set_push_private", &bad, &alex).await.0.unwrap_err()["code"], "bad_request");
        }
        for stranger in [app("a1b2c3d4", Some(SAM)), app("ffff0000", Some(ALEX))] {
            assert_eq!(r.act(&s, "set_push_private", &json!({"private": true}), &stranger).await.0.unwrap_err()["code"], "not_registered");
        }
        assert_eq!(r.act(&s, "helper_status", &json!({}), &alex).await.0.unwrap()["private"], false);
        assert_eq!(r.act(&s, "set_push_private", &json!({"private": true}), &alex).await.0.unwrap(), json!({"private": true, "registered": true}));
        assert_eq!(r.act(&s, "helper_status", &json!({}), &alex).await.0.unwrap()["private"], true);
        assert_eq!(r.act(&s, "helper_status", &json!({}), &app("b1b2c3d4", Some(ALEX))).await.0.unwrap()["private"], false);

        let mut sent = 0;
        for (n, (category, body)) in [(PushCategory::Blocked, "An agent needs you."), (PushCategory::Done, "An agent finished."), (PushCategory::Notice, "A program sent a notification.")].into_iter().enumerate() {
            let mut i = desk_event(category, if category == PushCategory::Notice { "" } else { "claude" });
            i.block.block_id = format!("block:{n}");
            i.headline = Some("Secret plan".into());
            i.fp = Some("d110a7daf17e741b".into());
            i.at = Some(time(1));
            let ctx = BlockContext { tab_label: Some("Secret tab".into()), session_label: Some("Secret session".into()), ..Default::default() };
            r.deliver(&i, &PushMessage::compose(&i, &ctx), devices(&r), &[], &[], false, moment(0.0)).await;
            sent += 2;
            let all = bodies(&seen);
            assert_eq!(all.len(), sent, "{category:?}");
            let (private, other) = (&all[sent - 2]["payload"], &all[sent - 1]["payload"]);
            assert_eq!(*private, json!({
                "aps": {"alert": {"title": crate::app_name!(), "body": body}, "category": category.as_str(), "thread-id": DESK_SERVER,
                    "interruption-level": other["aps"]["interruption-level"], "sound": other["aps"].get("sound")},
                "server": DESK_SERVER, "session_id": "session:1", "block_id": format!("block:{n}"),
            }).as_object().map(|o| {
                let mut o = o.clone();
                let aps = o["aps"].as_object_mut().unwrap();
                aps.retain(|_, v| !v.is_null());
                Value::Object(o)
            }).unwrap());
            assert!(other.to_string().contains("Which database?") && other.to_string().contains("Secret"));
        }
        // A test names no computer.
        r.act(&s, "send_test", &json!({}), &alex).await.0.unwrap();
        assert_eq!(bodies(&seen)[sent]["payload"]["aps"]["alert"], json!({"title": crate::app_name!(), "body": "Test notification."}));
        let log = captured_log();
        assert!(!log.contains("database") && !log.contains("Secret"), "{log}");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_that_was_held_or_under_way_follows_the_phones_wish_of_now() {
        let (r, _, seen, dir) = desk_relay("private-held", vec![canned(200, "{}")]).await;
        let (s, alex) = (r.servers[0].clone(), app("a1b2c3d4", Some(ALEX)));
        let i = desk_event(PushCategory::Blocked, "claude");
        desk_push(&r, &i, true, &[], moment(0.0)).await;
        assert_eq!(held(&r), 1);
        // The phones as they were when another push was begun.
        let before = devices(&r);
        r.act(&s, "set_push_private", &json!({"private": true}), &alex).await.0.unwrap();
        r.release(Some(SendKind::Away)).await;
        let mut other = i.clone();
        other.block.block_id = "block:b2".into();
        r.deliver(&other, &PushMessage::compose(&other, &BlockContext::default()), before, &[], &[], false, Moment::now()).await;
        assert_eq!(words(&seen), ["An agent needs you.", "An agent needs you."]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_second_request_of_one_push_follows_the_phones_wish_too() {
        let answered = Arc::new(tokio::sync::Notify::new());
        let refusal = crate::net::testing::Canned { after: Some(answered.clone()), ..canned(400, r#"{"error":"invalid_request"}"#) };
        let (r, _, seen, dir) = desk_relay("private-again", vec![refusal, canned(200, "{}")]).await;
        let (s, alex) = (r.servers[0].clone(), app("a1b2c3d4", Some(ALEX)));
        let mut i = desk_event(PushCategory::Blocked, "claude");
        i.fp = Some("d110a7daf17e741b".into());
        let (relay, d, m) = (r.clone(), devices(&r)[0].clone(), PushMessage::compose(&i, &BlockContext::default()));
        let push = tokio::spawn(async move { relay.hand_over(&m, &d).await });
        assert!(until(|| sent(&seen) == 1).await);
        r.act(&s, "set_push_private", &json!({"private": true}), &alex).await.0.unwrap();
        answered.notify_one();
        assert_eq!(push.await.unwrap(), SendResult::Sent(None));
        assert_eq!(words(&seen), ["Which database?", "An agent needs you."]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_push_for_a_registration_that_is_gone_or_replaced_is_not_sent() {
        let (r, _, seen, dir) = desk_relay("private-gone", vec![canned(200, "{}")]).await;
        let (s, alex) = (r.servers[0].clone(), app("a1b2c3d4", Some(ALEX)));
        let (before, i) = (devices(&r), desk_event(PushCategory::Blocked, "claude"));
        r.act(&s, "set_push_private", &json!({"private": true}), &alex).await.0.unwrap();
        r.act(&s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &alex).await.0.unwrap();
        let push = async || r.deliver(&i, &PushMessage::compose(&i, &BlockContext::default()), before.clone(), &[], &[], false, Moment::now()).await;
        push().await;
        r.store.lock().unwrap().register(Device { push_secret: NEW_SECRET.into(), ..before[0].clone() }).unwrap();
        push().await;
        assert_eq!((sent(&seen), held(&r)), (0, 0));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_wish_that_cannot_be_saved_is_said_to_be_and_no_words_go_out() {
        let (r, _, seen, dir) = desk_relay("private-unsaved", vec![canned(200, "{}")]).await;
        let (s, alex) = (r.servers[0].clone(), app("a1b2c3d4", Some(ALEX)));
        std::fs::create_dir_all(dir.join("private_phones.json").join("in the way")).unwrap();
        assert_eq!(r.act(&s, "set_push_private", &json!({"private": true}), &alex).await.0.unwrap_err()["code"], "not_saved");
        assert_eq!(r.act(&s, "helper_status", &json!({}), &alex).await.0.unwrap()["private"], true);
        let mut args = register_args();
        args["gateway"] = json!(devices(&r)[0].gateway);
        args["private"] = json!(false);
        assert_eq!(register(&r, &args, ALEX).unwrap_err()["code"], "not_saved");
        desk_push(&r, &desk_event(PushCategory::Blocked, "claude"), false, &[], moment(0.0)).await;
        assert_eq!(words(&seen), ["An agent needs you."]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_new_registration_keeps_the_words_out_until_it_says_otherwise() {
        let dir = temp("private-register");
        let r = relay(&dir, true);
        let with = |secret: &str, private: Value| {
            let mut a = register_args();
            a["push_secret"] = json!(secret);
            a["private"] = private;
            register(&r, &a, ALEX).map(|_| r.any_private())
        };
        assert!(!register(&r, &register_args(), ALEX).map(|_| r.any_private()).unwrap(), "an app that knows nothing of it");
        assert_eq!(with(SECRET, json!("yes")).unwrap_err()["code"], "bad_request");
        assert!(with(SECRET, json!(true)).unwrap());
        assert!(with(SECRET, Value::Null).unwrap());
        assert!(with(NEW_SECRET, Value::Null).unwrap(), "a new secret");
        // The gateway gave the phone up: it registers anew.
        r.settle(&devices(&r)[0], &SendResult::Gone("gone".into()), 0.0);
        assert!(devices(&r).is_empty());
        assert!(with(SECRET, Value::Null).unwrap());
        assert!(!with(SECRET, json!(false)).unwrap());
        assert!(!with(&SECRET.replace('S', "T"), Value::Null).unwrap());
        std::fs::remove_dir_all(dir).unwrap();
    }

    // MARK: Keep Awake While Agents Work, and how busy the computer is

    #[tokio::test]
    async fn only_someone_with_a_phone_here_sees_and_changes_what_the_computer_does() {
        let dir = temp("awake-who");
        let sense = Arc::new(TestSense::default());
        *sense.beacon.lock().unwrap() = Some(std::thread::current().id());
        *sense.load.lock().unwrap() = load::Sample { cpu: Some(load::Cpu::Load(2.0)), memory_short: Some(false) };
        let r = relay_sensing(vec![], &dir, true, Sender::DryRun, &[GATEWAY], sense.clone());
        let (s, away) = (server(), server());
        s.st.lock().unwrap().endpoint = Some(Endpoint::Unix("/tmp/rex".into()));
        away.st.lock().unwrap().endpoint = Endpoint::parse("https://studio.example.ts.net");
        let (alex, sam) = (app("a1b2c3d4", Some(ALEX)), app("b1b2c3d4", Some(SAM)));
        register(&r, &register_args(), ALEX).unwrap();
        let status = async |s: &Server, who: &Requester| r.act(s, "helper_status", &json!({}), who).await.0.unwrap();
        let set = async |s: &Server, on: Value, who: &Requester| r.act(s, "set_keep_awake", &json!({"on": on}), who).await.0.map_err(|e| e["code"].clone());

        let seen = status(&s, &alex).await;
        assert_eq!((&seen["keep_awake"], &seen["load"]), (&json!({"can": true, "on": false, "holding": false, "why": "idle"}), &json!({"busy": true})));
        for (s, who) in [(&s, &sam), (&away, &alex)] {
            let seen = status(s, who).await;
            assert!(seen.get("keep_awake").is_none() && seen.get("load").is_none(), "{seen}");
        }
        assert_eq!(set(&s, json!(true), &sam).await, Err(json!("not_registered")));
        assert_eq!(set(&away, json!(true), &alex).await, Err(json!("not_available")));
        assert_eq!(set(&s, json!("on"), &alex).await, Err(json!("bad_request")));
        assert_eq!(set(&s, json!(true), &alex).await, Ok(json!({"on": true})));
        assert_eq!(status(&s, &alex).await["keep_awake"]["on"], true);

        // Someone else with a phone here may turn the same switch; it stays Alex's while it is on.
        let mut theirs = register_args();
        theirs["device_id"] = json!("b1b2c3d4");
        register(&r, &theirs, SAM).unwrap();
        assert_eq!(set(&s, json!(true), &sam).await, Ok(json!({"on": true})));
        assert_eq!(r.awake.lock().unwrap().by(), Some(ALEX));
        r.act(&s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &alex).await.0.unwrap();
        assert_eq!(status(&s, &sam).await["keep_awake"]["on"], false, "with Alex's last phone");
        assert_eq!(set(&s, json!(true), &sam).await, Ok(json!({"on": true})));
        assert_eq!(set(&s, json!(false), &sam).await, Ok(json!({"on": false})));

        // A system that can't, and a reading that fails.
        sense.sleeps.store(true, Ordering::SeqCst);
        *sense.load.lock().unwrap() = load::Sample::default();
        let r = relay_sensing(vec![], &dir, true, Sender::DryRun, &[GATEWAY], sense.clone());
        let status = async |s: &Server, who: &Requester| r.act(s, "helper_status", &json!({}), who).await.0.unwrap();
        let set = async |s: &Server, on: Value, who: &Requester| r.act(s, "set_keep_awake", &json!({"on": on}), who).await.0.map_err(|e| e["code"].clone());
        assert_eq!(set(&s, json!(true), &sam).await, Err(json!("not_available")));
        assert_eq!(set(&s, json!(false), &sam).await, Ok(json!({"on": false})));
        let seen = status(&s, &sam).await;
        assert_eq!((&seen["keep_awake"]["can"], seen.get("load")), (&json!(false), None));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn a_load_that_a_second_reading_cannot_tell_is_left_out() {
        let dir = temp("load-twice");
        let sense = Arc::new(TestSense::default());
        *sense.load.lock().unwrap() = load::Sample { cpu: Some(load::Cpu::Times { busy: 5, all: 10 }), memory_short: Some(false) };
        let r = relay_sensing(vec![], &dir, true, Sender::DryRun, &[GATEWAY], sense.clone());
        let began = tokio::time::Instant::now();
        assert_eq!(r.busy().await, None);
        assert_eq!((sense.loads.load(Ordering::SeqCst), began.elapsed().as_millis() / 10), (2, load::SPAN.as_millis() / 10));
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A Beacon on this computer's own socket, connected, with every agent read and the switch on.
    /// Nothing looks at the hold but the test, or the watch it starts.
    #[cfg(unix)]
    async fn awake_relay(tag: &str, rex: &Arc<FakeRex>) -> (Arc<Relay>, Arc<TestSense>, PathBuf) {
        // Short: a socket's path has a limit.
        let dir = temp(tag);
        let sense = Arc::new(TestSense::default());
        *sense.beacon.lock().unwrap() = Some(std::thread::current().id());
        let r = relay_sensing(vec![Some(rex.also_at(&dir.join("s")))], &dir, false, Sender::Gateway, &[GATEWAY], sense.clone());
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        r.awake.lock().unwrap().set(Some(ALEX)).unwrap();
        connected(&r).await;
        (r, sense, dir)
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn the_computer_is_kept_awake_while_an_agent_works_and_let_go_on_every_way_out() {
        let (rex, _) = FakeRex::start().await;
        rex.set("block:1", "working", "");
        let (r, sense, dir) = awake_relay("aw", &rex).await;
        let watch = tokio::spawn(r.clone().awake_watch());
        let holds = |n: usize| {
            let sense = sense.clone();
            async move { until(|| sense.holds.load(Ordering::SeqCst) == n).await }
        };
        let (s, alex) = (r.servers[0].clone(), app("a1b2c3d4", Some(ALEX)));
        let set = async |on: bool| r.act(&s, "set_keep_awake", &json!({"on": on}), &alex).await.0.unwrap();
        assert!(holds(1).await, "one that worked before Beacon came");
        let status = r.act(&s, "helper_status", &json!({}), &alex).await.0.unwrap();
        assert_eq!(status["keep_awake"], json!({"can": true, "on": true, "holding": true, "why": "working"}));

        // Off: at once, in the same turn.
        set(false).await;
        assert_eq!(sense.holds.load(Ordering::SeqCst), 0);
        set(true).await;
        assert!(holds(1).await);

        // The session is closed, and the close undone.
        rex.event(json!({"type": "session_destroyed", "payload": {"session_id": "session:1"}}));
        assert!(holds(0).await);
        rex.event(json!({"type": "session_created", "payload": {"session": {"session_id": "session:1", "label": "work"}}}));
        assert!(holds(1).await, "back, without a word of its agent");

        // The plug is pulled, and is back.
        *sense.supply.lock().unwrap() = Some(Supply::Battery);
        r.awake_look.notify_one();
        assert!(holds(0).await);
        assert_eq!(r.act(&s, "helper_status", &json!({}), &alex).await.0.unwrap()["keep_awake"]["why"], "battery");
        *sense.supply.lock().unwrap() = None;
        r.awake_look.notify_one();
        assert!(holds(1).await);

        // The last phone goes: here, at the gateway, and with `forget` on the computer.
        let again = || {
            r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
            r.awake.lock().unwrap().set(Some(ALEX)).unwrap();
            r.awake_look.notify_one();
        };
        r.act(&s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &alex).await.0.unwrap();
        assert_eq!((sense.holds.load(Ordering::SeqCst), r.awake.lock().unwrap().by()), (0, None));
        again();
        assert!(holds(1).await);
        r.settle(&devices(&r)[0], &SendResult::Gone("gone".into()), 0.0);
        assert_eq!(sense.holds.load(Ordering::SeqCst), 0);
        again();
        assert!(holds(1).await);
        assert!(crate::devices::forget(&dir.join("devices.json"), "a1b2c3d4").unwrap());
        drop(r.store());
        assert!(holds(0).await);
        assert_eq!(Awake::load(Some(&dir)).by(), None);
        again();
        assert!(holds(1).await);

        // It asks something: the phone has a while to answer. Then Beacon stops.
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| !r.awake.lock().unwrap().any_works(Moment::now())).await);
        assert!(r.awake_tick().await.is_some());
        assert_eq!(sense.holds.load(Ordering::SeqCst), 1);
        r.stop();
        assert_eq!(sense.holds.load(Ordering::SeqCst), 0);
        watch.await.unwrap();
        assert_eq!(sense.holds.load(Ordering::SeqCst), 0, "and nothing takes it again");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn an_agent_quiet_for_hours_is_kept_awake_for_only_when_its_pane_still_runs_it() {
        for (front, holds) in [(json!({"pid": 20, "name": "node"}), 1), (json!({"pid": 10, "name": "zsh"}), 0), (Value::Null, 0)] {
            let (rex, _) = FakeRex::start().await;
            let mut record = rex.set("block:1", "working", "");
            record["updated_at"] = json!(crate::util::iso8601(now() as i64 - 3 * 3600));
            rex.panes.lock().unwrap().insert("block:1".into(), vec![record]);
            *rex.process.lock().unwrap() = json!({"child": {"pid": 10}, "foreground": front});
            let (r, sense, dir) = awake_relay("aq", &rex).await;
            assert!(r.awake.lock().unwrap().any_works(Moment::now()));
            r.awake_tick().await;
            assert_eq!(rex.asked("com.superlogical.terminal.process"), 1);
            assert_eq!(sense.holds.load(Ordering::SeqCst), holds, "{front}");
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn sleep_ends_the_hold_and_the_power_is_read_anew_after_it() {
        let (rex, _) = FakeRex::start().await;
        rex.set("block:1", "working", "");
        let (r, sense, dir) = awake_relay("as", &rex).await;
        let holds = || sense.holds.load(Ordering::SeqCst);
        let (power, events) = tokio::sync::mpsc::unbounded_channel();
        *sense.power.lock().unwrap() = Some(events);
        r.watch_power();
        r.awake_tick().await;
        assert_eq!(holds(), 1);
        let (done, allowed) = std::sync::mpsc::sync_channel(1);
        power.send(Power::WillSleep(done)).unwrap();
        assert!(tokio::task::spawn_blocking(move || allowed.recv_timeout(Duration::from_secs(5))).await.unwrap().is_ok());
        assert_eq!(holds(), 0);

        // A look on the way to sleep takes it once more. The plug is pulled while it sleeps.
        r.awake_tick().await;
        assert_eq!(holds(), 1);
        *sense.supply.lock().unwrap() = Some(Supply::Battery);
        // What asked for a look before.
        let _ = tokio::time::timeout(Duration::ZERO, r.awake_look.notified()).await;
        power.send(Power::PoweredOn).unwrap();
        assert!(tokio::time::timeout(Duration::from_secs(5), r.awake_look.notified()).await.is_ok(), "at once, not at the next minute");
        assert_eq!(holds(), 0);
        assert_eq!((r.awake_tick().await, holds()), (Some(awake::RENEW), 0));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn what_happens_while_the_power_is_read_counts() {
        let (rex, _) = FakeRex::start().await;
        rex.set("block:1", "working", "");
        let (r, sense, dir) = awake_relay("ar", &rex).await;
        let (s, alex) = (r.servers[0].clone(), app("a1b2c3d4", Some(ALEX)));
        for slept in [true, false] {
            let (go, slow) = std::sync::mpsc::channel();
            *sense.slow.lock().unwrap() = Some(slow);
            let reads = sense.supplies.load(Ordering::SeqCst);
            let look = tokio::spawn({
                let r = r.clone();
                async move { r.awake_tick().await }
            });
            assert!(until(|| sense.supplies.load(Ordering::SeqCst) > reads).await);
            if slept {
                r.awake.lock().unwrap().slept();
            } else {
                r.act(&s, "set_keep_awake", &json!({"on": false}), &alex).await.0.unwrap();
            }
            go.send(()).unwrap();
            assert_eq!(look.await.unwrap(), slept.then_some(Duration::ZERO), "looked at again after sleep");
            assert_eq!(sense.holds.load(Ordering::SeqCst), 0);
        }
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn rex_is_asked_nothing_more_while_it_is_off_and_once_when_it_is_switched_on() {
        let (rex, _) = FakeRex::start().await;
        rex.set("block:1", "working", "");
        let (r, sense, dir) = awake_relay("ao", &rex).await;
        let (s, alex) = (r.servers[0].clone(), app("a1b2c3d4", Some(ALEX)));
        let set = async |on: bool| r.act(&s, "set_keep_awake", &json!({"on": on}), &alex).await.0.unwrap();
        let asked = || (rex.asked("session.view"), rex.asked("com.superlogical.terminal.program_status"));
        set(false).await;
        let before = asked();
        rex.event(json!({"type": "session_destroyed", "payload": {"session_id": "session:1"}}));
        rex.event(json!({"type": "session_created", "payload": {"session": {"session_id": "session:1", "label": "work"}}}));
        rex.says("session:1", "block_created", "block:1");
        assert!(until(|| r.servers[0].st.lock().unwrap().homes.contains_key("block:1") && !r.awake.lock().unwrap().any_works(Moment::now())).await);
        // Calls are answered in their order, so one of the events' would have been noted before.
        s.conn.call("server.status", json!({})).await.unwrap();
        assert_eq!(asked(), before);
        set(true).await;
        r.awake_tick().await;
        assert_eq!(asked(), (before.0 + 2, before.1 + 1), "each session and each pane once");
        assert_eq!(sense.holds.load(Ordering::SeqCst), 1, "its agent said nothing since");
        set(true).await;
        r.awake_tick().await;
        assert_eq!(asked(), (before.0 + 2, before.1 + 1));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn an_agent_of_a_server_behind_an_address_keeps_nothing_awake() {
        let dir = temp("awake-away");
        let (rex, at) = FakeRex::start().await;
        let sense = Arc::new(TestSense::default());
        let r = relay_sensing(vec![Some(at)], &dir, false, Sender::Gateway, &[GATEWAY], sense.clone());
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        r.awake.lock().unwrap().set(Some(ALEX)).unwrap();
        rex.set("block:1", "working", "");
        connected(&r).await;
        rex.report("block:2", "working", "");
        assert!(until(|| r.servers[0].st.lock().unwrap().homes.contains_key("block:2")).await, "heard");
        assert!(!r.awake.lock().unwrap().any_works(Moment::now()));
        assert_eq!(r.awake_tick().await, None);
        assert_eq!(sense.holds.load(Ordering::SeqCst), 0);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_dry_run_holds_in_memory_only() {
        let dir = temp("desk-dry");
        let r = relay_watching(vec![None], &dir, true, Sender::DryRun, &[GATEWAY]);
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        desk_push(&r, &desk_event(PushCategory::Blocked, ""), true, &[], moment(0.0)).await;
        assert_eq!(held(&r), 1);
        desk_push(&r, &desk_event(PushCategory::Blocked, "other"), false, &[], moment(1.0)).await;
        assert!(!dir.join(crate::hold::PARKED_FILE).exists() && !dir.join(crate::hold::DELIVERED_FILE).exists());
        std::fs::remove_dir_all(dir).unwrap();
    }

    // MARK: Questions that could not go at once, against a Rex and a gateway in the test

    /// A Rex server with two sessions, over a WebSocket on this machine's loopback.
    #[derive(Default)]
    struct FakeRex {
        tailscale: Mutex<Option<String>>,
        /// Pane -> its status records.
        panes: Mutex<HashMap<String, Vec<Value>>>,
        /// The session of each pane that is not in `session:1`.
        homes: Mutex<HashMap<String, String>>,
        /// These panes move while the views are read, so that they are in neither.
        slip: Mutex<Vec<String>>,
        viewed: Mutex<Option<String>>,
        /// The phone, while it is connected.
        phone: AtomicBool,
        /// Events that go out right before the answer to the next read of a pane. A pane whose
        /// status they tell is there from then on. What follows a null waits for the read after.
        on_read: Mutex<Vec<Value>>,
        /// So many of the next reads of a pane bring an error.
        failing: std::sync::atomic::AtomicUsize,
        /// The connection ends at the next read of a pane.
        cut: AtomicBool,
        /// Calls of this method that name this pane or session bring an error.
        broken: Mutex<Option<(&'static str, &'static str)>>,
        /// And such calls get no answer until `resume`.
        silent: Mutex<Option<(&'static str, &'static str)>>,
        unanswered: Mutex<Vec<Value>>,
        /// What `terminal.process` answers. Null: no such pane.
        process: Mutex<Value>,
        /// What `program_resume_records` answers.
        resumes: Mutex<Vec<Value>>,
        /// What `client.list` answers beside the phone.
        clients: Mutex<Vec<Value>>,
        out: Mutex<Option<tokio::sync::mpsc::UnboundedSender<Value>>>,
        connections: std::sync::atomic::AtomicUsize,
        /// The newest API revision it knows, or below 0 for a Rex that names none. A test that
        /// changes it ends the connection too.
        knows: std::sync::atomic::AtomicI64,
        /// Every method that was called.
        calls: Mutex<Vec<String>>,
    }

    impl FakeRex {
        /// How often this method was called.
        #[cfg(unix)]
        fn asked(&self, method: &str) -> usize {
            self.calls.lock().unwrap().iter().filter(|m| *m == method).count()
        }

        async fn start() -> (Arc<FakeRex>, Endpoint) {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let at = Endpoint::parse(&format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port())).unwrap();
            let rex = Arc::new(FakeRex { tailscale: Mutex::new(Some(DESK_SERVER.into())), knows: 31.into(), ..Default::default() });
            let me = rex.clone();
            tokio::spawn(async move {
                while let Ok((io, _)) = listener.accept().await {
                    tokio::spawn(me.clone().serve(io));
                }
            });
            (rex, at)
        }

        /// The same server behind a socket at `path`.
        #[cfg(unix)]
        fn also_at(self: &Arc<Self>, path: &std::path::Path) -> Endpoint {
            let (me, listener) = (self.clone(), tokio::net::UnixListener::bind(path).unwrap());
            tokio::spawn(async move {
                while let Ok((io, _)) = listener.accept().await {
                    tokio::spawn(me.clone().serve(io));
                }
            });
            Endpoint::Unix(path.into())
        }

        async fn serve(self: Arc<Self>, io: impl tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static) {
            use futures_util::SinkExt;
            use tokio_tungstenite::tungstenite::{handshake::server, Message};
            #[allow(clippy::result_large_err)]
            let protocol = |_: &server::Request, mut answer: server::Response| {
                answer.headers_mut().insert("Sec-WebSocket-Protocol", "rex.control.v1".parse().unwrap());
                Ok(answer)
            };
            let Ok(ws) = tokio_tungstenite::accept_hdr_async(io, protocol).await else { return };
            let (mut sink, mut stream) = ws.split();
            let (out, mut events) = tokio::sync::mpsc::unbounded_channel::<Value>();
            *self.out.lock().unwrap() = Some(out);
            self.connections.fetch_add(1, Ordering::SeqCst);
            let mut revision = 0;
            loop {
                let message = tokio::select! {
                    Some(e) = events.recv() => {
                        if e.is_null() {
                            return;
                        }
                        e
                    }
                    m = stream.next() => {
                        let Some(Ok(Message::Text(t))) = m else { return };
                        let q: Value = serde_json::from_str(&t).unwrap();
                        if q.str("type") == Some("hello") {
                            let knows = self.knows.load(Ordering::SeqCst);
                            // No revision that both know: Rex closes with 1008.
                            if q.int("api_min_revision").unwrap_or(0) > knows.max(0) {
                                return;
                            }
                            revision = q.int("api_revision").unwrap_or(0).min(knows.max(0));
                            let mut welcome = json!({"type": "welcome", "client": {"id": "client:beacon"}, "limits": {"max_message_bytes": 100_000}});
                            if knows >= 0 {
                                welcome["api_revision"] = json!(revision);
                                welcome["api_server_revision"] = json!(knows);
                            }
                            welcome
                        } else {
                            let method = q.str("method").unwrap();
                            self.calls.lock().unwrap().push(method.into());
                            if let Some(error) = self.refusal(method, revision) {
                                let e = json!({"type": "response", "id": q["id"], "error": error});
                                let _ = sink.send(Message::text(e.to_string())).await;
                                continue;
                            }
                            let is = |of: &Mutex<Option<(&str, &str)>>| of.lock().unwrap().is_some_and(|(m, id)| method == m && q["payload"].to_string().contains(id));
                            if is(&self.silent) {
                                self.unanswered.lock().unwrap().push(q.clone());
                                continue;
                            }
                            if is(&self.broken) {
                                let e = json!({"type": "response", "id": q["id"], "error": {"code": "internal", "message": "not now"}});
                                let _ = sink.send(Message::text(e.to_string())).await;
                                continue;
                            }
                            if method.ends_with("program_status") {
                                let first = {
                                    let mut events = self.on_read.lock().unwrap();
                                    let n = events.iter().position(Value::is_null).unwrap_or(events.len());
                                    let later = events.split_off(n).into_iter().skip(1).collect();
                                    std::mem::replace(&mut *events, later)
                                };
                                for e in first {
                                    let told = &e["payload"]["event"]["payload"];
                                    if told.str("name") == Some("program_status_changed") {
                                        let pane = told.str("block_id").unwrap().to_string();
                                        self.panes.lock().unwrap().entry(pane).or_insert_with(|| vec![told["payload"]["record"].clone()]);
                                    }
                                    let _ = sink.send(Message::text(json!({"type": "event", "payload": e}).to_string())).await;
                                }
                                if self.cut.swap(false, Ordering::SeqCst) {
                                    return;
                                }
                                if self.failing.load(Ordering::SeqCst) > 0 {
                                    self.failing.fetch_sub(1, Ordering::SeqCst);
                                    let e = json!({"type": "response", "id": q["id"], "error": {"code": "internal", "message": "not now"}});
                                    let _ = sink.send(Message::text(e.to_string())).await;
                                    continue;
                                }
                            }
                            if method == "session.view" {
                                for e in self.slipped(q["payload"].str("session_id").unwrap()) {
                                    let _ = sink.send(Message::text(json!({"type": "event", "payload": e}).to_string())).await;
                                }
                            }
                            self.reply(&q)
                        }
                    }
                };
                if sink.send(Message::text(message.to_string())).await.is_err() {
                    return;
                }
            }
        }

        /// The error for a method that a connection of that revision can't call, as Rex words it:
        /// it is newer than the connection, or this Rex has none of that name. A method that
        /// Beacon calls anew needs a line here, with the revision that brought it.
        fn refusal(&self, method: &str, revision: i64) -> Option<Value> {
            let since = match method {
                "session.bootstrap" | "session.attach" | "session.view" | "server.status" => 0,
                "client.keymap" | "client.list" | "client.reply" => 0,
                "com.superlogical.terminal.program_status" | "com.superlogical.terminal.process" => 0,
                "com.superlogical.terminal.program_resume_records" => 24,
                _ => i64::MAX,
            };
            if since > self.knows.load(Ordering::SeqCst).max(0) {
                return Some(json!({"code": "method_not_found", "message": format!("method not found: {method:?}"), "status": 404}));
            }
            (since > revision).then(|| json!({"code": "revision_too_low", "message": format!("method {method:?} needs API revision {since}, but this connection uses revision {revision}"), "status": 400}))
        }

        fn reply(&self, q: &Value) -> Value {
            match self.answer(q.str("method").unwrap(), &q["payload"]) {
                Value::Null => json!({"type": "response", "id": q["id"], "error": {"code": "not_found", "message": "no such pane"}}),
                answer => json!({"type": "response", "id": q["id"], "payload": answer}),
            }
        }

        /// Answers what `silent` kept back, as things are now, and all that comes after.
        fn resume(&self) {
            *self.silent.lock().unwrap() = None;
            for q in std::mem::take(&mut *self.unanswered.lock().unwrap()) {
                self.out.lock().unwrap().as_ref().unwrap().send(self.reply(&q)).unwrap();
            }
        }

        fn removed(&self, pane: &str) -> Value {
            json!({"type": "session_event", "payload": {"session_id": "session:1", "event": {"type": "block_event",
                "payload": {"block_id": pane, "name": "program_status_removed", "payload": {"ids": ["claude"]}}}}})
        }

        fn answer(&self, method: &str, args: &Value) -> Value {
            let status = json!({"tailscale": {"https": {"url": *self.tailscale.lock().unwrap()}}});
            match method {
                "session.bootstrap" => json!({"server_status": status, "attach_all": {"sessions": [{"session_id": "session:1", "label": "work"}, {"session_id": "session:2", "label": "play"}]}}),
                "server.status" => status,
                "session.view" => {
                    let blocks: Vec<Value> = self.panes.lock().unwrap().keys().filter(|b| Some(self.home(b).as_str()) == args.str("session_id")).map(|b| json!({"block_id": b})).collect();
                    json!({"revision": 1, "windows": [{"window_id": "window:1", "layers": [{"blocks": blocks}]}]})
                }
                "com.superlogical.terminal.program_status" if args.str("session_id") != Some(self.home(args.str("block_id").unwrap()).as_str()) => Value::Null,
                "com.superlogical.terminal.program_status" => {
                    self.panes.lock().unwrap().get(args.str("block_id").unwrap()).map_or(Value::Null, |records| json!({"records": records}))
                }
                "com.superlogical.terminal.process" => self.process.lock().unwrap().clone(),
                "com.superlogical.terminal.program_resume_records" => json!({"records": *self.resumes.lock().unwrap()}),
                "client.list" if !self.phone.load(Ordering::SeqCst) => json!({"clients": *self.clients.lock().unwrap()}),
                "client.list" if self.phone.load(Ordering::SeqCst) => json!({"clients": [{"client_id": "client:a1b2c3d4", "connection_state": "connected",
                    "info": {"kind": "app", "platform": "ios", "label": "Alex's iPhone #a1b2c3d4"}}]}),
                _ => json!({}),
            }
        }

        fn home(&self, pane: &str) -> String {
            self.homes.lock().unwrap().get(pane).cloned().unwrap_or_else(|| "session:1".into())
        }

        fn in_session(sid: &str, kind: &str, pane: &str) -> Value {
            json!({"type": "session_event", "payload": {"session_id": sid, "event": {"type": kind, "payload": {"block_id": pane, "reason": "request"}}}})
        }

        /// Rex says that `pane` closed in `sid`, or was created there.
        fn says(&self, sid: &str, kind: &str, pane: &str) {
            self.event(Self::in_session(sid, kind, pane));
        }

        /// Before the first view the panes of `slip` are in the other session; before the second
        /// they move to the one that was read already.
        fn slipped(&self, sid: &str) -> Vec<Value> {
            let panes = self.slip.lock().unwrap().clone();
            let first = self.viewed.lock().unwrap().replace(sid.into());
            let other = if sid == "session:1" { "session:2" } else { "session:1" };
            let mut events = vec![];
            for pane in &panes {
                self.homes.lock().unwrap().insert(pane.clone(), other.into());
                if first.is_some() {
                    events.extend([Self::in_session(sid, "block_closed", pane), Self::in_session(other, "block_created", pane)]);
                }
            }
            if first.is_some() {
                self.slip.lock().unwrap().clear();
            }
            events
        }

        /// Rex starts again as a version whose newest API revision is this one.
        fn is_replaced(&self, knows: i64) {
            self.knows.store(knows, Ordering::SeqCst);
            self.out.lock().unwrap().take().unwrap().send(Value::Null).unwrap();
        }

        fn event(&self, event: Value) {
            self.out.lock().unwrap().as_ref().unwrap().send(json!({"type": "event", "payload": event})).unwrap();
        }

        /// The agent of `pane` is in `state` now, without an event (Beacon may not be there).
        fn set(&self, pane: &str, state: &str, msg: &str) -> Value {
            let record = json!({"id": "claude", "state": state, "app": "claude", "msg": msg});
            self.panes.lock().unwrap().insert(pane.into(), vec![record.clone()]);
            record
        }

        /// The same, and Rex tells Beacon.
        fn report(&self, pane: &str, state: &str, msg: &str) {
            let record = self.set(pane, state, msg);
            self.tell(pane, record);
        }

        /// The same, with the second of the report's time.
        fn report_at(&self, pane: &str, state: &str, msg: &str, s: u32) {
            let mut record = self.set(pane, state, msg);
            record["updated_at"] = json!(time(s));
            self.panes.lock().unwrap().insert(pane.into(), vec![record.clone()]);
            self.tell(pane, record);
        }

        fn tell(&self, pane: &str, record: Value) {
            self.event(self.news(pane, record));
        }

        fn news(&self, pane: &str, record: Value) -> Value {
            json!({"type": "session_event", "payload": {"session_id": self.home(pane), "event": {"type": "block_event",
                "payload": {"block_id": pane, "name": "program_status_changed", "payload": {"id": record.str("id").unwrap_or(""), "record": record}}}}})
        }

        /// The pane is in `sid` now, without an event.
        fn put(&self, pane: &str, sid: &str) {
            self.homes.lock().unwrap().insert(pane.into(), sid.into());
        }
    }

    /// The session Beacon knows `pane` to be in.
    fn home_of(r: &Relay, pane: &str) -> Option<String> {
        r.servers[0].st.lock().unwrap().homes.get(pane).cloned()
    }

    fn closing(r: &Relay, pane: &str) -> bool {
        r.servers[0].st.lock().unwrap().closing.contains_key(pane)
    }

    /// The session each push that went out names.
    fn sessions(seen: &SeenLog) -> Vec<String> {
        bodies(seen).iter().map(|b| b["payload"]["session_id"].as_str().unwrap().to_string()).collect()
    }

    fn at_home(pane: &str, sid: &str) -> (String, String) {
        (pane.into(), sid.into())
    }

    const STATUS: &str = "com.superlogical.terminal.program_status";

    /// The session that parked.json names for each held question.
    fn kept_in(dir: &std::path::Path) -> Vec<String> {
        Holds::load(Some(dir)).parked().iter().map(|p| p.intent.block.session_id.clone()).collect()
    }

    /// The words each push that went out shows.
    fn words(seen: &SeenLog) -> Vec<String> {
        bodies(seen).iter().map(|b| b["payload"]["aps"]["alert"]["body"].as_str().unwrap().to_string()).collect()
    }

    /// `started`, and connected without a word on what it could read.
    async fn ready(dir: &std::path::Path, at: &Endpoint, gateway: &str) -> Arc<Relay> {
        let r = started(dir, at, gateway);
        r.watch_restored();
        tokio::spawn(r.clone().run_server(r.servers[0].clone()));
        assert!(until(|| r.servers[0].st.lock().unwrap().ready).await);
        a_moment().await;
        r
    }

    #[tokio::test]
    async fn a_question_answered_and_followed_by_one_with_its_words_or_its_fingerprint_does_not_go() {
        for title_only in [false, true] {
            let dir = temp("superseded");
            let (base, seen) = serve(vec![canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            let r = beacon(&dir, &at, &base).await;
            r.policy.lock().unwrap().debounce = 1.0;
            let ask = |title: &str, msg: Option<&str>, kind: Option<&str>| json!({"id": "claude", "state": "blocked", "app": "claude", "title": title, "msg": msg, "kind": kind});
            let (first, second) = if title_only {
                (ask("Delete staging?", None, None), ask("Delete production?", None, None))
            } else {
                (ask("", Some("Run it?"), None), ask("", Some("Run it?"), Some("permission")))
            };
            // Both are told while Rex is asked about the first.
            *rex.on_read.lock().unwrap() = vec![rex.news("block:1", json!({"id": "claude", "state": "working", "app": "claude"})), rex.news("block:1", second.clone())];
            rex.panes.lock().unwrap().insert("block:1".into(), vec![second]);
            rex.tell("block:1", first);
            assert_eq!(requests(&seen, 1).await, 1);
            tokio::time::sleep(Duration::from_millis(1500)).await;
            assert_eq!((held(&r), words(&seen)), (0, vec![if title_only { "Delete production?" } else { "Run it?" }.to_string()]));
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn another_title_found_after_a_restart_is_the_question_that_goes() {
        let dir = temp("retitled");
        let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        let ask = |title: &str| json!({"id": "claude", "state": "blocked", "app": "claude", "title": title});
        let put = |title: &str| drop(rex.panes.lock().unwrap().insert("block:1".into(), vec![ask(title)]));
        put("Delete staging?");
        rex.tell("block:1", ask("Delete staging?"));
        assert!(until(|| held(&r) == 1).await);
        stopped(r).await;
        put("Delete production?");
        let r = beacon(&dir, &at, &base).await;
        assert_eq!(requests(&seen, 2).await, 2);
        a_moment().await;
        assert_eq!((held(&r), words(&seen)), (0, vec!["Delete staging?".into(), "Delete production?".into()]));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn another_title_after_a_restart_is_news_also_where_the_phone_has_the_first() {
        let ask = |title: &str| json!({"id": "claude", "state": "blocked", "app": "claude", "title": title});
        // Found when the panes are read, or told by an event before that.
        for told in [false, true] {
            let dir = temp("retitled-sent");
            let (base, seen) = serve(vec![canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            let r = beacon(&dir, &at, &base).await;
            let put = |title: &str| drop(rex.panes.lock().unwrap().insert("block:1".into(), vec![ask(title)]));
            put("Delete staging?");
            rex.tell("block:1", ask("Delete staging?"));
            assert_eq!(requests(&seen, 1).await, 1);
            a_moment().await;
            stopped(r).await;
            put("Delete production?");
            if told {
                *rex.on_read.lock().unwrap() = vec![rex.news("block:1", ask("Delete production?"))];
            }
            for _ in 0..2 {
                let r = beacon(&dir, &at, &base).await;
                assert_eq!(requests(&seen, 2).await, 2);
                a_moment().await;
                assert_eq!((held(&r), words(&seen)), (0, vec!["Delete staging?".into(), "Delete production?".into()]));
                stopped(r).await;
            }
            assert!(!std::fs::read_to_string(dir.join(crate::seen::SEEN_FILE)).unwrap().contains("Delete"), "no words are kept");
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn a_restored_question_asked_again_with_another_kind_goes_once() {
        let dir = temp("restored-kind");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        rex.set("block:1", "blocked", "Which database?");
        stopped(beacon(&dir, &at, &base).await).await;
        hold_at_the_desk(&dir, &at, &base, &["block:1"]).await;
        let mut again = rex.set("block:1", "blocked", "Which database?");
        again["kind"] = json!("permission");
        rex.panes.lock().unwrap().insert("block:1".into(), vec![again]);
        // The catch-up gets no answer for the pane before the question's cap ends.
        *rex.silent.lock().unwrap() = Some((STATUS, "block:1"));
        let r = started(&dir, &at, &base);
        tokio::spawn(r.clone().run_server(r.servers[0].clone()));
        assert!(until(|| !rex.unanswered.lock().unwrap().is_empty()).await);
        *rex.silent.lock().unwrap() = None;
        r.release(Some(SendKind::Cap)).await;
        assert_eq!((held(&r), sent(&seen)), (1, 0), "not known yet which question this is");
        // Connected anew, it is read.
        r.servers[0].conn.close(CloseCode::Away);
        assert_eq!(requests(&seen, 1).await, 1);
        r.release(Some(SendKind::Cap)).await;
        assert!(until(|| held(&r) == 0).await);
        a_moment().await;
        assert_eq!(sent(&seen), 1);
        assert_eq!(bodies(&seen)[0]["payload"]["fp"], crate::policy::fingerprint("blocked", Some("permission"), Some("Which database?")));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_record_removed_during_a_slow_move_leaves_its_question_to_where_the_pane_arrives() {
        let dir = temp("move-slow-removed");
        let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        *rex.silent.lock().unwrap() = Some(("session.view", "session:2"));
        rex.put("block:1", "session:2");
        rex.says("session:1", "block_closed", "block:1");
        // The old session's word comes when Rex was asked already, without an answer.
        assert!(until(|| !rex.unanswered.lock().unwrap().is_empty()).await);
        rex.event(rex.removed("block:1"));
        assert!(until(|| r.servers[0].st.lock().unwrap().status_removed_at.contains_key("block:1")).await);
        a_moment().await;
        assert_eq!((held(&r), closing(&r, "block:1")), (1, true));
        rex.says("session:2", "block_created", "block:1");
        assert!(until(|| home_of(&r, "block:1").as_deref() == Some("session:2")).await);
        rex.resume();
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 2).await, 2);
        assert!(until(|| held(&r) == 0).await);
        a_moment().await;
        assert_eq!(sessions(&seen), ["session:1", "session:2"]);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_record_removed_while_rex_is_asked_ends_its_question() {
        let dir = temp("removed-late");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        // Rex's answer still has the record.
        *rex.on_read.lock().unwrap() = vec![rex.removed("block:1")];
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| rex.on_read.lock().unwrap().is_empty()).await);
        a_moment().await;
        assert_eq!((held(&r), sent(&seen)), (0, 0));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_session_that_could_not_be_read_keeps_its_question_and_what_the_phone_has() {
        for sent_before in [false, true] {
            let dir = temp("view-fails");
            let (base, seen) = serve(vec![canned(if sent_before { 200 } else { 503 }, ""), canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            let r = beacon(&dir, &at, &base).await;
            rex.report("block:1", "blocked", "Which database?");
            assert_eq!(requests(&seen, 1).await, 1);
            assert!(until(|| held(&r) == usize::from(!sent_before)).await);
            stopped(r).await;
            *rex.broken.lock().unwrap() = Some(("session.view", "session:1"));
            let r = ready(&dir, &at, &base).await;
            assert_eq!((held(&r), sent(&seen)), (usize::from(!sent_before), 1));
            *rex.broken.lock().unwrap() = None;
            if sent_before {
                // Started once more, with nothing in the way: the phone has it.
                stopped(r).await;
                let r = beacon(&dir, &at, &base).await;
                a_moment().await;
                assert_eq!((held(&r), sent(&seen)), (0, 1));
                stopped(r).await;
            } else {
                // Rex answers again, on the same connection and without an event.
                assert_eq!(requests(&seen, 2).await, 2);
                assert!(until(|| held(&r) == 0).await);
                stopped(r).await;
            }
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn a_pane_that_is_long_on_its_way_keeps_its_question_until_rex_says_where_it_is() {
        let dir = temp("move-slow");
        let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        // No event tells where it went, and the session can't be read at first.
        *rex.broken.lock().unwrap() = Some(("session.view", "session:2"));
        rex.put("block:1", "session:2");
        rex.says("session:1", "block_closed", "block:1");
        tokio::time::sleep(MOVE_WAIT + Duration::from_millis(300)).await;
        assert_eq!((held(&r), sent(&seen)), (1, 1));
        *rex.broken.lock().unwrap() = None;
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 2).await, 2);
        rex.says("session:2", "block_created", "block:1");
        rex.report("block:1", "blocked", "Which database?");
        a_moment().await;
        assert_eq!((held(&r), sessions(&seen)), (0, vec!["session:1".to_string(), "session:2".to_string()]));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn two_looks_at_once_send_a_held_question_once() {
        let dir = temp("two-looks");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        rex.set("block:1", "blocked", "Which database?");
        hold_at_the_desk(&dir, &at, &base, &["block:1"]).await;
        let r = started(&dir, &at, &base);
        *r.shown_in_test.lock().unwrap() = Some(true);
        connected(&r).await;
        // The desk goes, and the computer is put to sleep while Rex is asked.
        *rex.silent.lock().unwrap() = Some((STATUS, "block:1"));
        *r.shown_in_test.lock().unwrap() = Some(false);
        let answer = async {
            a_moment().await;
            assert_eq!(sent(&seen), 0);
            rex.resume();
        };
        let sleep = async {
            r.release(Some(SendKind::Away)).await;
            assert_eq!((held(&r), sent(&seen)), (0, 1), "sleep waits for what is on its way");
        };
        tokio::join!(r.release(None), sleep, answer);
        a_moment().await;
        assert_eq!((held(&r), sent(&seen)), (0, 1));
        assert!(r.going.lock().unwrap().is_empty());
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_there_is_no_room_to_hold_goes_once_rex_can_be_asked() {
        for elsewhere in [false, true] {
            let dir = temp("no-room");
            let (rex, at) = FakeRex::start().await;
            let gateway = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let r = beacon(&dir, &at, &format!("http://{}", gateway.local_addr().unwrap())).await;
            *r.shown_in_test.lock().unwrap() = Some(true);
            for n in 0..crate::hold::PARKED_LIMIT {
                let mut q = desk_question("claude", "Held");
                q.block.block_id = format!("block:held{n}");
                assert_eq!(r.holds.lock().unwrap().decide("a1b2c3d4", &q, true, Moment::now()), Verdict::Park);
            }
            let breaks = || *rex.broken.lock().unwrap() = Some((STATUS, "block:1"));
            if !elsewhere {
                breaks();
            }
            rex.report("block:1", "blocked", "Which database?");
            if elsewhere {
                // The gateway would hold it, and then Rex can't be asked.
                answers_after(&gateway, async { breaks() }, "202 Held").await;
            }
            assert!(tokio::time::timeout(Duration::from_millis(300), gateway.accept()).await.is_err(), "not unseen");
            *rex.broken.lock().unwrap() = None;
            tokio::time::timeout(Duration::from_secs(5), answers_after(&gateway, async {}, "200 OK")).await.expect("it goes");
            assert_eq!(held(&r), crate::hold::PARKED_LIMIT);
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn a_held_question_goes_with_a_pane_that_moves_whichever_session_tells_first() {
        for created_first in [false, true] {
            let dir = temp("move-held");
            let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            let r = beacon(&dir, &at, &base).await;
            rex.report("block:1", "blocked", "Which database?");
            assert!(until(|| held(&r) == 1).await);
            rex.homes.lock().unwrap().insert("block:1".into(), "session:2".into());
            let mut news = [("session:1", "block_closed"), ("session:2", "block_created")];
            if created_first {
                news.reverse();
            }
            for (sid, kind) in news {
                rex.says(sid, kind, "block:1");
            }
            assert!(until(|| home_of(&r, "block:1").as_deref() == Some("session:2")).await);
            assert!(until(|| kept_in(&dir) == ["session:2"]).await, "also after a restart");
            // Nor does the close end it later.
            tokio::time::sleep(MOVE_WAIT + Duration::from_millis(300)).await;
            assert_eq!((held(&r), sent(&seen)), (1, 1));
            r.holds.lock().unwrap().no_wait("a1b2c3d4");
            assert_eq!(requests(&seen, 2).await, 2);
            assert!(until(|| held(&r) == 0).await);
            // A repeat in the new session is no news.
            rex.report("block:1", "blocked", "Which database?");
            a_moment().await;
            assert_eq!(sessions(&seen), ["session:1", "session:2"]);
            assert_eq!(bodies(&seen)[1]["payload"]["aps"]["alert"]["subtitle"], Value::Null, "the names are the new session's");
            assert!(bodies(&seen)[1]["payload"]["aps"]["alert"]["title"].as_str().unwrap().ends_with("play"));
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn nothing_is_sent_for_a_pane_that_closed_and_its_question_is_dropped() {
        let dir = temp("close-held");
        let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        rex.says("session:1", "block_closed", "block:1");
        // One asked as the other pane closes is not sent either, nor kept.
        rex.says("session:1", "block_closed", "block:2");
        rex.report("block:2", "blocked", "Run it?");
        rex.panes.lock().unwrap().clear();
        assert!(until(|| closing(&r, "block:2")).await);
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        r.release(Some(SendKind::Cap)).await;
        a_moment().await;
        assert_eq!((held(&r), sent(&seen)), (2, 1), "they may be moving");
        assert!(until(|| held(&r) == 0).await);
        a_moment().await;
        assert_eq!((held(&r), sent(&seen)), (0, 1));
        // Composed before the pane closed, delivered after: not sent, and held at a desk only
        // until it would go.
        for here in [false, true] {
            let mut late = desk_question("claude", "Which database?");
            late.block.block_id = "block:1".into();
            desk_push(&r, &late, here, &[], Moment::now()).await;
        }
        assert!(until(|| held(&r) == 0).await);
        assert_eq!(sent(&seen), 1);
        let st = r.servers[0].st.lock().unwrap();
        assert!(st.homes.is_empty() && st.closing.is_empty() && st.reads.is_empty(), "nothing is remembered");
        drop(st);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_asked_while_its_pane_moves_goes_once_from_where_it_arrives_unless_answered() {
        let dir = temp("move-fresh");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        for pane in ["block:1", "block:2"] {
            rex.set(pane, "working", "");
            rex.says("session:1", "block_closed", pane);
            rex.report(pane, "blocked", "Which database?");
        }
        rex.report("block:2", "working", "");
        a_moment().await;
        assert_eq!(sent(&seen), 0, "not before it is known where the pane is");
        for pane in ["block:1", "block:2"] {
            rex.homes.lock().unwrap().insert(pane.into(), "session:2".into());
            rex.says("session:2", "block_created", pane);
        }
        assert_eq!(requests(&seen, 1).await, 1);
        tokio::time::sleep(MOVE_WAIT).await;
        assert_eq!((sessions(&seen), held(&r)), (vec!["session:2".to_string()], 0));
        assert_eq!(bodies(&seen)[0]["payload"]["block_id"], "block:1");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_the_debounce_holds_back_goes_from_the_new_session() {
        for created_first in [false, true] {
            let dir = temp("move-pending");
            let (base, seen) = serve(vec![canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            let r = beacon(&dir, &at, &base).await;
            r.policy.lock().unwrap().debounce = 1.0;
            rex.report("block:1", "blocked", "First?");
            assert_eq!(requests(&seen, 1).await, 1);
            rex.report("block:1", "blocked", "Second?");
            rex.homes.lock().unwrap().insert("block:1".into(), "session:2".into());
            if created_first {
                rex.says("session:2", "block_created", "block:1");
                rex.says("session:1", "block_closed", "block:1");
            } else {
                rex.says("session:1", "block_closed", "block:1");
                // Its time comes while the pane is in no session.
                tokio::time::sleep(Duration::from_millis(1400)).await;
                assert_eq!(sent(&seen), 1);
                rex.says("session:2", "block_created", "block:1");
            }
            assert_eq!(requests(&seen, 2).await, 2);
            a_moment().await;
            assert_eq!((sessions(&seen), held(&r)), (vec!["session:1".to_string(), "session:2".to_string()], 0));
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    /// Two phones on one gateway: `a1b2c3d4` can answer a finish, `b1b2c3d4` can't.
    async fn two_apps(name: &str, answers: Vec<crate::net::testing::Canned>) -> (Arc<Relay>, Arc<FakeRex>, SeenLog, PathBuf) {
        let dir = temp(name);
        let (base, seen) = serve(answers).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        r.store.lock().unwrap().register(Device { push_version: FINISH_REPLIES, ..phone("a1b2c3d4", &base) }).unwrap();
        r.store.lock().unwrap().register(Device { push_version: FINISH_REPLIES - 1, ..phone("b1b2c3d4", &base) }).unwrap();
        (r, rex, seen, dir)
    }

    /// The category, words and report of each push the phone `id` was sent.
    fn got(seen: &SeenLog, id: &str) -> Vec<(String, String, Option<String>)> {
        let secret = format!("Bearer {SECRET}{id}");
        let all: Vec<bool> = seen.lock().unwrap().iter().map(|q| q.headers.iter().any(|(_, v)| *v == secret)).collect();
        let every = bodies(seen).into_iter().zip(times(seen)).zip(words(seen));
        every.zip(all).filter(|(_, its)| *its).map(|(((b, t), w), _)| (b["payload"]["aps"]["category"].as_str().unwrap().into(), w, t)).collect()
    }

    fn push(category: &str, words: &str, time: Option<&str>) -> (String, String, Option<String>) {
        (category.into(), words.into(), time.map(Into::into))
    }

    /// An agent's record in `block:1`, as reported at the second `s`.
    fn record(id: &str, state: &str, msg: &str, s: u32) -> Value {
        json!({"id": id, "state": state, "app": id, "msg": msg, "updated_at": time(s)})
    }

    /// The agent of `block:1` finished with this report. Returns once every phone was dealt with.
    async fn finished(r: &Arc<Relay>, done: Value) {
        let e = RelayEvent::Status(
            BlockRef { server: DESK_SERVER.into(), at: String::new(), session_id: "session:1".into(), block_id: "block:1".into() },
            StatusReport::from_event(&json!({"id": done["id"], "record": done})).unwrap(),
        );
        let decision = r.policy.lock().unwrap().decide(e, now());
        let Decision::Push(i) = decision else { panic!("{decision:?}") };
        r.clone().dispatch(i).await;
    }

    #[tokio::test]
    async fn a_finish_names_its_report_only_for_an_app_that_can_answer_it() {
        let (r, rex, seen, dir) = two_apps("finish", vec![canned(200, "{}")]).await;
        rex.report_at("block:1", "done", "First", 1);
        assert_eq!(requests(&seen, 2).await, 2);
        // Told again, and finished again within the window: no push to either.
        rex.report_at("block:1", "done", "First", 2);
        rex.report_at("block:1", "working", "", 3);
        rex.report_at("block:1", "done", "Second", 4);
        rex.report_at("block:1", "working", "", 5);
        rex.report_at("block:1", "error", "Third", 6);
        assert_eq!(requests(&seen, 4).await, 4);
        assert_eq!(got(&seen, "a1b2c3d4"), [push("AGENT_DONE_ACT", "First", Some("01")), push("AGENT_DONE_ACT", "Error: Third", Some("06"))]);
        assert_eq!(got(&seen, "b1b2c3d4"), [push("AGENT_DONE", "First", None), push("AGENT_DONE", "Error: Third", None)]);
        assert_eq!(r.policy.lock().unwrap().next_due(), None);
        for b in bodies(&seen) {
            assert_eq!(gateway_problem(&b, now() as i64), None);
            let named = b["payload"]["aps"]["category"] == "AGENT_DONE_ACT";
            assert!(b["payload"].get("fp").is_some() == named && b["payload"].get("record").is_some() == named);
        }
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_finish_the_agent_left_while_rex_was_asked_goes_only_to_an_app_that_never_asked() {
        // The answer is newer than any event; an event comes before the answer; another agent of
        // the pane asks something meanwhile, or waits already, and that push must not be replaced
        // by this one.
        for how in ["answer", "event", "question", "waiting"] {
            let (r, rex, seen, dir) = two_apps("finish-left", vec![canned(200, "{}")]).await;
            let done = record("claude", "done", "Built", 1);
            let working = record("claude", "working", "", 2);
            let asks = record("codex", "blocked", "Allow?", 2);
            let there = match how {
                "answer" => vec![working.clone()],
                "event" => vec![done.clone()],
                _ => vec![done.clone(), asks.clone()],
            };
            rex.panes.lock().unwrap().insert("block:1".into(), there);
            match how {
                "answer" | "waiting" => {}
                "event" => *rex.on_read.lock().unwrap() = vec![rex.news("block:1", working)],
                _ => {
                    let mut e = rex.news("block:1", asks);
                    e["payload"]["event"]["payload"]["payload"]["id"] = json!("codex");
                    *rex.on_read.lock().unwrap() = vec![e];
                }
            }
            finished(&r, done).await;
            let built = |id: &str| got(&seen, id).into_iter().filter(|p| p.1 == "Built").collect::<Vec<_>>();
            assert_eq!((built("a1b2c3d4"), built("b1b2c3d4")), (vec![], vec![push("AGENT_DONE", "Built", None)]), "{how}");
            if how == "question" {
                assert_eq!(requests(&seen, 3).await, 3);
                assert_eq!(got(&seen, "a1b2c3d4"), [push("AGENT_BLOCKED_ACT", "Allow?", Some("02"))]);
            }
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn a_finish_rex_tells_nothing_of_or_tells_otherwise_goes_as_it_always_did() {
        for how in ["retold", "silent", "gone", "removed"] {
            let (r, rex, seen, dir) = two_apps("finish-plain", vec![canned(200, "{}")]).await;
            // Other words of the same finish: the push shows the old ones, so it offers nothing.
            let there = if how == "gone" || how == "removed" { vec![] } else { vec![record("claude", "done", "Built and tested", 2)] };
            rex.panes.lock().unwrap().insert("block:1".into(), there);
            if how == "silent" {
                *rex.silent.lock().unwrap() = Some((STATUS, "block:1"));
            }
            if how == "removed" {
                *rex.on_read.lock().unwrap() = vec![rex.removed("block:1")];
            }
            let pushed = tokio::spawn({
                let r = r.clone();
                async move { finished(&r, record("claude", "done", "Built", 1)).await }
            });
            if how == "silent" {
                // The app that asks for nothing has its push before Rex is asked for the other.
                assert!(until(|| !rex.unanswered.lock().unwrap().is_empty()).await);
                assert_eq!(got(&seen, "b1b2c3d4").len(), 1);
            }
            pushed.await.unwrap();
            for id in ["a1b2c3d4", "b1b2c3d4"] {
                assert_eq!(got(&seen, id), [push("AGENT_DONE", "Built", None)], "{how}");
            }
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn a_finish_an_older_gateway_refuses_goes_plain_only_if_the_agent_is_still_finished() {
        for went_on in [false, true] {
            let refusal = canned(400, r#"{"error":"invalid_request"}"#);
            let (r, rex, seen, dir) = two_apps("finish-refused", vec![canned(200, "{}"), refusal, canned(200, "{}")]).await;
            let done = record("claude", "done", "Built", 1);
            rex.panes.lock().unwrap().insert("block:1".into(), vec![done.clone()]);
            if went_on {
                // Told at the second look at the pane, after the refusal.
                *rex.on_read.lock().unwrap() = vec![Value::Null, rex.news("block:1", record("claude", "working", "", 2))];
            }
            finished(&r, done).await;
            let mut expected = vec![push("AGENT_DONE_ACT", "Built", Some("01"))];
            if !went_on {
                expected.push(push("AGENT_DONE", "Built", None));
            }
            assert_eq!(got(&seen, "a1b2c3d4"), expected);
            assert_eq!(got(&seen, "b1b2c3d4"), [push("AGENT_DONE", "Built", None)]);
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    /// The pane, the session and the words of a push.
    fn went(block: &str, session: &str, words: &str) -> [String; 3] {
        [block, session, words].map(String::from)
    }

    /// Those of every push, in the order they went.
    fn pushes(seen: &SeenLog) -> Vec<[String; 3]> {
        bodies(seen).iter().map(|b| [&b["payload"]["block_id"], &b["payload"]["session_id"], &b["payload"]["aps"]["alert"]["body"]].map(|v| v.as_str().unwrap().to_string())).collect()
    }

    #[tokio::test]
    async fn a_closed_session_takes_its_questions_but_not_those_of_a_pane_that_left_it() {
        let dir = temp("session-gone");
        let (base, seen) = serve(vec![canned(503, ""), canned(503, ""), canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        for n in 1..=3 {
            rex.report(&format!("block:{n}"), "blocked", "Which database?");
            assert!(until(|| held(&r) == n).await);
            // However long the test takes, only a push that gets through ends their wait.
            r.holds.lock().unwrap().failed("a1b2c3d4", Moment::now(), Some(600.0), false, 0.0);
        }
        // One pane has moved, one is on its way, and one is in the session as it closes for
        // Undo, which no `block_closed` tells.
        rex.homes.lock().unwrap().extend(["block:2", "block:3"].map(|b| at_home(b, "session:2")));
        rex.says("session:1", "block_closed", "block:2");
        rex.says("session:2", "block_created", "block:2");
        rex.says("session:1", "block_closed", "block:3");
        rex.event(json!({"type": "session_destroyed", "payload": {"session_id": "session:1"}}));
        assert!(until(|| held(&r) == 2).await);
        rex.says("session:2", "block_created", "block:3");
        assert!(until(|| home_of(&r, "block:3").as_deref() == Some("session:2")).await);
        a_moment().await;
        assert_eq!(held(&r), 2);
        // Brought back: its panes count again.
        rex.event(json!({"type": "session_created", "payload": {"session": {"session_id": "session:1", "label": "work"}}}));
        rex.report("block:1", "blocked", "Which table?");
        // It gets through, so the phone can be reached again, and the two that were kept follow it from their new
        // session. The first question of the closed session never does.
        assert_eq!(requests(&seen, 6).await, 6);
        assert!(until(|| held(&r) == 0).await);
        a_moment().await;
        let first = |n: u8| went(&format!("block:{n}"), "session:1", "Which database?");
        let mut all = pushes(&seen);
        all[4..].sort();
        assert_eq!(all[..4], [first(1), first(2), first(3), went("block:1", "session:1", "Which table?")]);
        assert_eq!(all[4..], ["block:2", "block:3"].map(|b| went(b, "session:2", "Which database?")));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_pane_that_moves_between_two_views_keeps_its_question_and_is_read_where_it_arrives() {
        let dir = temp("move-views");
        let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        stopped(r).await;
        // Asked while Beacon was away, in a pane neither view shows.
        rex.set("block:2", "blocked", "Run it?");
        *rex.viewed.lock().unwrap() = None;
        *rex.slip.lock().unwrap() = vec!["block:1".into(), "block:2".into()];
        let r = beacon(&dir, &at, &base).await;
        assert_eq!(requests(&seen, 3).await, 3);
        assert!(until(|| held(&r) == 0).await);
        a_moment().await;
        let (one, two) = (rex.home("block:1"), rex.home("block:2"));
        let mut went: Vec<(String, String)> = bodies(&seen)[1..].iter().map(|b| (b["payload"]["block_id"].as_str().unwrap().into(), b["payload"]["session_id"].as_str().unwrap().into())).collect();
        went.sort();
        assert_eq!(went, [at_home("block:1", &one), at_home("block:2", &two)]);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// Rex's word that it left out an event of a pane, in the form 1.1.0-preview.4 sends it.
    fn dropped(name: Option<&str>) -> Value {
        json!({"type": "event_dropped", "payload": {"event_type": "block_event", "session_id": "session:1", "block_id": "block:1", "creator_name": "com.example.em", "block_event_name": name, "size": 2_400_259}})
    }

    /// The question itself was in an event too large to send, told for the server or for a session,
    /// or in one of which Rex doesn't say what it was.
    #[tokio::test]
    async fn a_question_in_an_event_that_was_dropped_is_still_told() {
        let status = dropped(Some("program_status_changed"));
        for event in [status.clone(), json!({"type": "session_event", "payload": {"session_id": "session:1", "event": status}}), dropped(None)] {
            let dir = temp("dropped");
            let (base, seen) = serve(vec![canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            let r = beacon(&dir, &at, &base).await;
            rex.set("block:1", "blocked", "Which database?");
            rex.event(event);
            assert_eq!(requests(&seen, 1).await, 1);
            assert_eq!(rex.connections.load(Ordering::SeqCst), 2);
            a_moment().await;
            assert_eq!(sent(&seen), 1, "once");
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    /// A plugin that sends large events without end must not keep Beacon connecting.
    #[tokio::test]
    async fn a_dropped_event_that_beacon_does_not_read_keeps_the_connection() {
        let dir = temp("dropped-other");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        for name in ["big", "clipboard_written", "desktop_notification"] {
            rex.event(dropped(Some(name)));
            rex.event(json!({"type": "session_event", "payload": {"session_id": "session:1", "event": dropped(Some(name))}}));
        }
        rex.report("block:1", "blocked", "Which database?");
        assert_eq!(requests(&seen, 1).await, 1);
        a_moment().await;
        assert_eq!((rex.connections.load(Ordering::SeqCst), sent(&seen)), (1, 1));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_dropped_event_is_missed_when_it_is_read_or_not_named() {
        let of = |kind: &str| Missed::of(&json!({"event_type": kind}));
        let of_pane = |name: &str| Missed::of(&json!({"event_type": "block_event", "block_event_name": name}));
        for kind in ["session_created", "session_destroyed", "client_left", "tailscale_status_changed", "session_view_changed", "session_label_changed", "block_created", "block_closed"] {
            assert_eq!(of(kind), Missed::Read, "{kind}");
        }
        for name in ["program_status_changed", "program_status_removed", "ports_changed"] {
            assert_eq!(of_pane(name), Missed::Read, "{name}");
        }
        assert_eq!(of_pane("desktop_notification"), Missed::Notification);
        for other in ["client_perform_requested", "client_performed", "desktop_notification"] {
            assert_eq!(of(other), Missed::Other, "{other}");
        }
        assert_eq!((of_pane("clipboard_written"), of_pane("block_closed")), (Missed::Other, Missed::Other));
        assert_eq!((Missed::of(&json!({})), of("block_event")), (Missed::Read, Missed::Read));
        for blank in ["", " \t"] {
            assert_eq!(of(blank), Missed::Read, "{blank:?}");
            assert_eq!(of_pane(blank), Missed::Read, "{blank:?}");
        }
    }

    #[tokio::test]
    async fn a_pane_that_moved_or_closed_while_beacon_was_away_is_found_or_let_go() {
        for restart in [true, false] {
            let dir = temp("move-away");
            let (base, seen) = serve(vec![canned(503, ""), canned(503, ""), canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            let mut r = beacon(&dir, &at, &base).await;
            for n in 1..=2 {
                rex.report(&format!("block:{n}"), "blocked", "Which database?");
                assert!(until(|| held(&r) == n).await);
            }
            for pane in ["block:1", "block:2"] {
                rex.says("session:1", "block_closed", pane);
            }
            assert!(until(|| closing(&r, "block:2")).await);
            // The connection ends before Rex tells what became of them.
            rex.homes.lock().unwrap().insert("block:1".into(), "session:2".into());
            rex.panes.lock().unwrap().remove("block:2");
            if restart {
                stopped(r).await;
                assert_eq!(Holds::load(Some(&dir)).parked().len(), 2, "nothing is decided without Rex");
                r = beacon(&dir, &at, &base).await;
            } else {
                r.servers[0].conn.close(CloseCode::Away);
                assert!(until(|| rex.connections.load(Ordering::SeqCst) == 2 && r.servers[0].st.lock().unwrap().checked).await);
            }
            r.holds.lock().unwrap().no_wait("a1b2c3d4");
            assert_eq!(requests(&seen, 3).await, 3);
            assert!(until(|| held(&r) == 0).await);
            tokio::time::sleep(MOVE_WAIT).await;
            assert_eq!((sent(&seen), &bodies(&seen)[2]["payload"]["block_id"], &bodies(&seen)[2]["payload"]["session_id"]), (3, &json!("block:1"), &json!("session:2")));
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn a_record_removed_while_its_pane_moves_is_looked_for_where_the_pane_arrives() {
        let dir = temp("move-removed");
        let (base, seen) = serve(vec![canned(503, ""), canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        r.policy.lock().unwrap().debounce = 0.0;
        for n in 1..=2 {
            rex.report(&format!("block:{n}"), "blocked", "Which database?");
            assert!(until(|| held(&r) == n).await);
            r.holds.lock().unwrap().failed("a1b2c3d4", Moment::now(), Some(600.0), false, 0.0);
        }
        rex.panes.lock().unwrap().insert("block:2".into(), vec![]);
        // The first reads of each bring nothing.
        rex.failing.store(4 * ARRIVAL_READS as usize, Ordering::SeqCst);
        for pane in ["block:1", "block:2"] {
            rex.says("session:1", "block_closed", pane);
            rex.event(rex.removed(pane));
            rex.put(pane, "session:2");
            rex.says("session:2", "block_created", pane);
        }
        assert!(until(|| held(&r) == 1).await);
        assert_eq!(r.holds.lock().unwrap().parked()[0].intent.block.block_id, "block:1");
        // The next agent there asks in the same words: that is news. It gets through, and the one kept follows it.
        rex.report("block:2", "blocked", "Which database?");
        assert_eq!(requests(&seen, 4).await, 4);
        assert!(until(|| held(&r) == 0).await);
        a_moment().await;
        let asked = [("block:1", "session:1"), ("block:2", "session:1"), ("block:2", "session:2"), ("block:1", "session:2")];
        assert_eq!(pushes(&seen), asked.map(|(b, s)| went(b, s, "Which database?")));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_connection_that_ends_during_the_catch_up_drops_no_question_of_a_pane_that_moves() {
        let dir = temp("cut-catch-up");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        hold_at_the_desk(&dir, &at, &base, &["block:1"]).await;
        rex.set("block:1", "blocked", "Which database?");
        rex.set("block:2", "working", "");
        // The pane leaves its session while the panes are read, and the connection ends before
        // Rex tells where it went.
        *rex.on_read.lock().unwrap() = vec![FakeRex::in_session("session:1", "block_closed", "block:1")];
        rex.cut.store(true, Ordering::SeqCst);
        let r = started(&dir, &at, &base);
        *r.shown_in_test.lock().unwrap() = Some(true);
        r.watch_restored();
        tokio::spawn(r.clone().run_server(r.servers[0].clone()));
        assert!(until(|| rex.connections.load(Ordering::SeqCst) == 1 && !rex.cut.load(Ordering::SeqCst)).await);
        rex.put("block:1", "session:2");
        assert!(until(|| r.servers[0].st.lock().unwrap().checked).await);
        assert_eq!(rex.connections.load(Ordering::SeqCst), 2);
        tokio::time::sleep(MOVE_WAIT + Duration::from_millis(300)).await;
        assert_eq!((held(&r), sent(&seen)), (1, 0), "held at the desk all along");
        r.release(Some(SendKind::Cap)).await;
        assert_eq!((held(&r), sessions(&seen)), (0, vec!["session:2".to_string()]));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_desk_hold_read_back_within_a_move_goes_from_the_new_session_and_not_for_a_closed_pane() {
        let dir = temp("restart-desk");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        hold_at_the_desk(&dir, &at, &base, &["block:1", "block:2"]).await;
        // Meanwhile one pane moved and the other closed.
        rex.set("block:1", "blocked", "Which database?");
        rex.put("block:1", "session:2");
        let r = started(&dir, &at, &base);
        // The cap is over before Beacon is connected.
        r.release(Some(SendKind::Cap)).await;
        assert_eq!((held(&r), sent(&seen)), (2, 0));
        // And again when it is connected, and has not read the sessions.
        *r.shown_in_test.lock().unwrap() = Some(true);
        *rex.silent.lock().unwrap() = Some(("session.view", "session:"));
        tokio::spawn(r.clone().run_server(r.servers[0].clone()));
        assert!(until(|| !rex.unanswered.lock().unwrap().is_empty()).await);
        let read = async {
            a_moment().await;
            assert!(r.servers[0].conn.is_connected() && !r.servers[0].st.lock().unwrap().checked);
            assert_eq!((held(&r), sent(&seen)), (2, 0));
            assert_eq!(kept_in(&dir), ["session:1", "session:1"]);
            rex.resume();
        };
        tokio::join!(r.release(Some(SendKind::Cap)), read);
        assert!(until(|| held(&r) == 0).await);
        assert_eq!((held(&r), sessions(&seen)), (0, vec!["session:2".to_string()]));
        assert_eq!(bodies(&seen)[0]["payload"]["block_id"], "block:1");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn an_answer_or_the_same_question_again_right_before_a_push_leaves_ends_that_push() {
        for again in [false, true] {
            let dir = temp("answered-late");
            let (base, seen) = serve(vec![canned(200, "{}")]).await;
            let (rex, at) = FakeRex::start().await;
            let r = beacon(&dir, &at, &base).await;
            r.policy.lock().unwrap().debounce = 1.0;
            let mut record = rex.set("block:1", "blocked", "Which database?");
            record["updated_at"] = json!(time(1));
            let first = record.clone();
            // Told while Rex is asked, whose answer still has the question.
            let mut news = vec![rex.news("block:1", json!({"id": "claude", "state": "working", "app": "claude"}))];
            if again {
                record["updated_at"] = json!(time(3));
                news.push(rex.news("block:1", record.clone()));
            }
            rex.panes.lock().unwrap().insert("block:1".into(), vec![record]);
            *rex.on_read.lock().unwrap() = news;
            rex.tell("block:1", first);
            assert!(until(|| rex.on_read.lock().unwrap().is_empty()).await);
            a_moment().await;
            assert_eq!((held(&r), sent(&seen)), (0, 0));
            tokio::time::sleep(Duration::from_millis(1500)).await;
            assert_eq!((held(&r), times(&seen)), (0, if again { vec![Some("03".into())] } else { vec![] }));
            stopped(r).await;
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test]
    async fn the_same_question_asked_again_during_a_send_that_fails_goes_once() {
        let dir = temp("again-in-flight");
        let (rex, at) = FakeRex::start().await;
        let gateway = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let r = beacon(&dir, &at, &format!("http://{}", gateway.local_addr().unwrap())).await;
        r.policy.lock().unwrap().debounce = 1.0;
        rex.report_at("block:1", "blocked", "Which database?", 1);
        let again = async {
            rex.report_at("block:1", "working", "", 2);
            rex.report_at("block:1", "blocked", "Which database?", 3);
            a_moment().await;
        };
        answers_after(&gateway, again, "503 No").await;
        a_moment().await;
        assert_eq!(held(&r), 0, "the first is over, and the second has its own push");
        answers_after(&gateway, async {}, "200 OK").await;
        assert!(tokio::time::timeout(Duration::from_secs(1), gateway.accept()).await.is_err(), "nothing more goes");
        assert_eq!(held(&r), 0);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_whose_pane_could_not_be_read_is_held_and_goes_when_it_can() {
        let dir = temp("unread");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        *r.shown_in_test.lock().unwrap() = Some(true);
        rex.failing.store(2, Ordering::SeqCst);
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        // At a desk now, and its cap comes: still no answer.
        r.release(Some(SendKind::Cap)).await;
        assert_eq!((held(&r), sent(&seen), rex.failing.load(Ordering::SeqCst)), (1, 0, 0));
        r.release(Some(SendKind::Cap)).await;
        assert_eq!((held(&r), sent(&seen)), (0, 1));
        assert_eq!(bodies(&seen)[0]["payload"]["aps"]["sound"], "default");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn the_same_words_under_another_fingerprint_go_as_rex_has_them() {
        let dir = temp("other-kind");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        let first = rex.set("block:1", "blocked", "Run it?");
        let mut second = first.clone();
        second["kind"] = json!("permission");
        rex.panes.lock().unwrap().insert("block:1".into(), vec![second.clone()]);
        // A repeat to the policy, so no other push tells of it.
        *rex.on_read.lock().unwrap() = vec![rex.news("block:1", second)];
        rex.tell("block:1", first);
        assert_eq!(requests(&seen, 1).await, 1);
        a_moment().await;
        assert_eq!((held(&r), sent(&seen)), (0, 1));
        assert_eq!(bodies(&seen)[0]["payload"]["fp"], crate::policy::fingerprint("blocked", Some("permission"), Some("Run it?")));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    fn time(s: u32) -> String {
        format!("2026-12-26T10:00:{s:02}.5Z")
    }

    /// The report each push that went out names, by its second.
    fn times(seen: &SeenLog) -> Vec<Option<String>> {
        bodies(seen).iter().map(|b| b["payload"]["at"].as_str().map(|t| t[17..19].to_string())).collect()
    }

    /// Whether a held question names the report of the second `s`.
    fn held_at(r: &Relay, s: u32) -> bool {
        r.holds.lock().unwrap().parked().iter().any(|p| p.intent.at == Some(time(s)))
    }

    #[tokio::test]
    async fn a_question_kept_goes_with_its_newest_report_and_a_later_one_sends_nothing() {
        let dir = temp("retold");
        let (base, seen) = serve(vec![canned(500, "boom"), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report_at("block:1", "blocked", "Which database?", 1);
        assert!(until(|| held(&r) == 1).await);
        rex.report_at("block:1", "blocked", "Which database?", 2);
        assert!(until(|| held_at(&r, 2)).await);
        a_moment().await;
        assert_eq!(sent(&seen), 1, "a repeat is no news");
        // A restart, and a report meanwhile that no event told of.
        stopped(r).await;
        let mut record = rex.set("block:1", "blocked", "Which database?");
        record["updated_at"] = json!(time(3));
        rex.panes.lock().unwrap().insert("block:1".into(), vec![record]);
        let r = beacon(&dir, &at, &base).await;
        assert_eq!(requests(&seen, 2).await, 2);
        assert!(until(|| held(&r) == 0).await);
        assert_eq!(times(&seen), [Some("01".into()), Some("03".into())]);
        let retry = &bodies(&seen)[1];
        assert!(retry["payload"]["aps"].get("sound").is_none(), "still the question the phone may have");
        assert_eq!(gateway_problem(retry, now() as i64), None);
        // Told again after the push left: nothing more goes out.
        rex.report_at("block:1", "blocked", "Which database?", 4);
        a_moment().await;
        assert_eq!((sent(&seen), held(&r)), (2, 0));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_report_during_a_send_is_the_one_the_question_waits_with() {
        let dir = temp("retold-in-flight");
        let (rex, at) = FakeRex::start().await;
        // The gateway takes the push, waits until the question was told again, then says 500.
        let gateway = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", gateway.local_addr().unwrap());
        let r = beacon(&dir, &at, &base).await;
        rex.report_at("block:1", "blocked", "Which database?", 1);
        let again = async {
            rex.report_at("block:1", "blocked", "Which database?", 2);
            a_moment().await;
        };
        answers_after(&gateway, again, "500 Oops").await;
        assert!(until(|| held(&r) == 1).await);
        assert!(held_at(&r, 2) && r.holds.lock().unwrap().parked()[0].maybe);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A gateway that takes one push and answers it only after `meanwhile`.
    async fn answers_after(gateway: &tokio::net::TcpListener, meanwhile: impl std::future::Future<Output = ()>, status: &str) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (mut io, _) = gateway.accept().await.unwrap();
        meanwhile.await;
        let _ = io.read(&mut [0; 65536]).await;
        let body = if status.starts_with("202") { HELD } else { "" };
        io.write_all(format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    }

    #[tokio::test]
    async fn a_server_that_gets_its_name_during_a_send_ends_the_hold_all_the_same() {
        let dir = temp("renamed-in-flight");
        let (rex, at) = FakeRex::start().await;
        *rex.tailscale.lock().unwrap() = None;
        let gateway = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let r = beacon(&dir, &at, &format!("http://{}", gateway.local_addr().unwrap())).await;
        rex.report_at("block:1", "blocked", "Which database?", 1);
        answers_after(&gateway, async {}, "503 No").await;
        assert!(until(|| held(&r) == 1).await);
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        let named = async {
            *rex.tailscale.lock().unwrap() = Some(DESK_SERVER.into());
            rex.event(json!({"type": "tailscale_status_changed", "payload": {}}));
            assert!(until(|| r.servers[0].st.lock().unwrap().name == DESK_SERVER).await);
        };
        answers_after(&gateway, named, "200 OK").await;
        assert!(until(|| held(&r) == 0).await, "it went, under whatever name");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_held_question_is_not_given_the_time_of_the_same_words_asked_again() {
        let (r, _, _, dir) = desk_relay("retold-again", vec![canned(503, "")]).await;
        let hear = |msg: &str, s: u32| {
            let record = json!({"state": "blocked", "app": "claude", "msg": msg, "updated_at": time(s)});
            r.heard(&r.servers[0], RelayEvent::Status(desk_event(PushCategory::Blocked, "").block, StatusReport::from_event(&json!({"id": "claude", "record": record})).unwrap()));
        };
        // The gateway fails: held until the wait after that is over.
        hear("Allow?", 1);
        assert!(until(|| held(&r) == 1).await);
        hear("Allow?", 2);
        assert!(held_at(&r, 2));
        // Another question, then the first one's words again, all within the debounce window.
        hear("Run it?", 3);
        hear("Allow?", 4);
        assert!(held_at(&r, 2), "that is another wait, which goes by itself when the window ends");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_report_no_event_told_of_is_found_when_the_pane_is_read() {
        let dir = temp("retold-read");
        let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report_at("block:1", "blocked", "Which database?", 1);
        assert!(until(|| held(&r) == 1).await);
        rex.panes.lock().unwrap().get_mut("block:1").unwrap()[0]["updated_at"] = json!(time(2));
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 2).await, 2);
        assert_eq!(times(&seen), [Some("01".into()), Some("02".into())]);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_restored_question_on_its_way_does_not_take_the_same_words_asked_again_with_it() {
        let (r, _, _, dir) = desk_relay("restored-in-flight", vec![canned(200, "{}")]).await;
        let gateway = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", gateway.local_addr().unwrap());
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        let report = |state: &str, s: u32| {
            let record = json!({"state": state, "app": "claude", "msg": "Which database?", "updated_at": time(s)});
            StatusReport::from_event(&json!({"id": "claude", "record": record})).unwrap()
        };
        let mut q = desk_question("claude", "Which database?");
        q.at = Some(time(1));
        desk_push(&r, &q, true, &[], moment(0.0)).await;
        drop(r);
        // Started again, and Rex is not back yet when the question's cap is over.
        let r = restarted(&dir, &base);
        let due = r.holds.lock().unwrap().due(moment(HOLD_CAP_TEST), |_| false);
        assert_eq!(due.len(), 1);
        // On its way, the agent is heard to go on and to ask the same again, at the desk.
        let meanwhile = async {
            r.heard(&r.servers[0], RelayEvent::Status(q.block.clone(), report("working", 2)));
            assert_eq!(held(&r), 0);
            let Decision::Push(again) = r.policy.lock().unwrap().decide(RelayEvent::Status(q.block.clone(), report("blocked", 3)), now()) else { panic!("a new question") };
            assert_eq!(r.holds.lock().unwrap().decide("a1b2c3d4", &again, true, Moment::now()), Verdict::Park);
        };
        tokio::join!(r.send_held(due, &[]), answers_after(&gateway, meanwhile, "200 OK"));
        assert_eq!(r.holds.lock().unwrap().delivered().len(), 1, "the first went");
        assert!(held(&r) == 1 && held_at(&r, 3), "the second still has to go");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_push_on_its_way_takes_a_repeat_but_never_the_same_words_asked_again() {
        let (r, _, seen, dir) = desk_relay("retold-fresh", vec![canned(200, "{}")]).await;
        let report = |state: &str, s: u32| {
            let record = json!({"state": state, "app": "claude", "msg": "Allow?", "updated_at": time(s)});
            RelayEvent::Status(desk_event(PushCategory::Blocked, "").block, StatusReport::from_event(&json!({"id": "claude", "record": record})).unwrap())
        };
        let tell = |state: &str, s: u32| r.policy.lock().unwrap().decide(report(state, s), T0 + f64::from(s));
        let Decision::Push(q) = tell("blocked", 1) else { panic!("a question is pushed") };
        // Its names are still being looked up when the agent reports again.
        assert_eq!(tell("blocked", 2), Decision::Drop("repeat report"));
        desk_push(&r, &q, false, &[], moment(2.0)).await;
        // Another phone's copy comes after the answer, and after the same words were asked again:
        // that question has a push of its own.
        tell("working", 3);
        desk_push(&r, &q, false, &[], moment(3.0)).await;
        tell("blocked", 4);
        desk_push(&r, &q, false, &[], moment(4.0)).await;
        assert_eq!((times(&seen), held(&r)), (vec![Some("02".into())], 0));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_held_at_a_desk_here_or_elsewhere_goes_with_its_newest_report() {
        for (n, here) in [true, false].into_iter().enumerate() {
            let answers = if here { vec![canned(200, "{}")] } else { vec![canned(202, HELD), canned(200, "{}")] };
            let (r, _, seen, dir) = keyed_relay(&format!("retold-desk-{n}"), answers).await;
            let mut q = desk_question("claude", "Which database?");
            q.at = Some(time(1));
            desk_push_on(&r, &q, here, &[], &desk_clients(), Moment::now()).await;
            assert!(held_at(&r, 1));
            let again = StatusReport { record_id: "claude".into(), state: "blocked".into(), msg: q.text.clone(), fp: q.fp.clone(), at: Some(time(2)), ..Default::default() };
            r.seen.lock().unwrap().saw("", "block:b1", "claude", q.fp.as_deref().unwrap(), q.words());
            r.heard(&r.servers[0], RelayEvent::Status(q.block.clone(), again));
            r.release(Some(SendKind::Cap)).await;
            assert_eq!(held(&r), 0);
            assert_eq!(times(&seen).last().unwrap().as_deref(), Some("02"));
            assert_eq!(sent(&seen), if here { 1 } else { 2 });
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    /// A Beacon on the state folder `dir`, for the Rex at `at`, that is not connected yet.
    fn started(dir: &std::path::Path, at: &Endpoint, gateway: &str) -> Arc<Relay> {
        let r = relay_watching(vec![Some(at.clone())], dir, false, Sender::Gateway, &[gateway]);
        if devices(&r).is_empty() {
            r.store.lock().unwrap().register(phone("a1b2c3d4", gateway)).unwrap();
        }
        *r.hold_poll.lock().unwrap() = Duration::from_millis(20);
        r
    }

    async fn connected(r: &Arc<Relay>) {
        tokio::spawn(r.clone().run_server(r.servers[0].clone()));
        assert!(until(|| r.servers[0].st.lock().unwrap().checked).await, "connected and read");
    }

    /// `started`, connected, and with what waits read.
    async fn beacon(dir: &std::path::Path, at: &Endpoint, gateway: &str) -> Arc<Relay> {
        let r = started(dir, at, gateway);
        r.watch_restored();
        connected(&r).await;
        r
    }

    /// A Beacon that saw these panes ask while someone was at the desk, and that stopped.
    async fn hold_at_the_desk(dir: &std::path::Path, at: &Endpoint, gateway: &str, panes: &[&str]) {
        let r = started(dir, at, gateway);
        for pane in panes {
            let mut q = desk_question("claude", "Which database?");
            q.block.block_id = pane.to_string();
            r.seen.lock().unwrap().saw(&at.to_string(), pane, "claude", q.fp.as_deref().unwrap(), q.words());
            desk_push(&r, &q, true, &[], Moment::now()).await;
        }
        assert!(held(&r) == panes.len() && r.holds.lock().unwrap().parked().iter().all(|p| !p.later && !p.remote));
        r.stop();
    }

    async fn stopped(r: Arc<Relay>) {
        r.stop();
        assert!(until(|| !r.servers[0].conn.is_connected()).await);
    }

    /// Long enough for whatever would come at once to have come.
    async fn a_moment() {
        tokio::time::sleep(Duration::from_millis(150)).await;
    }

    fn sent(seen: &SeenLog) -> usize {
        seen.lock().unwrap().len()
    }

    #[tokio::test]
    async fn a_question_that_did_not_get_through_goes_again_in_its_own_place_without_a_second_sound() {
        let dir = temp("retry");
        let (base, seen) = serve(vec![canned(500, "boom"), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert_eq!(requests(&seen, 1).await, 1);
        assert!(until(|| held(&r) == 1).await, "kept");
        a_moment().await;
        assert_eq!(sent(&seen), 1, "not before its wait is over");
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 2).await, 2);
        assert!(until(|| held(&r) == 0).await);
        let sent = bodies(&seen);
        assert_eq!(sent[0]["collapse_id"], sent[1]["collapse_id"], "it replaces the first on the phone");
        assert_eq!(sent[0]["payload"]["aps"]["sound"], "default");
        assert!(sent[1]["payload"]["aps"].get("sound").is_none(), "the phone may have the first");
        assert_eq!(sent[1]["payload"]["aps"]["interruption-level"], "time-sensitive");
        assert_eq!(gateway_problem(&sent[1], now() as i64), None);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A question whose first send brings `first`, and the sound of its retry.
    async fn retry_sound(name: &str, first: crate::net::testing::Canned) -> Option<String> {
        let dir = temp(name);
        let (base, seen) = serve(vec![first, canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 2).await, 2);
        assert!(until(|| held(&r) == 0).await);
        let sound = bodies(&seen)[1]["payload"]["aps"]["sound"].as_str().map(String::from);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
        sound
    }

    #[tokio::test]
    async fn a_retry_after_a_429_sounds() {
        assert_eq!(retry_sound("sound-429", canned(429, r#"{"error":"rate_limited"}"#)).await.as_deref(), Some("default"));
    }

    #[tokio::test]
    async fn a_retry_after_the_gateway_failed_before_it_asked_apple_sounds() {
        assert_eq!(retry_sound("sound-not-sent", canned(500, r#"{"error":"not_sent"}"#)).await.as_deref(), Some("default"));
    }

    #[tokio::test]
    async fn a_retry_after_apples_own_fault_sounds() {
        let apple = canned(502, r#"{"error":"apns_error","status":503,"reason":"ServiceUnavailable"}"#);
        assert_eq!(retry_sound("sound-apple", apple).await.as_deref(), Some("default"));
    }

    #[tokio::test]
    async fn a_retry_after_an_answer_that_does_not_say_is_silent() {
        for (n, unclear) in [canned(500, r#"{"error":"internal_error"}"#), canned(502, r#"{"error":"apns_unreachable"}"#), canned(522, "error code: 522")].into_iter().enumerate() {
            assert_eq!(retry_sound(&format!("sound-unclear-{n}"), unclear).await, None);
        }
    }

    #[tokio::test]
    async fn a_retry_after_no_connection_sounds() {
        let dir = temp("sound-connect");
        // Nothing listens at the gateway's address at first.
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let away = format!("http://{NOWHERE}");
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &away).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        assert!(!r.holds.lock().unwrap().parked()[0].maybe);
        r.store.lock().unwrap().register(phone("a1b2c3d4", &base)).unwrap();
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 1).await, 1);
        assert_eq!(bodies(&seen)[0]["payload"]["aps"]["sound"], "default");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_kept_is_dropped_when_it_is_answered_and_nothing_else_is_kept() {
        let dir = temp("retry-answered");
        let (base, seen) = serve(vec![canned(503, "")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        rex.report("block:1", "working", "");
        assert!(until(|| held(&r) == 0).await, "answered");
        rex.report("block:2", "done", "Finished");
        assert_eq!(requests(&seen, 2).await, 2);
        a_moment().await;
        assert_eq!((held(&r), sent(&seen)), (0, 2), "a finished agent is told of once or not at all");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_kept_waits_as_long_as_the_gateway_asks_and_so_does_the_next_one() {
        let dir = temp("retry-after");
        let mut limited = canned(429, r#"{"error":"rate_limited"}"#);
        limited.headers = "Retry-After: 600\r\n".into();
        let (base, seen) = serve(vec![limited, canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        rex.report("block:2", "blocked", "Run it?");
        assert!(until(|| held(&r) == 2).await);
        a_moment().await;
        assert_eq!(sent(&seen), 1);
        assert!(r.holds.lock().unwrap().waits("a1b2c3d4", Moment::now()).unwrap() > 590.0);
        // Nothing got through the first time, so both make their sound.
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 3).await, 3);
        assert!(bodies(&seen)[1..].iter().all(|b| b["payload"]["aps"]["sound"] == "default"));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn an_outage_costs_one_request_per_phone_and_wait_whatever_is_held() {
        let dir = temp("retry-storm");
        let (base, seen) = serve(vec![canned(503, "")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        for n in 0..5 {
            rex.report(&format!("block:{n}"), "blocked", "Which database?");
        }
        assert!(until(|| held(&r) == 5).await);
        assert_eq!(sent(&seen), 5, "each question is tried once when it is asked");
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 6).await, 6);
        a_moment().await;
        assert_eq!((sent(&seen), held(&r)), (6, 5));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_kept_outlives_a_restart_and_nothing_is_kept_for_a_phone_the_gateway_refuses() {
        let dir = temp("retry-restart");
        let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}"), canned(401, UNAUTHORIZED)]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        stopped(r).await;
        let r = beacon(&dir, &at, &base).await;
        assert_eq!(requests(&seen, 2).await, 2);
        assert!(until(|| held(&r) == 0).await);
        rex.report("block:2", "blocked", "Run it?");
        assert_eq!(requests(&seen, 3).await, 3);
        a_moment().await;
        assert_eq!((held(&r), sent(&seen)), (0, 3));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_asked_while_the_app_counts_as_open_goes_when_the_claim_ends_unless_answered() {
        let dir = temp("claim");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        rex.phone.store(true, Ordering::SeqCst);
        let r = beacon(&dir, &at, &base).await;
        let alex = app("a1b2c3d4", Some(ALEX));
        r.act(&r.servers[0], "push_presence", &json!({"active": true}), &alex).await.0.unwrap();
        rex.report("block:1", "blocked", "Which database?");
        rex.report("block:2", "blocked", "Run it?");
        assert!(until(|| held(&r) == 2).await);
        a_moment().await;
        assert_eq!((sent(&seen), held(&r)), (0, 2), "the person may be looking at it");
        rex.report("block:2", "working", "");
        assert!(until(|| held(&r) == 1).await);
        // The phone lost its network: Rex drops it, and with it the claim.
        rex.phone.store(false, Ordering::SeqCst);
        assert_eq!(requests(&seen, 1).await, 1);
        a_moment().await;
        assert_eq!((sent(&seen), held(&r)), (1, 0));
        assert_eq!(bodies(&seen)[0]["payload"]["block_id"], "block:1");
        assert_eq!(bodies(&seen)[0]["payload"]["aps"]["sound"], "default");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_asked_while_beacon_was_away_goes_once_and_one_the_phone_has_never_again() {
        let dir = temp("catch-up");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        // The first start with questions.json can't tell what the phone has: silent.
        rex.set("block:old", "blocked", "Asked before");
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert_eq!(requests(&seen, 1).await, 1);
        a_moment().await;
        stopped(r).await;

        // A restart or an update: nothing again, also when an agent repeats its report.
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        a_moment().await;
        assert_eq!(sent(&seen), 1);
        stopped(r).await;

        // Asked meanwhile: a new pane, and a new question where the phone has the last one.
        rex.set("block:2", "blocked", "Run it?");
        rex.set("block:1", "blocked", "Which table?");
        rex.set("block:3", "done", "Finished");
        let r = beacon(&dir, &at, &base).await;
        assert_eq!(requests(&seen, 3).await, 3);
        // The connection drops and comes back: read again, and nothing is new.
        r.servers[0].conn.close(CloseCode::Away);
        assert!(until(|| rex.connections.load(Ordering::SeqCst) == 4 && r.servers[0].st.lock().unwrap().checked).await);
        a_moment().await;
        let mut words: Vec<String> = bodies(&seen)[1..].iter().map(|b| b["payload"]["aps"]["alert"]["body"].as_str().unwrap().to_string()).collect();
        words.sort();
        assert_eq!(words, ["Run it?", "Which table?"]);
        assert!(!std::fs::read_to_string(dir.join(crate::seen::SEEN_FILE)).unwrap().contains("Which"), "no words are kept");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_question_kept_goes_only_when_rex_says_that_very_one_still_waits() {
        let dir = temp("retry-verify");
        let (base, seen) = serve(vec![canned(503, ""), canned(503, ""), canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        for n in 1..=3 {
            rex.report(&format!("block:{n}"), "blocked", "Which database?");
        }
        assert!(until(|| held(&r) == 3).await);
        // Without an event: one pane is gone (Rex answers with an error), one asks something
        // else now, one is as it was.
        rex.panes.lock().unwrap().remove("block:1");
        rex.set("block:2", "blocked", "Run it?");
        // Held for a desk elsewhere meanwhile, they are asked about just the same.
        let kept = r.holds.lock().unwrap().parked().to_vec();
        for p in kept {
            r.holds.lock().unwrap().park_remote("a1b2c3d4", &p.intent, Moment { wall: p.parked_at, mono: p.mono });
        }
        assert!(r.holds.lock().unwrap().parked().iter().all(|p| p.later && p.remote));
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        r.release(Some(SendKind::Cap)).await;
        assert_eq!((sent(&seen), held(&r)), (4, 0), "Rex says of the pane that is gone that no session has it");
        assert_eq!(bodies(&seen)[3]["payload"]["block_id"], "block:3");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_pane_rex_does_not_answer_for_keeps_the_others_waiting_no_longer_than_that_call() {
        let dir = temp("probe-unread");
        let (base, seen) = serve([vec![canned(503, ""); 4], vec![canned(200, "{}")]].concat()).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        r.store.lock().unwrap().register(phone("ffff0000", &base)).unwrap();
        for n in 1..=2 {
            rex.report(&format!("block:{n}"), "blocked", "Which database?");
            assert!(until(|| held(&r) == 2 * n).await);
        }
        let kept = r.holds.lock().unwrap().parked().to_vec();
        for p in &kept {
            r.holds.lock().unwrap().park_remote(&p.device_id, &p.intent, Moment { wall: p.parked_at, mono: p.mono });
        }
        *rex.silent.lock().unwrap() = Some((STATUS, "block:1"));
        {
            let mut holds = r.holds.lock().unwrap();
            for d in ["a1b2c3d4", "ffff0000"] {
                // Long ago, so that the gateway may be asked again.
                holds.asked(d, DESK_SERVER, Moment { wall: 0.0, mono: None });
                holds.no_wait(d);
            }
        }
        // One call for each phone ends without an answer.
        assert!(until(|| rex.unanswered.lock().unwrap().len() == 1).await);
        a_moment().await;
        assert_eq!(sent(&seen), 4);
        tokio::time::sleep(2 * rex::ANSWER_WAIT).await;
        assert_eq!(requests(&seen, 6).await, 6);
        assert!(bodies(&seen)[4..].iter().all(|b| b["payload"]["block_id"] == "block:2"));
        assert!(until(|| held(&r) == 2).await);
        assert!(r.holds.lock().unwrap().parked().iter().all(|p| p.intent.block.block_id == "block:1"));
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn an_event_during_the_catch_up_leaves_the_panes_other_agents_and_new_panes_as_they_are() {
        let dir = temp("catch-up-race");
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        stopped(beacon(&dir, &at, &base).await).await;
        // Two agents in one pane asked while Beacon was away. While the pane is read one of them
        // reports that it works, and a pane that was not in the view asks.
        let ask = |id: &str| json!({"id": id, "state": "blocked", "app": "claude", "msg": id});
        rex.panes.lock().unwrap().insert("block:1".into(), vec![ask("one"), ask("two")]);
        let report = |pane: &str, record: Value| {
            json!({"type": "session_event", "payload": {"session_id": "session:1", "event": {"type": "block_event",
                "payload": {"block_id": pane, "name": "program_status_changed", "payload": {"id": record["id"], "record": record}}}}})
        };
        *rex.on_read.lock().unwrap() = vec![report("block:1", json!({"id": "one", "state": "working", "app": "claude"})), report("block:9", ask("new"))];
        let r = beacon(&dir, &at, &base).await;
        assert_eq!(requests(&seen, 2).await, 2);
        a_moment().await;
        let mut words: Vec<String> = bodies(&seen).iter().map(|b| b["payload"]["aps"]["alert"]["body"].as_str().unwrap().to_string()).collect();
        words.sort();
        assert_eq!(words, ["new", "two"]);
        let noted = std::fs::read_to_string(dir.join(crate::seen::SEEN_FILE)).unwrap();
        assert!(noted.contains("block:9") && noted.contains("two") && !noted.contains("\"one\""), "{noted}");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_server_that_gets_its_tailscale_address_late_is_called_by_it_from_then_on() {
        let dir = temp("late-name");
        let (base, seen) = serve(vec![canned(503, ""), canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        *rex.tailscale.lock().unwrap() = None;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "Which database?");
        assert!(until(|| held(&r) == 1).await);
        *rex.tailscale.lock().unwrap() = Some(format!("{DESK_SERVER}/"));
        rex.event(json!({"type": "tailscale_status_changed", "payload": {}}));
        assert!(until(|| r.servers[0].st.lock().unwrap().name == DESK_SERVER).await);
        // The question that was kept goes under the new name, and a repeat of it is no news.
        rex.report("block:1", "blocked", "Which database?");
        r.holds.lock().unwrap().no_wait("a1b2c3d4");
        assert_eq!(requests(&seen, 2).await, 2);
        assert!(until(|| held(&r) == 0).await);
        a_moment().await;
        assert_eq!((sent(&seen), bodies(&seen)[1]["payload"]["server"].clone()), (2, json!(DESK_SERVER)));
        stopped(r).await;
        // Started again before Tailscale is up: the name it had.
        *rex.tailscale.lock().unwrap() = None;
        let r = beacon(&dir, &at, &base).await;
        assert_eq!(r.servers[0].st.lock().unwrap().name, DESK_SERVER);
        a_moment().await;
        assert_eq!(sent(&seen), 2);
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn no_word_of_an_agent_or_a_notification_is_logged() {
        let dir = temp("quiet-log");
        capture_log();
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        let (rex, at) = FakeRex::start().await;
        let r = beacon(&dir, &at, &base).await;
        rex.report("block:1", "blocked", "A private question");
        rex.event(json!({"type": "session_event", "payload": {"session_id": "session:1", "event": {"type": "block_event",
            "payload": {"block_id": "block:2", "name": "desktop_notification", "payload": {"title": "A private title", "body": "A private body"}}}}}));
        rex.event(json!({"type": "session_event", "payload": {"session_id": "session:1", "event": {"type": "block_event",
            "payload": {"block_id": "block:3", "name": "program_status_changed", "payload": {"id": "a private id", "record": {"state": "done", "app": "a private app"}}}}}}));
        assert_eq!(requests(&seen, 2).await, 2);
        a_moment().await;
        let log = captured_log();
        assert!(log.contains("-> blocked (claude)") && log.contains("notification lock:2"), "{log}");
        assert!(!log.contains("private"), "{log}");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    // MARK: Port shares and port owners (share.rs, owner.rs)
    //
    // Loopback stands in for the tailnet: the computer is desk.example.ts.net at 127.0.0.1,
    // and a phone may have any loopback address.

    use crate::share::testing::{exchange, get, Dev};

    async fn code(r: &Relay, s: &Server, action: &str, who: &Requester, args: &Value) -> String {
        r.act(s, action, args, who).await.0.unwrap_err()["code"].as_str().unwrap().to_string()
    }

    /// Whether the share's port stops taking connections. A closed share's task drops its
    /// listener when the runtime next runs it, which on a busy machine can be a while, so
    /// this asks again until the port refuses or `STEP` has passed.
    async fn closed(to: std::net::SocketAddr) -> bool {
        tokio::time::timeout(crate::share::testing::STEP, async {
            while tokio::net::TcpStream::connect(to).await.is_ok() {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .is_ok()
    }

    #[tokio::test]
    async fn port_share_is_only_for_a_registered_phone_and_a_port_that_listens() {
        let dir = temp("share-owner");
        let r = relay(&dir, false);
        let s = named_server("https://rex.example.ts.net");
        let dev = Dev::start().await;
        let alex = app("a1b2c3d4", Some(ALEX));
        let ask = json!({"block": "block:1", "port": dev.port(), "phone_ip": "127.0.0.1"});
        // Nobody is registered; a client the server did not identify is refused before that.
        assert_eq!(code(&r, &s, "port_share", &alex, &ask).await, "not_registered");
        assert_eq!(code(&r, &s, "port_share", &app("a1b2c3d4", None), &ask).await, "refused");
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        // Someone else's client with this phone's id, and another phone of the owner.
        for other in [app("a1b2c3d4", Some(SAM)), app("ffff0000", Some(ALEX))] {
            assert_eq!(code(&r, &s, "port_share", &other, &ask).await, "not_registered", "{other:?}");
        }
        // The owner: a request that names no port or no address of a phone is no request.
        for bad in [
            json!({"block": "block:1", "phone_ip": "127.0.0.1"}),
            json!({"block": "block:1", "port": 0, "phone_ip": "127.0.0.1"}),
            json!({"block": "block:1", "port": 70000, "phone_ip": "127.0.0.1"}),
            json!({"block": "block:1", "port": "3000", "phone_ip": "127.0.0.1"}),
            json!({"block": "block:1", "port": dev.port()}),
            json!({"block": "block:1", "port": dev.port(), "phone_ip": "phone.example"}),
            json!({"block": "block:1", "port": dev.port(), "phone_ip": "192.168.1.20"}),
            json!({"block": "b".repeat(201), "port": dev.port(), "phone_ip": "127.0.0.1"}),
        ] {
            assert_eq!(code(&r, &s, "port_share", &alex, &bad).await, "bad_request", "{bad}");
        }
        // The system's ports and the usual ports of debuggers and databases are refused,
        // listening or not.
        for port in [9229, 9225, 5432, 11434, 22, 443] {
            assert_eq!(code(&r, &s, "port_share", &alex, &json!({"port": port, "phone_ip": "127.0.0.1"})).await, "refused", "{port}");
        }
        assert_eq!(r.shares.count(), 0);
        // The port listens: the answer is where to open it.
        let opened = r.act(&s, "port_share", &ask, &alex).await.0.unwrap();
        let port = opened["port"].as_u64().unwrap();
        assert_eq!(
            opened,
            json!({"url": format!("http://desk.example.ts.net:{port}"), "ip_url": format!("http://127.0.0.1:{port}"), "port": port, "same_port": false, "idle_seconds": 1800, "waiting_seconds": 600})
        );
        let to: std::net::SocketAddr = format!("127.0.0.1:{port}").parse().unwrap();
        let (head, _) = exchange(to, &get("/", &format!("desk.example.ts.net:{port}"))).await;
        assert!(head.starts_with("HTTP/1.1 200 OK"), "{head}");
        // Asked again, it is the same share.
        assert_eq!(r.act(&s, "port_share", &ask, &alex).await.0.unwrap(), opened);
        assert_eq!(r.shares.count(), 1);
        // A port nothing listens on is not shared. (The number stays held while the test
        // asks, so that no other test's server gets it meanwhile: `Held`.)
        let held = Dev::start().await.stop().await;
        let silent = json!({"block": "block:1", "port": held.port(), "phone_ip": "127.0.0.1"});
        assert_eq!(code(&r, &s, "port_share", &alex, &silent).await, "not_listening");
        drop(held);
        assert_eq!(r.shares.count(), 1);
        r.stop();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_phone_that_unregisters_loses_its_shares_and_a_stop_ends_them_all() {
        let dir = temp("share-ends");
        let r = relay(&dir, false);
        let s = named_server("https://rex.example.ts.net");
        let (one, two) = (Dev::start().await, Dev::start().await);
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        r.store.lock().unwrap().register(phone("ffff0000", GATEWAY)).unwrap();
        let (alex, other) = (app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(ALEX)));
        let mut at = vec![];
        for (who, dev) in [(&alex, &one), (&other, &one), (&other, &two)] {
            let opened = r.act(&s, "port_share", &json!({"block": "block:1", "port": dev.port(), "phone_ip": "127.0.0.1"}), who).await.0.unwrap();
            at.push(format!("127.0.0.1:{}", opened["port"]).parse::<std::net::SocketAddr>().unwrap());
        }
        assert_eq!(r.shares.count(), 3);
        // Someone else's unregister of that id removes nothing, and ends no share.
        assert_eq!(r.act(&s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &app("a1b2c3d4", Some(SAM))).await.0.unwrap(), json!({"removed": false}));
        assert_eq!(r.shares.count(), 3);
        assert_eq!(r.act(&s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &alex).await.0.unwrap(), json!({"removed": true}));
        assert_eq!(r.shares.count(), 2, "the phone's own share went with its registration");
        assert!(closed(at[0]).await);
        // A phone the gateway no longer knows is unregistered, and its shares go as well.
        let dropped = r.store.lock().unwrap().get("ffff0000").cloned().unwrap();
        r.settle(&dropped, &SendResult::Gone("unregistered".into()), 0.0);
        assert_eq!(r.shares.count(), 0);
        assert!(closed(at[1]).await && closed(at[2]).await);
        // A Beacon that stops shares nothing.
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        let opened = r.act(&s, "port_share", &json!({"port": two.port(), "phone_ip": "127.0.0.1"}), &alex).await.0.unwrap();
        assert_eq!(r.shares.count(), 1);
        r.stop();
        assert_eq!(r.shares.count(), 0);
        assert!(closed(format!("127.0.0.1:{}", opened["port"]).parse().unwrap()).await);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn the_port_share_turned_off_closes_what_is_open_and_makes_nothing() {
        let dir = temp("share-off");
        let r = relay(&dir, false);
        let s = named_server("https://rex.example.ts.net");
        let dev = Dev::start().await;
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        let alex = app("a1b2c3d4", Some(ALEX));
        let ask = json!({"block": "block:1", "port": dev.port(), "phone_ip": "127.0.0.1"});
        let opened = r.act(&s, "port_share", &ask, &alex).await.0.unwrap();
        let at: std::net::SocketAddr = format!("127.0.0.1:{}", opened["port"]).parse().unwrap();
        let mut open = tokio::net::TcpStream::connect(at).await.unwrap();
        assert_eq!((r.shares.count(), status(&r, &alex).await["share_possible"].clone()), (1, json!(true)));
        // Off: the share, its connection and its listener go, and both answers say no,
        // at once (what `share_possible` remembered of Tailscale does not hide it).
        r.set_sharing(false);
        assert_eq!(r.shares.count(), 0);
        assert!(closed(at).await);
        use tokio::io::AsyncReadExt;
        assert_eq!(tokio::time::timeout(Duration::from_secs(5), open.read(&mut [0u8; 16])).await.unwrap().unwrap_or(0), 0, "the open connection ended");
        assert_eq!(code(&r, &s, "port_share", &alex, &ask).await, "not_available");
        assert_eq!((r.shares.count(), status(&r, &alex).await["share_possible"].clone()), (0, json!(false)));
        // Who holds a port is still answered: it opens nothing.
        assert!(r.act(&s, "port_owner", &json!({"pid": std::process::id()}), &alex).await.0.is_ok() || code(&r, &s, "port_owner", &alex, &json!({"pid": std::process::id()})).await == "not_available");
        // On again, without a restart.
        r.set_sharing(true);
        assert_eq!(status(&r, &alex).await["share_possible"], true);
        let again = r.act(&s, "port_share", &ask, &alex).await.0.unwrap();
        assert_eq!(r.shares.count(), 1);
        assert!(again["port"].as_u64().is_some());
        r.stop();
        // A Beacon whose config turns it off starts with it off.
        let off = Relay::new(vec![], DeviceStore::open(dir.join("devices-off.json")), Sender::Gateway, Updater::with_env(Env { dry_run: false, debug_build: true, keys: Ok(vec![[7u8; 32]]), place: Err("test".into()), service: false, writable: false }, false, &dir), Options { port_share: false, ..options(&dir, false, &[GATEWAY], Arc::new(TestSense::default())) });
        off.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        assert_eq!(code(&off, &s, "port_share", &alex, &ask).await, "not_available");
        assert_eq!((off.shares.count(), status(&off, &alex).await["share_possible"].clone()), (0, json!(false)));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn the_release_list_turns_the_port_share_off_and_on_within_a_check() {
        let dir = temp("share-switch");
        let r = relay(&dir, false);
        r.follow_updater();
        let s = named_server("https://rex.example.ts.net");
        let dev = Dev::start().await;
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        let alex = app("a1b2c3d4", Some(ALEX));
        let ask = json!({"block": "block:1", "port": dev.port(), "phone_ip": "127.0.0.1"});
        let opened = r.act(&s, "port_share", &ask, &alex).await.0.unwrap();
        let at: std::net::SocketAddr = format!("127.0.0.1:{}", opened["port"]).parse().unwrap();
        let mut open = tokio::net::TcpStream::connect(at).await.unwrap();
        assert_eq!((r.shares.count(), status(&r, &alex).await["share_possible"].clone()), (1, json!(true)));
        // A check that brought nothing new, and one that names something else: as before.
        r.updater.switches_changed();
        crate::update::Switches::store(&dir, &["something_later".to_string()], 100);
        r.updater.switches_changed();
        assert_eq!(r.shares.count(), 1);
        // The check whose list turns it off: the share, its connection and its listener
        // are gone when that check has ended, and both answers say no at once.
        crate::update::Switches::store(&dir, &["something_later".to_string(), PORT_SHARE.to_string()], 200);
        r.updater.switches_changed();
        assert_eq!(r.shares.count(), 0);
        assert!(closed(at).await);
        use tokio::io::AsyncReadExt;
        assert_eq!(tokio::time::timeout(Duration::from_secs(5), open.read(&mut [0u8; 16])).await.unwrap().unwrap_or(0), 0, "the open connection ended");
        assert_eq!(code(&r, &s, "port_share", &alex, &ask).await, "not_available");
        assert_eq!((r.shares.count(), status(&r, &alex).await["share_possible"].clone()), (0, json!(false)));
        // A check that could not have the list, or had one that was not accepted, wrote
        // nothing: it stays off.
        r.updater.switches_changed();
        assert_eq!(code(&r, &s, "port_share", &alex, &ask).await, "not_available");
        // A Beacon that starts while it is off starts with it off, before any check.
        let env = || Env { dry_run: false, debug_build: true, keys: Ok(vec![[7u8; 32]]), place: Err("test".into()), service: false, writable: false };
        let sense = || -> Arc<dyn Sense> { Arc::new(TestSense::default()) };
        let again = Relay::new(vec![], DeviceStore::open(dir.join("devices.json")), Sender::Gateway, Updater::with_env(env(), false, &dir), options(&dir, false, &[GATEWAY], sense()));
        assert_eq!(code(&again, &s, "port_share", &alex, &ask).await, "not_available");
        assert_eq!(status(&again, &alex).await["share_possible"], false);
        // The list turns it on again: it works without a restart.
        crate::update::Switches::store(&dir, &[], 300);
        r.updater.switches_changed();
        assert_eq!(status(&r, &alex).await["share_possible"], true);
        r.act(&s, "port_share", &ask, &alex).await.0.unwrap();
        assert_eq!(r.shares.count(), 1);
        r.stop();
        // Off on this computer wins over a list that has it on.
        let local = Relay::new(vec![], DeviceStore::open(dir.join("devices.json")), Sender::Gateway, Updater::with_env(env(), false, &dir), Options { port_share: false, ..options(&dir, false, &[GATEWAY], sense()) });
        local.follow_updater();
        local.updater.switches_changed();
        assert_eq!(code(&local, &s, "port_share", &alex, &ask).await, "not_available");
        assert_eq!(status(&local, &alex).await["share_possible"], false);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_share_is_asked_for_only_after_a_look_at_what_the_list_turned_off() {
        let dir = temp("share-look");
        let (public, ..) = crate::update::list_for_test(VERSION, &[], 0);
        let env = Env { dry_run: false, debug_build: true, keys: Ok(vec![public]), place: Err("test".into()), service: false, writable: false };
        let r = Relay::new(vec![], DeviceStore::open(dir.join("devices.json")), Sender::Gateway, Updater::with_env(env, false, &dir), options(&dir, false, &[GATEWAY], Arc::new(TestSense::default())));
        r.follow_updater();
        let s = named_server("https://rex.example.ts.net");
        let (one, two) = (Dev::start().await, Dev::start().await);
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        let alex = app("a1b2c3d4", Some(ALEX));
        let ask = |dev: &Dev| json!({"block": "block:1", "port": dev.port(), "phone_ip": "127.0.0.1"});
        // The list as published now, and how often it was fetched.
        let published = Arc::new(Mutex::new(crate::update::list_for_test(VERSION, &[], 10)));
        let fetched = Arc::new(Mutex::new(0));
        let (list, count) = (published.clone(), fetched.clone());
        r.updater.set_list_source(Arc::new(move || {
            *count.lock().unwrap() += 1;
            let (_, data, sig) = list.lock().unwrap().clone();
            Box::pin(async move { Ok((data, sig)) })
        }));
        // Time is moved on by hand, and runs as it does while a share is asked for.
        async fn later(by: Duration) {
            tokio::time::pause();
            tokio::time::advance(by).await;
            tokio::time::resume();
        }
        // The first ask looks, finds it on, and is answered; one who is not registered
        // makes no fetch at all.
        assert_eq!(code(&r, &s, "port_share", &app("ffff0000", Some(ALEX)), &ask(&one)).await, "not_registered");
        assert_eq!(*fetched.lock().unwrap(), 0);
        let opened = r.act(&s, "port_share", &ask(&one), &alex).await.0.unwrap();
        let at: std::net::SocketAddr = format!("127.0.0.1:{}", opened["port"]).parse().unwrap();
        assert_eq!((r.shares.count(), *fetched.lock().unwrap()), (1, 1));
        // The publisher turns it off. An ask inside ten minutes of that look still goes by it.
        *published.lock().unwrap() = crate::update::list_for_test(VERSION, &["port_share"], 20);
        later(crate::update::SWITCH_LOOK_EVERY - Duration::from_secs(1)).await;
        r.act(&s, "port_share", &ask(&one), &alex).await.0.unwrap();
        assert_eq!((r.shares.count(), *fetched.lock().unwrap()), (1, 1));
        // The first ask after them looks again: it is this very ask that is refused, and
        // the share that was open is closed.
        later(Duration::from_secs(1)).await;
        assert_eq!(code(&r, &s, "port_share", &alex, &ask(&two)).await, "not_available");
        assert_eq!((r.shares.count(), *fetched.lock().unwrap()), (0, 2));
        assert_eq!(status(&r, &alex).await["share_possible"], false);
        assert!(closed(at).await);
        // Turned on again: the next look lets it through.
        *published.lock().unwrap() = crate::update::list_for_test(VERSION, &[], 30);
        later(crate::update::SWITCH_LOOK_EVERY).await;
        r.act(&s, "port_share", &ask(&two), &alex).await.0.unwrap();
        assert_eq!((r.shares.count(), *fetched.lock().unwrap()), (1, 3));
        r.stop();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_phone_removed_with_forget_loses_its_shares() {
        let dir = temp("share-forget");
        let r = relay(&dir, false);
        let s = named_server("https://rex.example.ts.net");
        let dev = Dev::start().await;
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        r.store.lock().unwrap().register(phone("ffff0000", GATEWAY)).unwrap();
        let (alex, other) = (app("a1b2c3d4", Some(ALEX)), app("ffff0000", Some(ALEX)));
        let ask = json!({"block": "block:1", "port": dev.port(), "phone_ip": "127.0.0.1"});
        let mine = r.act(&s, "port_share", &ask, &alex).await.0.unwrap();
        let theirs = r.act(&s, "port_share", &ask, &other).await.0.unwrap();
        assert_eq!(r.shares.count(), 2);
        let forget = |id: &str| {
            // What `rex-duo-helper forget <id>` does: another process writes the file.
            let mut file = DeviceStore::open(dir.join("devices.json"));
            assert!(file.remove(id).unwrap());
        };
        // The next time Beacon reads its registrations, for whatever reason, the share goes.
        forget("a1b2c3d4");
        assert_eq!(r.shares.count(), 2, "nothing has made Beacon look yet");
        status(&r, &other).await;
        assert_eq!(r.shares.count(), 1);
        let at = |opened: &Value| format!("127.0.0.1:{}", opened["port"]).parse::<std::net::SocketAddr>().unwrap();
        assert!(closed(at(&mine)).await);
        // And when nothing makes it look, the share itself asks before it serves anyone.
        r.watch_shares();
        let (head, _) = exchange(at(&theirs), &get("/", &format!("desk.example.ts.net:{}", theirs["port"]))).await;
        assert!(head.starts_with("HTTP/1.1 200 OK"), "{head}");
        forget("ffff0000");
        assert_eq!(r.shares.count(), 1);
        assert!(crate::share::testing::nothing(at(&theirs), &get("/", &format!("desk.example.ts.net:{}", theirs["port"]))).await);
        assert_eq!(r.shares.count(), 0);
        assert!(closed(at(&theirs)).await);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn rex_events_about_a_pane_reach_the_shares_of_its_ports() {
        let dir = temp("share-events");
        let r = relay(&dir, false);
        let s = Arc::new(named_server("https://rex.example.ts.net"));
        let dev = Dev::start().await;
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        let alex = app("a1b2c3d4", Some(ALEX));
        r.act(&s, "port_share", &json!({"block": "block:1", "port": dev.port(), "phone_ip": "127.0.0.1"}), &alex).await.0.unwrap();
        let ports = |block: &str, ports: Value| {
            json!({"type": "session_event", "payload": {"session_id": "session:1", "event": {"type": "block_event",
                "payload": {"block_id": block, "name": "ports_changed", "payload": {"status": "ok", "ports": ports}}}}})
        };
        let listed = json!([{"port": dev.port(), "protocol": "tcp", "address": "127.0.0.1"}]);
        // The pane still lists the port, or it is another pane's list, or another server's.
        r.handle(&s, ports("block:1", listed.clone()));
        r.handle(&s, ports("block:2", json!([])));
        r.handle(&Arc::new(named_server("https://other.example.ts.net")), ports("block:1", json!([])));
        assert_eq!(r.shares.waiting(), 0);
        // The pane's list without it: the share waits. With it again: it doesn't.
        r.handle(&s, ports("block:1", json!([])));
        assert_eq!((r.shares.waiting(), r.shares.count()), (1, 1));
        r.handle(&s, ports("block:1", listed));
        assert_eq!(r.shares.waiting(), 0);
        // The pane closes.
        r.handle(&s, json!({"type": "session_event", "payload": {"session_id": "session:1", "event": {"type": "block_closed", "payload": {"block_id": "block:1"}}}}));
        assert_eq!(r.shares.waiting(), 0, "it may be moving to another session");
        assert!(until(|| (r.shares.waiting(), r.shares.count()) == (1, 1)).await);
        r.stop();
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// What a test's processes carry among their arguments, and no log line or error may.
    const ARGV_SECRET: &str = "s3cr3t-from-a-flag";

    /// A relay on a computer with these processes, all of this user unless said otherwise.
    fn relay_with_processes(dir: &std::path::Path, processes: &[(u32, &str, u32, u32, Option<u32>)]) -> Arc<Relay> {
        let sense = Arc::new(TestSense::default());
        for (pid, name, ppid, pgid, tty_pgid) in processes {
            let p = crate::desk::Process { path: format!("/usr/bin/{name}"), name: name.to_string(), uid: crate::platform::user_id(), ppid: *ppid, pgid: *pgid, sid: 900, tty_pgid: *tty_pgid };
            sense.processes.lock().unwrap().insert(*pid, p);
            // Every process was started with a token among its arguments.
            let argv = vec![name.as_bytes().to_vec(), b"run".to_vec(), format!("--token={ARGV_SECRET}").into_bytes()];
            sense.invocations.lock().unwrap().insert(*pid, crate::platform::Invocation { argv, truncated: false, cwd: Some("/app".into()) });
        }
        let r = relay_sensing(vec![], dir, false, Sender::Gateway, &[GATEWAY], sense);
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        r
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn the_changes_of_a_panes_folder_go_to_its_registered_phone_only() {
        let dir = temp("git").canonicalize().unwrap();
        let top = dir.join("secret-project");
        std::fs::create_dir(&top).unwrap();
        let git = crate::platform::GIT.iter().find(|g| std::path::Path::new(g).exists()).unwrap();
        assert!(crate::tools::command(git).unwrap().args(["init", "-q", "-b", "secret-branch"]).current_dir(&top).status().unwrap().success());
        std::fs::write(top.join("secret-file"), "secret-line\n").unwrap();
        let (rex, at) = FakeRex::start().await;
        let sense = Arc::new(TestSense::default());
        let pane = crate::desk::Process { uid: crate::platform::user_id(), ..Default::default() };
        sense.processes.lock().unwrap().insert(4242, pane.clone());
        sense.invocations.lock().unwrap().insert(4242, crate::platform::Invocation { cwd: Some(top.to_str().unwrap().into()), ..Default::default() });
        let here = rex.also_at(&dir.join("s"));
        let r = relay_sensing(vec![Some(here), Some(at)], &dir, false, Sender::Gateway, &[GATEWAY], sense.clone());
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        r.store.lock().unwrap().register(phone("b1b2c3d4", GATEWAY)).unwrap();
        capture_log();
        for s in &r.servers {
            tokio::spawn(r.clone().run_server(s.clone()));
            assert!(until(|| s.st.lock().unwrap().checked).await);
        }
        let (s, away, alex) = (&r.servers[0], &r.servers[1], app("a1b2c3d4", Some(ALEX)));
        let possible = async |s: &Server| r.act(s, "helper_status", &json!({}), &alex).await.0.unwrap()["changes_possible"].clone();
        assert_eq!((possible(s).await, possible(away).await), (json!(true), json!(false)));
        assert_eq!(s.conn.max_message(), 100_000);

        let ask = json!({"session": "session:1", "block": "block:1", "scope": "uncommitted"});
        assert_eq!(code(&r, s, "git_changes", &alex, &ask).await, "no_folder");
        let front = |pid: u32, cwd: &std::path::Path| *rex.process.lock().unwrap() = json!({"child": {"pid": 4242, "cwd": top}, "foreground": {"pid": pid, "name": "zsh", "cwd": cwd}});
        front(4242, &top);
        let list = r.act(s, "git_changes", &ask, &alex).await.0.unwrap();
        assert_eq!((&list["branch"], &list["files"]), (&json!("secret-branch"), &json!([{"path": "secret-file", "kind": "new", "added": 1, "removed": 0}])));
        let file = json!({"root": list["root"], "comparison": list["comparison"], "scope": "uncommitted", "path": "secret-file"});
        assert_eq!(r.act(s, "git_diff", &file, &alex).await.0.unwrap()["patch"], "@@ -0,0 +1 @@\n+secret-line\n");
        // Through a server that is behind an address, though it says the same; and from
        // another phone of the same person.
        assert_eq!(code(&r, away, "git_changes", &alex, &ask).await, "no_folder");
        assert_eq!(code(&r, away, "git_diff", &alex, &file).await, "no_folder");
        assert_eq!(code(&r, s, "git_diff", &app("b1b2c3d4", Some(ALEX)), &file).await, "stale");

        // A process of another computer, of another folder or of another user; no program in
        // front, whatever the pane started.
        front(4243, &top);
        assert_eq!(code(&r, s, "git_changes", &alex, &ask).await, "no_folder");
        front(4242, &dir);
        assert_eq!(code(&r, s, "git_changes", &alex, &ask).await, "no_folder");
        front(4242, &top);
        sense.processes.lock().unwrap().insert(4242, crate::desk::Process { uid: pane.uid.wrapping_add(1), ..pane.clone() });
        assert_eq!(code(&r, s, "git_changes", &alex, &ask).await, "no_folder");
        rex.process.lock().unwrap().as_object_mut().unwrap().remove("foreground");
        assert_eq!(code(&r, s, "git_changes", &alex, &ask).await, "no_folder");

        for bad in [json!({}), json!({"scope": "all"}), json!({"scope": "uncommitted", "session": "session:1"}), json!({"session": "session:1", "block": "block:1", "scope": "branch", "offset": 5})] {
            assert_eq!(code(&r, s, "git_changes", &alex, &bad).await, "bad_request", "{bad}");
        }
        for path in ["../secret", "/etc/passwd", ""] {
            let mut bad = file.clone();
            bad["path"] = json!(path);
            assert_eq!(code(&r, s, "git_diff", &alex, &bad).await, "bad_request", "{path}");
        }
        for (stranger, refusal) in [(app("a1b2c3d4", Some(SAM)), "not_registered"), (app("ffff0000", Some(ALEX)), "not_registered"), (app("a1b2c3d4", None), "refused")] {
            assert_eq!(code(&r, s, "git_changes", &stranger, &ask).await, refusal);
            assert_eq!(code(&r, s, "git_diff", &stranger, &file).await, refusal);
        }
        let log = captured_log();
        assert!(log.contains("git_diff from") && !log.contains("secret"), "{log}");
        stopped(r).await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// `s` seconds since 1970 as Rex writes a time.
    #[cfg(unix)]
    fn precisely(s: f64) -> String {
        format!("{}.{:03}Z", crate::util::iso8601(s as i64).trim_end_matches('Z'), (s.fract() * 1000.0) as u32)
    }

    /// `helper_status.agents` for a phone that may read answers, with an agent here that could have a
    /// hook and has none.
    #[cfg(unix)]
    fn reach(revision: i64) -> Value {
        json!({"allowed": ["answers"], "answers": agents::supported(revision), "choices": agents::answerable(revision, &[]), "hooks": {"claude-code": false}})
    }

    /// An agent in `block:1` of a server of this computer, with a session file of `turns`
    /// answers, and a phone that was allowed to read them.
    #[cfg(unix)]
    struct Desk {
        dir: PathBuf,
        rex: Arc<FakeRex>,
        sense: Arc<TestSense>,
        r: Arc<Relay>,
        file: PathBuf,
        key: grants::testing::Phone,
    }

    #[cfg(unix)]
    impl Desk {
        const SESSION: &'static str = "0a1b2c3d-0000-4000-8000-000000000001";
        const OTHER: &'static str = "0a1b2c3d-0000-4000-8000-000000000002";

        async fn new(tag: &str) -> Desk {
            let dir = temp(tag).canonicalize().unwrap();
            let (rex, away) = FakeRex::start().await;
            let sense = Arc::new(TestSense::default());
            *sense.beacon.lock().unwrap() = Some(std::thread::current().id());
            for (pid, ppid) in [(4200, 1), (4242, 4200)] {
                sense.processes.lock().unwrap().insert(pid, crate::desk::Process { uid: crate::platform::user_id(), ppid, path: "/claude".into(), ..Default::default() });
            }
            *rex.process.lock().unwrap() = json!({"child": {"pid": 4200}});
            let here = rex.also_at(&dir.join("s"));
            let r = relay_sensing(vec![Some(here), Some(away)], &dir, false, Sender::Gateway, &[GATEWAY], sense.clone());
            r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
            r.store.lock().unwrap().register(phone("b1b2c3d4", GATEWAY)).unwrap();
            // The fake server's events go to the one that connected last.
            for s in r.servers.iter().rev() {
                tokio::spawn(r.clone().run_server(s.clone()));
                assert!(until(|| s.st.lock().unwrap().checked).await);
                s.st.lock().unwrap().client_id = Some("client:helper".into());
            }
            let file = dir.join(format!("home/.claude/projects/-app/{}.jsonl", Self::SESSION));
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            let desk = Desk { dir, rex, sense, r, file, key: grants::testing::Phone::new(1) };
            desk.resumes(Self::SESSION);
            [4200, 4242].iter().for_each(|pid| desk.born(*pid, "10.5"));
            desk.says("idle").await;
            desk
        }

        fn born(&self, pid: u32, mark: &str) {
            self.sense.births.lock().unwrap().insert(pid, crate::platform::Birth { mark: mark.into(), by: 1.0 });
        }

        /// The file of another session, beside the first one's.
        fn other_file(&self) -> PathBuf {
            self.file.with_file_name(format!("{}.jsonl", Self::OTHER))
        }

        /// The session the agent tells Rex to resume.
        fn resumes(&self, id: &str) {
            let mut record = agents::recorded("claude")["resume"][0].clone();
            record["owner"]["pid"] = json!(4242);
            record["command"][2] = json!(id);
            *self.rex.resumes.lock().unwrap() = vec![record];
        }

        /// The session that the agent's own note says it has open; None: there is no note.
        fn notes(&self, id: Option<&str>) {
            let path = self.dir.join("home/.claude/sessions/4242.json");
            let Some(id) = id else { return std::fs::remove_file(path).unwrap() };
            let mut note = agents::recorded("claude")["note"].clone();
            (note["pid"], note["sessionId"]) = (json!(4242), json!(id));
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, note.to_string()).unwrap();
        }

        /// Claude Code's status record as a real one was, but for these.
        fn record(pid: u32, state: &str, at: f64) -> Value {
            let mut record = agents::recorded("claude")["status"].clone();
            (record["state"], record["updated_at"], record["owner"]["pid"]) = (json!(state), json!(precisely(at)), json!(pid));
            record
        }

        fn status(&self, state: &str, at: f64) -> Value {
            let record = Self::record(4242, state, at);
            self.rex.panes.lock().unwrap().insert("block:1".into(), vec![record.clone()]);
            record
        }

        /// The agent reports `state` now, and what there is of it is taken down. Gives the time.
        async fn says(&self, state: &str) -> f64 {
            let at = now();
            self.rex.tell("block:1", self.status(state, at));
            a_moment().await;
            if self.r.store().devices.iter().any(|d| d.allows(grants::ANSWERS)) {
                until(|| self.r.agents.turns.lock().unwrap().settled()).await;
            }
            at
        }

        fn wrote_to(&self, file: &std::path::Path, text: &str) {
            self.wrote_at(file, text, now());
        }

        fn wrote_at(&self, file: &std::path::Path, text: &str, at: f64) {
            let id = file.file_stem().unwrap().to_str().unwrap();
            let row = |kind: &str, message: Value| json!({"type": kind, "uuid": "u", "isSidechain": false, "sessionId": id, "timestamp": precisely(at), "message": message});
            let mut all = std::fs::read(file).unwrap_or_default();
            all.extend(agents::fixtures::lines(&[
                row("user", json!({"role": "user", "content": "secret-question"})),
                row("assistant", json!({"id": format!("m{text}"), "role": "assistant", "model": "some-model", "content": [{"type": "thinking", "thinking": "secret-thought"}, {"type": "text", "text": text}], "stop_reason": "end_turn"})),
            ]));
            std::fs::write(file, all).unwrap();
        }

        /// A whole turn that ended with `text`, and when that was.
        async fn turn(&self, text: &str) -> f64 {
            self.says("working").await;
            self.wrote_to(&self.file, text);
            self.says("done").await
        }

        /// A turn with an answer, during which `what` happens after that was written.
        async fn turn_with(&self, what: impl FnOnce()) -> f64 {
            self.says("working").await;
            self.wrote_to(&self.file, "An answer");
            what();
            self.says("done").await
        }

        fn allow(&self, who: &Requester, key: &grants::testing::Phone, code: &str) -> Value {
            let ends = grants::Ends { helper: "client:helper", requester: &who.client_id };
            let id = who.device_id().unwrap_or("none");
            json!({"allow": ["answers"], "key": key.key(), "seal": grants::testing::seal(code, &grants::seal_message(&["answers".into()], &key.key(), id, ends).unwrap())})
        }

        async fn allowed(&self) -> &Desk {
            grants::store_code(&self.dir, grants::testing::CODE, crate::platform::since_boot()).unwrap();
            let alex = app("a1b2c3d4", Some(ALEX));
            let reply = self.r.act(&self.r.servers[0], "allow_agents", &self.allow(&alex, &self.key, grants::testing::CODE), &alex).await.0;
            assert_eq!(reply, Ok(json!({"allowed": ["answers"]})));
            // Rex tells times in milliseconds: the next turn begins after this one.
            a_moment().await;
            self
        }

        fn asks(&self, ended: f64, who: &Requester, key: &grants::testing::Phone) -> Value {
            let ask = json!({"session": "session:1", "block": "block:1", "record": "", "at": precisely(ended)});
            let message = grants::answer_message(&agents::Ask::parse(&ask).unwrap(), grants::Ends { helper: "client:helper", requester: &who.client_id }).unwrap();
            let mut ask = ask;
            ask["signature"] = json!(key.sign(&message));
            ask
        }

        /// The answer of the turn that ended then, or the error's code.
        async fn answer(&self, ended: f64) -> String {
            let alex = app("a1b2c3d4", Some(ALEX));
            let reply = self.r.act(&self.r.servers[0], "last_answer", &self.asks(ended, &alex, &self.key), &alex).await.0;
            reply.map_or_else(|e| e["code"].as_str().unwrap().into(), |v| v["text"].as_str().unwrap().into())
        }

        /// The answer of a turn that ends now, where `what` happens while it is read. The file is
        /// read a second after the end.
        async fn answer_during(&self, what: &dyn Fn()) -> String {
            let t = self.turn("An answer").await;
            let (answer, _) = tokio::join!(self.answer(t), async {
                a_moment().await;
                assert_eq!(self.answer(t).await, "busy");
                what();
            });
            answer
        }

        async fn end(self) {
            stopped(self.r).await;
            std::fs::remove_dir_all(self.dir).unwrap();
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn the_last_answer_goes_to_a_phone_that_was_allowed_and_nowhere_else() {
        let d = Desk::new("answer").await;
        capture_log();
        let early = d.turn("secret-answer").await;
        assert_eq!(d.answer(early).await, "not_allowed", "nobody allowed it yet");
        // Not with another code, and a code is used once.
        let (alex, second) = (app("a1b2c3d4", Some(ALEX)), app("b1b2c3d4", Some(ALEX)));
        let (r, s) = (&d.r, &d.r.servers[0]);
        let wrong = d.allow(&alex, &d.key, &grants::testing::CODE.replace('0', "1"));
        assert_eq!(code(r, s, "allow_agents", &alex, &wrong).await, "not_allowed");
        d.allowed().await;
        assert_eq!(code(r, s, "allow_agents", &second, &d.allow(&second, &d.key, grants::testing::CODE)).await, "not_allowed");
        assert_eq!(d.answer(early).await, "not_available", "nothing was looked at for that turn");
        let t = d.turn("secret-answer").await;
        assert_eq!(d.answer(t).await, "secret-answer");
        let status = async |s: &Server, who: &Requester| r.act(s, "helper_status", &json!({}), who).await.0.unwrap()["agents"].clone();
        assert_eq!(status(s, &alex).await, reach(rex::API_REVISION));
        assert_eq!(status(s, &second).await["allowed"], json!([]));
        assert_eq!((status(&r.servers[1], &alex).await, status(s, &app("a1b2c3d4", Some(SAM))).await), (Value::Null, Value::Null));

        // Another program of the same account that says it is this phone, with its own key, or
        // with a request it saw; another phone; another person; a tagged device.
        let good = d.asks(t, &alex, &d.key);
        assert_eq!(code(r, s, "last_answer", &alex, &d.asks(t, &alex, &grants::testing::Phone::new(2))).await, "not_allowed");
        let posing = Requester { client_id: "client:other".into(), ..alex.clone() };
        assert_eq!(code(r, s, "last_answer", &posing, &good).await, "not_allowed");
        assert_eq!(code(r, s, "last_answer", &second, &d.asks(t, &second, &d.key)).await, "not_allowed");
        assert_eq!(code(r, s, "last_answer", &app("a1b2c3d4", Some(SAM)), &good).await, "not_registered");
        let tagged = Requester { tagged: true, ..alex.clone() };
        for (action, args) in [("last_answer", &good), ("allow_agents", &d.allow(&alex, &d.key, grants::testing::CODE))] {
            assert_eq!(code(r, s, action, &tagged, args).await, "not_allowed");
            // Through a server behind an address, though it says the same.
            assert_eq!(code(r, &r.servers[1], action, &alex, args).await, "not_available");
        }
        for (k, v) in [("block", json!("block:2")), ("at", json!(precisely(t - 1.0))), ("signature", json!(""))] {
            let mut bad = good.clone();
            bad[k] = v;
            assert_eq!(code(r, s, "last_answer", &alex, &bad).await, "not_allowed", "{k}");
        }
        assert_eq!(code(r, s, "last_answer", &alex, &json!({"block": "block:1"})).await, "bad_request");
        for bad in [json!([]), json!(["everything"]), json!("answers"), json!(null)] {
            let mut args = d.allow(&alex, &d.key, grants::testing::CODE);
            args["allow"] = bad;
            assert_eq!(code(r, s, "allow_agents", &alex, &args).await, "bad_request");
        }

        // Nothing of it stays: not in the log, nor in the state folder.
        let log = captured_log();
        assert!(log.contains("last_answer from") && log.contains("answered"), "{log}");
        let mut kept = log;
        for entry in std::fs::read_dir(&d.dir).unwrap().flatten().filter(|e| e.file_type().unwrap().is_file()) {
            kept += &String::from_utf8_lossy(&std::fs::read(entry.path()).unwrap());
        }
        for part in ["secret-", grants::testing::CODE, good["signature"].as_str().unwrap(), Desk::SESSION, ".jsonl"] {
            assert!(!kept.contains(part), "{part}");
        }
        assert_eq!(r.act(s, "revoke_agents", &json!({}), &alex).await.0, Ok(json!({"allowed": []})));
        assert_eq!(d.answer(t).await, "not_allowed");
        d.end().await;
    }

    /// Rex is updated, or an older one put in its place, while Beacon runs.
    #[cfg(unix)]
    #[tokio::test]
    async fn the_agents_that_can_be_read_follow_the_rex_that_is_connected() {
        let d = Desk::new("older-rex").await;
        d.allowed().await;
        let (r, s, alex) = (&d.r, &d.r.servers[0], app("a1b2c3d4", Some(ALEX)));
        let status = async || r.act(s, "helper_status", &json!({}), &alex).await.0.unwrap()["agents"].clone();
        let replaced = async |knows: i64| {
            let before = d.rex.connections.load(Ordering::SeqCst);
            d.rex.is_replaced(knows);
            assert!(until(|| d.rex.connections.load(Ordering::SeqCst) > before && s.st.lock().unwrap().checked).await, "{knows}");
            s.st.lock().unwrap().client_id = Some("client:helper".into());
            assert_eq!(s.conn.revision(), knows.clamp(0, rex::API_REVISION));
        };
        let t = d.turn("The first").await;
        assert_eq!((d.answer(t).await.as_str(), status().await), ("The first", reach(24)));

        // 23 knows no resume records, 14 is what Beacon asked for before them, and the last names
        // no revision at all.
        for older in [23, 14, -1] {
            replaced(older).await;
            assert_eq!(status().await, reach(older));
            assert!(!status().await["answers"].as_array().unwrap().contains(&json!("claude-code")));
            d.says("idle").await;
            let asked = d.rex.asked("com.superlogical.terminal.program_resume_records");
            let t = d.turn("The second").await;
            assert_eq!(d.answer(t).await, "not_supported");
            assert_eq!(d.rex.asked("com.superlogical.terminal.program_resume_records"), asked, "it is not asked for what it doesn't have");
        }

        // What the phone was allowed stayed, so the next turn on a newer one has its answer.
        replaced(47).await;
        assert_eq!(status().await, reach(24));
        d.says("idle").await;
        let t = d.turn("The third").await;
        assert_eq!(d.answer(t).await, "The third");
        d.end().await;
    }

    /// `fixtures/agents.json`: requests as the app's code made them, taken here from the code's
    /// file to the answer, and every reply the app's tests read, as it is given here.
    #[cfg(unix)]
    #[tokio::test]
    async fn the_app_and_beacon_say_the_same_of_agents_answers() {
        let all: Value = serde_json::from_str(include_str!("../fixtures/agents.json")).unwrap();
        let (from_app, said) = (&all["app"], &all["beacon"]);
        let text = |k: &str| from_app[k].as_str().unwrap().to_string();
        let d = Desk::new("contract").await;
        let (r, s) = (&d.r, &d.r.servers[0]);
        s.st.lock().unwrap().client_id = Some(text("helper"));
        r.store().register(phone(&text("device"), GATEWAY)).unwrap();
        let me = Requester { client_id: text("requester"), ..app(&text("device"), Some(ALEX)) };
        let stranger = Requester { client_id: text("requester"), ..app("ffff0000", Some(ALEX)) };
        let refusal = |action: &str, code: &str| said["refusals"][action].as_array().unwrap().iter().find(|e| e["code"] == code).cloned().unwrap();
        let act = async |action: &str, args: &Value| r.act(s, action, args, &me).await.0;
        let status = async |who: &Requester| {
            let all = r.act(s, "helper_status", &json!({}), who).await.0.unwrap();
            let kept = all.as_object().unwrap().iter().filter(|(k, _)| ["registered", "paused", "agents"].contains(&k.as_str()));
            Value::Object(kept.map(|(k, v)| (k.clone(), v.clone())).collect())
        };
        let expected = |name: &str| {
            let mut status = said["status"][name].clone();
            if status.get("agents").is_some() {
                assert_eq!(status["agents"]["answers"], said["answers"]["macos"]);
                status["agents"]["answers"] = said["answers"][if cfg!(target_os = "macos") { "macos" } else { "linux" }].clone();
            }
            status
        };
        assert_eq!(status(&stranger).await, expected("a phone it doesn't know"));
        assert_eq!(status(&me).await, expected("not allowed"));

        // The code, in the file the app's script makes of it.
        let (allow, asks) = (&from_app["allow"], from_app["asks"].as_array().unwrap());
        assert_eq!(act("last_answer", &asks[0]["args"]).await, Err(refusal("last_answer", "not_allowed")));
        assert_eq!(act("allow_agents", allow).await, Err(refusal("allow_agents", "not_allowed")));
        let file = d.dir.join("typed");
        crate::platform::write_private(&file, text("code").as_bytes()).unwrap();
        let code = crate::setup::read_nonce_file(&file, crate::platform::user_id()).unwrap();
        grants::store_code(&d.dir, &code, crate::platform::since_boot()).unwrap();
        let mut bad = allow.clone();
        bad["key"] = json!("AAAA");
        assert_eq!(act("allow_agents", &bad).await, Err(refusal("allow_agents", "bad_request")));
        assert_eq!(r.act(s, "allow_agents", allow, &stranger).await.0, Err(refusal("allow_agents", "not_registered")));
        assert_eq!(r.act(&r.servers[1], "allow_agents", allow, &me).await.0, Err(refusal("allow_agents", "not_available")));
        assert_eq!(act("allow_agents", allow).await, Ok(said["allowed"].clone()));
        assert_eq!(status(&me).await, expected("allowed"));

        // The app's signatures: taken, so there is only no such turn. One letter off, and they aren't.
        for ask in asks {
            let args = &ask["args"];
            let ends = grants::Ends { helper: &text("helper"), requester: &me.client_id };
            assert_eq!(grants::answer_message(&agents::Ask::parse(args).unwrap(), ends).as_deref(), ask["signed"].as_str());
            assert_eq!(act("last_answer", args).await, Err(refusal("last_answer", "not_available")), "{args}");
            for k in ["session", "block", "record", "at"] {
                let mut other = args.clone();
                other[k] = json!(format!("{}x", args[k].as_str().unwrap()));
                assert_eq!(act("last_answer", &other).await, Err(refusal("last_answer", "not_allowed")), "{k}");
            }
        }

        // Whole answers, also with the notifications off.
        a_moment().await;
        let key = grants::testing::Phone::kept(&crate::util::base64_decode(&text("phone_key")).unwrap());
        assert_eq!(json!(key.key()), allow["key"]);
        let ask = |at: f64| {
            let mut args = json!({"session": "session:1", "block": "block:1", "record": "", "at": precisely(at)});
            let ends = grants::Ends { helper: &text("helper"), requester: &me.client_id };
            args["signature"] = json!(key.sign(&grants::answer_message(&agents::Ask::parse(&args).unwrap(), ends).unwrap()));
            args
        };
        let first = d.turn(said["answer"]["written"].as_str().unwrap()).await;
        assert_eq!(act("last_answer", &ask(first)).await, Ok(said["answer"]["reply"].clone()));
        assert!(act("set_push_paused", &json!({"paused": true})).await.is_ok());
        assert_eq!(status(&me).await, expected("allowed, notifications off"));
        let long = |n: &str| said["long"]["unit"].as_str().unwrap().repeat(said["long"][n].as_u64().unwrap() as usize);
        let second = d.turn(&long("written")).await;
        assert_eq!(act("last_answer", &ask(second)).await, Ok(json!({"text": long("sent"), "cut": true})));

        assert_eq!(act("last_answer", &json!({})).await, Err(refusal("last_answer", "bad_request")));
        assert_eq!(r.act(s, "last_answer", &ask(second), &stranger).await.0, Err(refusal("last_answer", "not_registered")));
        let mut other = d.status("done", second);
        other["effective_app"] = json!("aider");
        d.rex.panes.lock().unwrap().insert("block:1".into(), vec![other]);
        assert_eq!(act("last_answer", &ask(second)).await, Err(refusal("last_answer", "not_supported")));
        let (code, message) = agents::Refusal::Busy.words();
        assert_eq!(error(code, message), refusal("last_answer", "busy"));
        assert_eq!((not_saved(), not_saved()), (refusal("allow_agents", "not_saved"), refusal("revoke_agents", "not_saved")));
        assert_eq!(r.act(s, "revoke_agents", &json!({}), &stranger).await.0, Err(refusal("revoke_agents", "not_registered")));
        assert_eq!(act("revoke_agents", &json!({})).await, Ok(said["revoked"].clone()));
        d.end().await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn an_answer_is_the_turns_own_or_there_is_none() {
        let d = Desk::new("turns").await;
        d.allowed().await;
        // A turn whose start Beacon did not see.
        d.wrote_to(&d.file, "Zero");
        let zero = d.says("done").await;
        assert_eq!(d.answer(zero).await, "not_available");
        let one = d.turn("One").await;
        assert_eq!((d.answer(one).await, d.answer(one - 1.0).await), ("One".into(), "not_available".into()));
        // The next turn works, then ends without an answer in the file: never the one before.
        d.says("working").await;
        assert_eq!(d.answer(one).await, "not_available");
        let two = d.says("done").await;
        assert_eq!((d.answer(one).await, d.answer(two).await), ("not_available".into(), "not_available".into()));
        // Nor one that was there before the turn, whose time is in it: the clock was set back.
        d.wrote_at(&d.file, "Old", now() + 0.4);
        d.says("working").await;
        let old = d.says("done").await;
        assert_eq!(d.answer(old).await, "not_available");
        let three = d.turn("Three").await;
        assert_eq!(d.answer(three).await, "Three");

        // The same process has another session now, with an answer of the same time; the file has
        // another behind its name; the process's id is another's; it left the pane.
        d.wrote_to(&d.other_file(), "Another session's");
        d.resumes(Desk::OTHER);
        assert_eq!(d.answer(three).await, "not_available");
        d.resumes(Desk::SESSION);
        let copy = d.dir.join("copy");
        std::fs::rename(&d.file, &copy).unwrap();
        std::fs::copy(&copy, &d.file).unwrap();
        assert_eq!(d.answer(three).await, "not_available");
        std::fs::rename(&copy, &d.file).unwrap();
        d.born(4242, "11.0");
        assert_eq!(d.answer(three).await, "not_available");
        d.born(4242, "10.5");
        d.sense.processes.lock().unwrap().get_mut(&4242).unwrap().ppid = 1;
        assert_eq!(d.answer(three).await, "not_available", "it is not in this pane");
        d.sense.processes.lock().unwrap().get_mut(&4242).unwrap().ppid = 4200;
        assert_eq!(d.answer(three).await, "Three");

        // An agent whose answers can't be read.
        let mut record = d.status("done", three);
        record["effective_app"] = json!("another-agent");
        d.rex.panes.lock().unwrap().insert("block:1".into(), vec![record]);
        assert_eq!(d.answer(three).await, "not_supported");
        d.status("done", three);

        // The connection ended in between: a turn may have gone unheard.
        d.r.agents.turns.lock().unwrap().lost(&d.r.servers[0].key());
        assert_eq!(d.answer(three).await, "not_available");
        d.end().await;
    }

    /// Everything is as it should be when the phone asks, and was at the turn's end, but it was
    /// not so at its start.
    #[cfg(unix)]
    #[tokio::test]
    async fn what_changes_during_a_turn_leaves_it_without_an_answer() {
        let d = Desk::new("switch").await;
        d.allowed().await;
        let fine = d.turn_with(|| {}).await;
        assert_eq!(d.answer(fine).await, "An answer");
        // Both sessions have a file, and a whole turn of this time in it.
        let switched = d.turn_with(|| {
            d.wrote_to(&d.other_file(), "Another session's");
            d.resumes(Desk::OTHER);
        });
        let switched = switched.await;
        assert_eq!(d.answer(switched).await, "not_available");
        d.resumes(Desk::SESSION);
        let restarted = d.turn_with(|| d.born(4242, "10.6")).await;
        assert_eq!(d.answer(restarted).await, "not_available");
        let replaced = d.turn_with(|| {
            let all = std::fs::read(&d.file).unwrap();
            std::fs::rename(&d.file, d.dir.join("rotated")).unwrap();
            std::fs::write(&d.file, all).unwrap();
        });
        let replaced = replaced.await;
        assert_eq!(d.answer(replaced).await, "not_available");
        let again = d.turn("At last").await;
        assert_eq!(d.answer(again).await, "At last");
        d.end().await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn what_changes_while_an_answer_is_read_ends_it() {
        let d = Desk::new("during").await;
        d.allowed().await;
        let during = async |what: &dyn Fn()| d.answer_during(what).await;
        assert_eq!(during(&|| {}).await, "An answer");
        assert_eq!(during(&|| d.resumes(Desk::OTHER)).await, "not_available");
        d.resumes(Desk::SESSION);
        assert_eq!(during(&|| d.rex.resumes.lock().unwrap().clear()).await, "not_available");
        d.resumes(Desk::SESSION);
        assert_eq!(during(&|| d.rex.tell("block:1", d.status("working", now()))).await, "not_available");
        assert_eq!(during(&|| d.r.agents.turns.lock().unwrap().lost(&d.r.servers[0].key())).await, "not_available");
        d.says("idle").await;
        // `forget` at the computer, then the same phone again: it is not allowed any more.
        let gone = || {
            let mut store = DeviceStore::open(d.dir.join("devices.json"));
            store.remove("a1b2c3d4").unwrap();
        };
        assert_eq!(during(&gone).await, "not_allowed");
        d.r.store().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        assert_eq!(d.answer(now()).await, "not_allowed");
        d.allowed().await;
        assert_eq!(during(&|| assert!(d.r.store().allow("a1b2c3d4", None).unwrap())).await, "not_allowed");
        d.end().await;
    }

    /// Claude Code without Rex's hook: there is no resume record.
    #[cfg(unix)]
    #[tokio::test]
    async fn claudes_own_note_gives_an_answer_on_linux_while_it_alone_names_the_session() {
        let d = Desk::new("note").await;
        d.born(4242, &format!("boot:{}", agents::recorded("claude")["note"]["procStart"].as_str().unwrap()));
        let untold = || d.rex.resumes.lock().unwrap().clear();
        untold();
        d.notes(Some(Desk::SESSION));
        d.allowed().await;
        let t = d.turn("An answer").await;
        if !cfg!(target_os = "linux") {
            assert_eq!(d.answer(t).await, "not_available");
            return d.end().await;
        }
        assert_eq!(d.answer(t).await, "An answer");
        assert_eq!(d.answer_during(&|| {}).await, "An answer");
        assert_eq!(d.answer_during(&|| d.notes(None)).await, "not_available");
        d.notes(Some(Desk::SESSION));
        d.wrote_to(&d.other_file(), "Another session's");
        assert_eq!(d.answer_during(&|| d.notes(Some(Desk::OTHER))).await, "not_available");
        d.notes(Some(Desk::SESSION));

        // Rex and the note name the same session, but not the same one of them all the time.
        let told = || d.resumes(Desk::SESSION);
        assert_eq!(d.answer_during(&told).await, "not_available");
        assert_eq!(d.answer_during(&|| {}).await, "An answer", "Rex names it");
        assert_eq!(d.answer_during(&untold).await, "not_available");
        let t = d.turn_with(told).await;
        assert_eq!(d.answer(t).await, "not_available");
        let t = d.turn_with(untold).await;
        assert_eq!(d.answer(t).await, "not_available");
        d.end().await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_phone_reads_no_turn_from_before_it_was_allowed() {
        let d = Desk::new("since").await;
        d.allowed().await;
        let one = d.turn("One").await;
        // Another phone is allowed now, with a key of its own.
        let (r, s) = (&d.r, &d.r.servers[0]);
        let (alex, second, key) = (app("a1b2c3d4", Some(ALEX)), app("b1b2c3d4", Some(ALEX)), grants::testing::Phone::new(2));
        grants::store_code(&d.dir, grants::testing::CODE, crate::platform::since_boot()).unwrap();
        assert!(r.act(s, "allow_agents", &d.allow(&second, &key, grants::testing::CODE), &second).await.0.is_ok());
        assert_eq!(code(r, s, "last_answer", &second, &d.asks(one, &second, &key)).await, "not_available");
        // The first one registers again as it does with each connection, and keeps what it had.
        r.store().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        assert_eq!(d.answer(one).await, "One");
        // Then it is taken back and allowed again, while the other one's stays.
        assert!(r.revoke_agents(&alex, ALEX).is_ok());
        d.allowed().await;
        assert_eq!(d.answer(one).await, "not_available");
        let two = d.turn("Two").await;
        assert_eq!(d.answer(two).await, "Two");
        assert_eq!(r.act(s, "last_answer", &d.asks(two, &second, &key), &second).await.0.unwrap()["text"], "Two");
        d.end().await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn an_agent_at_work_since_before_a_phone_was_allowed_leaves_the_turns_beside_it_without_an_answer() {
        let d = Desk::new("beside").await;
        let other = async |state: &str| {
            d.rex.tell("block:2", Desk::record(4300, state, now()));
            a_moment().await;
        };
        other("working").await;
        d.allowed().await;
        other("working").await;
        let beside = d.turn("Perhaps the other's").await;
        assert_eq!(d.answer(beside).await, "not_available");
        other("idle").await;
        assert_eq!(d.answer(beside).await, "not_available", "it stays so");
        let alone = d.turn("Its own").await;
        assert_eq!(d.answer(alone).await, "Its own");
        d.end().await;
    }

    /// `what` happens while the code that a phone sent is looked at.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_phone_is_not_allowed_by_what_it_asked_before_its_registration_changed() {
        let d = Desk::new("meanwhile").await;
        let (alex, r, s) = (app("a1b2c3d4", Some(ALEX)), &d.r, &d.r.servers[0]);
        let during = async |what: &dyn Fn()| {
            grants::store_code(&d.dir, grants::testing::CODE, crate::platform::since_boot()).unwrap();
            let lock = crate::setup::lock(&d.dir).unwrap();
            let args = d.allow(&alex, &d.key, grants::testing::CODE);
            let (reply, _) = tokio::join!(r.act(s, "allow_agents", &args, &alex), async {
                a_moment().await;
                what();
                drop(lock);
            });
            assert_eq!(r.store().get("a1b2c3d4").is_some_and(|d| d.allows(grants::ANSWERS)), reply.0.is_ok());
            reply.0.is_ok()
        };
        let unregister = || r.unregister(&server(), &json!({"device_id": "a1b2c3d4"}), &alex, ALEX).unwrap();
        let register = || r.register(&server(), &register_args(), &alex, ALEX).unwrap();
        assert!(during(&|| r.store().allow("b1b2c3d4", None).map(drop).unwrap()).await, "another phone's");
        assert!(r.revoke_agents(&alex, ALEX).is_ok());
        assert!(!during(&|| drop(r.revoke_agents(&alex, ALEX).unwrap())).await);
        assert!(!during(&|| drop((unregister(), register()))).await);
        assert!(!during(&|| drop(register())).await);
        assert!(!during(&|| drop(unregister())).await);
        d.end().await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_code_dies_with_the_beacon_it_was_given_to() {
        let dir = temp("code-restart");
        let kept = dir.join("agents_code.json");
        let start = async |dry_run: bool| {
            grants::store_code(&dir, grants::testing::CODE, crate::platform::since_boot()).unwrap();
            let r = relay_watching(vec![], &dir, dry_run, Sender::Gateway, &[GATEWAY]);
            r.start();
            a_moment().await;
            r.stop();
            kept.exists()
        };
        assert!(start(true).await, "a dry run leaves the other Beacon's");
        assert!(!start(false).await);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn port_owner_names_the_group_and_the_ancestry_of_a_wrapped_server() {
        let dir = temp("owner");
        // `npm run dev` in a pane: zsh 900 started npm 4200, npm a shell 4201, that node 4242.
        let r = relay_with_processes(&dir, &[(4242, "node", 4201, 4200, Some(4200)), (4201, "sh", 4200, 4200, Some(4200)), (4200, "npm", 900, 4200, Some(4200)), (900, "zsh", 1, 900, Some(4200))]);
        let s = server();
        let alex = app("a1b2c3d4", Some(ALEX));
        capture_log();
        let owner = r.act(&s, "port_owner", &json!({"pid": 4242}), &alex).await.0.unwrap();
        let entry = |pid: u32, ppid: u32, pgid: u32, name: &str| {
            json!({"pid": pid, "ppid": ppid, "pgid": pgid, "sid": 900, "group_leader": pid == pgid, "session_leader": pid == 900, "name": name, "path": format!("/usr/bin/{name}"),
                "argv": [name, "run", format!("--token={ARGV_SECRET}")], "argv_lossy": false, "truncated": false, "cwd": "/app"})
        };
        assert_eq!(
            owner,
            json!({"pid": 4242, "pgid": 4200, "tty_foreground_pgid": 4200, "foreground": true, "job_members": 1, "ancestry": [
                entry(4242, 4201, 4200, "node"), entry(4201, 4200, 4200, "sh"), entry(4200, 900, 4200, "npm"), entry(900, 1, 900, "zsh")
            ]})
        );
        // `pid` wins over `port`: no tool is run to look the port up.
        assert_eq!(r.act(&s, "port_owner", &json!({"pid": 4242, "port": 3000}), &alex).await.0.unwrap(), owner);
        // A process that is not there, or another user's.
        assert_eq!(code(&r, &s, "port_owner", &alex, &json!({"pid": 5555})).await, "not_available");
        let elsewhere = temp("owner-none");
        let other = relay_with_processes(&elsewhere, &[]);
        assert_eq!(code(&other, &s, "port_owner", &alex, &json!({"pid": 4242})).await, "not_available");
        for bad in [json!({}), json!({"pid": 0}), json!({"pid": 1}), json!({"pid": -5}), json!({"pid": "4242"}), json!({"port": 0}), json!({"port": 70000})] {
            assert_eq!(code(&r, &s, "port_owner", &alex, &bad).await, "bad_request", "{bad}");
        }
        // Only for someone with a phone registered here, as the server names them.
        for stranger in [app("a1b2c3d4", Some(SAM)), app("ffff0000", Some(ALEX))] {
            assert_eq!(code(&r, &s, "port_owner", &stranger, &json!({"pid": 4242})).await, "not_registered");
        }
        // What nobody but the caller gets: an error says nothing of a process, and neither
        // does the log, whoever asked and whatever came of it.
        for (who, args) in [(&alex, json!({"pid": 5555})), (&alex, json!({"pid": "4242"})), (&app("a1b2c3d4", Some(SAM)), json!({"pid": 4242})), (&app("a1b2c3d4", None), json!({"pid": 4242}))] {
            let refusal = r.act(&s, "port_owner", &args, who).await.0.unwrap_err().to_string();
            assert!(!refusal.contains(ARGV_SECRET) && !refusal.contains("--token") && !refusal.contains("/app"), "{refusal}");
        }
        assert_eq!(code(&r, &s, "port_owner", &app("a1b2c3d4", None), &json!({"pid": 4242})).await, "refused");
        let log = captured_log();
        assert!(!log.contains(ARGV_SECRET) && !log.contains("--token") && !log.contains("npm"), "{log}");
        // Nor is it in any file Beacon keeps.
        r.write_status();
        for file in std::fs::read_dir(&dir).unwrap() {
            let path = file.unwrap().path();
            if path.is_file() {
                assert!(!String::from_utf8_lossy(&std::fs::read(&path).unwrap()).contains(ARGV_SECRET), "{}", path.display());
            }
        }
        std::fs::remove_dir_all(dir).unwrap();
        std::fs::remove_dir_all(elsewhere).unwrap();
    }

    #[tokio::test]
    async fn a_beacon_from_before_these_actions_says_it_has_none() {
        // What an app gets from a Beacon that does not know an action, which is how it
        // tells that "Open in Browser" is not there: `not_supported`, as for any other name.
        let dir = temp("unknown-action");
        let r = relay(&dir, false);
        r.store.lock().unwrap().register(phone("a1b2c3d4", GATEWAY)).unwrap();
        assert_eq!(code(&r, &server(), "port_share_v2", &app("a1b2c3d4", Some(ALEX)), &json!({})).await, "not_supported");
        assert!(KNOWN_ACTIONS.contains(&"port_share") && KNOWN_ACTIONS.contains(&"port_owner"));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
