//! Which Rex events become pushes: debounce, flap handling and per-device rate limits.
//! Pure state machines, so they are unit-tested. Time is seconds since 1970 (`util::now`).

use crate::push::Wait;
use crate::util::Json;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;

/// Where an event came from: one block on one server.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct BlockRef {
    pub server: String,
    pub session_id: String,
    pub block_id: String,
}

/// One OSC 7501 record, from a `program_status_changed` block event.
#[derive(Clone, Debug, Default)]
pub struct StatusReport {
    pub record_id: String,
    pub state: String,
    pub kind: Option<String>,
    pub app: Option<String>,
    pub title: Option<String>,
    pub msg: Option<String>,
    /// The report's fingerprint (`fingerprint`), for a record whose state is exactly `blocked`,
    /// `done` or `error`. It says nothing of whether the agent waits: `question` does. It is made from the record's `state`, `kind` and `msg` as Rex gave them, not from the
    /// trimmed fields above, because that is what the app compares it with.
    pub fp: Option<String>,
    /// The time Rex took this report (`updated_at`), as Rex wrote it, for a record that has a
    /// fingerprint. None when an older Rex gives none, and empty when what it gives is not of
    /// the form the gateway passes on (`is_report_time`): such a report can't be named.
    pub at: Option<String>,
}

/// The `app` of the status record `setup.sh` writes.
pub const SETUP_APP: &str = "rexduo-setup";

impl StatusReport {
    /// The fingerprint of the question this report asks. None: the agent does not wait.
    pub fn question(&self) -> Option<&str> {
        self.fp.as_deref().filter(|_| self.state == "blocked")
    }

    /// What a push shows of the report: its message, or its title without one.
    pub fn words(&self) -> &str {
        self.msg.as_deref().or(self.title.as_deref()).unwrap_or("")
    }

    /// Parses `{id, record: {state, kind, app, effective_app, title, msg, updated_at}}`.
    pub fn from_event(e: &Value) -> Option<Self> {
        let rec = e.obj("record")?;
        // The helper's own installer reports its steps as a program status, for Rex's sidebar
        // and the phone's install sheet. It is not an agent: nothing to notify about.
        if rec.str("app") == Some(SETUP_APP) || rec.str("effective_app") == Some(SETUP_APP) {
            return None;
        }
        let raw_state = rec.str("state")?;
        let named = ["blocked", "done", "error"].contains(&raw_state);
        Some(StatusReport {
            record_id: e.str("id").or_else(|| rec.str("id")).unwrap_or("").to_string(),
            fp: named.then(|| fingerprint(raw_state, rec.str("kind"), rec.str("msg"))),
            at: rec
                .get("updated_at")
                .filter(|t| named && !t.is_null())
                .map(|t| t.as_str().filter(|t| is_report_time(t)).unwrap_or("").into()),
            state: rec.text("state")?,
            kind: rec.text("kind"),
            app: rec.text("effective_app").or_else(|| rec.text("app")),
            title: rec.text("title"),
            msg: rec.text("msg"),
        })
    }
}

/// A short name for what an agent waits for: its state, kind and whole message, each as Rex
/// gave it. The app makes the same name from the record it reads before it types an answer
/// (`ActionGuard.fingerprint` in Packages/RexGlance), and types only when the two are equal,
/// so this must stay that function byte for byte: FNV-1a, 64 bits, over a mark for present
/// or missing, the text and an end mark for each part, as 16 hex characters. A missing kind
/// or message differs from an empty one. `fixtures/fingerprints.json` holds the cases both
/// sides are tested against.
pub fn fingerprint(state: &str, kind: Option<&str>, message: Option<&str>) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    let mut add = |bytes: &[u8]| {
        for b in bytes {
            hash = (hash ^ u64::from(*b)).wrapping_mul(0x0000_0100_0000_01b3);
        }
    };
    for part in [Some(state), kind, message] {
        add(&[u8::from(part.is_some())]);
        add(part.unwrap_or("").as_bytes());
        add(&[0xff]);
    }
    format!("{hash:016x}")
}

/// Whether `text` is a report's time as the gateway passes one on (`at` in
/// Gateway/src/validate.ts): `2026-12-26T10:00:00`, then up to nine digits of a second's
/// fraction, then `Z` or an offset like `-05:00`. Only the form counts, as there: the time is a
/// name for the report, compared as text by the app and read by nobody.
pub fn is_report_time(text: &str) -> bool {
    fn like<'a>(t: &'a [u8], form: &[u8]) -> Option<&'a [u8]> {
        let (head, rest) = t.split_at_checked(form.len())?;
        let fits = head.iter().zip(form).all(|(b, f)| if *f == b'0' { b.is_ascii_digit() } else { b == f });
        fits.then_some(rest)
    }
    let Some(mut rest) = like(text.as_bytes(), b"0000-00-00T00:00:00") else { return false };
    if let Some(fraction) = rest.strip_prefix(b".") {
        let digits = fraction.iter().take_while(|b| b.is_ascii_digit()).count();
        if !(1..=9).contains(&digits) {
            return false;
        }
        rest = &fraction[digits..];
    }
    rest == b"Z" || [&b"+00:00"[..], b"-00:00"].iter().any(|form| like(rest, form).is_some_and(<[u8]>::is_empty))
}

/// What the relay reacts to, already reduced from Rex events.
#[derive(Clone, Debug)]
pub enum RelayEvent {
    Status(BlockRef, StatusReport),
    StatusRemoved(BlockRef, Vec<String>),
    Notification(BlockRef, Option<String>, String),
    BlockClosed(BlockRef),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum PushCategory {
    Blocked,
    Done,
    Notice,
}

impl PushCategory {
    pub fn as_str(self) -> &'static str {
        match self {
            PushCategory::Blocked => "AGENT_BLOCKED",
            PushCategory::Done => "AGENT_DONE",
            PushCategory::Notice => "NOTICE",
        }
    }
}

