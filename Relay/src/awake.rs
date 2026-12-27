//! Keep Awake While Agents Work: whether this computer is kept from going to sleep by itself.
//! It is while someone with a phone here switched it on, an agent on this computer works (or
//! stopped a moment ago, so the phone can still answer it) and the computer runs on mains
//! power. When in doubt it may sleep.
//!
//! Pure but for the file: what the agents say and the times come from the relay, the power and
//! the hold from `idle.rs`, so every rule is tested. A closed lid, a low battery and a person who
//! puts the computer to sleep still do.

use crate::desk::Moment;
use crate::idle::{Held, Supply};
use crate::policy::StatusReport;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// A hold ends by itself after this long, so one that is not renewed (Beacon hangs) keeps no
/// computer awake. One of a Beacon that ended is gone at once.
pub const LEASE: Duration = Duration::from_secs(120);
/// How often the power is read and the hold renewed, while an agent works.
pub const RENEW: Duration = Duration::from_secs(60);
/// The hold goes on for this long after an agent stopped, for the answer to its question.
pub const AFTER_WORK: f64 = 600.0;
/// And for this long after the connection to Rex was lost: Rex is back within seconds when it
/// only restarted, and a computer that sat idle would sleep the moment it is let go.
pub const AFTER_LOSS: f64 = 60.0;
/// An agent that said nothing for this long is asked about in Rex, and again each time it has
/// passed.
pub const QUIET: f64 = 2.0 * 3600.0;
/// An agent that said nothing for this long does not count any more, whatever Rex says.
pub const SILENT: f64 = 12.0 * 3600.0;

pub const FILE: &str = "awake.json";

/// awake.json.
#[derive(Default, Serialize, Deserialize)]
struct Saved {
    /// Who switched it on (`auth::identity_of`). None: it is off.
    #[serde(default)]
    by: Option<String>,
}

/// A status record that said `working`, for as long as Rex has it.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Work {
    /// Its last report, or when this Beacon first saw it if that has no time. No later read of the
    /// same report makes it younger.
    heard: Moment,
    /// When Rex last said that it still works (`QUIET`).
    asked: Option<Moment>,
    /// It stopped, or what it does is not known now: since when, and for how many seconds the hold
    /// goes on for it.
    over: Option<(Moment, f64)>,
}

impl Work {
    fn works(&self, now: Moment) -> bool {
        self.over.is_none() && age(self.heard, now) < SILENT
    }

    fn grace_left(&self, now: Moment) -> f64 {
        self.over.map_or(0.0, |(since, seconds)| (seconds - age(since, now)).max(0.0))
    }
}

/// A hold and when it was taken: it ends `LEASE` later.
pub type Hold = (Box<dyn Held>, Moment);

/// An agent to ask Rex about: its server, pane and record, and its last report as it was then.
#[derive(Clone, Debug, PartialEq)]
pub struct Quiet {
    pub server: String,
    pub pane: String,
    pub record: String,
    heard: Moment,
}

/// Why the computer is kept awake, or not.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Why {
    Working,
    Battery,
    Idle,
}

impl Why {
    pub fn as_str(self) -> &'static str {
        match self {
            Why::Working => "working",
            Why::Battery => "battery",
            Why::Idle => "idle",
        }
    }
}

/// Seconds from `a` to `b`, the longer of the two clocks' counts. A wall clock that went back
/// leaves the other one, which only misses the time the computer slept.
fn age(a: Moment, b: Moment) -> f64 {
    let mono = a.mono.zip(b.mono).map_or(0.0, |(a, b)| b - a);
    (b.wall - a.wall).max(mono)
}

/// Whether a hold taken at `at` has ended by itself.
fn expired(at: Moment, now: Moment) -> bool {
    age(at, now) >= LEASE.as_secs_f64()
}

pub struct Awake {
    /// None: nothing is read or written (a dry run).
    path: Option<PathBuf>,
    by: Option<String>,
    /// By server (`Server::key`, which no new name of the server changes), pane and record.
    works: HashMap<(String, String, String), Work>,
    /// It was switched on, and the agents were not read since (`take_unread`).
    unread: bool,
    supply: Supply,
    /// How often the computer slept or woke: a supply read before that says nothing after it.
    sleeps: u64,
    hold: Option<Hold>,
    /// The system did not give the last hold, or ended it early.
    failed: bool,
}

