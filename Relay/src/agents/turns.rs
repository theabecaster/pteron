//! When the last turn of each agent began and ended, as Beacon itself saw Rex tell it, and what it
//! took down of the agent's session at both times (`Seen`). An answer is given only for a turn in
//! here. Kept in memory only, so after a start of Beacon, or a lost connection, nothing is known
//! of the turns before.
//!
//! A turn begins with a `working` that came after the agent was seen at rest. One whose start or
//! end came late, that has nothing taken down at its start before it ended, or during which the
//! clock was set, is no turn here: its times prove nothing.

use super::{Clock, Seen};
use crate::policy::StatusReport;
use std::collections::HashMap;

/// How long ago Rex may have taken a report that is only heard now, in seconds. Its clock is
/// this computer's.
const LATE: f64 = 2.0;

/// A turn that ended, in seconds since 1970 by this computer's clock.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Turn {
    pub began: f64,
    pub ended: f64,
}

/// A turn that Beacon saw whole: what there was of the agent at its start is there at its end.
#[derive(Clone, Debug, PartialEq)]
pub struct Whole {
    pub turn: Turn,
    pub start: Seen,
    pub end: Seen,
}

/// What an agent does. `began` is when Rex took the report that began the turn.
enum State {
    Resting,
    /// At work in a turn whose start was not seen.
    Busy,
    Working { began: Clock, start: Option<Seen> },
    Done { turn: Turn, at: String, began: Clock, heard: Clock, start: Seen, end: Option<Seen> },
}

struct Record {
    state: State,
    /// The number of the last look at it, so that what was found is not noted for a later turn.
    look: u64,
    /// What there was of it at the last look that found it.
    open: Option<Seen>,
    /// The others there were during its turn, once its start is known only those with its session.
    others: Vec<Seen>,
}

/// An agent's record: its server, pane and id.
type Key = (String, String, String);

fn key(server: &str, block: &str, record: &str) -> Key {
    (server.into(), block.into(), record.into())
}

#[derive(Default)]
pub struct Turns {
    records: HashMap<Key, Record>,
    looks: u64,
    /// The highest wall time there was.
    highest: f64,
}

impl Turns {
    /// Whether the wall clock is not behind where it was once: an answer from before it was set
    /// back can have the time of a turn after that.
    fn is_ahead(&mut self, now: Clock) -> bool {
        let ahead = now.wall >= self.highest;
        self.highest = self.highest.max(now.wall);
        ahead
    }

    /// Rex told of a report as it came, heard at `now`. (What Rex says when it is asked is not
    /// heard here.) Gives a number when what there is of the agent has to be taken down (`seen`):
    /// when a turn began or ended, seen whole or not.
    pub fn heard(&mut self, server: &str, block: &str, rep: &StatusReport, now: Clock) -> Option<u64> {
        let key = key(server, block, &rep.record_id);
        let ahead = self.is_ahead(now);
        let told = rep.told.filter(|t| ahead && (now.wall - t).abs() <= LATE).map(|t| now.at(t));
        let at = rep.at.clone().filter(|at| !at.is_empty());
        let (before, mut look, open, mut others) = self.records.remove(&key).map_or((None, 0, None, vec![]), |r| (Some(r.state), r.look, r.open, r.others));
        let (state, looks) = match (rep.state.as_str(), before, told) {
            // A question and its answer are part of the turn.
            ("working" | "blocked", Some(same @ (State::Working { .. } | State::Busy)), _) => (same, false),
            ("working", Some(State::Resting | State::Done { .. }), Some(began)) => (State::Working { began, start: None }, true),
            ("working" | "blocked", ..) => (State::Busy, true),
            // The same report again.
            ("done", Some(State::Done { turn, at: last, began, heard, start, end }), _) if at.as_ref() == Some(&last) => (State::Done { turn, at: last, began, heard, start, end }, false),
            ("done", Some(State::Working { began, start: Some(start) }), Some(ended)) if began.wall <= ended.wall && now.ran_since(&began) => {
                let turn = Turn { began: began.wall, ended: ended.wall };
                (at.map_or(State::Resting, |at| State::Done { turn, at, began, heard: now, start, end: None }), true)
            }
            ("done", ..) => (State::Resting, true),
            _ => (State::Resting, false),
        };
        if looks {
            self.looks += 1;
            look = self.looks;
            if matches!(state, State::Working { .. }) {
                others = self.records.values().filter_map(|r| r.open.clone()).collect();
            }
        }
        self.records.insert(key, Record { state, look, open, others });
        looks.then_some(look)
    }