/// A push the policy decided to send, before it's dressed with tab and session names. A held
/// one is kept in parked.json as it is (`hold.rs`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PushIntent {
    pub category: PushCategory,
    pub block: BlockRef,
    /// done / error / blocked for status pushes, None for notices.
    pub state: Option<String>,
    pub record_id: Option<String>,
    pub blocked_kind: Option<String>,
    pub agent: Option<String>,
    pub headline: Option<String>,
    pub text: Option<String>,
    /// The fingerprint of a question or a finish (`StatusReport::fp`), which goes into its push
    /// with the record id so the app can answer it. A question parked by an earlier version has none.
    #[serde(default)]
    pub fp: Option<String>,
    /// The time of the newest report of this question or finish (`StatusReport::at`), which goes into
    /// its push too. A question reported again keeps its place and takes the new time.
    #[serde(default)]
    pub at: Option<String>,
    /// Which wait or finish this is, as `PushPolicy` counts them, or 0 for a push that is about
    /// none. One read back after a restart is counted anew (`PushPolicy::restore`). It tells the same words asked again from a repeated report.
    #[serde(skip)]
    pub wait: u64,
    /// A finish the debounce held back: it goes only to a phone that can answer it, since any
    /// other never got one (`Relay::send_one`).
    #[serde(skip)]
    pub late: bool,
}

impl PushIntent {
    /// The same of a question's push as `StatusReport::words` of its report.
    pub fn words(&self) -> &str {
        self.text.as_deref().or(self.headline.as_deref()).unwrap_or("")
    }

    /// Whether both are the same question: equal in all but which report of it they name and
    /// the session its pane was in, and of one wait, as far as both can say which. The same
    /// words asked again are another.
    pub fn same(&self, other: &PushIntent) -> bool {
        // Named one by one, so that a field added later has to be decided on here.
        let PushIntent { category, block, state, record_id, blocked_kind, agent, headline, text, fp, at: _, wait, late: _ } = self;
        *category == other.category
            && (&block.server, &block.block_id) == (&other.block.server, &other.block.block_id)
            && *state == other.state
            && *record_id == other.record_id
            && *blocked_kind == other.blocked_kind
            && *agent == other.agent
            && *headline == other.headline
            && *text == other.text
            // One wait keeps its number when it is told again with another kind.
            && if *wait == 0 || other.wait == 0 { *fp == other.fp } else { *wait == other.wait }
    }

