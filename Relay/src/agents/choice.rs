//! The requests an agent waits with, as a phone that was allowed (`grants::CHOICES`) sees and
//! answers them: a permission with the agent's own decisions, or questions with their options.
//!
//! Every request comes from a source that names it itself and takes an answer for it alone
//! (codex.rs, asks.rs). Nothing here is typed into a pane. A request gets an id made up here,
//! which is good for one answer: it is used up before the answer leaves, so a second tap, an old
//! notification and another phone find nothing. The ids end with Beacon.
//!
//! What a phone is shown is the agent's text and so untrusted: `plain` makes everything visible
//! that would hide or reorder it. What can't be shown whole can't be allowed (`Choice::whole`).
//! The texts stay in memory, and none of them, nor an answer, is ever logged.

use super::explain::{self, Summary};
use crate::desk::mono;
use crate::policy::StatusReport;
use crate::push::{columns, WHOLE_COLUMNS, WHOLE_LINES, WHOLE_WORD};
use crate::util::Json;
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use tokio::sync::{mpsc, oneshot};

/// The most bytes of all the texts of one request. What is longer is cut and not whole.
const TEXT: usize = 48 * 1024;
/// The most requests that are open at once.
const OPEN: usize = 64;
/// The most answers remembered, to give a repeated `action_id` its first result.
const GIVEN: usize = 256;
/// How much older than a request the report about it may be, in seconds.
const EARLY: f64 = 2.0;
/// How long after a request that was left to its agent's own dialog the report of that may come, in
/// seconds: a later one is of something else.
const LATE: f64 = 10.0;
/// The most bytes of an answer's JSON, and of one text in it.
const ANSWER: usize = 32 * 1024;
const OTHER_TEXT: usize = 8 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Allow,
    AllowAlways,
    Deny,
}

impl Role {
    fn name(self) -> &'static str {
        match self {
            Role::Allow => "allow",
            Role::AllowAlways => "allow_always",
            Role::Deny => "deny",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Question {
    pub header: String,
    pub text: String,
    pub multiple: bool,
    /// Another text than the options is taken.
    pub other: bool,
    /// Label and description.
    pub options: Vec<(String, String)>,
}

/// One request, with the texts as the agent gave them.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Choice {
    /// The agent's name in its status record.
    pub agent: String,
    pub title: String,
    /// Of a permission: Beacon's own line, and what it recognized.
    pub summary: Option<Summary>,
    /// What it is about: a name of the wire format, and the text.
    pub details: Vec<(&'static str, String)>,
    /// Nothing is left out.
    pub whole: bool,
    /// Of a permission.
    pub decisions: Vec<(String, Role)>,
    /// Of a question. One of the two lists is empty.
    pub questions: Vec<Question>,
}

/// What a phone chose, by place in the choice's own lists.
#[derive(Clone, Debug, PartialEq)]
pub enum Given {
    Decision(usize),
    /// For each question in order: the options, and another text.
    Answers(Vec<(Vec<usize>, Option<String>)>),
}

/// What became of an answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// The agent was given it.
    Sent,
    /// The request was over. Nothing was sent.
    Ended,
    /// It left, and nobody said what came of it.
    Unsure,
}

impl Outcome {
    pub fn name(self) -> &'static str {
        match self {
            Outcome::Sent => "sent",
            Outcome::Ended => "ended",
            Outcome::Unsure => "unsure",
        }
    }
}

/// `text` with every character visible that hides, or turns the order of what is around it.
pub fn plain(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.replace("\r\n", "\n").chars() {
        match c {
            '\n' | '\t' => out.push(c),
            '\0'..='\u{1f}' => out.push(char::from_u32(0x2400 + c as u32).unwrap_or('\u{fffd}')),
            '\u{7f}' => out.push('\u{2421}'),
            _ if hides(c) => out.push_str(&format!("‹U+{:04X}›", c as u32)),
            _ => out.push(c),
        }
    }
    out
}

/// Whether a person can tell these options apart. An agent is told by its label what was chosen.
pub fn differ(options: &[(String, String)]) -> bool {
    let mut labels: Vec<String> = options.iter().map(|(label, _)| plain(label).trim().to_string()).collect();
    labels.sort_unstable();
    labels.windows(2).all(|two| two[0] != two[1])
}

/// Whether a line has a wide gap. Of a change the blanks between the mark and the text are the code's
/// own form, so they count only from 32 on, the mark's own blank with them: with spaces the text then
/// still begins on the first line that a notification shows of it. A tab is one blank.
fn is_spread(line: &str, changes: bool) -> bool {
    let gap = |text: &str, most: usize| text.split(|c: char| c != ' ' && c != '\t').any(|run| run.len() >= most);
    let text = if changes { line.get(1..).unwrap_or("").trim_start() } else { line };
    gap(text, explain::BLANKS) || gap(line, 4 * explain::BLANKS)
}

/// Controls, marks of direction, characters without a width and other blanks than the space.
fn hides(c: char) -> bool {
    matches!(c, '\u{80}'..='\u{a0}' | '\u{ad}' | '\u{34f}' | '\u{61c}' | '\u{115f}' | '\u{1160}' | '\u{1680}' | '\u{17b4}' | '\u{17b5}' | '\u{180b}'..='\u{180f}'
        | '\u{2000}'..='\u{200f}' | '\u{2028}'..='\u{202f}' | '\u{205f}'..='\u{206f}' | '\u{2800}' | '\u{3000}' | '\u{3164}' | '\u{feff}' | '\u{ffa0}' | '\u{fff0}'..='\u{fffb}'
        | '\u{1d173}'..='\u{1d17a}' | '\u{e0000}'..='\u{e0fff}')
}

/// The first `most` bytes of `text` at most, and whether that is all of it.
fn cut(text: &str, most: usize) -> (&str, bool) {
    let end = (0..=most.min(text.len())).rev().find(|i| text.is_char_boundary(*i)).unwrap_or(0);
    (&text[..end], end == text.len())
}

