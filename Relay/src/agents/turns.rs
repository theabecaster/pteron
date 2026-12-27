//! When the last turn of each agent began and ended, as Beacon itself saw Rex tell it. An answer
//! is given only for a turn in here: what a session's file holds is tied to the turn by these two
//! times. Kept in memory only, so after a start of Beacon, or a lost connection, nothing is known
//! of the turns before.

use crate::policy::StatusReport;
use std::collections::HashMap;

/// A turn that ended, in seconds since 1970 by this computer's clock.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Turn {
    pub began: f64,
    pub ended: f64,
}

#[derive(Clone, Debug, PartialEq)]
enum State {
    Working { began: f64 },
    Done { turn: Turn, at: String },
}

/// The agents' records by server, pane and id.
#[derive(Default)]
pub struct Turns(HashMap<(String, String), HashMap<String, State>>);

impl Turns {
    /// Rex told of a report as it came. (What Rex says when it is asked is not a turn seen.)
    pub fn heard(&mut self, server: &str, block: &str, rep: &StatusReport) {
        let pane = (server.to_string(), block.to_string());
        let before = self.0.get_mut(&pane).and_then(|records| records.remove(&rep.record_id));
        let next = match (rep.state.as_str(), before, rep.told) {
            // A question and its answer are part of the turn.
            ("working" | "blocked", Some(working @ State::Working { .. }), _) => Some(working),
            ("working" | "blocked", _, Some(began)) => Some(State::Working { began }),
            ("done", Some(State::Working { began }), Some(ended)) => rep.at.clone().filter(|at| !at.is_empty() && began <= ended).map(|at| State::Done { turn: Turn { began, ended }, at }),
            // The same report again. Another one, without a start before it, may be another
            // turn's.
            ("done", Some(State::Done { turn, at }), _) if rep.at.as_ref() == Some(&at) => Some(State::Done { turn, at }),
            _ => None,
        };
        if let Some(next) = next {
            self.0.entry(pane).or_default().insert(rep.record_id.clone(), next);
        } else if self.0.get(&pane).is_some_and(HashMap::is_empty) {
            self.0.remove(&pane);
        }
    }

    pub fn removed(&mut self, server: &str, block: &str, ids: &[String]) {
        if let Some(records) = self.0.get_mut(&(server.to_string(), block.to_string())) {
            records.retain(|id, _| !ids.contains(id));
        }
        self.0.retain(|_, records| !records.is_empty());
    }

    pub fn closed(&mut self, server: &str, block: &str) {
        self.0.remove(&(server.to_string(), block.to_string()));
    }

    /// The connection to `server` ended: what happens now goes unheard.
    pub fn lost(&mut self, server: &str) {
        self.0.retain(|(s, _), _| s != server);
    }

    /// The turn that the report of the time `at` ended, while it is the record's last one.
    pub fn ended(&self, server: &str, block: &str, record: &str, at: &str) -> Option<Turn> {
        match self.0.get(&(server.to_string(), block.to_string()))?.get(record)? {
            State::Done { turn, at: told } if told == at => Some(*turn),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn time(s: f64) -> String {
        format!("2026-12-26T10:00:{s:06.3}Z")
    }

    fn say(turns: &mut Turns, state: &str, s: f64) {
        let rep = StatusReport::from_event(&json!({"id": "", "record": {"state": state, "app": "claude", "updated_at": time(s)}})).unwrap();
        turns.heard("server", "block:1", &rep);
    }

    fn ended(turns: &Turns, s: f64) -> Option<(f64, f64)> {
        let start = crate::policy::seconds_of(&time(0.0)).unwrap();
        turns.ended("server", "block:1", "", &time(s)).map(|t| ((t.began - start) * 1000.0, (t.ended - start) * 1000.0)).map(|(a, b)| (a.round() / 1000.0, b.round() / 1000.0))
    }

    #[test]
    fn a_turn_has_a_start_and_an_end_that_were_both_seen() {
        let mut t = Turns::default();
        say(&mut t, "done", 1.0);
        assert_eq!(ended(&t, 1.0), None, "its start was before Beacon's");
        for (state, s) in [("working", 2.5), ("blocked", 3.0), ("working", 4.0), ("done", 9.25)] {
            say(&mut t, state, s);
        }
        assert_eq!(ended(&t, 9.25), Some((2.5, 9.25)));
        assert_eq!(ended(&t, 9.0), None, "another report");
        // The same report again changes nothing; a later one has no start.
        say(&mut t, "done", 9.25);
        assert_eq!(ended(&t, 9.25), Some((2.5, 9.25)));
        say(&mut t, "done", 11.0);
        assert_eq!((ended(&t, 9.25), ended(&t, 11.0)), (None, None));
    }

    #[test]
    fn nothing_is_known_after_a_gap() {
        let whole = |then: &dyn Fn(&mut Turns)| {
            let mut t = Turns::default();
            say(&mut t, "working", 1.0);
            then(&mut t);
            say(&mut t, "done", 5.0);
            ended(&t, 5.0)
        };
        assert_eq!(whole(&|_| {}), Some((1.0, 5.0)));
        assert_eq!(whole(&|t| t.lost("another")), Some((1.0, 5.0)));
        assert_eq!(whole(&|t| t.lost("server")), None);
        assert_eq!(whole(&|t| t.closed("server", "block:1")), None);
        assert_eq!(whole(&|t| t.removed("server", "block:1", &[String::new()])), None);
        assert_eq!(whole(&|t| say(t, "idle", 2.0)), None);
        assert_eq!(whole(&|t| say(t, "error", 2.0)), None);
        // The end of one turn doesn't outlive the start of the next.
        let mut t = Turns::default();
        [("working", 1.0), ("done", 2.0), ("working", 3.0)].into_iter().for_each(|(state, s)| say(&mut t, state, s));
        assert_eq!(ended(&t, 2.0), None);
        say(&mut t, "idle", 4.0);
        assert!(t.0.is_empty(), "nothing is kept of a quiet agent");
    }
}
