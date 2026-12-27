//! When the last turn of each agent began and ended, as Beacon itself saw Rex tell it, and what it
//! took down of the agent's session at both times (`Seen`). An answer is given only for a turn in
//! here. Kept in memory only, so after a start of Beacon, or a lost connection, nothing is known
//! of the turns before.
//!
//! A turn whose start or end came late, that has nothing taken down at its start before it ended,
//! or during which the clock was set, is no turn here: its times prove nothing.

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

enum State {
    Working { number: u64, told: f64, heard: Clock, start: Option<Seen> },
    Done { number: u64, turn: Turn, at: String, began: Clock, ended: Clock, start: Seen, end: Option<Seen> },
}

type Pane = (String, String);

/// The agents' records by server, pane and id.
#[derive(Default)]
pub struct Turns {
    records: HashMap<Pane, HashMap<String, State>>,
    /// The number of the last turn, so what was looked up for one is not noted for the next.
    last: u64,
}

impl Turns {
    /// Rex told of a report as it came, heard at `now`. (What Rex says when it is asked is not a
    /// turn seen.) Gives the turn's number when a turn began or ended: then what there is of the
    /// agent has to be taken down (`seen`).
    pub fn heard(&mut self, server: &str, block: &str, rep: &StatusReport, now: Clock) -> Option<u64> {
        let pane = (server.to_string(), block.to_string());
        let before = self.records.get_mut(&pane).and_then(|records| records.remove(&rep.record_id));
        let told = rep.told.filter(|t| (now.wall - t).abs() <= LATE);
        let (next, look) = match (rep.state.as_str(), before, told) {
            // A question and its answer are part of the turn.
            ("working" | "blocked", Some(working @ State::Working { .. }), _) => (Some(working), None),
            ("working" | "blocked", _, Some(told)) => {
                self.last += 1;
                (Some(State::Working { number: self.last, told, heard: now, start: None }), Some(self.last))
            }
            ("done", Some(State::Working { number, told: began, heard, start: Some(start) }), Some(ended)) if began <= ended && now.since(&heard).is_some() => {
                let at = rep.at.clone().filter(|at| !at.is_empty());
                let look = at.is_some().then_some(number);
                (at.map(|at| State::Done { number, turn: Turn { began, ended }, at, began: heard, ended: now, start, end: None }), look)
            }
            // The same report again. Another one, without a start before it, may be another
            // turn's.
            ("done", Some(State::Done { number, turn, at, began, ended, start, end }), _) if rep.at.as_ref() == Some(&at) => (Some(State::Done { number, turn, at, began, ended, start, end }), None),
            _ => (None, None),
        };
        if let Some(next) = next {
            self.records.entry(pane).or_default().insert(rep.record_id.clone(), next);
        } else if self.records.get(&pane).is_some_and(HashMap::is_empty) {
            self.records.remove(&pane);
        }
        look
    }

    /// Notes what was taken down for the start or the end of turn `number`, if that is still
    /// where the agent is.
    pub fn seen(&mut self, server: &str, block: &str, record: &str, number: u64, seen: Seen) {
        match self.records.get_mut(&(server.to_string(), block.to_string())).and_then(|records| records.get_mut(record)) {
            Some(State::Working { number: n, start: slot, .. } | State::Done { number: n, end: slot, .. }) if *n == number && slot.is_none() => *slot = Some(seen),
            _ => {}
        }
    }

    pub fn removed(&mut self, server: &str, block: &str, ids: &[String]) {
        if let Some(records) = self.records.get_mut(&(server.to_string(), block.to_string())) {
            records.retain(|id, _| !ids.contains(id));
        }
        self.records.retain(|_, records| !records.is_empty());
    }

    pub fn closed(&mut self, server: &str, block: &str) {
        self.records.remove(&(server.to_string(), block.to_string()));
    }

    /// The connection to `server` ended: what happens now goes unheard.
    pub fn lost(&mut self, server: &str) {
        self.records.retain(|(s, _), _| s != server);
    }

    fn state(&self, server: &str, block: &str, record: &str) -> Option<&State> {
        self.records.get(&(server.to_string(), block.to_string()))?.get(record)
    }