    pub fn new(category: PushCategory, block: BlockRef) -> Self {
        PushIntent {
            category,
            block,
            state: None,
            record_id: None,
            blocked_kind: None,
            agent: None,
            headline: None,
            text: None,
            fp: None,
            at: None,
            wait: 0,
            late: false,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
#[allow(clippy::large_enum_variant)] // short-lived, one per event
pub enum Decision {
    Push(PushIntent),
    /// Suppressed for now; call `due` at this time, which may release a trailing push.
    Deferred(f64),
    Drop(&'static str),
}

/// The newest report of a waiting record, or of a finished one.
struct Asked {
    wait: u64,
    /// The words it shows (`StatusReport::words`). The fingerprint knows no title.
    words: String,
    fp: Option<String>,
    at: Option<String>,
}

impl Asked {
    /// Whether the question `i` is about this wait.
    fn is(&self, i: &PushIntent) -> bool {
        if i.wait == 0 { i.fp.is_some() && self.fp == i.fp } else { i.wait == self.wait }
    }
}

struct Pending {
    intent: PushIntent,
    due: f64,
    record_key: String,
}

/// - blocked: pushed when a record enters `blocked` (or reports a new message while blocked).
///   At most once per block per `debounce` window; a block that blocks again inside the window
///   gets one trailing push at the window's end if it's still blocked then.
/// - done / error: pushed on entering the state, at most once per block and state per window. One
///   more inside the window is deferred to its end if its push can name it, for the phones that
///   can answer it (`PushIntent::late`). It changes no window, so every other phone gets what it
///   would get without it, and it never takes a question's place.
/// - desktop notifications: identical ones from the same block within the window are dropped.
pub struct PushPolicy {
    pub debounce: f64,
    last_state: HashMap<String, String>, // record key -> state
    asked: HashMap<String, Asked>,       // record key -> its wait, while blocked
    finished: HashMap<String, Asked>,    // record key -> its finish, while done or error
    waits: u64,                          // how many waits and finishes there were so far
    last_push: HashMap<String, f64>,     // block key + category/state -> time
    pending: HashMap<String, Pending>,   // block key -> trailing blocked push
    finishes: HashMap<String, Pending>,  // block key -> trailing done or error push
}

fn block_key(r: &BlockRef) -> String {
    format!("{}|{}", r.server, r.block_id)
}

fn record_key(r: &BlockRef, id: &str) -> String {
    format!("{}|{id}", block_key(r))
}

impl PushPolicy {
    pub fn new(debounce: f64) -> Self {
        PushPolicy {
            debounce,
            last_state: HashMap::new(),
            asked: HashMap::new(),
            finished: HashMap::new(),
            waits: 0,
            last_push: HashMap::new(),
            pending: HashMap::new(),
            finishes: HashMap::new(),
        }
    }

    pub fn next_due(&self) -> Option<f64> {
        self.pending.values().chain(self.finishes.values()).map(|p| p.due).reduce(f64::min)
    }

    pub fn decide(&mut self, event: RelayEvent, now: f64) -> Decision {
        match event {
            RelayEvent::Status(r, rep) => self.status(r, rep, now),
            RelayEvent::StatusRemoved(r, ids) => {
                for id in ids {
                    self.forget_record(&record_key(&r, &id));
                }
                Decision::Drop("status cleared")
            }
            RelayEvent::Notification(r, title, body) => {
                let key = format!("{}|notice|{}|{body}", block_key(&r), title.as_deref().unwrap_or(""));
                if let Some(t) = self.last_push.get(&key) {
                    if now - t < self.debounce {
                        return Decision::Drop("duplicate notification");
                    }
                }
                self.last_push.insert(key, now);
                let mut i = PushIntent::new(PushCategory::Notice, r);
                i.headline = title;
                i.text = Some(body);
                Decision::Push(i)
            }
            RelayEvent::BlockClosed(r) => {
                let bkey = block_key(&r);
                let prefix = format!("{bkey}|");
                self.last_state.retain(|k, _| !k.starts_with(&prefix));
                self.asked.retain(|k, _| !k.starts_with(&prefix));
                self.finished.retain(|k, _| !k.starts_with(&prefix));
                self.last_push.retain(|k, _| !k.starts_with(&prefix));
                self.pending.remove(&bkey);
                self.finishes.remove(&bkey);
                Decision::Drop("block closed")
            }
        }
    }

    fn status(&mut self, r: BlockRef, rep: StatusReport, now: f64) -> Decision {
        let rkey = record_key(&r, &rep.record_id);
        let bkey = block_key(&r);
        let prev = self.last_state.insert(rkey.clone(), rep.state.clone());

        match rep.state.as_str() {
            "blocked" => {
                self.goes_on(&rkey);
                if self.asks(&rkey, &rep, prev.as_deref() == Some("blocked")) {
                    return Decision::Drop("repeat report");
                }
                let intent = PushIntent {
                    category: PushCategory::Blocked,
                    block: r,
                    state: Some("blocked".into()),
                    record_id: Some(rep.record_id),
                    blocked_kind: rep.kind,
                    agent: rep.app,
                    headline: rep.title,
                    text: rep.msg,
                    fp: rep.fp,
                    at: rep.at,
                    wait: self.asked.get(&rkey).map_or(0, |a| a.wait),
                    late: false,
                };
                let pkey = format!("{bkey}|blocked");
                if let Some(&t) = self.last_push.get(&pkey) {
                    if now - t < self.debounce {
                        let due = t + self.debounce;
                        self.pending.insert(bkey, Pending { intent, due, record_key: rkey });
                        return Decision::Deferred(due);
                    }
                }
                self.last_push.insert(pkey, now);
                self.pending.remove(&bkey);
                Decision::Push(intent)
            }
            "done" | "error" => {
                self.cancel_pending(&rkey, &bkey);
                self.asked.remove(&rkey);
                let again = prev.as_deref() == Some(rep.state.as_str());
                let wait = self.finishes(&rkey, &rep, again);
                let pkey = format!("{bkey}|{}", rep.state);
                let intent = PushIntent {
                    category: PushCategory::Done,
                    block: r,
                    state: Some(rep.state),
                    record_id: Some(rep.record_id),
                    blocked_kind: None,
                    agent: rep.app,
                    headline: rep.title,
                    text: rep.msg,
                    fp: rep.fp,
                    at: rep.at,
                    wait,
                    late: false,
                };
                if again {
                    // One that is deferred goes with the newest report's words.
                    if let Some(p) = self.finishes.get_mut(&bkey).filter(|p| p.record_key == rkey) {
                        p.intent = PushIntent { late: true, ..intent };
                    }
                    return Decision::Drop("repeat report");
                }
                if let Some(&t) = self.last_push.get(&pkey) {
                    if now - t < self.debounce {
                        if Wait::of(&intent).is_none() {
                            return Decision::Drop("debounced");
                        }
                        let due = t + self.debounce;
                        self.finishes.insert(bkey, Pending { intent: PushIntent { late: true, ..intent }, due, record_key: rkey });
                        return Decision::Deferred(due);
                    }
                }
                self.last_push.insert(pkey, now);
                Decision::Push(intent)
            }
            _ => {
                // idle, working, unknown
                self.cancel_pending(&rkey, &bkey);
                self.asked.remove(&rkey);
                self.goes_on(&rkey);
                Decision::Drop("not notable")
            }
        }
    }

    /// Takes over what a blocked record says. Returns whether it is the wait it was in, told
    /// again: it was blocked before (`blocked`) and has the same words, whatever its kind. The
    /// first report of a record after a restart goes on with the wait restored for it when it has
    /// that one's words and fingerprint. Any other report begins a new wait.
    fn asks(&mut self, rkey: &str, rep: &StatusReport, blocked: bool) -> bool {
        match self.asked.get_mut(rkey).filter(|a| a.words == rep.words() && (blocked || a.fp.is_none() || a.fp == rep.fp)) {
            Some(asked) => {
                (asked.fp, asked.at) = (rep.fp.clone(), rep.at.clone());
                blocked
            }
            None => {
                self.waits += 1;
                self.asked.insert(rkey.into(), Asked { wait: self.waits, words: rep.words().into(), fp: rep.fp.clone(), at: rep.at.clone() });
                false
            }
        }
    }

    /// Takes over what a finished record says, and returns the number of that finish. `again`:
    /// it was in that state before, so this is the same finish told again.
    fn finishes(&mut self, rkey: &str, rep: &StatusReport, again: bool) -> u64 {
        if !again {
            self.goes_on(rkey);
            self.waits += 1;
        }
        let wait = self.finished.get(rkey).map_or(self.waits, |f| f.wait);
        self.finished.insert(rkey.into(), Asked { wait, words: rep.words().into(), fp: rep.fp.clone(), at: rep.at.clone() });
        wait
    }

    /// The record is not in the finish it was in any more.
    fn goes_on(&mut self, rkey: &str) {
        self.finished.remove(rkey);
        self.finishes.retain(|_, p| p.record_key != rkey);
    }

    /// Counts the waits of the questions held before a restart, given in the order they were
    /// asked, so that whatever is asked from now on comes after them. Copies of one question for
    /// several phones are one wait. Nothing is known of their records' states by this.
    pub fn restore<'a>(&mut self, held: impl Iterator<Item = &'a mut PushIntent>) {
        for i in held {
            let key = record_key(&i.block, i.record_id.as_deref().unwrap_or(""));
            i.wait = match self.asked.get(&key).filter(|a| a.fp == i.fp && a.words == i.words()) {
                Some(a) => a.wait,
                None => {
                    self.waits += 1;
                    self.asked.insert(key, Asked { wait: self.waits, words: i.words().into(), fp: i.fp.clone(), at: i.at.clone() });
                    self.waits
                }
            };
        }
    }

    /// Gives a question the time and the fingerprint of the newest report of its wait. One whose wait is over
    /// keeps the time it has, so that it can't be taken for the same words asked again. One
    /// that can't say which wait it is (`PushIntent::wait`) is taken for this one from now on.
    /// A finish told again with other words has no time any more: its push shows the old ones,
    /// and must not offer to answer the new.
    pub fn retell(&self, i: &mut PushIntent) {
        let key = record_key(&i.block, i.record_id.as_deref().unwrap_or(""));
        if i.category == PushCategory::Done {
            if let Some(f) = self.finished.get(&key).filter(|f| f.wait == i.wait) {
                i.at = f.at.clone().filter(|_| f.words == i.words() && f.fp == i.fp);
            }
            return;
        }
        if let Some(a) = self.asked.get(&key).filter(|a| a.is(i)) {
            (i.at, i.fp, i.wait) = (a.at.clone(), a.fp.clone(), a.wait);
        }
    }

    /// Whether the agent still waits with the question `i` is about, as far as it told: it did
    /// not go on, its record and pane are there, and it asked nothing since, not even the same
    /// again, which is another question with a push of its own. For a finish: whether the agent
    /// did not go on. One whose record is gone since still counts, but not a late one, and that
    /// one only while no agent of the pane waits: its push would take the question's place.
    pub fn waits(&self, i: &PushIntent) -> bool {
        let key = record_key(&i.block, i.record_id.as_deref().unwrap_or(""));
        if i.category == PushCategory::Done {
            let stands = match self.finished.get(&key) {
                Some(f) => f.wait == i.wait,
                None => !i.late && !self.last_state.contains_key(&key),
            };
            return i.wait == 0 || stands && !(i.late && self.waits_in(&i.block));
        }
        self.asked.get(&key).map_or(i.wait == 0, |a| a.is(i))
    }

    /// Whether an agent of this pane waits.
    pub fn waits_in(&self, r: &BlockRef) -> bool {
        let prefix = format!("{}|", block_key(r));
        self.asked.keys().any(|k| k.starts_with(&prefix))
    }

    /// Whether this report asks something else than the last one under the same fingerprint,
    /// which knows no title.
    pub fn is_retitled(&self, r: &BlockRef, rep: &StatusReport) -> bool {
        self.asked.get(&record_key(r, &rep.record_id)).is_some_and(|a| a.fp == rep.fp && a.words != rep.words())
    }

    /// Whether this record has reported anything since Beacon started.
    pub fn knows(&self, r: &BlockRef, record_id: &str) -> bool {
        self.last_state.contains_key(&record_key(r, record_id))
    }

    /// Takes a record's state as read, not as news: nothing is pushed for it.
    pub fn note(&mut self, r: &BlockRef, rep: &StatusReport) {
        let rkey = record_key(r, &rep.record_id);
        let prev = self.last_state.insert(rkey.clone(), rep.state.clone());
        let again = prev.as_deref() == Some(rep.state.as_str());
        if rep.state == "blocked" {
            self.goes_on(&rkey);
            self.asks(&rkey, rep, again);
        } else {
            self.cancel_pending(&rkey, &block_key(r));
            self.asked.remove(&rkey);
            match rep.state.as_str() {
                "done" | "error" => drop(self.finishes(&rkey, rep, again)),
                _ => self.goes_on(&rkey),
            }
        }
    }

    /// A pane was read whole: its records that are not among `there` are gone.
    pub fn keep_records(&mut self, r: &BlockRef, there: &[&str]) {
        let prefix = format!("{}|", block_key(r));
        let gone: Vec<String> =
            self.last_state.keys().chain(self.asked.keys()).filter(|k| k.strip_prefix(&prefix).is_some_and(|id| !there.contains(&id))).cloned().collect();
        for key in gone {
            self.forget_record(&key);
        }
    }

    /// The server `old` is called `new` now: everything known of it goes on under that name.
    pub fn rename_server(&mut self, old: &str, new: &str) {
        fn moved<V>(map: &mut HashMap<String, V>, old: &str, new: &str) {
            let prefix = format!("{old}|");
            let keys: Vec<String> = map.keys().filter(|k| k.starts_with(&prefix)).cloned().collect();
            for key in keys {
                if let Some(v) = map.remove(&key) {
                    map.insert(format!("{new}|{}", &key[prefix.len()..]), v);
                }
            }
        }
        moved(&mut self.last_state, old, new);
        moved(&mut self.asked, old, new);
        moved(&mut self.finished, old, new);
        moved(&mut self.last_push, old, new);
        moved(&mut self.pending, old, new);
        moved(&mut self.finishes, old, new);
        for p in self.pending.values_mut().chain(self.finishes.values_mut()).filter(|p| p.intent.block.server == old) {
            p.intent.block.server = new.into();
            p.record_key = record_key(&p.intent.block, p.intent.record_id.as_deref().unwrap_or(""));
        }
    }

    /// Trailing pushes whose window has ended and whose record is still blocked, and after them
    /// the finishes held back as long: one whose agent went on is not among them (`goes_on`).
    pub fn due(&mut self, now: f64) -> Vec<PushIntent> {
        let ready: Vec<String> = self.pending.iter().filter(|(_, p)| p.due <= now).map(|(k, _)| k.clone()).collect();
        let mut out = vec![];
        for bkey in ready {
            let p = self.pending.remove(&bkey).unwrap();
            if self.last_state.get(&p.record_key).map(String::as_str) != Some("blocked") {
                continue;
            }
            self.last_push.insert(format!("{bkey}|blocked"), now);
            out.push(p.intent);
        }
        let ready: Vec<String> = self.finishes.iter().filter(|(_, p)| p.due <= now).map(|(k, _)| k.clone()).collect();
        out.extend(ready.iter().filter_map(|bkey| self.finishes.remove(bkey)).map(|p| p.intent));
        out
    }

    fn cancel_pending(&mut self, rkey: &str, bkey: &str) {
        if self.pending.get(bkey).is_some_and(|p| p.record_key == rkey) {
            self.pending.remove(bkey);
        }
    }

    fn forget_record(&mut self, rkey: &str) {
        self.last_state.remove(rkey);
        self.asked.remove(rkey);
        self.goes_on(rkey);
        self.pending.retain(|_, p| p.record_key != rkey);
    }
}

/// Token bucket per device: `capacity` pushes at once, refilled at `per_minute`.
pub struct RateLimiter {
    pub capacity: f64,
    pub per_minute: f64,
    buckets: HashMap<String, (f64, f64)>, // key -> (tokens, at)
}

impl RateLimiter {
    pub fn new(capacity: f64, per_minute: f64) -> Self {
        RateLimiter { capacity, per_minute, buckets: HashMap::new() }
    }

    /// How many pushes may go at `now`.
    pub fn left(&self, key: &str, now: f64) -> f64 {
        let (tokens, at) = self.buckets.get(key).copied().unwrap_or((self.capacity, now));
        self.capacity.min(tokens + (now - at) * self.per_minute / 60.0)
    }

    pub fn allow(&mut self, key: &str, now: f64) -> bool {
        let mut tokens = self.left(key, now);
        let ok = tokens >= 1.0;
        if ok {
            tokens -= 1.0;
        }
        self.buckets.insert(key.to_string(), (tokens, now));
        ok
    }

    /// Gives back the token `allow` took for a request that reached no phone (the gateway held
    /// the push): holding never uses up a phone's allowance.
    pub fn refund(&mut self, key: &str) {
        if let Some((tokens, _)) = self.buckets.get_mut(key) {
            *tokens = self.capacity.min(*tokens + 1.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::push::{BlockContext, PushMessage};
    use serde_json::json;

    const T0: f64 = 1_000_000.0;
    fn at(s: f64) -> f64 {
        T0 + s
    }
    fn block(b: &str) -> BlockRef {
        BlockRef { server: "https://rex.example.ts.net".into(), session_id: "session:s1".into(), block_id: b.into() }
    }
    fn status_on(state: &str, msg: Option<&str>, id: &str, b: &str) -> RelayEvent {
        RelayEvent::Status(
            block(b),
            StatusReport {
                record_id: id.into(),
                state: state.into(),
                kind: Some("question".into()),
                app: Some("claude".into()),
                title: None,
                msg: msg.map(Into::into),
                fp: (state == "blocked").then(|| fingerprint(state, Some("question"), msg)),
                at: None,
            },
        )
    }
    fn status(state: &str, msg: Option<&str>) -> RelayEvent {
        status_on(state, msg, "", "block:b1")
    }
    #[test]
    fn the_installers_own_status_is_not_an_agents() {
        let done = json!({"id": "rexduo-setup", "record": {"state": "done", "app": "rexduo-setup", "msg": "Installed."}});
        assert!(StatusReport::from_event(&done).is_none());
        let asking = json!({"id": "rexduo-setup", "record": {"state": "blocked", "kind": "auth", "app": "rexduo-setup"}});
        assert!(StatusReport::from_event(&asking).is_none());
        let agent = json!({"id": "r", "record": {"state": "done", "app": "claude"}});
        assert!(StatusReport::from_event(&agent).is_some());
    }

    fn intent(d: Decision) -> Option<PushIntent> {
        match d {
            Decision::Push(i) => Some(i),
            _ => None,
        }
    }

    #[test]
    fn blocked_pushes() {
        let mut p = PushPolicy::new(30.0);
        let i = intent(p.decide(status("blocked", Some("Which DB?")), T0)).unwrap();
        assert_eq!(i.category, PushCategory::Blocked);
        assert_eq!(i.agent.as_deref(), Some("claude"));
        assert_eq!(i.text.as_deref(), Some("Which DB?"));
        assert_eq!(i.blocked_kind.as_deref(), Some("question"));
    }

    #[test]
    fn repeated_blocked_report_is_dropped() {
        let mut p = PushPolicy::new(30.0);
        p.decide(status("blocked", Some("Q")), T0);
        assert_eq!(p.decide(status("blocked", Some("Q")), at(5.0)), Decision::Drop("repeat report"));
        // Same report much later is still the same blocked state.
        assert_eq!(p.decide(status("blocked", Some("Q")), at(500.0)), Decision::Drop("repeat report"));
    }

    #[test]
    fn flapping_is_deferred_to_one_trailing_push() {
        let mut p = PushPolicy::new(30.0);
        assert!(intent(p.decide(status("blocked", Some("Q1")), T0)).is_some());
        p.decide(status("working", None), at(3.0));
        assert_eq!(p.decide(status("blocked", Some("Q2")), at(5.0)), Decision::Deferred(at(30.0)));
        assert_eq!(p.next_due(), Some(at(30.0)));
        assert!(p.due(at(29.0)).is_empty());
        let trailing = p.due(at(30.0));
        assert_eq!(trailing.len(), 1);
        assert_eq!(trailing[0].text.as_deref(), Some("Q2"));
        assert_eq!(p.next_due(), None);
    }

    #[test]
    fn trailing_push_cancelled_when_unblocked() {
        let mut p = PushPolicy::new(30.0);
        p.decide(status("blocked", Some("Q1")), T0);
        p.decide(status("working", None), at(2.0));
        p.decide(status("blocked", Some("Q2")), at(4.0));
        p.decide(status("working", None), at(6.0));
        assert!(p.due(at(31.0)).is_empty());
    }

    #[test]
    fn blocked_again_after_window_pushes_immediately() {
        let mut p = PushPolicy::new(30.0);
        p.decide(status("blocked", Some("Q1")), T0);
        p.decide(status("working", None), at(10.0));
        assert!(intent(p.decide(status("blocked", Some("Q2")), at(31.0))).is_some());
    }

    #[test]
    fn debounce_is_per_block() {
        let mut p = PushPolicy::new(30.0);
        assert!(intent(p.decide(status("blocked", Some("Q")), T0)).is_some());
        assert!(intent(p.decide(status_on("blocked", Some("Q"), "", "block:b2"), at(1.0))).is_some());
    }

    #[test]
    fn done_and_error_are_passive_done_pushes() {
        let mut p = PushPolicy::new(30.0);
        p.decide(status("working", None), T0);
        let done = intent(p.decide(status("done", Some("All good")), at(1.0))).unwrap();
        assert_eq!(done.category, PushCategory::Done);
        assert_eq!(done.state.as_deref(), Some("done"));
        assert_eq!(p.decide(status("done", Some("All good")), at(2.0)), Decision::Drop("repeat report"));
        let err = intent(p.decide(status("error", Some("boom")), at(3.0))).unwrap();
        assert_eq!(err.state.as_deref(), Some("error"));
        let m = PushMessage::compose(&err, &BlockContext { tab_label: Some("api".into()), ..Default::default() });
        assert_eq!(m.interruption_level, "passive");
        assert!(!m.sound);
        assert_eq!(m.body, "Error: boom");
    }

    #[test]
    fn done_flap_within_window_is_dropped() {
        let mut p = PushPolicy::new(30.0);
        assert!(intent(p.decide(status("done", None), T0)).is_some());
        p.decide(status("working", None), at(2.0));
        assert_eq!(p.decide(status("done", None), at(4.0)), Decision::Drop("debounced"));
        p.decide(status("working", None), at(40.0));
        assert!(intent(p.decide(status("done", None), at(41.0))).is_some());
    }

    #[test]
    fn working_and_idle_never_push() {
        let mut p = PushPolicy::new(30.0);
        assert_eq!(p.decide(status("working", None), T0), Decision::Drop("not notable"));
        assert_eq!(p.decide(status("idle", None), T0), Decision::Drop("not notable"));
    }

    #[test]
    fn cleared_record_forgets_state() {
        let mut p = PushPolicy::new(30.0);
        p.decide(status_on("blocked", Some("Q"), "a", "block:b1"), T0);
        p.decide(RelayEvent::StatusRemoved(block("block:b1"), vec!["a".into()]), at(40.0));
        assert!(intent(p.decide(status_on("blocked", Some("Q"), "a", "block:b1"), at(41.0))).is_some());
    }

    #[test]
    fn closed_block_forgets_state() {
        let mut p = PushPolicy::new(30.0);
        p.decide(status("blocked", Some("Q1")), T0);
        p.decide(status("working", None), at(1.0));
        p.decide(status("blocked", Some("Q2")), at(2.0));
        p.decide(RelayEvent::BlockClosed(block("block:b1")), at(3.0));
        assert_eq!(p.next_due(), None);
        assert!(intent(p.decide(status("blocked", Some("Q1")), at(4.0))).is_some());
    }

    #[test]
    fn notifications_deduped() {
        let mut p = PushPolicy::new(30.0);
        let n = || RelayEvent::Notification(block("block:b1"), None, "Build finished".into());
        assert_eq!(intent(p.decide(n(), T0)).unwrap().category, PushCategory::Notice);
        assert_eq!(p.decide(n(), at(5.0)), Decision::Drop("duplicate notification"));
        let other = RelayEvent::Notification(block("block:b1"), None, "Other".into());
        assert!(intent(p.decide(other, at(6.0))).is_some());
        assert!(intent(p.decide(n(), at(31.0))).is_some());
    }

    #[test]
    fn rate_limiter() {
        let mut r = RateLimiter::new(3.0, 6.0);
        assert!(r.allow("d", T0));
        assert!(r.allow("d", T0));
        assert!(r.allow("d", T0));
        assert!(!r.allow("d", T0));
        assert!(r.allow("other", T0));
        assert!(!r.allow("d", at(5.0)));
        assert!(r.allow("d", at(10.0))); // 6/min refills one every 10 s
    }

    /// The cases the app's tests check `ActionGuard.fingerprint` against as well
    /// (Packages/RexGlance, `FingerprintVectorTests`): one list, the same expected values.
    #[test]
    fn the_fingerprint_is_the_apps_for_every_shared_case() {
        let cases: Vec<Value> = serde_json::from_str(include_str!("../fixtures/fingerprints.json")).unwrap();
        assert!(cases.len() >= 20);
        let mut seen = std::collections::HashSet::new();
        for c in &cases {
            let name = c.str("name").unwrap();
            let fp = fingerprint(c.str("state").unwrap(), c.str("kind"), c.str("message"));
            assert_eq!(fp, c.str("fp").unwrap(), "{name}");
            assert!(fp.len() == 16 && fp.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)), "{name}");
            assert!(seen.insert(fp), "{name} gives another case's fingerprint");
        }
        // The list has the cases that matter: missing against empty, and text that is trimmed
        // elsewhere in this file.
        let has = |kind: Value, message: Value| cases.iter().any(|c| c["state"] == "blocked" && c["kind"] == kind && c["message"] == message);
        assert!(has(Value::Null, Value::Null) && has(json!(""), json!("")) && has(Value::Null, json!("")) && has(json!(""), Value::Null));
        assert!(cases.iter().any(|c| c.str("message").is_some_and(|m| m != m.trim())));
        assert!(cases.iter().any(|c| c.str("message").is_some_and(|m| m.len() > 1000)));
    }

    #[test]
    fn a_report_names_its_wait_from_the_record_as_rex_gave_it() {
        // The fields the helper shows are trimmed; the fingerprint is not.
        let e = json!({"id": "claude", "record": {"state": "blocked", "kind": " permission ", "msg": "  Allow?\n", "app": "claude"}});
        let r = StatusReport::from_event(&e).unwrap();
        assert_eq!((r.kind.as_deref(), r.msg.as_deref()), (Some("permission"), Some("Allow?")));
        assert_eq!(r.fp, Some(fingerprint("blocked", Some(" permission "), Some("  Allow?\n"))));
        assert_ne!(r.fp, Some(fingerprint("blocked", Some("permission"), Some("Allow?"))));
        // A blank message is no message to show, and still an empty or blank one to the app.
        let blank = StatusReport::from_event(&json!({"id": "claude", "record": {"state": "blocked", "kind": "", "msg": "  "}})).unwrap();
        assert_eq!((blank.kind, blank.msg), (None, None));
        assert_eq!(blank.fp, Some(fingerprint("blocked", Some(""), Some("  "))));
        let bare = StatusReport::from_event(&json!({"id": "claude", "record": {"state": "blocked"}})).unwrap();
        assert_eq!(bare.fp, Some(fingerprint("blocked", None, None)));
        // A value that is no string is a missing one, as the app reads it.
        let odd = StatusReport::from_event(&json!({"id": "claude", "record": {"state": "blocked", "kind": 7, "msg": null}})).unwrap();
        assert_eq!(odd.fp, bare.fp);
        // Only a record that waits or finished has one, and only when its state is that word
        // exactly: the app answers no other.
        for state in ["working", "idle", "done ", "Error", " blocked", "blocked ", "Blocked"] {
            let r = StatusReport::from_event(&json!({"id": "claude", "record": {"state": state, "msg": "x"}})).unwrap();
            assert_eq!(r.fp, None, "{state:?}");
        }
    }

    #[test]
    fn a_question_carries_its_wait_and_a_trailing_one_its_own() {
        let report = |msg: &str| RelayEvent::Status(block("block:b1"), StatusReport::from_event(&json!({"id": "claude", "record": {"state": "blocked", "kind": "question", "app": "claude", "msg": msg}})).unwrap());
        let mut p = PushPolicy::new(30.0);
        let first = intent(p.decide(report("Q1"), T0)).unwrap();
        assert_eq!(first.record_id.as_deref(), Some("claude"));
        assert_eq!(first.fp, Some(fingerprint("blocked", Some("question"), Some("Q1"))));
        // Inside the window the next question waits, and goes with its own wait, not the first's.
        p.decide(status_on("working", None, "claude", "block:b1"), at(3.0));
        assert_eq!(p.decide(report("Q2"), at(5.0)), Decision::Deferred(at(30.0)));
        let trailing = p.due(at(30.0));
        assert_eq!(trailing.len(), 1);
        assert_eq!((trailing[0].record_id.as_deref(), trailing[0].fp.clone()), (Some("claude"), Some(fingerprint("blocked", Some("question"), Some("Q2")))));
    }

    #[test]
    fn status_report_parsing() {
        let e = json!({"id": "", "reason": "report",
                       "record": {"state": "blocked", "kind": "permission", "app": "claude",
                                  "effective_app": "claude", "msg": "Allow?", "updated_at": "2026-11-16T00:00:00Z"}});
        let r = StatusReport::from_event(&e).unwrap();
        assert_eq!(r.state, "blocked");
        assert_eq!(r.kind.as_deref(), Some("permission"));
        assert_eq!(r.msg.as_deref(), Some("Allow?"));
        assert!(StatusReport::from_event(&json!({"id": ""})).is_none());
        assert_eq!(r.at.as_deref(), Some("2026-11-16T00:00:00Z"));
        // Rex for Windows writes the time with the computer's offset instead of `Z`. It is
        // taken as it is, and is no part of the fingerprint.
        let windows = json!({"id": "", "reason": "report",
                             "record": {"state": "blocked", "kind": "permission", "app": "claude",
                                        "effective_app": "claude", "msg": "Allow?", "updated_at": "2026-12-06T03:41:07.5165894-05:00"}});
        let w = StatusReport::from_event(&windows).unwrap();
        assert_eq!(w.at.as_deref(), Some("2026-12-06T03:41:07.5165894-05:00"));
        assert_eq!((w.state, w.kind, w.msg, w.fp), (r.state, r.kind, r.msg, r.fp));
    }

    #[test]
    fn a_reports_time_is_taken_only_in_the_gateways_form() {
        let time = |state: &str, at: Value| StatusReport::from_event(&json!({"id": "claude", "record": {"state": state, "updated_at": at}})).unwrap().at;
        // The cases of Gateway/test/payload.test.ts.
        for good in ["2026-12-26T10:00:00Z", "2026-12-26T10:00:00.123456Z", "2026-12-26T10:00:00.1Z", "2026-12-06T03:41:07.516589412-05:00", "2026-12-06T03:41:07+14:00"] {
            assert!(is_report_time(good), "{good}");
            assert_eq!(time("blocked", json!(good)).as_deref(), Some(good), "as Rex wrote it");
        }
        let long = format!("2026-12-26T10:00:00.{}Z", "1".repeat(500));
        for bad in [
            "", "yesterday", "2026-12-26T10:00:00", "2026-12-26 10:00:00Z", "2026-12-26t10:00:00z", "2026-12-26T10:00:00.Z", "2026-12-26T10:00:00.",
            "2026-12-26T10:00:00.1234567890Z", &long, "2026-12-26T10:00:00Z Which DB?", "2026-12-26T10:00:00Z\n", " 2026-12-26T10:00:00Z",
            "2026-12-26T10:00:00-0500", "2026-12-26T10:00:00+05:000", "2026-12-26T10:00:00é", "２026-12-26T10:00:00Z", "2026-12-26T10:00",
        ] {
            assert!(!is_report_time(bad), "{bad:?}");
            assert_eq!(time("blocked", json!(bad)).as_deref(), Some(""), "{bad:?} is there and can't be sent");
        }
        assert_eq!(time("blocked", json!(1798279200)).as_deref(), Some(""));
        // A Rex that gives none, and records that neither wait nor finished.
        assert_eq!(time("blocked", Value::Null), None);
        assert_eq!(StatusReport::from_event(&json!({"id": "claude", "record": {"state": "blocked"}})).unwrap().at, None);
        assert_eq!(time("done", json!("2026-12-26T10:00:00Z")).as_deref(), Some("2026-12-26T10:00:00Z"));
        assert_eq!(time("working", json!("2026-12-26T10:00:00Z")), None);
    }

    /// A report of the record `claude` at the second `s`.
    fn report(state: &str, msg: &str, s: u32) -> StatusReport {
        let record = json!({"state": state, "app": "claude", "msg": msg, "updated_at": format!("2026-12-26T10:00:{s:02}Z")});
        StatusReport::from_event(&json!({"id": "claude", "record": record})).unwrap()
    }

    fn told(p: &PushPolicy, i: &PushIntent) -> String {
        let mut i = i.clone();
        p.retell(&mut i);
        i.at.unwrap_or_default().trim_start_matches("2026-12-26T10:00:").into()
    }

    #[test]
    fn a_question_takes_the_newest_report_of_its_own_wait_only() {
        let mut p = PushPolicy::new(30.0);
        let b = || block("block:b1");
        let first = intent(p.decide(RelayEvent::Status(b(), report("blocked", "Allow?", 1)), T0)).unwrap();
        assert_eq!(told(&p, &first), "01Z");
        // Told again, by an event or by a read of the pane: no push, a new time.
        assert_eq!(p.decide(RelayEvent::Status(b(), report("blocked", "Allow?", 2)), at(2.0)), Decision::Drop("repeat report"));
        assert_eq!(told(&p, &first), "02Z");
        p.note(&b(), &report("blocked", "Allow?", 3));
        assert_eq!(told(&p, &first), "03Z");
        // The server's new name changes nothing.
        p.rename_server("https://rex.example.ts.net", "https://new.example.ts.net");
        let mut renamed = first.clone();
        renamed.block.server = "https://new.example.ts.net".into();
        assert_eq!((told(&p, &renamed), told(&p, &first)), ("03Z".into(), "01Z".into()));
        p.rename_server("https://new.example.ts.net", "https://rex.example.ts.net");

        // Answered, and the same words asked again: another wait. The first question's push,
        // if it is still on its way, must not be taken for it.
        p.decide(RelayEvent::Status(b(), report("working", "", 4)), at(4.0));
        assert_eq!(told(&p, &first), "01Z", "over: it keeps what it has");
        p.decide(RelayEvent::Status(b(), report("blocked", "Allow?", 5)), at(5.0));
        assert_eq!(told(&p, &first), "01Z");
        // The second is held back by the debounce; it goes with its own newest report.
        p.decide(RelayEvent::Status(b(), report("blocked", "Allow?", 6)), at(6.0));
        let second = p.due(at(30.0)).remove(0);
        assert!(!second.same(&first), "another question, with the same words");
        assert_eq!((second.at.as_deref(), told(&p, &second)), (Some("2026-12-26T10:00:05Z"), "06Z".into()));
        // One without a count: the words decide.
        let restored: PushIntent = serde_json::from_value(serde_json::to_value(&first).unwrap()).unwrap();
        assert_eq!((restored.wait, told(&p, &restored)), (0, "06Z".into()));
        assert!(restored.same(&first) && restored.same(&second));
        // Other words, another fingerprint, a removed record, a closed pane.
        p.decide(RelayEvent::Status(b(), report("blocked", "Run it?", 7)), at(40.0));
        assert_eq!((told(&p, &second), told(&p, &restored)), ("05Z".into(), "01Z".into()));
        for gone in [RelayEvent::StatusRemoved(b(), vec!["claude".into()]), RelayEvent::BlockClosed(b())] {
            p.note(&b(), &report("blocked", "Allow?", 8));
            assert_eq!(told(&p, &restored), "08Z");
            p.decide(gone, at(50.0));
            assert_eq!(told(&p, &restored), "01Z");
        }
        assert!(p.asked.is_empty());
    }

    #[test]
    fn a_question_held_before_a_restart_comes_before_whatever_is_asked_since() {
        let b = || block("block:b1");
        let ask = |id: &str, msg: &str| {
            let mut i = PushIntent::new(PushCategory::Blocked, b());
            i.record_id = Some(id.into());
            i.text = Some(msg.into());
            i.fp = Some(fingerprint("blocked", None, Some(msg)));
            i.at = Some("old".into());
            i
        };
        let restored = || {
            let mut p = PushPolicy::new(30.0);
            // Two phones hold the first question; a third one's is of another agent in the pane.
            let mut held = [ask("claude", "Allow?"), ask("claude", "Allow?"), ask("codex", "Run it?")];
            p.restore(held.iter_mut());
            assert_eq!(held.iter().map(|i| i.wait).collect::<Vec<_>>(), [1, 1, 2]);
            assert!(!p.knows(&b(), "claude") && p.waits(&held[0]), "nothing is known of the record itself");
            (p, held)
        };
        // Told again: the same wait, by whichever way it is heard of.
        let (mut p, held) = restored();
        p.note(&b(), &report("blocked", "Allow?", 1));
        assert_eq!((told(&p, &held[0]), told(&p, &held[2])), ("01Z".into(), "old".into()));
        let (mut p, held) = restored();
        let again = intent(p.decide(RelayEvent::Status(b(), report("blocked", "Allow?", 1)), T0)).unwrap();
        assert_eq!((again.wait, told(&p, &held[0])), (1, "01Z".into()));
        // Without a message the title is what the phone shows, and no part of the fingerprint:
        // another title is another question.
        let mut p = PushPolicy::new(30.0);
        let titled = |title: &str| StatusReport { record_id: "claude".into(), state: "blocked".into(), title: Some(title.into()), fp: Some("aa".into()), at: Some("new".into()), ..Default::default() };
        let mut old = PushIntent { text: None, headline: Some("Delete staging?".into()), fp: Some("aa".into()), ..ask("claude", "") };
        p.restore(std::iter::once(&mut old));
        p.note(&b(), &titled("Delete production?"));
        assert_eq!(told(&p, &old), "old");
        // Answered and asked again, or gone when the pane was read: another wait, a later one.
        for gone in [0, 1] {
            let (mut p, held) = restored();
            match gone {
                0 => drop(p.decide(RelayEvent::Status(b(), report("working", "", 1)), T0)),
                _ => p.keep_records(&b(), &["codex"]),
            }
            let again = intent(p.decide(RelayEvent::Status(b(), report("blocked", "Allow?", 2)), at(1.0))).unwrap();
            assert_eq!((again.wait, told(&p, &held[0])), (3, "old".into()));
        }
    }

    #[test]
    fn a_finish_within_the_window_waits_for_its_end_and_goes_as_it_was_told_last() {
        let mut p = PushPolicy::new(30.0);
        let b = || block("block:b1");
        let tell = |p: &mut PushPolicy, state: &str, msg: &str, s: u32| p.decide(RelayEvent::Status(b(), report(state, msg, s)), at(f64::from(s)));
        let first = intent(tell(&mut p, "done", "One", 1)).unwrap();
        assert!(first.fp == Some(fingerprint("done", None, Some("One"))) && !first.late && p.waits(&first) && !p.waits_in(&b()));
        tell(&mut p, "working", "", 2);
        assert!(!p.waits(&first), "it went on");
        assert_eq!(tell(&mut p, "done", "Two", 3), Decision::Deferred(at(31.0)));
        assert!(!p.waits(&first), "another finish");
        // Told again with other words: still one push, with those.
        assert_eq!(tell(&mut p, "done", "Two!", 4), Decision::Drop("repeat report"));
        assert_eq!(p.next_due(), Some(at(31.0)));
        let late = p.due(at(31.0));
        assert_eq!(late.iter().map(|i| (i.text.as_deref(), i.at.as_deref(), i.late)).collect::<Vec<_>>(), [(Some("Two!"), Some("2026-12-26T10:00:04Z"), true)]);
        assert!(p.waits(&late[0]) && p.due(at(99.0)).is_empty() && p.next_due().is_none());
        // Told again on its way: the new time with the same words, none with others.
        p.note(&b(), &report("done", "Two!", 5));
        assert_eq!(told(&p, &late[0]), "05Z");
        p.note(&b(), &report("done", "Two?", 6));
        assert_eq!(told(&p, &late[0]), "");
        // The window is the one of the push before it.
        tell(&mut p, "working", "", 32);
        assert!(intent(tell(&mut p, "done", "Three", 33)).is_some_and(|i| !i.late));

        // Whatever ends the finish ends the push.
        for n in 0..5 {
            tell(&mut p, "working", "", 34);
            assert!(matches!(tell(&mut p, "done", "Four", 35), Decision::Deferred(_)), "{n}");
            match n {
                0 => drop(tell(&mut p, "working", "", 36)),
                1 => drop(tell(&mut p, "blocked", "Allow?", 36)),
                2 => p.note(&b(), &report("idle", "", 36)),
                3 => p.keep_records(&b(), &[]),
                _ => drop(p.decide(RelayEvent::BlockClosed(b()), at(36.0))),
            }
            assert!(p.finishes.is_empty() && p.finished.is_empty(), "{n}");
        }
    }

    #[test]
    fn a_finish_held_back_leaves_the_panes_questions_alone_and_comes_after_them() {
        let mut p = PushPolicy::new(30.0);
        let tell = |p: &mut PushPolicy, id: &str, state: &str, msg: &str, s: u32| {
            p.decide(RelayEvent::Status(block("block:b1"), StatusReport { record_id: id.into(), ..report(state, msg, s) }), at(f64::from(s)))
        };
        // Two agents in one pane, both within their windows, both due at once.
        tell(&mut p, "codex", "blocked", "Q1", 1);
        tell(&mut p, "claude", "done", "One", 1);
        tell(&mut p, "codex", "working", "", 2);
        tell(&mut p, "claude", "working", "", 2);
        assert_eq!(tell(&mut p, "codex", "blocked", "Q2", 3), Decision::Deferred(at(31.0)));
        assert_eq!(tell(&mut p, "claude", "done", "Two", 4), Decision::Deferred(at(31.0)));
        p.rename_server("https://rex.example.ts.net", "https://new.example.ts.net");
        let due = p.due(at(31.0));
        assert_eq!(due.iter().map(|i| i.text.as_deref().unwrap()).collect::<Vec<_>>(), ["Q2", "Two"]);
        assert!(due.iter().all(|i| i.block.server == "https://new.example.ts.net"));
        assert!(p.waits(&due[0]) && !p.waits(&due[1]), "the pane has a question");
    }
}