impl Choice {
    /// The same with its texts plain and within the limit. What is cut is no longer whole. The
    /// labels go first and the longest detail last, so that a long command leaves the rest readable.
    fn shown(mut self) -> Choice {
        let (mut left, mut whole) = (TEXT, self.whole);
        let mut fit = |t: &mut String| {
            let all = plain(t);
            let (part, fits) = cut(&all, left);
            (left, whole) = (left - part.len(), whole && fits);
            *t = part.into();
        };
        fit(&mut self.title);
        self.decisions.iter_mut().for_each(|(label, _)| fit(label));
        let mut details: Vec<&mut String> = self.details.iter_mut().map(|(_, t)| t).collect();
        details.sort_by_key(|t| t.len());
        details.into_iter().for_each(&mut fit);
        for q in &mut self.questions {
            fit(&mut q.header);
            fit(&mut q.text);
            for (label, description) in &mut q.options {
                fit(label);
                fit(description);
            }
        }
        if let Some(s) = &mut self.summary {
            s.text = plain(&s.text);
            s.findings.iter_mut().for_each(|f| f.text = plain(&f.text));
        }
        self.whole = whole;
        self
    }

    /// The roles a phone is offered: nothing is allowed that it can't be shown whole.
    fn offers(&self, role: Role) -> bool {
        self.whole || role == Role::Deny
    }

    fn json(&self, id: &str, at: &Place, asked_at: i64, home: &str) -> Value {
        let decisions: Vec<Value> = (self.decisions.iter().enumerate())
            .filter(|(_, (_, role))| self.offers(*role))
            .map(|(n, (label, role))| json!({"id": format!("d{n}"), "label": label, "role": role.name()}))
            .collect();
        let questions: Vec<Value> = (self.questions.iter().enumerate())
            .map(|(n, q)| {
                let options: Vec<Value> = q.options.iter().enumerate().map(|(n, (label, text))| json!({"id": format!("o{n}"), "label": label, "description": text})).collect();
                json!({"id": format!("q{n}"), "header": q.header, "text": q.text, "multiple": q.multiple, "other": q.other, "options": options})
            })
            .collect();
        let details: Vec<Value> = self.details.iter().map(|(name, text)| json!({"name": name, "text": text})).collect();
        let mut made = json!({
            "id": id, "agent": self.agent, "session": at.session, "block": at.block,
            "kind": if self.questions.is_empty() { "permission" } else { "question" },
            "title": self.title, "details": details, "whole": self.whole, "decisions": decisions, "questions": questions,
            "asked_at": crate::util::iso8601(asked_at),
        });
        if let Some(s) = &self.summary {
            let findings: Vec<Value> = s.findings.iter().map(|f| json!({"name": f.name, "text": f.text})).collect();
            made["summary"] = json!({"text": s.text, "findings": findings});
            if let Some(notice) = self.notice(home) {
                made["notice"] = json!(notice);
            }
        }
        made
    }

    /// What a notification that doesn't show it says of a permission.
    pub fn kind(&self) -> Option<&'static str> {
        self.summary.as_ref().map(|s| s.kind.wants())
    }

    /// What a notification with Allow and Deny says: Beacon's line, then every part of the request.
    /// What the agent says of it is only in the app. None: it doesn't hold all of that in a form that
    /// can be judged at a glance, or something was found that is allowed in the app only. Nor of a tool
    /// that the line doesn't name: another tool's request could read the same.
    pub fn notice(&self, home: &str) -> Option<String> {
        let summary = self.summary.as_ref()?;
        let count = |role: Role| self.decisions.iter().filter(|(_, r)| *r == role).count();
        if !self.whole || !self.questions.is_empty() || (count(Role::Allow), count(Role::Deny)) != (1, 1) || summary.findings.iter().any(|f| f.sheet) || summary.text == explain::NAMELESS {
            return None;
        }
        let (mut lines, mut last) = (vec![summary.text.clone()], vec![]);
        for (name, text) in self.details.iter().filter(|(name, _)| *name != "reason") {
            // A line that only looks like one of ours, and words that are pushed out of sight.
            let changes = *name == "change";
            if (!changes && text.contains(['\n', '\t'])) || text.split('\n').any(|l| is_spread(l, changes)) {
                return None;
            }
            match *name {
                "folder" => last.insert(0, format!("In {}", explain::tilde(text, home))),
                "input" => last.push(text.clone()),
                _ => lines.push(text.clone()),
            }
        }
        (lines.len() > 1 || !last.is_empty()).then_some(())?;
        lines.append(&mut last);
        let text = lines.join("\n");
        let wide = |t: &str| t.chars().map(columns).sum::<Option<usize>>();
        let fits = wide(&text)? <= WHOLE_COLUMNS && text.split([' ', '\n', '/', '-']).all(|word| wide(word).is_some_and(|w| w <= WHOLE_WORD));
        (fits && text.split('\n').count() <= WHOLE_LINES).then_some(text)
    }

    /// What `answer`, the JSON a phone signed, chooses here. None: it doesn't fit this request.
    fn given(&self, answer: &str) -> Option<Given> {
        let v: Value = serde_json::from_str(answer).ok().filter(|_| answer.len() <= ANSWER)?;
        let place = |id: &str, mark: char| id.strip_prefix(mark).and_then(|n| n.parse::<usize>().ok()).filter(|n| id == format!("{mark}{n}"));
        let object = v.as_object().filter(|o| o.len() == 1)?;
        if let Some(d) = object.get("decision") {
            let n = place(d.as_str()?, 'd')?;
            return self.decisions.get(n).filter(|(_, role)| self.offers(*role)).map(|_| Given::Decision(n));
        }
        let answers = object.get("answers")?.as_array()?;
        if answers.len() != self.questions.len() || answers.is_empty() || !self.whole {
            return None;
        }
        let mut all: Vec<Option<(Vec<usize>, Option<String>)>> = vec![None; answers.len()];
        for a in answers {
            let n = place(a.str("question")?, 'q')?;
            let q = self.questions.get(n)?;
            let mut options = a.get("options")?.as_array()?.iter().map(|o| place(o.as_str()?, 'o').filter(|o| *o < q.options.len())).collect::<Option<Vec<_>>>()?;
            let chosen = options.len();
            options.sort_unstable();
            options.dedup();
            let text = match a.get("text") {
                None | Some(Value::Null) => None,
                Some(t) => Some(t.as_str().map(str::trim).filter(|t| q.other && !t.is_empty() && t.len() <= OTHER_TEXT)?.to_string()),
            };
            let picks = options.len() + usize::from(text.is_some());
            if options.len() != chosen || picks == 0 || (picks > 1 && !q.multiple) || all[n].is_some() {
                return None;
            }
            all[n] = Some((options, text));
        }
        all.into_iter().collect::<Option<_>>().map(Given::Answers)
    }
}