    /// When the turn was heard to end that the report of the time `at` ended, while it is the
    /// record's last one.
    pub fn ended(&self, server: &str, block: &str, record: &str, at: &str) -> Option<Clock> {
        match self.state(server, block, record)? {
            State::Done { at: told, ended, .. } if told == at => Some(*ended),
            _ => None,
        }
    }

    /// That turn, when what was taken down of it at its start was still so at its end, the clock
    /// was not set since, and no other agent has the same session open: its answers go into the
    /// same file.
    pub fn whole(&self, server: &str, block: &str, record: &str, at: &str, now: Clock) -> Option<Whole> {
        let State::Done { turn, at: told, began, start, end: Some(end), .. } = self.state(server, block, record)? else { return None };
        let mut others = self.records.values().flat_map(HashMap::values).filter_map(|state| match state {
            State::Working { start, .. } => start.as_ref(),
            State::Done { start, .. } => Some(start),
        });
        let fine = told == at && start.became(end) && now.since(began).is_some() && !others.any(|other| other.shares_session(start));
        fine.then(|| Whole { turn: *turn, start: start.clone(), end: end.clone() })
    }

    /// Whether everything that is to be taken down has been.
    #[cfg(test)]
    pub fn settled(&self) -> bool {
        self.records.values().flat_map(HashMap::values).all(|s| matches!(s, State::Working { start: Some(_), .. } | State::Done { end: Some(_), .. }))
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
        if let Some(number) = turns.heard("server", block, &report(state, s), clock(s, 0.0)) {
            turns.seen("server", block, "", number, what);
        }
    }

    fn say(turns: &mut Turns, state: &str, s: f64) {
        say_of(turns, "block:1", state, s, seen("a", 500));
    }

    fn whole(turns: &Turns, s: f64) -> Option<(f64, f64)> {
        let start = clock(0.0, 0.0).wall;
        let of = |t: f64| ((t - start) * 1000.0).round() / 1000.0;
        turns.whole("server", "block:1", "", &time(s), clock(s + 1.0, 0.0)).map(|w| (of(w.turn.began), of(w.turn.ended)))
    }

    #[test]
    fn a_turn_has_a_start_and_an_end_that_were_both_seen() {
        let mut t = Turns::default();
        say(&mut t, "done", 1.0);
        assert_eq!(whole(&t, 1.0), None, "its start was before Beacon's");
        for (state, s) in [("working", 2.5), ("blocked", 3.0), ("working", 4.0), ("done", 9.25)] {
            say(&mut t, state, s);
        }
        assert_eq!(whole(&t, 9.25), Some((2.5, 9.25)));
        assert_eq!(whole(&t, 9.0), None, "another report");
        // The same report again changes nothing; a later one has no start.
        say(&mut t, "done", 9.25);
        assert_eq!(whole(&t, 9.25), Some((2.5, 9.25)));
        say(&mut t, "done", 11.0);
        assert_eq!((whole(&t, 9.25), whole(&t, 11.0)), (None, None));
    }

    #[test]
    fn nothing_is_known_after_a_gap() {
        let after = |then: &dyn Fn(&mut Turns)| {
            let mut t = Turns::default();
            say(&mut t, "working", 1.0);
            then(&mut t);
            say(&mut t, "done", 5.0);
            whole(&t, 5.0)
        };
        assert_eq!(after(&|_| {}), Some((1.0, 5.0)));
        assert_eq!(after(&|t| t.lost("another")), Some((1.0, 5.0)));
        assert_eq!(after(&|t| t.lost("server")), None);
        assert_eq!(after(&|t| t.closed("server", "block:1")), None);
        assert_eq!(after(&|t| t.removed("server", "block:1", &[String::new()])), None);
        assert_eq!(after(&|t| say(t, "idle", 2.0)), None);
        assert_eq!(after(&|t| say(t, "error", 2.0)), None);
        // The end of one turn doesn't outlive the start of the next.
        let mut t = Turns::default();
        [("working", 1.0), ("done", 2.0), ("working", 3.0)].into_iter().for_each(|(state, s)| say(&mut t, state, s));
        assert_eq!(whole(&t, 2.0), None);
        say(&mut t, "idle", 4.0);
        assert!(t.records.is_empty(), "nothing is kept of a quiet agent");
    }

