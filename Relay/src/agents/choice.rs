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

use crate::desk::mono;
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
/// The most characters and lines of a request that a notification shows whole.
const NOTICE_CHARS: usize = 240;
const NOTICE_LINES: usize = 6;
/// How much older than a request the report about it may be, in seconds.
const EARLY: f64 = 2.0;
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
        self.whole = whole;
        self
    }

    /// The roles a phone is offered: nothing is allowed that it can't be shown whole.
    fn offers(&self, role: Role) -> bool {
        self.whole || role == Role::Deny
    }

    fn json(&self, id: &str, at: &Place, asked_at: i64) -> Value {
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
        json!({
            "id": id, "agent": self.agent, "session": at.session, "block": at.block,
            "kind": if self.questions.is_empty() { "permission" } else { "question" },
            "title": self.title, "details": details, "whole": self.whole, "decisions": decisions, "questions": questions,
            "asked_at": crate::util::iso8601(asked_at),
        })
    }

    /// What a notification with Allow and Deny says. None unless it holds all of the request.
    pub fn notice(&self) -> Option<String> {
        let count = |role: Role| self.decisions.iter().filter(|(_, r)| *r == role).count();
        if !self.whole || !self.questions.is_empty() || (count(Role::Allow), count(Role::Deny)) != (1, 1) || self.details.is_empty() {
            return None;
        }
        let mut lines = vec![self.title.clone()];
        lines.extend(self.details.iter().map(|(_, text)| text.clone()));
        let text = lines.join("\n");
        (text.chars().count() <= NOTICE_CHARS && text.split('\n').count() <= NOTICE_LINES).then_some(text)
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

/// An answer on its way to the source of its request.
pub struct Told {
    pub id: String,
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

/// The requests that are open now, and the answers that were given.
#[derive(Default)]
pub struct Choices {
    open: Mutex<Vec<Open>>,
    given: Mutex<VecDeque<Action>>,
    /// Held while an agent is asked what it waits with.
    pub looking: tokio::sync::Mutex<()>,
}

impl Choices {
    /// Notes a request, whose answer goes to `to`. None: there are too many. While nothing else
    /// holds that sender, its receiver ends with the request.
    pub fn add(&self, choice: Choice, place: Place, tie: Tie, asked: i64, to: mpsc::UnboundedSender<Told>) -> Option<String> {
        let mut id = [0u8; 8];
        ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut id).ok()?;
        let id: String = id.iter().map(|b| format!("{b:02x}")).collect();
        let mut open = self.open.lock().unwrap();
        if open.len() >= OPEN {
            return None;
        }
        open.push(Open { id: id.clone(), choice: choice.shown(), place, tie, asked, since: mono(), to });
        Some(id)
    }

    /// Ends the requests that are `over`: no answer reaches them any more, and their sources learn
    /// of it from their receivers.
    fn end(&self, over: impl Fn(&mut Open) -> bool) {
        let mut open = self.open.lock().unwrap();
        let mut n = 0;
        while n < open.len() {
            if over(&mut open[n]) {
                open.remove(n);
            } else {
                n += 1;
            }
        }
    }

    pub fn ended(&self, id: &str) {
        self.end(|o| o.id == id);
    }

    pub fn end_all(&self) {
        self.end(|_| true);
    }

    /// The pane closed.
    pub fn closed(&self, server: &str, block: &str) {
        self.end(|o| (o.place.server.as_str(), o.place.block.as_str()) == (server, block));
    }

    /// These records of the pane are gone.
    pub fn removed(&self, server: &str, block: &str, records: &[String]) {
        self.end(|o| (o.place.server.as_str(), o.place.block.as_str()) == (server, block) && records.contains(&o.place.record));
    }

    /// The agent of a record reported a state: a request it no longer waits with is over.
    pub fn heard(&self, server: &str, block: &str, record: &str, state: &str, told: Option<f64>) {
        self.end(|o| {
            if (o.place.server.as_str(), o.place.block.as_str(), o.place.record.as_str()) != (server, block, record) {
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
        });
    }

    /// Whether the request is still open and still has no report of its own.
    pub fn unreported(&self, id: &str) -> bool {
        self.open.lock().unwrap().iter().any(|o| o.id == id && matches!(o.tie, Tie::Report(None, _)))
    }

    /// The ids of a pane's open requests, the oldest first.
    pub fn of_pane(&self, server: &str, block: &str) -> Vec<String> {
        let open = self.open.lock().unwrap();
        let mut found: Vec<&Open> = open.iter().filter(|o| (o.place.server.as_str(), o.place.block.as_str()) == (server, block)).collect();
        found.sort_by(|a, b| (a.asked, a.since).partial_cmp(&(b.asked, b.since)).unwrap_or(std::cmp::Ordering::Equal));
        found.into_iter().map(|o| o.id.clone()).collect()
    }

    pub fn len(&self) -> usize {
        self.open.lock().unwrap().len()
    }

    pub fn choice(&self, id: &str) -> Option<Choice> {
        self.open.lock().unwrap().iter().find(|o| o.id == id).map(|o| o.choice.clone())
    }

    /// The request as a phone gets it, when it is of that server. `session` is the pane's now.
    pub fn json(&self, server: &str, id: &str, session: impl Fn(&str) -> Option<String>) -> Option<Value> {
        let open = self.open.lock().unwrap();
        let o = open.iter().find(|o| o.id == id && o.place.server == server)?;
        let place = Place { session: session(&o.place.block).unwrap_or_else(|| o.place.session.clone()), ..o.place.clone() };
        Some(o.choice.json(id, &place, o.asked))
    }

    /// Gives the request `id` the answer of a phone. The id is used up before it leaves, and the
    /// same `action` of that phone again brings the first result and sends nothing.
    pub async fn answer(self: &Arc<Self>, server: &str, device: &str, id: &str, action: &str, answer: &str) -> Result<Outcome, Not> {
        let of = (id.to_string(), crate::util::sha256_hex(answer.as_bytes()));
        let waiting = {
            let mut given = self.given.lock().unwrap();
            if let Some(a) = given.iter().find(|a| (a.device.as_str(), a.id.as_str()) == (device, action)) {
                return if a.of == of { a.outcome.ok_or(Not::Now) } else { Err(Not::Fits) };
            }
            let taken = {
                let mut open = self.open.lock().unwrap();
                match open.iter().position(|o| o.id == id && o.place.server == server) {
                    None => None,
                    Some(n) => {
                        let what = open[n].choice.given(answer).ok_or(Not::Fits)?;
                        Some((open.remove(n), what))
                    }
                }
            };
            if given.len() >= GIVEN {
                given.pop_front();
            }
            given.push_back(Action { device: device.into(), id: action.into(), of, outcome: taken.is_none().then_some(Outcome::Ended) });
            let Some((open, what)) = taken else { return Ok(Outcome::Ended) };
            let (back, outcome) = oneshot::channel();
            let left = open.to.send(Told { id: id.into(), given: what, back }).is_ok();
            (left, outcome)
        };
        // Its own task: the answer is on its way, whether or not the phone still waits.
        let (me, device, action) = (self.clone(), device.to_string(), action.to_string());
        let done = tokio::spawn(async move {
            let (left, outcome) = waiting;
            // A source that went before it took the answer sent nothing.
            let outcome = if left { outcome.await.unwrap_or(Outcome::Ended) } else { Outcome::Ended };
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
        let roles = |c: &Choice| c.json("x", &place("b"), 0)["decisions"].as_array().unwrap().iter().map(|d| (d["id"].as_str().unwrap().to_string(), d["role"].as_str().unwrap().to_string())).collect::<Vec<_>>();
        assert_eq!(roles(&short).len(), 3);
        assert_eq!(roles(&long), [("d2".to_string(), "deny".to_string())]);
        assert_eq!((long.given(r#"{"decision":"d0"}"#), long.given(r#"{"decision":"d2"}"#)), (None, Some(Given::Decision(2))));
        let cut = Choice { questions: vec![question(false, false)], decisions: vec![], whole: false, ..permission("x") };
        assert_eq!(cut.given(r#"{"answers":[{"question":"q0","options":["o0"]}]}"#), None);
    }

    #[test]
    fn a_notification_holds_all_of_a_request_or_offers_nothing() {
        assert_eq!(permission("ls").notice().as_deref(), Some("Run a command?\nls"));
        let room = NOTICE_CHARS - "Run a command?\n".len();
        assert!(permission(&"é".repeat(room)).notice().is_some() && permission(&"é".repeat(room + 1)).notice().is_none());
        assert!(permission("1\n2\n3\n4\n5").notice().is_some() && permission("1\n2\n3\n4\n5\n6").notice().is_none());
        let with = |change: &dyn Fn(&mut Choice)| {
            let mut c = permission("ls");
            change(&mut c);
            c.notice()
        };
        assert_eq!(with(&|c| c.whole = false), None);
        assert_eq!(with(&|c| drop(c.decisions.pop())), None);
        assert_eq!(with(&|c| c.decisions.push(("No".into(), Role::Deny))), None);
        assert_eq!(with(&|c| c.details.clear()), None);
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
        let id = all.add(permission("ls"), place("b"), Tie::Blocked, 0, to).unwrap();
        assert_eq!((all.answer("s", "phone", &id, "a", r#"{"decision":"d9"}"#).await, all.of_pane("s", "b").len()), (Err(Not::Fits), 1));
        assert_eq!(all.answer("other", "phone", &id, "z", YES).await, Ok(Outcome::Ended));
        let first = tokio::spawn({
            let (all, id) = (all.clone(), id.clone());
            async move { all.answer("s", "phone", &id, "a", YES).await }
        });
        let t = told.recv().await.unwrap();
        assert_eq!((t.id.as_str(), &t.given), (id.as_str(), &Given::Decision(0)));
        assert_eq!(all.answer("s", "phone", &id, "a", YES).await, Err(Not::Now));
        assert_eq!(all.answer("s", "other", &id, "a", YES).await, Ok(Outcome::Ended), "another phone comes too late");
        t.back.send(Outcome::Unsure).unwrap();
        assert_eq!(first.await.unwrap(), Ok(Outcome::Unsure));
        assert_eq!(all.answer("s", "phone", &id, "a", YES).await, Ok(Outcome::Unsure), "the same tap again");
        assert_eq!(all.answer("s", "phone", &id, "a", r#"{"decision":"d2"}"#).await, Err(Not::Fits));
        assert!(told.recv().await.is_none() && all.len() == 0);
    }

    #[test]
    fn a_request_ends_when_its_agent_no_longer_waits_with_it() {
        let all = Choices::default();
        let (to, _told) = mpsc::unbounded_channel();
        let add = |tie| all.add(permission("ls"), place("b"), tie, 0, to.clone()).unwrap();
        let hear = |state: &str, told: f64| all.heard("s", "b", "", state, Some(told));
        add(Tie::Blocked);
        hear("blocked", 1.0);
        hear("blocked", 2.0);
        assert_eq!(all.len(), 1);
        hear("working", 3.0);
        assert_eq!(all.len(), 0);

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
}