/// Where a request is open. `session` is where the pane was then.
#[derive(Clone, Debug, PartialEq)]
pub struct Place {
    /// The Rex server's key.
    pub server: String,
    pub session: String,
    pub block: String,
    /// The status record of the agent that asks.
    pub record: String,
}

impl Place {
    fn is_in(&self, server: &str, block: &str) -> bool {
        (self.server.as_str(), self.block.as_str()) == (server, block)
    }
}

/// An answer on its way to the source of its request.
pub struct Told {
    pub id: String,
    /// Where the pane is now.
    pub session: String,
    pub given: Given,
    pub back: oneshot::Sender<Outcome>,
}

/// What the agent's record has to go on saying while a request is open.
#[derive(Clone, Debug, PartialEq)]
pub enum Tie {
    /// `blocked`, whenever it was reported.
    Blocked,
    /// `blocked`, by one report, known by its time: None until that comes. The other is when the
    /// request came (both in seconds since 1970), and its report may be up to `EARLY` older. An
    /// older one may as well be of the request before, so a newer one still takes its place.
    Report(Option<f64>, f64),
    /// `working`: the agent waits for its hook before it shows anything.
    Working,
}

struct Open {
    id: String,
    choice: Choice,
    place: Place,
    tie: Tie,
    /// When it was asked, in seconds since 1970, and when it came here (`mono`).
    asked: i64,
    since: f64,
    to: mpsc::UnboundedSender<Told>,
}

struct Action {
    device: String,
    id: String,
    /// The request and the answer it was for.
    of: (String, String),
    /// None while it is on its way.
    outcome: Option<Outcome>,
}

/// Why an answer was not taken. Nothing was sent, and the id stays good.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Not {
    Fits,
    /// The same action is on its way.
    Now,
}

/// A request that was given an answer, until it is known what came of that. The agent may go on
/// saying that it waits, and its source may tell of the request again: it is offered once.
struct Away {
    id: String,
    place: Place,
    /// Nobody said what came of it. Then only the agent's own next word ends this.
    unsure: bool,
    /// The agent went on meanwhile.
    over: bool,
}

/// A pane whose agent is being asked what it waits with.
struct Asking {
    number: u64,
    server: String,
    block: String,
    /// The status record it is about, once that is known.
    record: Option<String>,
}

/// A request that is left to its agent's own dialog, since no notification can show all of it.
struct Left {
    server: String,
    block: String,
    /// From when on that dialog may come, in seconds since 1970.
    from: f64,
    /// The report that it is there, once that came: the status record, and what it says.
    report: Option<(String, String)>,
}

impl Left {
    fn is_in(&self, server: &str, block: &str) -> bool {
        (self.server.as_str(), self.block.as_str()) == (server, block)
    }
}

impl Open {
    fn is_hooks(&self) -> bool {
        !matches!(self.tie, Tie::Blocked)
    }
}

impl Asking {
    fn is_about(&self, server: &str, block: &str, is: impl Fn(&str) -> bool) -> bool {
        (self.server.as_str(), self.block.as_str()) == (server, block) && self.record.as_deref().is_none_or(is)
    }
}

#[derive(Default)]
struct State {
    open: Vec<Open>,
    away: Vec<Away>,
    asking: Vec<Asking>,
    count: u64,
    /// The newest hook of each agent whose request was noted: how many had come to Beacon by then.
    newest: Vec<(Place, u64)>,
    left: Vec<Left>,
}

impl State {
    /// Ends the requests that are `over`, and the looks at the panes that are.
    fn end(&mut self, over: impl Fn(&mut Open) -> bool, away: impl Fn(&Place) -> bool, asking: impl Fn(&Asking) -> bool) {
        self.open.retain_mut(|o| !over(o));
        self.away.iter_mut().filter(|a| away(&a.place)).for_each(|a| a.over = true);
        self.away.retain(|a| !(a.over && a.unsure));
        self.asking.retain(|a| !asking(a));
    }
}

/// One look at what the agent in a pane waits with. It ends when the agent goes on or its pane is
/// gone: what was found by then is of the past, and is not noted.
pub struct Look {
    all: Arc<Choices>,
    number: u64,
}

impl Look {
    /// The status record that is asked about. Until then the word of any in the pane ends this.
    pub fn is_about(&self, record: &str) {
        if let Some(a) = self.all.state.lock().unwrap().asking.iter_mut().find(|a| a.number == self.number) {
            a.record = Some(record.into());
        }
    }
}

impl Drop for Look {
    fn drop(&mut self) {
        self.all.state.lock().unwrap().asking.retain(|a| a.number != self.number);
    }
}

/// The requests that are open now, and the answers that were given.
#[derive(Default)]
pub struct Choices {
    state: Mutex<State>,
    given: Mutex<VecDeque<Action>>,
    /// Held while an agent is asked what it waits with.
    pub looking: tokio::sync::Mutex<()>,
}