impl Awake {
    pub fn load(dir: Option<&Path>) -> Awake {
        let path = dir.map(|d| d.join(FILE));
        let saved: Saved = path.as_deref().map(crate::devices::read_json).unwrap_or_default();
        let by = saved.by.filter(|by| !by.is_empty());
        Awake { path, by, works: HashMap::new(), unread: false, supply: Supply::Unknown, sleeps: 0, hold: None, failed: false }
    }

    /// Who switched it on. None: it is off.
    pub fn by(&self) -> Option<&str> {
        self.by.as_deref()
    }

    /// Switches it on for `by`, or off, and writes the file. An error: nothing changed.
    /// Off lets go of the hold at once.
    pub fn set(&mut self, by: Option<&str>) -> Result<(), String> {
        let by = by.map(String::from);
        if by != self.by {
            if let Some(path) = &self.path {
                crate::devices::try_write_json(path, &Saved { by: by.clone() })?;
            }
            self.unread = self.by.is_none();
            self.by = by;
        }
        if self.by.is_none() {
            self.release();
            // It may be tried again: the app offers no switch while this is said.
            self.failed = false;
        }
        Ok(())
    }

    /// Off, whether or not that can be written: nobody it is on for is left. (At the next start
    /// that is found again.)
    pub fn nobody(&mut self) {
        if self.set(None).is_err() {
            self.by = None;
            self.release();
        }
    }

    /// True once after it was switched on: Rex told of some agents while it was off, which nobody
    /// read then.
    pub fn take_unread(&mut self) -> bool {
        std::mem::take(&mut self.unread) && self.by.is_some()
    }

    // MARK: What the agents say. Each answers whether to look at the hold now.

    /// A report of a record, as it came.
    pub fn report(&mut self, server: &str, pane: &str, rep: &StatusReport, now: Moment) -> bool {
        let before = self.state(now);
        self.note(server, pane, rep, Some(now), now);
        self.state(now) != before
    }

    /// Notes a report that is as old as it says. Without a time that can be true it is of
    /// `untimed`; None: it is the one that is known, or was first seen now.
    fn note(&mut self, server: &str, pane: &str, rep: &StatusReport, untimed: Option<Moment>, now: Moment) {
        let key = (server.to_string(), pane.to_string(), rep.record_id.clone());
        if rep.state != "working" {
            if let Some(w) = self.works.get_mut(&key).filter(|w| w.over.is_none()) {
                w.over = Some((now, AFTER_WORK));
            }
            return;
        }
        let old = rep.told.map(|told| now.wall - told).filter(|old| *old >= 0.0);
        let heard = old.map(|old| Moment { wall: now.wall - old, mono: now.mono.map(|m| m - old) }).or(untimed);
        // Rex's times have no fraction here.
        let known = self.works.get(&key).filter(|w| heard.is_none_or(|h| age(w.heard, now) <= age(h, now) + 1.0));
        let work = known.map_or(Work { heard: heard.unwrap_or(now), asked: None, over: None }, |w| Work { over: None, ..*w });
        self.works.insert(key, work);
    }

    /// Records that are gone from a pane.
    pub fn removed(&mut self, server: &str, pane: &str, records: &[String], now: Moment) -> bool {
        self.drop_where(now, |(s, p, r)| s == server && p == pane && records.contains(r))
    }

    pub fn closed(&mut self, server: &str, pane: &str, now: Moment) -> bool {
        self.drop_where(now, |(s, p, _)| s == server && p == pane)
    }

    /// The connection to a server ended: what its agents do is not known until they are read again.
    pub fn lost(&mut self, server: &str, now: Moment) -> bool {
        let before = self.state(now);
        for (_, w) in self.works.iter_mut().filter(|((s, ..), w)| s == server && w.works(now)) {
            w.over = Some((now, AFTER_LOSS));
        }
        self.state(now) != before
    }

    /// The panes a server has, after all of it was read: the agents of others closed unheard.
    pub fn keep_panes(&mut self, server: &str, there: &HashSet<String>) {
        self.works.retain(|(s, p, _), _| s != server || there.contains(p));
    }

    /// All records of a pane, as Rex gave them when it was asked. The ones in `newer` had an event
    /// meanwhile and are left as they are.
    pub fn read(&mut self, server: &str, pane: &str, reports: &[StatusReport], newer: &HashSet<String>, now: Moment) -> bool {
        let before = self.state(now);
        self.works.retain(|(s, p, r), _| s != server || p != pane || newer.contains(r) || reports.iter().any(|rep| rep.record_id == *r));
        for rep in reports.iter().filter(|rep| !newer.contains(&rep.record_id)) {
            self.note(server, pane, rep, None, now);
        }
        self.state(now) != before
    }