    /// Notes what was taken down at `look`, if that is still the last one at the agent.
    pub fn seen(&mut self, server: &str, block: &str, record: &str, look: u64, seen: Seen) {
        let key = key(server, block, record);
        let Some(record) = self.records.get_mut(&key).filter(|r| r.look == look) else { return };
        if let State::Working { start: slot @ None, .. } | State::Done { end: slot @ None, .. } = &mut record.state {
            *slot = Some(seen.clone());
        }
        record.open = Some(seen.clone());
        for (_, other) in self.records.iter_mut().filter(|(k, _)| **k != key) {
            let counts = match &other.state {
                State::Working { start: None, .. } => true,
                State::Working { start: Some(start), .. } | State::Done { start, .. } => start.shares_session(&seen) && !other.others.iter().any(|o| start.shares_session(o)),
                State::Resting | State::Busy => false,
            };
            if counts {
                other.others.push(seen.clone());
            }
        }
    }

    pub fn removed(&mut self, server: &str, block: &str, ids: &[String]) {
        self.records.retain(|(s, b, id), _| s != server || b != block || !ids.contains(id));
    }

    pub fn closed(&mut self, server: &str, block: &str) {
        self.records.retain(|(s, b, _), _| s != server || b != block);
    }

    /// The connection to `server` ended: what happens now goes unheard.
    pub fn lost(&mut self, server: &str) {
        self.records.retain(|(s, ..), _| s != server);
    }

    /// When the turn was heard to end that the report of the time `at` ended, while it is the
    /// record's last one.
    pub fn ended(&self, server: &str, block: &str, record: &str, at: &str) -> Option<Clock> {
        match &self.records.get(&key(server, block, record))?.state {
            State::Done { at: told, heard, .. } if told == at => Some(*heard),
            _ => None,
        }
    }

    /// That turn, when what was taken down of it at its start was still so at its end, by a
    /// process older than it, the clock was not set since, and no other pane had the same session
    /// open since it began: its answers go into the same file.
    pub fn whole(&mut self, server: &str, block: &str, record: &str, at: &str, now: Clock) -> Option<Whole> {
        let ahead = self.is_ahead(now);
        let Record { state, others, .. } = self.records.get(&key(server, block, record))?;
        let State::Done { turn, at: told, began, start, end: Some(end), .. } = state else { return None };
        let shared = others.iter().any(|o| o.shares_session(start));
        let fine = ahead && told == at && start.became(end) && start.is_older_than(began) && now.ran_since(began) && !shared;
        fine.then(|| Whole { turn: *turn, start: start.clone(), end: end.clone() })
    }