impl Choices {
    /// Notes a request, whose answer goes to `to`. `look`: it was found by that, which has to go on
    /// still. None: it doesn't, or there are too many. While nothing else holds that sender, its
    /// receiver ends with the request.
    pub fn add(&self, look: Option<&Look>, choice: Choice, place: Place, tie: Tie, asked: i64, to: mpsc::UnboundedSender<Told>) -> Option<String> {
        let mut id = [0u8; 8];
        ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut id).ok()?;
        let id: String = id.iter().map(|b| format!("{b:02x}")).collect();
        let choice = choice.shown();
        let mut state = self.state.lock().unwrap();
        if state.open.len() >= OPEN || look.is_some_and(|l| !state.asking.iter().any(|a| a.number == l.number)) {
            return None;
        }
        state.open.push(Open { id: id.clone(), choice, place, tie, asked, since: mono(), to });
        Some(id)
    }

    /// Begins to ask the agent in a pane what it waits with. None: an answer to it is on its way, or
    /// left and nobody knows what came of it, so the same request could be found again.
    pub fn look(self: &Arc<Self>, server: &str, block: &str) -> Option<Look> {
        let mut state = self.state.lock().unwrap();
        if state.away.iter().any(|a| a.place.is_in(server, block)) {
            return None;
        }
        state.count += 1;
        let number = state.count;
        state.asking.push(Asking { number, server: server.into(), block: block.into(), record: None });
        Some(Look { all: self.clone(), number })
    }

    pub fn ended(&self, id: &str) {
        self.state.lock().unwrap().end(|o| o.id == id, |_| false, |_| false);
    }

    pub fn end_all(&self) {
        self.state.lock().unwrap().end(|_| true, |_| false, |_| true);
    }

    /// No phone may have the requests of hooks any more.
    pub fn end_hooks(&self) {
        self.state.lock().unwrap().end(|o| o.is_hooks(), |_| false, |_| false);
    }

    /// Whether a hook brought this request.
    pub fn is_hooks(&self, id: &str) -> bool {
        self.state.lock().unwrap().open.iter().any(|o| o.id == id && o.is_hooks())
    }

    /// Whether the hook that came to Beacon as the `number`th is its agent's newest. Then it stays so
    /// until another one comes: whose hook it is takes its time to find out, so one that came earlier
    /// may be here later.
    pub fn is_newest(&self, place: &Place, number: u64) -> bool {
        let newest = &mut self.state.lock().unwrap().newest;
        match newest.iter_mut().find(|(p, _)| p.is_in(&place.server, &place.block) && p.record == place.record) {
            Some((_, known)) if *known > number => return false,
            Some((_, known)) => *known = number,
            None => newest.push((place.clone(), number)),
        }
        true
    }

    /// The connection to that server ended: what its agents did since is not known.
    pub fn lost(&self, server: &str) {
        let mut state = self.state.lock().unwrap();
        state.newest.retain(|(p, _)| p.server != server);
        state.left.retain(|l| l.server != server);
        state.end(|o| o.place.server == server, |p| p.server == server, |a| a.server == server);
    }

    /// The pane closed.
    pub fn closed(&self, server: &str, block: &str) {
        let mut state = self.state.lock().unwrap();
        state.newest.retain(|(p, _)| !p.is_in(server, block));
        state.left.retain(|l| !l.is_in(server, block));
        state.end(|o| o.place.is_in(server, block), |p| p.is_in(server, block), |a| (a.server.as_str(), a.block.as_str()) == (server, block));
    }

    /// These records of the pane are gone, or their agents ask something new.
    pub fn removed(&self, server: &str, block: &str, records: &[String]) {
        let is = |p: &Place| p.is_in(server, block) && records.contains(&p.record);
        let mut state = self.state.lock().unwrap();
        state.left.retain(|l| !l.is_in(server, block) || l.report.as_ref().is_none_or(|(r, _)| !records.contains(r)));
        state.end(|o| is(&o.place), is, |a| a.is_about(server, block, |r| records.iter().any(|gone| gone == r)));
    }

    /// The agent of a record reported a state: a request it no longer waits with is over.
    pub fn heard(&self, server: &str, block: &str, record: &str, state: &str, told: Option<f64>) {
        let is = |p: &Place| p.is_in(server, block) && p.record == record;
        let over = |o: &mut Open| {
            if !is(&o.place) {
                return false;
            }
            match &mut o.tie {
                Tie::Blocked => state != "blocked",
                Tie::Working => state != "working",
                Tie::Report(Some(known), came) if state != "blocked" || (told != Some(*known) && *known >= *came) => true,
                Tie::Report(known, came) => {
                    *known = told.filter(|t| state == "blocked" && *t >= *came - EARLY).or(*known);
                    false
                }
            }
        };
        let went_on = state != "blocked";
        self.state.lock().unwrap().end(over, |p| went_on && is(p), |a| went_on && a.is_about(server, block, |r| r == record));
    }

    /// Notes that a request which came at `came` is left to the dialog of the agent in that pane.
    pub fn leave(&self, server: &str, block: &str, came: f64) {
        let left = &mut self.state.lock().unwrap().left;
        if left.len() >= OPEN {
            left.remove(0);
        }
        left.push(Left { server: server.into(), block: block.into(), from: came - EARLY, report: None });
    }

    /// A record in a pane reported something. `is_its`: the agent whose requests are left did.
    /// The same words again are the same wait, as for `PushPolicy`. A dialog goes with any other report of
    /// its record. Of several requests the agent asks one after the other, so the next dialog may come from
    /// then on.
    pub fn heard_left(&self, server: &str, block: &str, rep: &StatusReport, is_its: bool) {
        let (record, state) = (rep.record_id.as_str(), rep.state.as_str());
        let left = &mut self.state.lock().unwrap().left;
        let is_it = |l: &Left| state == "blocked" && l.report.as_ref().is_some_and(|(_, words)| words == rep.words());
        let count = left.len();
        left.retain(|l| !l.is_in(server, block) || l.report.as_ref().is_none_or(|(r, _)| r != record) || is_it(l));
        let one_ended = left.len() < count;
        let mut here: Vec<&mut Left> = left.iter_mut().filter(|l| l.is_in(server, block)).collect();
        let (Some(told), true) = (rep.told, is_its) else { return };
        if one_ended {
            here.iter_mut().filter(|l| l.report.is_none()).for_each(|l| l.from = l.from.max(told - EARLY));
        }
        if state == "blocked" && here.iter().all(|l| l.report.is_none()) {
            if let Some(l) = here.into_iter().find(|l| (l.from..=l.from + EARLY + LATE).contains(&told)) {
                l.report = Some((record.into(), rep.words().into()));
            }
        } else if !["blocked", "working"].contains(&state) {
            left.retain(|l| !l.is_in(server, block));
        }
    }

    /// Whether what the agent of that record waits with now is a request that was left to its dialog.
    pub fn is_left(&self, server: &str, block: &str, record: &str) -> bool {
        self.state.lock().unwrap().left.iter().any(|l| l.is_in(server, block) && l.report.as_ref().is_some_and(|(r, _)| r == record))
    }

    /// Whether the request is still open and still has no report of its own.
    pub fn unreported(&self, id: &str) -> bool {
        self.state.lock().unwrap().open.iter().any(|o| o.id == id && matches!(o.tie, Tie::Report(None, _)))
    }

    /// The ids of a pane's open requests, the oldest first.
    pub fn of_pane(&self, server: &str, block: &str) -> Vec<String> {
        self.of(|o| o.place.is_in(server, block))
    }

    /// Whether the request is open, and the only one in its pane.
    pub fn is_alone(&self, id: &str) -> bool {
        let state = self.state.lock().unwrap();
        let place = state.open.iter().find(|o| o.id == id).map(|o| &o.place);
        place.is_some_and(|p| state.open.iter().filter(|o| o.place.is_in(&p.server, &p.block)).count() == 1)
    }

    /// Those of them that the agent `agent` with that status record asks.
    pub fn of_agent(&self, server: &str, block: &str, record: &str, agent: &str) -> Vec<String> {
        self.of(|o| o.place.is_in(server, block) && (o.place.record.as_str(), o.choice.agent.as_str()) == (record, agent))
    }

    fn of(&self, is: impl Fn(&Open) -> bool) -> Vec<String> {
        let state = self.state.lock().unwrap();
        let mut found: Vec<&Open> = state.open.iter().filter(|o| is(o)).collect();
        found.sort_by(|a, b| (a.asked, a.since).partial_cmp(&(b.asked, b.since)).unwrap_or(std::cmp::Ordering::Equal));
        found.into_iter().map(|o| o.id.clone()).collect()
    }

    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.state.lock().unwrap().open.len()
    }

    pub fn choice(&self, id: &str) -> Option<Choice> {
        self.state.lock().unwrap().open.iter().find(|o| o.id == id).map(|o| o.choice.clone())
    }

    /// The request as a phone gets it, when it is of that server. `session` is the pane's now.
    /// `home`: the user's home folder.
    pub fn json(&self, server: &str, id: &str, session: impl Fn(&str) -> Option<String>, home: &str) -> Option<Value> {
        let state = self.state.lock().unwrap();
        let o = state.open.iter().find(|o| o.id == id && o.place.server == server)?;
        let place = Place { session: session(&o.place.block).unwrap_or_else(|| o.place.session.clone()), ..o.place.clone() };
        Some(o.choice.json(id, &place, o.asked, home))
    }

    /// Gives the request `id` the answer of a phone. The id is used up before it leaves, and the
    /// same `action` of that phone again brings the first result and sends nothing. `session` is
    /// where the pane is now.
    pub async fn answer(self: &Arc<Self>, server: &str, device: &str, id: &str, action: &str, answer: &str, session: impl Fn(&str) -> Option<String>) -> Result<Outcome, Not> {
        let of = (id.to_string(), crate::util::sha256_hex(answer.as_bytes()));
        let waiting = {
            let mut given = self.given.lock().unwrap();
            if let Some(a) = given.iter().find(|a| (a.device.as_str(), a.id.as_str()) == (device, action)) {
                return if a.of == of { a.outcome.ok_or(Not::Now) } else { Err(Not::Fits) };
            }
            let taken = {
                let mut state = self.state.lock().unwrap();
                match state.open.iter().position(|o| o.id == id && o.place.server == server) {
                    None => None,
                    Some(n) => {
                        let what = state.open[n].choice.given(answer).ok_or(Not::Fits)?;
                        let open = state.open.remove(n);
                        if state.away.len() >= OPEN {
                            state.away.remove(0);
                        }
                        state.away.push(Away { id: id.into(), place: open.place.clone(), unsure: false, over: false });
                        Some((open, what))
                    }
                }
            };
            if given.len() >= GIVEN {
                given.pop_front();
            }
            given.push_back(Action { device: device.into(), id: action.into(), of, outcome: taken.is_none().then_some(Outcome::Ended) });
            let Some((open, what)) = taken else { return Ok(Outcome::Ended) };
            let (back, outcome) = oneshot::channel();
            let session = session(&open.place.block).unwrap_or(open.place.session);
            let left = open.to.send(Told { id: id.into(), session, given: what, back }).is_ok();
            (left, outcome)
        };
        // Its own task: the answer is on its way, whether or not the phone still waits.
        let (me, id, device, action) = (self.clone(), id.to_string(), device.to_string(), action.to_string());
        let done = tokio::spawn(async move {
            let (left, outcome) = waiting;
            // A source that went before it took the answer sent nothing.
            let outcome = if left { outcome.await.unwrap_or(Outcome::Ended) } else { Outcome::Ended };
            {
                let mut state = me.state.lock().unwrap();
                state.away.iter_mut().filter(|a| a.id == id).for_each(|a| a.unsure = outcome == Outcome::Unsure);
                state.away.retain(|a| a.id != id || (a.unsure && !a.over));
            }
            if let Some(a) = me.given.lock().unwrap().iter_mut().find(|a| (a.device.as_str(), a.id.as_str()) == (device.as_str(), action.as_str())) {
                a.outcome = Some(outcome);
            }
            outcome
        });
        Ok(done.await.unwrap_or(Outcome::Unsure))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn permission(text: &str) -> Choice {
        let decisions = [("Allow Once", Role::Allow), ("Always", Role::AllowAlways), ("Deny", Role::Deny)].map(|(l, r)| (l.to_string(), r)).to_vec();
        Choice { agent: "codex".into(), title: "Run a command?".into(), details: vec![("command", text.into())], whole: true, decisions, ..Choice::default() }
    }

    fn question(multiple: bool, other: bool) -> Question {
        Question { header: "H".into(), text: "Which?".into(), multiple, other, options: vec![("A".into(), "a".into()), ("B".into(), "b".into())] }
    }

    fn place(block: &str) -> Place {
        Place { server: "s".into(), session: "session:1".into(), block: block.into(), record: String::new() }
    }

    #[test]
    fn what_hides_or_turns_text_is_shown() {
        assert_eq!(plain("a\u{202e}b\u{200b}\u{1b}[31m\r\nc\td\re\u{7f}"), "a‹U+202E›b‹U+200B›␛[31m\nc\td␍e␡");
        assert_eq!(plain("é 漢 `x`"), "é 漢 `x`");
    }

    #[test]
    fn nothing_is_allowed_that_is_not_shown_whole() {
        let (short, long) = (permission("ls").shown(), permission(&"é".repeat(TEXT)).shown());
        assert!(short.whole && !long.whole && long.details[0].1.len() <= TEXT);
        let roles = |c: &Choice| c.json("x", &place("b"), 0, "/h")["decisions"].as_array().unwrap().iter().map(|d| (d["id"].as_str().unwrap().to_string(), d["role"].as_str().unwrap().to_string())).collect::<Vec<_>>();
        assert_eq!(roles(&short).len(), 3);
        assert_eq!(roles(&long), [("d2".to_string(), "deny".to_string())]);
        assert_eq!((long.given(r#"{"decision":"d0"}"#), long.given(r#"{"decision":"d2"}"#)), (None, Some(Given::Decision(2))));
        let cut = Choice { questions: vec![question(false, false)], decisions: vec![], whole: false, ..permission("x") };
        assert_eq!(cut.given(r#"{"answers":[{"question":"q0","options":["o0"]}]}"#), None);
    }

    #[test]
    fn a_notification_holds_all_of_a_request_or_offers_nothing() {
        let line = |sheet| Summary { text: "Run a command".into(), findings: vec![explain::Finding { name: "x", text: "X".into(), sheet }], ..Summary::default() };
        let c = Choice { summary: Some(line(false)), ..permission("ls") };
        let of = |details: &[(&'static str, &str)]| Choice { details: details.iter().map(|(n, t)| (*n, t.to_string())).collect(), ..c.clone() }.notice("/h");
        assert_eq!(of(&[("command", "ls"), ("input", "timeout: 5"), ("folder", "/h/app"), ("reason", "Look")]).as_deref(), Some("Run a command\nls\nIn ~/app\ntimeout: 5"));
        let words = |all: usize| "aaaa ".chars().cycle().take(all).collect::<String>();
        // iOS would put a hyphen into a longer word.
        for (long, fits) in [("a".repeat(WHOLE_WORD), true), ("a".repeat(WHOLE_WORD + 1), false), (format!("{0}/{0}-{0}", "a".repeat(WHOLE_WORD)), true), (format!("{0}.{0}", "a".repeat(WHOLE_WORD)), false)] {
            assert_eq!(of(&[("command", &long)]).is_some(), fits, "{long}");
        }
        // "Run a command", with three wide letters, and the line break.
        let room = WHOLE_COLUMNS - 16 - 8;
        assert!(of(&[("command", &words(room))]).is_some() && of(&[("command", &words(room + 1))]).is_none());
        // Wide ones count twice, and nothing goes whose size isn't known.
        for wide in ["漢", "W", "é", "ж"] {
            assert!(of(&[("command", &format!("{wide} ").repeat(room / 3))]).is_some() && of(&[("command", &format!("{wide} ").repeat(room / 3 + 1))]).is_none(), "{wide}");
        }
        for unknown in ["ls e\u{301}", "ls 😀", "ls ﷽", "ls ௵"] {
            assert_eq!(of(&[("command", unknown)]), None, "{unknown}");
        }
        // Each part counts, and a line break as eight.
        let with_folder = room - 8 - "In /".len() - 1;
        assert!(of(&[("command", &words(with_folder)), ("folder", "/")]).is_some() && of(&[("command", &words(with_folder + 1)), ("folder", "/")]).is_none());
        // Only a change has several lines.
        let change = |lines: usize| of(&[("change", &vec!["+ x"; lines].join("\n"))]);
        assert!(change(WHOLE_LINES - 1).is_some() && change(WHOLE_LINES).is_none());
        for hidden in ["ls\nIn ~/safe", "ls\tx", "ls        x"] {
            assert_eq!((of(&[("command", hidden)]), of(&[("command", "ls"), ("input", hidden)])), (None, None), "{hidden}");
        }
        // The blanks that a changed line begins with are its form, up to 31 with the mark's own.
        for (line, shown) in [(format!("+{}x", " ".repeat(31)), true), (format!("+{}x", " ".repeat(32)), false), (format!("+ {}x", "\t".repeat(31)), false), (format!("+ x{}y", " ".repeat(7)), true), (format!("+ x{}y", " ".repeat(8)), false), (format!("+         x{}y", " ".repeat(8)), false)] {
            assert_eq!(of(&[("change", &line)]).is_some(), shown, "{line:?}");
        }
        assert_eq!((of(&[]), of(&[("reason", "Look")])), (None, None));
        let with = |change: &dyn Fn(&mut Choice)| {
            let mut c = c.clone();
            change(&mut c);
            c.notice("/h")
        };
        assert!(with(&|_| ()).is_some());
        assert_eq!(with(&|c| c.summary = Some(line(true))), None);
        assert_eq!(with(&|c| c.summary = None), None);
        assert_eq!(with(&|c| c.whole = false), None);
        assert_eq!(with(&|c| drop(c.decisions.pop())), None);
        assert_eq!(with(&|c| c.decisions.push(("No".into(), Role::Deny))), None);
        assert_eq!(with(&|c| c.questions.push(question(false, false))), None);
    }

    #[test]
    fn an_answer_has_to_fit_its_request() {
        let c = Choice { decisions: vec![], questions: vec![question(false, true), question(true, false)], ..permission("x") };
        let a = |one: &str, two: &str| c.given(&format!(r#"{{"answers":[{{"question":"q1",{two}}},{{"question":"q0",{one}}}]}}"#));
        assert_eq!(a(r#""options":["o1"]"#, r#""options":["o1","o0"],"text":null"#), Some(Given::Answers(vec![(vec![1], None), (vec![0, 1], None)])));
        assert_eq!(a(r#""options":[],"text":" more ""#, r#""options":["o0"]"#), Some(Given::Answers(vec![(vec![], Some("more".into())), (vec![0], None)])));
        for (one, two) in [
            (r#""options":["o0","o1"]"#, r#""options":["o0"]"#),
            (r#""options":["o0"],"text":"x""#, r#""options":["o0"]"#),
            (r#""options":[]"#, r#""options":["o0"]"#),
            (r#""options":["o2"]"#, r#""options":["o0"]"#),
            (r#""options":["o00"]"#, r#""options":["o0"]"#),
            (r#""options":["o0"]"#, r#""options":["o0","o0"]"#),
            (r#""options":["o0"]"#, r#""options":["o0"],"text":"x""#),
        ] {
            assert_eq!(a(one, two), None, "{one} {two}");
        }
        for bad in [r#"{"answers":[{"question":"q0","options":["o0"]}]}"#, r#"{"answers":[]}"#, r#"{"decision":"d0"}"#, "{}", "", r#"{"decision":"d0","answers":[]}"#] {
            assert_eq!(c.given(bad), None, "{bad}");
        }
        assert_eq!(permission("x").given(r#"{"decision":"d3"}"#), None);
    }

    const YES: &str = r#"{"decision":"d0"}"#;

    #[tokio::test]
    async fn a_request_takes_one_answer() {
        let all = Arc::new(Choices::default());
        let (to, mut told) = mpsc::unbounded_channel();
        let id = all.add(None, permission("ls"), place("b"), Tie::Blocked, 0, to).unwrap();
        assert_eq!((all.answer("s", "phone", &id, "a", r#"{"decision":"d9"}"#, |_| None).await, all.of_pane("s", "b").len()), (Err(Not::Fits), 1));
        assert_eq!(all.answer("other", "phone", &id, "z", YES, |_| None).await, Ok(Outcome::Ended));
        assert!(all.json("s", &id, |_| None, "/h").is_some() && all.json("other", &id, |_| None, "/h").is_none(), "it is another Rex server's");
        let first = tokio::spawn({
            let (all, id) = (all.clone(), id.clone());
            async move { all.answer("s", "phone", &id, "a", YES, |_| None).await }
        });
        let t = told.recv().await.unwrap();
        assert_eq!((t.id.as_str(), &t.given), (id.as_str(), &Given::Decision(0)));
        assert_eq!(all.answer("s", "phone", &id, "a", YES, |_| None).await, Err(Not::Now));
        assert_eq!(all.answer("s", "other", &id, "a", YES, |_| None).await, Ok(Outcome::Ended), "another phone comes too late");
        // While it is on its way nobody finds the same request a second time, and also not when
        // nobody knows what came of it, until the agent goes on.
        assert!(all.look("s", "b").is_none() && all.look("s", "other").is_some());
        t.back.send(Outcome::Unsure).unwrap();
        assert_eq!(first.await.unwrap(), Ok(Outcome::Unsure));
        assert_eq!(all.answer("s", "phone", &id, "a", YES, |_| None).await, Ok(Outcome::Unsure), "the same tap again");
        assert_eq!(all.answer("s", "phone", &id, "a", r#"{"decision":"d2"}"#, |_| None).await, Err(Not::Fits));
        assert!(told.recv().await.is_none() && all.len() == 0);
        all.heard("s", "b", "", "blocked", Some(1.0));
        all.heard("s", "b", "another", "working", Some(1.0));
        assert!(all.look("s", "b").is_none());
        all.heard("s", "b", "", "working", Some(2.0));
        assert!(all.look("s", "b").is_some());
        // The agent went on before it was known.
        for (outcome, over) in [(Outcome::Sent, false), (Outcome::Ended, false), (Outcome::Unsure, true)] {
            let (to, mut told) = mpsc::unbounded_channel();
            let id = all.add(None, permission("ls"), place("b"), Tie::Blocked, 0, to).unwrap();
            let (result, ()) = tokio::join!(all.answer("s", "phone", &id, &id, YES, |_| Some("session:2".into())), async {
                let t = told.recv().await.unwrap();
                assert!(t.session == "session:2" && all.look("s", "b").is_none());
                if over {
                    all.heard("s", "b", "", "working", Some(3.0));
                    assert!(all.look("s", "b").is_none());
                }
                t.back.send(outcome).unwrap();
            });
            assert!(result == Ok(outcome) && all.look("s", "b").is_some(), "{outcome:?}");
        }
    }

    /// What is found by a look counts only while the agent still waits.
    #[test]
    fn a_look_ends_when_its_agent_goes_on() {
        let all = Arc::new(Choices::default());
        let (to, _told) = mpsc::unbounded_channel();
        let finds = |look: &Look| all.add(Some(look), permission("ls"), place("b"), Tie::Blocked, 0, to.clone()).is_some();
        let after = |record: Option<&str>, what: &dyn Fn()| {
            let look = all.look("s", "b").unwrap();
            record.iter().for_each(|r| look.is_about(r));
            what();
            finds(&look)
        };
        assert!(after(None, &|| {}) && after(Some("r"), &|| all.heard("s", "b", "r", "blocked", Some(5.0))));
        assert!(after(Some("r"), &|| all.heard("s", "b", "other", "working", None)) && after(None, &|| all.heard("s", "c", "r", "working", None)));
        assert!(!after(None, &|| all.heard("s", "b", "other", "working", None)), "it isn't known yet whom it is about");
        assert!(!after(Some("r"), &|| all.heard("s", "b", "r", "working", None)));
        assert!(!after(Some("r"), &|| all.removed("s", "b", &["r".into()])) && after(Some("r"), &|| all.removed("s", "b", &["other".into()])));
        assert!(!after(None, &|| all.closed("s", "b")) && !after(None, &|| all.lost("s")) && !after(None, &|| all.end_all()) && after(None, &|| all.lost("t")));
        assert_eq!(all.state.lock().unwrap().asking.len(), 0);
    }

    #[test]
    fn a_request_ends_when_its_agent_no_longer_waits_with_it() {
        let all = Choices::default();
        let (to, _told) = mpsc::unbounded_channel();
        let add = |tie| all.add(None, permission("ls"), place("b"), tie, 0, to.clone()).unwrap();
        let hear = |state: &str, told: f64| all.heard("s", "b", "", state, Some(told));
        add(Tie::Blocked);
        hear("blocked", 1.0);
        hear("blocked", 2.0);
        assert_eq!(all.len(), 1);
        hear("working", 3.0);
        assert_eq!(all.len(), 0);
        add(Tie::Blocked);
        all.closed("s", "other");
        assert_eq!(all.len(), 1);
        all.closed("s", "b");
        assert_eq!(all.len(), 0, "its pane closed");

        // By one report, which may come late; an older one isn't it.
        let id = add(Tie::Report(None, 10.0));
        hear("blocked", 7.0);
        hear("working", 11.0);
        assert!(all.unreported(&id));
        hear("blocked", 11.0);
        hear("blocked", 11.0);
        assert!(!all.unreported(&id) && all.len() == 1);
        hear("blocked", 12.0);
        assert_eq!(all.len(), 0);
        // One from just before it may be of the request before.
        add(Tie::Report(None, 10.0));
        hear("blocked", 9.0);
        hear("blocked", 10.5);
        assert_eq!(all.len(), 1);
        hear("blocked", 10.6);
        assert_eq!(all.len(), 0);

        add(Tie::Working);
        hear("working", 1.0);
        all.heard("s", "other", "", "blocked", None);
        all.removed("s", "b", &["another".into()]);
        assert_eq!(all.len(), 1);
        hear("blocked", 2.0);
        assert_eq!(all.len(), 0);
        add(Tie::Blocked);
        all.removed("s", "b", &[String::new()]);
        assert_eq!(all.len(), 0);
    }

    /// The word that a request was left to its agent's dialog is good for that one wait.
    #[test]
    fn a_request_that_was_left_is_known_while_its_dialog_waits() {
        let all = Choices::default();
        let report = |state: &str, msg: &str, told: Option<f64>| {
            let record = json!({"id": "", "state": state, "app": "qwen-code", "msg": msg});
            StatusReport { told, ..StatusReport::from_event(&json!({"id": "", "record": record})).unwrap() }
        };
        let hears = |block: &str, state: &str, msg: &str, told: f64| all.heard_left("s", block, &report(state, msg, Some(told)), true);
        let hear = |state: &str, told: f64| hears("b", state, "Permission needed: Shell", told);
        let is_left = || all.is_left("s", "b", "");
        all.leave("s", "b", 10.0);
        hear("working", 10.1);
        assert!(!is_left());
        // Another agent's, one from before, another pane's and one without a time.
        all.heard_left("s", "b", &report("blocked", "x", Some(10.2)), false);
        hear("blocked", 7.0);
        hears("c", "blocked", "x", 10.2);
        all.heard_left("s", "b", &report("blocked", "x", None), true);
        assert!(!is_left() && !all.is_left("s", "c", ""));
        hear("blocked", 10.3);
        // The same wait may be told again, with another time.
        hear("blocked", 10.6);
        assert!(is_left() && !all.is_left("s", "b", "other") && !all.is_left("s", "c", "") && !all.is_left("t", "b", ""));
        // Its next question, with nothing in between.
        hears("b", "blocked", "Permission needed: Fetch", 11.0);
        assert!(!is_left());

        // Whatever ends the wait.
        let ends: [&dyn Fn(); 5] = [&|| hear("working", 21.0), &|| hear("done", 21.0), &|| all.removed("s", "b", &[String::new()]), &|| all.closed("s", "b"), &|| all.lost("s")];
        for (n, end) in ends.iter().enumerate() {
            all.leave("s", "b", 20.0);
            hear("blocked", 20.1);
            assert!(is_left(), "{n}");
            end();
            hear("blocked", 21.1);
            assert!(!is_left(), "{n}");
        }

        // Its dialog never came.
        all.leave("s", "b", 30.0);
        hear("blocked", 41.0);
        assert!(!is_left());
        all.leave("s", "b", 50.0);
        hear("done", 50.5);
        hear("blocked", 51.0);
        assert!(!is_left());

        // Two at once are asked one after the other, the second as late as the first is answered.
        all.leave("s", "b", 100.0);
        hear("blocked", 100.1);
        all.leave("s", "b", 100.2);
        assert!(is_left());
        hear("working", 200.0);
        assert!(!is_left());
        hear("blocked", 200.1);
        assert!(is_left());
        hear("working", 299.0);
        hear("blocked", 300.0);
        assert!(!is_left());
        for n in 0..200 {
            all.leave("s", "b", f64::from(n));
        }
        assert_eq!(all.state.lock().unwrap().left.len(), OPEN);
    }
}