    fn drop_where(&mut self, now: Moment, gone: impl Fn(&(String, String, String)) -> bool) -> bool {
        let before = self.state(now);
        self.works.retain(|key, _| !gone(key));
        self.state(now) != before
    }

    /// What the next look depends on: a hold is wanted, and an agent works, so that its end is not
    /// to be waited for. The same all the time while it is off.
    fn state(&self, now: Moment) -> (bool, bool) {
        let wanted = self.wanted(now);
        (wanted, wanted && self.any_works(now))
    }

    /// Whether an agent works as far as is known.
    pub fn any_works(&self, now: Moment) -> bool {
        self.works.values().any(|w| w.works(now))
    }

    fn grace_left(&self, now: Moment) -> f64 {
        self.works.values().map(|w| w.grace_left(now)).fold(0.0, f64::max)
    }

    /// It is on, and an agent works or stopped a moment ago.
    fn wanted(&self, now: Moment) -> bool {
        self.by.is_some() && (self.any_works(now) || self.grace_left(now) > 0.0)
    }

    /// The agents Rex is to be asked about.
    pub fn quiet(&self, now: Moment) -> Vec<Quiet> {
        if self.by.is_none() {
            return vec![];
        }
        let due = self.works.iter().filter(|(_, w)| w.works(now) && age(w.asked.unwrap_or(w.heard), now) >= QUIET);
        due.map(|((server, pane, record), w)| Quiet { server: server.clone(), pane: pane.clone(), record: record.clone(), heard: w.heard }).collect()
    }

    /// What Rex said of one: it still works, or it does not count until it is read again. One that was heard of
    /// meanwhile is left as it is.
    pub fn answered(&mut self, q: Quiet, works: bool, now: Moment) {
        let key = (q.server, q.pane, q.record);
        let Some(w) = self.works.get_mut(&key).filter(|w| w.heard == q.heard) else { return };
        if works {
            w.asked = Some(now);
        } else {
            w.over = Some((now, 0.0));
        }
    }

    // MARK: The hold

    /// The computer goes to sleep or woke: the hold ends, and so does what was read of the power.
    pub fn slept(&mut self) {
        self.release();
        self.supply = Supply::Unknown;
        self.sleeps += 1;
    }

    /// To compare before and after the power is read (`slept`).
    pub fn sleeps(&self) -> u64 {
        self.sleeps
    }

    /// Whether the power is to be read and a hold to be taken or renewed. When not, there is none
    /// from here on.
    pub fn may_hold(&mut self, now: Moment) -> bool {
        let wanted = self.wanted(now);
        if !wanted {
            self.release();
        }
        wanted
    }

    /// Takes, renews or lets go of the hold, as the power was read now. `new` is the hold that was
    /// taken with it, None when the system gave none. Returns after how long to look again; None:
    /// when something happens.
    pub fn settle(&mut self, supply: Supply, new: Option<Hold>, now: Moment) -> Option<Duration> {
        self.supply = supply;
        if !self.may_hold(now) {
            return None;
        }
        if supply == Supply::Mains {
            // The new one is there before the old one goes, so there is no moment without.
            self.failed = new.is_none() || self.ended_early(now) || (self.failed && self.hold.is_none());
            self.hold = new;
        } else {
            self.release();
        }
        let left = Duration::from_secs_f64(self.grace_left(now) + 0.05);
        Some(if self.any_works(now) { RENEW } else { RENEW.min(left) })
    }

    pub fn release(&mut self) {
        self.hold = None;
    }

    fn ended_early(&mut self, now: Moment) -> bool {
        self.hold.as_mut().is_some_and(|(h, at)| !expired(*at, now) && !h.holds())
    }

    /// The system refuses the hold.
    pub fn failed(&mut self, now: Moment) -> bool {
        self.failed || self.ended_early(now)
    }

    pub fn holding(&mut self, now: Moment) -> bool {
        self.hold.as_mut().is_some_and(|(h, at)| !expired(*at, now) && h.holds())
    }

    pub fn why(&self, now: Moment) -> Why {
        match self.supply {
            _ if !self.wanted(now) => Why::Idle,
            Supply::Mains => Why::Working,
            Supply::Battery | Supply::Unknown => Why::Battery,
        }
    }
}