    /// Whether everything that is to be taken down of the turns has been.
    #[cfg(test)]
    pub fn settled(&self) -> bool {
        self.records.values().all(|r| !matches!(r.state, State::Working { start: None, .. } | State::Done { end: None, .. }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agents::tests::seen;
    use serde_json::json;

    fn time(s: f64) -> String {
        format!("2026-12-26T10:00:{s:06.3}Z")
    }

    /// Second `s` of the tests on both clocks, the wall clock `set` forward by that much.
    fn clock(s: f64, set: f64) -> Clock {
        Clock { wall: crate::policy::seconds_of(&time(0.0)).unwrap() + s + set, boot: 5000.0 + s }
    }

    fn report(state: &str, s: f64) -> StatusReport {
        StatusReport::from_event(&json!({"id": "", "record": {"state": state, "app": "claude", "updated_at": time(s)}})).unwrap()
    }

    /// The report comes at once, and what there is of the agent is taken down.
    fn say_of(turns: &mut Turns, block: &str, state: &str, s: f64, what: Seen) {
        if let Some(look) = turns.heard("server", block, &report(state, s), clock(s, 0.0)) {
            turns.seen("server", block, "", look, what);
        }
    }

    fn say(turns: &mut Turns, state: &str, s: f64) {
        say_of(turns, "block:1", state, s, seen("a", 500));
    }

    /// An agent at rest since second 0.
    fn resting() -> Turns {
        let mut t = Turns::default();
        say(&mut t, "idle", 0.0);
        t
    }

    fn whole(turns: &mut Turns, s: f64) -> Option<(f64, f64)> {
        let start = clock(0.0, 0.0).wall;
        let of = |t: f64| ((t - start) * 1000.0).round() / 1000.0;
        turns.whole("server", "block:1", "", &time(s), clock(s + 1.0, 0.0)).map(|w| (of(w.turn.began), of(w.turn.ended)))
    }

    #[test]
    fn a_turn_has_a_start_and_an_end_that_were_both_seen() {
        let mut t = Turns::default();
        // The first one's start was before Beacon's. The same report again changes nothing.
        for (state, s) in [("done", 1.0), ("working", 2.5), ("blocked", 3.0), ("working", 4.0), ("done", 9.25), ("done", 9.25)] {
            say(&mut t, state, s);
        }
        assert_eq!((whole(&mut t, 9.25), whole(&mut t, 9.0)), (Some((2.5, 9.25)), None));
        // A later one has no start.
        say(&mut t, "done", 11.0);
        assert_eq!((whole(&mut t, 9.25), whole(&mut t, 11.0)), (None, None));
    }

    #[test]
    fn a_turn_begins_when_an_agent_that_was_seen_at_rest_works() {
        let after = |before: &[&str]| {
            let mut t = Turns::default();
            before.iter().enumerate().for_each(|(n, state)| say(&mut t, state, n as f64));
            say(&mut t, "done", 9.0);
            whole(&mut t, 9.0).is_some()
        };
        for fine in [&["idle", "working"][..], &["done", "working"], &["error", "working", "blocked", "working"], &["working", "done", "working"]] {
            assert!(after(fine), "{fine:?}");
        }
        // It may have been at work for long, also when it asked something meanwhile.
        for bad in [&["working"][..], &["working", "working"], &["blocked"], &["blocked", "working"], &["working", "blocked", "working"], &["idle", "blocked", "working"], &["idle"], &[]] {
            assert!(!after(bad), "{bad:?}");
        }
    }

    #[test]
    fn nothing_is_known_after_a_gap() {
        let after = |then: &dyn Fn(&mut Turns)| {
            let mut t = resting();
            say(&mut t, "working", 1.0);
            then(&mut t);
            say(&mut t, "done", 5.0);
            whole(&mut t, 5.0)
        };
        assert_eq!(after(&|_| {}), Some((1.0, 5.0)));
        assert_eq!(after(&|t| t.lost("another")), Some((1.0, 5.0)));
        assert_eq!(after(&|t| t.lost("server")), None);
        assert_eq!(after(&|t| t.closed("server", "block:1")), None);
        assert_eq!(after(&|t| t.removed("server", "block:1", &[String::new()])), None);
        assert_eq!(after(&|t| say(t, "idle", 2.0)), None);
        assert_eq!(after(&|t| say(t, "error", 2.0)), None);
        // The end of one turn doesn't outlive the start of the next.
        let mut t = resting();
        [("working", 1.0), ("done", 2.0), ("working", 3.0)].into_iter().for_each(|(state, s)| say(&mut t, state, s));
        assert_eq!(whole(&mut t, 2.0), None);
        t.closed("server", "block:1");
        assert!(t.records.is_empty(), "nothing is kept of a closed pane");
    }

    /// Reports of one agent, each with its second and by how much the wall clock is set then, and
    /// the clock a second after the last one, when a phone asks. Whether there is an answer.
    fn with_clock(reports: &[(&str, f64, f64)], asked: f64) -> bool {
        let mut t = Turns::default();
        for (state, s, set) in reports {
            // Rex reads the same clock.
            if let Some(look) = t.heard("server", "block:1", &report(state, s + set), clock(*s, *set)) {
                t.seen("server", "block:1", "", look, seen("a", 500));
            }
        }
        let (_, s, set) = reports[reports.len() - 1];
        t.whole("server", "block:1", "", &time(s + set), clock(s + 1.0, asked)).is_some()
    }

    #[test]
    fn a_turn_during_which_the_clock_was_set_is_none() {
        let after = |began: f64, ended: f64, asked: f64| with_clock(&[("idle", 2.0, 0.0), ("working", 3.0, began), ("done", 5.0, ended)], asked);
        assert!(after(0.0, 0.0, 0.0) && after(0.0, 1.5, 0.75) && after(30.0, 30.0, 30.0));
        assert!(!after(0.0, 2.5, 2.5), "forward");
        assert!(!after(3.0, 0.5, 3.0), "back, and further than the turn is long");
        assert!(!after(0.0, 0.0, -3600.0) && !after(0.0, 0.0, 3600.0), "after its end");
    }

    #[test]
    fn no_turn_counts_until_a_clock_that_was_set_back_is_where_it_was() {
        // The first turn ends at 10. Its answer has that time, and may reach the file later.
        let next = |began: f64| with_clock(&[("idle", 8.0, 0.0), ("working", 9.0, 0.0), ("done", 10.0, 0.0), ("working", began, -2.0), ("done", 15.0, -2.0)], -2.0);
        assert!(!next(11.0) && !next(11.9));
        assert!(next(12.5));
        // Set back a little after the end, or when the phone asks.
        assert!(!with_clock(&[("idle", 8.0, 0.0), ("working", 9.0, 0.0), ("done", 10.0, 0.0)], -1.5));
    }

    #[test]
    fn a_report_that_comes_late_begins_and_ends_nothing() {
        for (began, ended, fine) in [(0.0, 0.0, true), (2.5, 0.0, false), (0.0, 2.5, false)] {
            let mut t = resting();
            for (state, s, late) in [("working", 1.0, began), ("working", 4.0, 0.0), ("done", 5.0, ended)] {
                if let Some(look) = t.heard("server", "block:1", &report(state, s), clock(s + late, 0.0)) {
                    t.seen("server", "block:1", "", look, seen("a", 500));
                }
            }
            assert_eq!(t.whole("server", "block:1", "", &time(5.0), clock(8.0, 0.0)).is_some(), fine, "{began} {ended}");
        }
    }

    #[test]
    fn what_was_seen_at_the_start_has_to_be_there_at_the_end() {
        let turn = |start: Option<Seen>, end: Option<Seen>| {
            let mut t = resting();
            for (state, s, what) in [("working", 1.0, start), ("done", 5.0, end)] {
                let look = t.heard("server", "block:1", &report(state, s), clock(s, 0.0));
                if let (Some(look), Some(what)) = (look, what) {
                    t.seen("server", "block:1", "", look, what);
                }
            }
            whole(&mut t, 5.0).is_some()
        };
        assert!(turn(Some(seen("a", 500)), Some(seen("a", 500))));
        assert!(!turn(Some(seen("a", 500)), Some(seen("b", 500))), "another session");
        assert!(!turn(Some(seen("a", 500)), Some(seen("a", 501))), "another process");
        assert!(!turn(None, Some(seen("a", 500))), "its start was not looked at in time");
        assert!(!turn(Some(seen("a", 500)), None));
        // What was looked up for one turn is not the next one's.
        let mut t = resting();
        let first = t.heard("server", "block:1", &report("working", 1.0), clock(1.0, 0.0)).unwrap();
        t.heard("server", "block:1", &report("idle", 2.0), clock(2.0, 0.0));
        t.heard("server", "block:1", &report("working", 3.0), clock(3.0, 0.0)).unwrap();
        t.seen("server", "block:1", "", first, seen("a", 500));
        assert!(!t.settled());
    }

    #[test]
    fn a_process_that_started_after_its_turn_began_is_another_one() {
        // The same at the start and at the end: it had the id before Beacon first looked.
        let started = |s: f64| {
            let mut what = seen("a", 500);
            what.process.birth.by = clock(s, 0.0).of_births();
            let mut t = resting();
            [("working", 3.0), ("done", 5.0)].into_iter().for_each(|(state, s)| say_of(&mut t, "block:1", state, s, what.clone()));
            whole(&mut t, 5.0).is_some()
        };
        assert!(started(2.9) && !started(3.0) && !started(3.1));
    }

    #[test]
    fn a_turn_that_shared_its_session_with_another_pane_stays_without_an_answer() {
        let turn = |during: &dyn Fn(&mut Turns)| {
            let mut t = resting();
            say(&mut t, "working", 3.0);
            during(&mut t);
            say(&mut t, "done", 6.0);
            whole(&mut t, 6.0).is_some()
        };
        let other = |t: &mut Turns, state: &str, s: f64, id: &str| say_of(t, "block:2", state, s, seen(id, 600));
        let gone = |t: &mut Turns| t.closed("server", "block:2");
        assert!(turn(&|t| other(t, "working", 4.0, "b")), "another session");
        assert!(!turn(&|t| other(t, "working", 4.0, "a")), "though its own start was not seen");
        assert!(!turn(&|t| other(t, "done", 4.0, "a")));
        assert!(!turn(&|t| {
            other(t, "working", 4.0, "a");
            gone(t);
        }));
        assert!(!turn(&|t| {
            other(t, "working", 4.0, "a");
            t.removed("server", "block:2", &[String::new()]);
        }));
        assert!(!turn(&|t| {
            other(t, "working", 4.0, "a");
            other(t, "done", 4.5, "b");
        }));
        // It had the session first, and left before the turn began, or while the turn's own
        // session was still being looked up.
        for before in [true, false] {
            let mut t = resting();
            other(&mut t, "working", 1.0, "a");
            if before {
                gone(&mut t);
            }
            let look = t.heard("server", "block:1", &report("working", 3.0), clock(3.0, 0.0)).unwrap();
            if !before {
                gone(&mut t);
            }
            t.seen("server", "block:1", "", look, seen("a", 500));
            say(&mut t, "done", 6.0);
            assert_eq!(whole(&mut t, 6.0).is_some(), before);
            // The next turn has it for itself.
            [("working", 8.0), ("done", 9.0)].into_iter().for_each(|(state, s)| say(&mut t, state, s));
            assert!(whole(&mut t, 9.0).is_some());
        }
    }
}