    #[test]
    fn a_turn_during_which_the_clock_was_set_is_none() {
        // Heard at 3 and at 5, and asked about at 6, each with the wall clock set by so much.
        let after = |began: f64, ended: f64, asked: f64| {
            let mut t = Turns::default();
            for (state, s, set) in [("working", 3.0, began), ("done", 5.0, ended)] {
                // Rex reads the same clock.
                if let Some(number) = t.heard("server", "block:1", &report(state, s + set), clock(s, set)) {
                    t.seen("server", "block:1", "", number, seen("a", 500));
                }
            }
            t.whole("server", "block:1", "", &time(5.0 + ended), clock(6.0, asked)).is_some()
        };
        assert!(after(0.0, 0.0, 0.0) && after(0.0, 1.5, 0.5) && after(30.0, 30.0, 30.0));
        assert!(!after(0.0, 2.5, 2.5), "forward");
        assert!(!after(3.0, 0.5, 0.5), "back, and the end is still after the start");
        assert!(!after(0.0, 0.0, -3600.0) && !after(0.0, 0.0, 3600.0), "after its end");
    }

    #[test]
    fn a_report_that_comes_late_begins_and_ends_nothing() {
        for (began, ended, fine) in [(0.0, 0.0, true), (2.5, 0.0, false), (0.0, 2.5, false)] {
            let mut t = Turns::default();
            for (state, s, late) in [("working", 1.0, began), ("done", 5.0, ended)] {
                if let Some(number) = t.heard("server", "block:1", &report(state, s), clock(s + late, 0.0)) {
                    t.seen("server", "block:1", "", number, seen("a", 500));
                }
            }
            assert_eq!(whole(&t, 5.0).is_some(), fine, "{began} {ended}");
        }
    }

    #[test]
    fn what_was_seen_at_the_start_has_to_be_there_at_the_end() {
        let turn = |start: Option<Seen>, end: Option<Seen>| {
            let mut t = Turns::default();
            for (state, s, what) in [("working", 1.0, start), ("done", 5.0, end)] {
                let number = t.heard("server", "block:1", &report(state, s), clock(s, 0.0));
                if let (Some(number), Some(what)) = (number, what) {
                    t.seen("server", "block:1", "", number, what);
                }
            }
            whole(&t, 5.0).is_some()
        };
        assert!(turn(Some(seen("a", 500)), Some(seen("a", 500))));
        assert!(!turn(Some(seen("a", 500)), Some(seen("b", 500))), "another session");
        assert!(!turn(Some(seen("a", 500)), Some(seen("a", 501))), "another process");
        assert!(!turn(None, Some(seen("a", 500))), "its start was not looked at in time");
        assert!(!turn(Some(seen("a", 500)), None));
        // What was looked up for one turn is not the next one's.
        let mut t = Turns::default();
        let first = t.heard("server", "block:1", &report("working", 1.0), clock(1.0, 0.0)).unwrap();
        t.heard("server", "block:1", &report("idle", 2.0), clock(2.0, 0.0));
        t.heard("server", "block:1", &report("working", 3.0), clock(3.0, 0.0)).unwrap();
        t.seen("server", "block:1", "", first, seen("a", 500));
        assert!(!t.settled());
    }

    #[test]
    fn two_agents_with_one_session_open_have_no_answer() {
        let mut t = Turns::default();
        say_of(&mut t, "block:2", "working", 0.5, seen("a", 600));
        say(&mut t, "working", 1.0);
        say(&mut t, "done", 5.0);
        assert_eq!(whole(&t, 5.0), None);
        // The other one has another session now.
        say_of(&mut t, "block:2", "idle", 6.0, seen("a", 600));
        say_of(&mut t, "block:2", "working", 7.0, seen("b", 600));
        assert_eq!(whole(&t, 5.0), Some((1.0, 5.0)));
    }
}