/// Whether the program in front of a pane (`terminal.process`) is something else than the shell
/// the terminal started: an agent's record that says `working` over a bare prompt was left behind
/// by one that ended. A pane may have been opened with the agent as its own program.
pub fn runs_something(process: &serde_json::Value) -> bool {
    use crate::util::Json;
    const SHELLS: [&str; 14] = ["sh", "bash", "zsh", "fish", "dash", "ash", "ksh", "tcsh", "csh", "nu", "elvish", "xonsh", "pwsh", "powershell"];
    let pid = |of: &str| process.obj(of).and_then(|p| p.int("pid"));
    let Some(front) = pid("foreground") else { return false };
    if pid("child").is_some_and(|child| child != front) {
        return true;
    }
    let Some(name) = process.obj("foreground").and_then(|p| p.text("name")) else { return false };
    let name = name.trim_start_matches('-').to_lowercase();
    let name = name.strip_suffix(".exe").unwrap_or(&name);
    name != "cmd" && !SHELLS.contains(&name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::Arc;

    const HOUR: f64 = 3600.0;

    fn at(s: f64) -> Moment {
        Moment { wall: 1_790_000_000.0 + s, mono: Some(1000.0 + s) }
    }

    fn says(record: &str, state: &str) -> StatusReport {
        StatusReport { record_id: record.into(), state: state.into(), ..Default::default() }
    }

    fn newer(records: &[&str]) -> HashSet<String> {
        records.iter().map(|r| r.to_string()).collect()
    }

    /// The system: how many holds there are and were at once, and whether it ends them early.
    #[derive(Default, Clone)]
    struct Computer {
        holds: Arc<AtomicUsize>,
        most: Arc<AtomicUsize>,
        ends_them: Arc<AtomicBool>,
    }

    struct TestHold(Computer);

    impl Held for TestHold {
        fn holds(&mut self) -> bool {
            !self.0.ends_them.load(Ordering::SeqCst)
        }
    }

    impl Drop for TestHold {
        fn drop(&mut self) {
            self.0.holds.fetch_sub(1, Ordering::SeqCst);
        }
    }

    impl Computer {
        fn hold(&self, at: Moment) -> Option<Hold> {
            self.most.fetch_max(self.holds.fetch_add(1, Ordering::SeqCst) + 1, Ordering::SeqCst);
            Some((Box::new(TestHold(self.clone())), at))
        }

        /// One look with the power read, as the relay does it.
        fn look(&self, a: &mut Awake, supply: Supply, now: Moment) -> Option<Duration> {
            let new = (supply == Supply::Mains).then(|| self.hold(now)).flatten();
            a.settle(supply, new, now)
        }

        fn held(&self) -> usize {
            self.holds.load(Ordering::SeqCst)
        }
    }

    fn on() -> (Awake, Computer) {
        let mut a = Awake::load(None);
        a.set(Some("tailscale:1")).unwrap();
        (a, Computer::default())
    }

    #[test]
    fn it_holds_while_an_agent_works_and_ten_minutes_more() {
        let (mut a, c) = on();
        assert_eq!((c.look(&mut a, Supply::Mains, at(0.0)), c.held()), (None, 0), "nobody works: no timer");
        assert!(a.report("s", "p", &says("claude", "working"), at(1.0)), "look now");
        assert!(!a.report("s", "p", &says("claude", "working"), at(2.0)), "nothing new");
        assert_eq!((c.look(&mut a, Supply::Mains, at(2.0)), c.held()), (Some(RENEW), 1));
        assert_eq!((c.look(&mut a, Supply::Mains, at(62.0)), c.held()), (Some(RENEW), 1), "renewed");
        assert_eq!(c.most.load(Ordering::SeqCst), 2, "the new one before the old one goes, so that there is always one");
        assert_eq!((a.holding(at(62.0)), a.failed(at(62.0)), a.why(at(62.0))), (true, false, Why::Working));
        // It asks something: the phone has ten minutes.
        assert!(a.report("s", "p", &says("claude", "blocked"), at(100.0)), "its end is waited for");
        assert_eq!((c.look(&mut a, Supply::Mains, at(100.0)), c.held()), (Some(RENEW), 1));
        let left = c.look(&mut a, Supply::Mains, at(690.0)).unwrap();
        assert!(left > Duration::from_secs(10) && left < Duration::from_secs(11), "{left:?}");
        assert_eq!((c.look(&mut a, Supply::Mains, at(700.5)), c.held(), a.why(at(700.5))), (None, 0, Why::Idle));
        // An agent that was never seen at work, and one that ends, keep nothing awake.
        assert!(!a.report("s", "p", &says("codex", "blocked"), at(800.0)));
        assert!(a.report("s", "p", &says("codex", "working"), at(801.0)));
        assert!(a.removed("s", "p", &["codex".into()], at(802.0)));
        assert!(!a.may_hold(at(802.0)));
    }

    #[test]
    fn it_never_holds_on_battery_or_when_the_power_is_not_known() {
        let (mut a, c) = on();
        a.report("s", "p", &says("claude", "working"), at(0.0));
        for supply in [Supply::Battery, Supply::Unknown] {
            c.look(&mut a, Supply::Mains, at(1.0));
            assert_eq!(c.held(), 1);
            // Looked at again: the plug may come back.
            assert_eq!((c.look(&mut a, supply, at(61.0)), c.held(), a.why(at(61.0))), (Some(RENEW), 0, Why::Battery));
            assert!(!a.failed(at(61.0)));
        }
    }

    #[test]
    fn switched_off_it_lets_go_at_once_and_stays_off() {
        let dir = std::env::temp_dir().join(format!("relay-awake-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        let c = Computer::default();
        let mut a = Awake::load(Some(&dir));
        assert_eq!(a.by(), None, "off at first");
        a.report("s", "p", &says("claude", "working"), at(0.0));
        assert_eq!((c.look(&mut a, Supply::Mains, at(0.0)), c.held()), (None, 0));
        a.set(Some("tailscale:1")).unwrap();
        assert!(a.take_unread() && !a.take_unread(), "the agents are read once");
        assert_eq!(Awake::load(Some(&dir)).by(), Some("tailscale:1"));
        c.look(&mut a, Supply::Mains, at(1.0));
        assert_eq!(c.held(), 1);
        a.set(None).unwrap();
        assert_eq!((c.held(), Awake::load(Some(&dir)).by()), (0, None));
        // What can't be written changes nothing, unless nobody is left to hold it for.
        a.set(Some("tailscale:1")).unwrap();
        c.look(&mut a, Supply::Mains, at(2.0));
        std::fs::remove_dir_all(&dir).unwrap();
        std::fs::write(&dir, "in the way").unwrap();
        assert!(a.set(None).is_err());
        assert_eq!((a.by(), c.held()), (Some("tailscale:1"), 1));
        a.nobody();
        assert_eq!((a.by(), c.held()), (None, 0));
        std::fs::remove_file(&dir).unwrap();
        // A file that says nothing useful is off.
        assert_eq!(serde_json::from_str::<Saved>("{}").unwrap().by, None);
    }

    #[test]
    fn a_dead_agent_is_dropped_after_two_hours_and_a_quiet_live_one_after_twelve() {
        for lives in [false, true] {
            let (mut a, _) = on();
            a.report("s", "p", &says("claude", "working"), at(0.0));
            assert!(a.quiet(at(QUIET - 1.0)).is_empty());
            let q = a.quiet(at(QUIET));
            assert_eq!(q.len(), 1);
            assert!(a.may_hold(at(QUIET)), "held while Rex is asked");
            a.answered(q[0].clone(), lives, at(QUIET));
            assert_eq!(a.may_hold(at(QUIET + 1.0)), lives);
            assert!(a.quiet(at(QUIET + 1.0)).is_empty());
            assert_eq!(a.quiet(at(2.0 * QUIET)).len(), usize::from(lives));
            assert!(a.quiet(at(SILENT)).is_empty());
            assert!(!a.may_hold(at(SILENT)));
        }
        // An event that comes while Rex is asked says more than the answer.
        let (mut a, _) = on();
        a.report("s", "p", &says("claude", "working"), at(0.0));
        let q = a.quiet(at(QUIET)).remove(0);
        a.report("s", "p", &says("claude", "working"), at(QUIET + 1.0));
        a.answered(q, false, at(QUIET + 2.0));
        assert!(a.may_hold(at(QUIET + 2.0)));
    }

    #[test]
    fn an_agent_read_from_rex_is_as_old_as_its_report() {
        let now = at(0.0);
        let told = |hours: f64| StatusReport { told: Some(now.wall - hours * HOUR), ..says("claude", "working") };
        let (mut a, _) = on();
        assert!(!a.read("s", "p", &[told(12.0)], &newer(&[]), now), "long dead");
        assert!(a.quiet(now).is_empty());
        assert!(a.read("s", "p", &[told(5.0)], &newer(&[]), now));
        assert_eq!(a.quiet(now).len(), 1, "asked about at once");
        let q = a.quiet(now).remove(0);
        a.answered(q, true, now);
        // Read again (the pane moved): what Rex said of it stands.
        a.read("s", "p", &[told(5.0)], &newer(&[]), at(1.0));
        assert!(a.quiet(at(1.0)).is_empty());
        // A clock ahead of Rex's, or a Rex that gives no time.
        a.read("s", "p", &[told(-3.0)], &newer(&[]), now);
        assert!(a.quiet(at(QUIET - 1.0)).is_empty() && !a.quiet(at(QUIET)).is_empty());
        // Gone from the pane, and one an event came for meanwhile.
        a.report("s", "p", &says("new", "working"), at(2.0));
        a.read("s", "p", &[], &newer(&["new"]), at(3.0));
        assert_eq!(a.works.len(), 1);
        a.read("s", "p", &[], &newer(&[]), at(4.0));
        assert!(a.works.is_empty());
    }

    #[test]
    fn a_closed_pane_and_a_lost_server_take_only_their_own_agents_along() {
        let (mut a, _) = on();
        for (server, pane) in [("s", "p"), ("s", "q"), ("t", "p")] {
            a.report(server, pane, &says("claude", "working"), at(0.0));
        }
        a.closed("s", "p", at(1.0));
        assert_eq!(a.works.len(), 2);
        assert!(!a.lost("s", at(2.0)), "another still works");
        let works = |a: &Awake| a.works.iter().filter(|(_, w)| w.works(at(2.0))).map(|((s, ..), _)| s.clone()).collect::<Vec<_>>();
        assert_eq!(works(&a), ["t"]);
        assert!(a.closed("t", "p", at(3.0)), "the end of the wait is to be waited for");
        assert!(a.may_hold(at(61.0)), "Rex may only have restarted");
        assert!(!a.may_hold(at(62.5)));
        // One that is let go of never makes a longer wait shorter.
        a.report("s", "p", &says("claude", "working"), at(100.0));
        a.report("s", "p", &says("claude", "done"), at(100.0));
        a.lost("s", at(101.0));
        assert!(a.may_hold(at(699.0)) && !a.may_hold(at(701.0)));
    }

    #[test]
    fn a_closed_pane_takes_only_its_own_wait_along() {
        let (mut a, c) = on();
        for pane in ["p", "q"] {
            a.report("s", pane, &says("claude", "working"), at(0.0));
        }
        a.report("s", "q", &says("claude", "blocked"), at(1.0));
        a.report("s", "p", &says("claude", "blocked"), at(100.0));
        c.look(&mut a, Supply::Mains, at(100.0));
        assert!(!a.closed("s", "p", at(101.0)), "the other question may still be answered");
        assert!(a.may_hold(at(600.0)) && !a.may_hold(at(602.0)), "for its own ten minutes");
        a.report("s", "q", &says("claude", "working"), at(700.0));
        a.report("s", "q", &says("claude", "blocked"), at(701.0));
        c.look(&mut a, Supply::Mains, at(701.0));
        assert!(a.closed("s", "q", at(702.0)));
        assert_eq!((a.may_hold(at(702.0)), c.held()), (false, 0));
    }

    #[test]
    fn a_report_of_unknown_age_is_never_younger_than_when_it_was_first_seen() {
        // No time, and one that can't be true.
        for told in [None, Some(at(9.0 * 86_400.0).wall)] {
            let (mut a, _) = on();
            let rep = StatusReport { told, ..says("claude", "working") };
            // Rex is lost and back every hour.
            for hour in 0..12 {
                let now = at(f64::from(hour) * HOUR);
                a.read("s", "p", std::slice::from_ref(&rep), &newer(&[]), now);
                assert!(a.may_hold(now));
                let due = a.quiet(now);
                assert_eq!(due.len(), usize::from(hour >= 2), "{hour}: Rex is asked, and once more when the agent was given up");
                due.into_iter().for_each(|q| a.answered(q, false, now));
                assert_eq!(a.may_hold(now), hour < 2);
                a.lost("s", at(f64::from(hour) * HOUR + 60.0));
            }
            a.read("s", "p", std::slice::from_ref(&rep), &newer(&[]), at(SILENT));
            assert!(!a.may_hold(at(SILENT)) && a.quiet(at(SILENT)).is_empty());
            // Its next word counts, unless that says how old it is.
            a.report("s", "p", &StatusReport { told: Some(at(0.0).wall), ..says("claude", "working") }, at(SILENT));
            assert!(!a.may_hold(at(SILENT)));
            a.report("s", "p", &says("claude", "working"), at(SILENT + 1.0));
            assert!(a.may_hold(at(SILENT + 1.0)));
            // A pane that closed while Rex was away.
            a.keep_panes("s", &newer(&["q"]));
            assert!(a.works.is_empty());
        }
    }

    #[test]
    fn a_hold_ends_with_its_lease_and_with_the_computers_sleep() {
        let (mut a, c) = on();
        a.report("s", "p", &says("claude", "working"), at(0.0));
        c.look(&mut a, Supply::Mains, at(0.0));
        assert!(a.holding(at(119.0)) && !a.holding(at(120.0)), "not renewed in time");
        assert!(!a.failed(at(120.0)), "that is no refusal");
        c.look(&mut a, Supply::Mains, at(121.0));
        assert!(a.holding(at(121.0)) && !a.failed(at(121.0)));
        let before = a.sleeps();
        a.slept();
        assert_eq!((c.held(), a.holding(at(122.0)), a.why(at(122.0))), (0, false, Why::Battery));
        assert_ne!(a.sleeps(), before);
        assert!(a.may_hold(at(122.0)), "looked at again");
    }

    #[test]
    fn a_change_of_the_clock_never_makes_a_hold_longer() {
        let (mut a, _) = on();
        a.report("s", "p", &says("claude", "working"), at(0.0));
        a.report("s", "p", &says("claude", "done"), at(0.0));
        // Back a day: the other clock counts.
        let back = |s: f64| Moment { wall: at(s).wall - 86_400.0, mono: at(s).mono };
        assert!(a.may_hold(back(599.0)) && !a.may_hold(back(601.0)));
        // Slept for a day, which the other clock misses.
        assert!(!a.may_hold(Moment { wall: at(86_400.0).wall, mono: at(5.0).mono }));
    }

    #[test]
    fn a_system_that_refuses_or_ends_the_hold_is_said_to_and_tried_again() {
        let (mut a, c) = on();
        a.report("s", "p", &says("claude", "working"), at(0.0));
        assert_eq!(a.settle(Supply::Mains, None, at(0.0)), Some(RENEW));
        assert!(a.failed(at(0.0)) && !a.holding(at(0.0)));
        // A new one says nothing yet: it has to last until it is renewed.
        c.look(&mut a, Supply::Mains, at(60.0));
        assert!(a.failed(at(60.0)) && a.holding(at(60.0)));
        c.look(&mut a, Supply::Mains, at(120.0));
        assert!(!a.failed(at(120.0)) && a.holding(at(120.0)));
        c.ends_them.store(true, Ordering::SeqCst);
        assert!(a.failed(at(121.0)) && !a.holding(at(121.0)));
        c.look(&mut a, Supply::Mains, at(180.0));
        c.ends_them.store(false, Ordering::SeqCst);
        assert!(a.failed(at(180.0)));
        a.set(None).unwrap();
        assert!(!a.failed(at(181.0)), "switched off, it may be tried again");
    }

    #[test]
    fn a_bare_prompt_runs_nothing() {
        let pane = |child: i64, front: i64, name: &str| json!({"child": {"pid": child}, "foreground": {"pid": front, "name": name}});
        assert!(runs_something(&pane(10, 20, "node")));
        assert!(runs_something(&pane(10, 20, "bash")), "an agent that is a script");
        for shell in ["zsh", "-zsh", "bash", "pwsh.exe", "PowerShell.exe", "cmd.exe", "nu", ""] {
            assert!(!runs_something(&pane(10, 10, shell)), "{shell}");
        }
        assert!(runs_something(&pane(10, 10, "claude")), "opened with the agent itself");
        for unknown in [json!(null), json!({}), json!({"child": {"pid": 10}}), json!({"foreground": {"pid": 10}})] {
            assert!(!runs_something(&unknown), "{unknown}");
        }
    }
}
