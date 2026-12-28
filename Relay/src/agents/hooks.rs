//! Beacon's one entry in the settings of an agent that can only be answered through a hook, and
//! the note in the state folder of what was put where (`hooks.json`).
//!
//! It is added when a phone is allowed `grants::HOOKS`, to the agents that are here then, and
//! taken out when no phone has that any more and when Beacon is uninstalled. The settings are the
//! person's: the text is changed only where the entry is, so that everything else keeps its
//! content, order and form, and taking the entry out gives back the bytes there were. A file that
//! can't be read for certain is left alone. No copy of it is kept, since it may hold secrets.
//!
//! What is about to be done is written down first. An edit that was cut short is finished when
//! Beacon starts next (`settle`). The very entry found there already is Beacon's too, from a state folder
//! that is gone.

use super::asks::EVENT;
use super::Agent;
use crate::platform::{Os, OS};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::time::Duration;

const NOTES: &str = "hooks.json";
/// The largest settings file that is changed.
const SETTINGS: u64 = 4 << 20;

/// How long an agent lets the hook run, in seconds. Claude Code goes on while it does, and Qwen
/// Code waits for it.
fn limit(agent: Agent) -> u64 {
    if agent == Agent::Qwen { 60 } else { 3600 }
}

/// How long Beacon holds a hook at most, from when it came. The rest of the agent's own limit is for
/// what comes before that and for giving an answer.
pub fn patience(agent: Agent) -> Duration {
    Duration::from_secs(limit(agent) - 10)
}

/// How long the hook runs at most, from its start, whatever Beacon does.
pub fn life(agent: Agent) -> Duration {
    Duration::from_secs(limit(agent) - 3)
}

/// Why an entry was not added or removed, for the person.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Why {
    /// It is no plain JSON object with hooks where they belong.
    Form,
    /// A link that leads out of the home folder, another user's file, or too large.
    Place,
    /// Another program wrote to it meanwhile, or it can't be written.
    Write,
}

impl Why {
    pub fn words(self) -> &'static str {
        match self {
            Why::Form => "Its settings file couldn't be read, so nothing was changed.",
            Why::Place => "Its settings file is somewhere else, so nothing was changed.",
            Why::Write => "Its settings file couldn't be changed. Try again.",
        }
    }
}

/// How much of the settings was made for the entry, and so goes with it when nothing else is in it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Made {
    Entry,
    /// The list of the event too.
    Event,
    /// And `hooks`.
    Hooks,
    /// And the file.
    File,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum State {
    /// It is being added, taken out or brought up to date: whichever was cut short, a phone that is
    /// still allowed gets it back.
    Adding,
    There,
    /// `uninstall` took it out. A Beacon that starts again while a phone is still allowed puts it
    /// back: Windows's installer uninstalls before it installs.
    Away,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Note {
    agent: String,
    /// The settings file, with the links in its path followed.
    path: PathBuf,
    entry: Value,
    made: Made,
    state: State,
}

/// The agents that are answered through a hook on this system.
fn hooked() -> impl Iterator<Item = Agent> {
    [Agent::Claude, Agent::Qwen].into_iter().filter(|a| a.is_here())
}

/// An agent's name in the notes, the hook's command and the wire format.
pub fn name(agent: Agent) -> &'static str {
    agent.names()[0]
}

pub fn named(name: &str) -> Option<Agent> {
    hooked().find(|a| self::name(*a) == name)
}

/// Where the hooks of the agents in `home` are kept track of.
pub struct Hooks<'a> {
    pub home: &'a Path,
    pub state_dir: &'a Path,
    /// This program, as the agents are to start it.
    pub program: &'a Path,
    /// The state folder goes into the command: it isn't the usual one.
    pub elsewhere: bool,
}

impl Hooks<'_> {
    /// The agents that a hook is for and that keep their settings here, and whether Beacon's hook
    /// is in them.
    pub fn found(&self) -> Vec<(Agent, bool)> {
        let notes = self.notes();
        // The person may have taken it out.
        let there = |a: Agent| notes.iter().any(|n| n.agent == name(a) && n.state == State::There && is_in(n));
        hooked().filter(|a| there(*a) || super::session::root(*a, self.home).is_some()).map(|a| (a, there(a))).collect()
    }

    /// Adds the entry to every agent that is here and has none. What could not be done.
    pub fn add(&self) -> Vec<(Agent, Why)> {
        let missing = self.found().into_iter().filter(|(_, there)| !there);
        missing.filter_map(|(a, _)| self.add_to(a).err().map(|why| (a, why))).collect()
    }

    /// Takes every entry out. With `keep` they come back with the next `settle` that wants them.
    pub fn remove(&self, keep: bool) -> Vec<(Agent, Why)> {
        let mut left = vec![];
        for mut note in self.notes() {
            let Some(agent) = named(&note.agent) else { continue };
            // One the person took out does not come back.
            let keep = keep && (note.state != State::There || is_in(&note));
            if note.state != State::Away {
                if let Err(why) = self.move_out(agent, &note) {
                    left.push((agent, why));
                    continue;
                }
            }
            note.state = State::Away;
            if self.write(agent, keep.then_some(note)).is_err() {
                left.push((agent, Why::Write));
            }
        }
        left
    }

    /// Finishes what was cut short, puts back what `uninstall` took out, and brings the entries up
    /// to date with where this program is, while some phone `wants` them. Otherwise takes them out.
    pub fn settle(&self, wants: bool) -> Vec<(Agent, Why)> {
        if !wants {
            return self.remove(false);
        }
        let mut left = vec![];
        for note in self.notes() {
            let Some(agent) = named(&note.agent) else { continue };
            if note.state == State::There {
                if note.entry == self.entry(agent) {
                    continue;
                }
                if !is_in(&note) {
                    let _ = self.write(agent, None);
                    continue;
                }
            }
            let done = if note.state == State::Away { Ok(()) } else { self.move_out(agent, &note) };
            // The note of the old one stays until that of the new one takes its place.
            if let Err(why) = done.and_then(|()| self.add_to(agent)) {
                left.push((agent, why));
            }
        }
        left
    }

    /// The entry as the agent's settings have it. On a Unix system a shell runs it, and whatever
    /// happens to this program, its end included, the agent gets no answer and goes on. On Windows
    /// Claude Code starts the program itself, and is told to go on when that fails.
    fn entry(&self, agent: Agent) -> Value {
        let limit = limit(agent) * if agent == Agent::Qwen { 1000 } else { 1 };
        let mut words = vec!["agent-event".to_string(), name(agent).into()];
        if self.elsewhere {
            words.extend(["--state-dir".into(), self.state_dir.to_string_lossy().into_owned()]);
        }
        let program = self.program.to_string_lossy();
        let run = if OS == Os::Windows {
            json!({"type": "command", "command": program, "args": words, "timeout": limit, "onFailure": "continue"})
        } else {
            let quoted = |w: &str| if w.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_./".contains(&b)) { w.to_string() } else { format!("'{}'", w.replace('\'', r"'\''")) };
            let line: Vec<String> = std::iter::once(quoted(&program)).chain(words.iter().map(|w| quoted(w))).collect();
            json!({"type": "command", "command": format!("{} 2>/dev/null || true", line.join(" ")), "timeout": limit})
        };
        json!({"hooks": [run]})
    }

    /// Adds the entry. When that fails, the agent's note is what it was.
    fn add_to(&self, agent: Agent) -> Result<(), Why> {
        let root = super::session::root(agent, self.home).ok_or(Why::Place)?;
        let path = settings(self.home, &root.join("settings.json"))?;
        let entry = self.entry(agent);
        let before = read(&path)?;
        let (after, made) = added(before.as_ref().map(|f| f.text.as_str()), &entry).ok_or(Why::Form)?;
        // It has to be read again to be taken out.
        if after.len() as u64 > SETTINGS {
            return Err(Why::Place);
        }
        let last = self.notes().into_iter().find(|n| n.agent == name(agent));
        let note = |state| Some(Note { agent: name(agent).into(), path: path.clone(), entry: entry.clone(), made, state });
        self.write(agent, note(State::Adding)).map_err(|_| Why::Write)?;
        if before.as_ref().is_none_or(|f| f.text != after) {
            if let Err(why) = replace(&path, before.as_ref(), Some(&after)) {
                let _ = self.write(agent, last);
                return Err(why);
            }
        }
        self.write(agent, note(State::There)).map_err(|_| Why::Write)
    }

    /// Takes the entry of `note` out, with the note saying so until the caller has written what
    /// comes next. When that fails, the note is what it was.
    fn move_out(&self, agent: Agent, note: &Note) -> Result<(), Why> {
        self.write(agent, Some(Note { state: State::Adding, ..note.clone() })).map_err(|_| Why::Write)?;
        self.take_out(note).inspect_err(|_| drop(self.write(agent, Some(note.clone()))))
    }

    fn take_out(&self, note: &Note) -> Result<(), Why> {
        let Some(file) = read(&note.path)? else { return Ok(()) };
        match without(&file.text, &note.entry, note.made).ok_or(Why::Form)? {
            Left::Same => Ok(()),
            Left::Text(text) => replace(&note.path, Some(&file), Some(&text)),
            Left::None => replace(&note.path, Some(&file), None),
        }
    }

    fn notes(&self) -> Vec<Note> {
        let data = crate::platform::read_private(&self.state_dir.join(NOTES), SETTINGS).unwrap_or_default();
        serde_json::from_slice(&data).unwrap_or_default()
    }

    /// Keeps `note` in the place of the agent's.
    fn write(&self, agent: Agent, note: Option<Note>) -> std::io::Result<()> {
        let mut notes = self.notes();
        notes.retain(|n| n.agent != name(agent));
        notes.extend(note);
        let path = self.state_dir.join(NOTES);
        if notes.is_empty() {
            return match std::fs::remove_file(&path) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
                _ => Ok(()),
            };
        }
        crate::platform::write_private(&path, json!(notes).to_string().as_bytes())
    }
}

/// Whether the entry is in the settings now.
fn is_in(note: &Note) -> bool {
    read(&note.path).ok().flatten().is_some_and(|f| {
        let root = parse(&f.text);
        let list = root.as_ref().and_then(|r| r.member("hooks")?.member(EVENT));
        list.is_some_and(|l| entry_in(&f.text, l, &note.entry).is_some())
    })
}

/// Where the settings file at `path` is. A link is followed, as people keep such files in a
/// folder of their own, but not out of their home.
fn settings(home: &Path, path: &Path) -> Result<PathBuf, Why> {
    let home = home.canonicalize().map_err(|_| Why::Place)?;
    let real = match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => path.to_path_buf(),
        // Also a link to nothing.
        _ => path.canonicalize().map_err(|_| Why::Place)?,
    };
    real.starts_with(&home).then_some(real).ok_or(Why::Place)
}

/// A settings file as it was read.
struct Text {
    text: String,
    id: Option<(u64, u64)>,
    rights: std::fs::Permissions,
}

/// The file at `path`. None: there is none.
fn read(path: &Path) -> Result<Option<Text>, Why> {
    use std::io::Read;
    if std::fs::symlink_metadata(path).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound) {
        return Ok(None);
    }
    let file = crate::platform::open_owned(path).ok_or(Why::Place)?;
    let rights = file.metadata().map_err(|_| Why::Place)?.permissions();
    let id = crate::platform::file_id(&file);
    let mut data = vec![];
    file.take(SETTINGS + 1).read_to_end(&mut data).map_err(|_| Why::Place)?;
    if data.len() as u64 > SETTINGS {
        return Err(Why::Place);
    }
    Ok(Some(Text { text: String::from_utf8(data).map_err(|_| Why::Form)?, id, rights }))
}

/// Puts `after` in the place of the file at `path`, or removes it, if it is still what `before`
/// was. It keeps its rights, and a reader sees the one text or the other.
fn replace(path: &Path, before: Option<&Text>, after: Option<&str>) -> Result<(), Why> {
    use std::io::Write;
    let same = || match (read(path), before) {
        (Ok(None), None) => true,
        (Ok(Some(now)), Some(then)) => now.text == then.text && now.id == then.id,
        _ => false,
    };
    let failed = |_: std::io::Error| Why::Write;
    let Some(after) = after else {
        return if same() { std::fs::remove_file(path).map_err(failed) } else { Err(Why::Write) };
    };
    let new = path.with_file_name(format!(".settings.{}.tmp", std::process::id()));
    let _ = std::fs::remove_file(&new);
    let written = (|| {
        let mut file = crate::platform::create_beside(&new).map_err(failed)?;
        file.write_all(after.as_bytes()).and_then(|()| file.sync_all()).map_err(failed)?;
        drop(file);
        if let Some(before) = before {
            std::fs::set_permissions(&new, before.rights.clone()).map_err(failed)?;
        }
        if !same() {
            return Err(Why::Write);
        }
        if before.is_some() { crate::platform::swap_file(&new, path) } else { crate::platform::move_file(&new, path) }.map_err(failed)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&new);
    }
    written
}

// MARK: The text

/// A value in a JSON text, and what is in it.
struct Node {
    at: Range<usize>,
    of: Of,
}

enum Of {
    /// Each member from its name on, with the name.
    Object(Vec<(String, usize, Node)>),
    Array(Vec<Node>),
    Plain,
}

/// The JSON text as places. None: serde_json doesn't take it, or it has a name twice in an object.
fn parse(text: &str) -> Option<Node> {
    serde_json::from_str::<Value>(text).ok()?;
    let mut at = 0;
    let node = value(text, &mut at)?;
    Some(node)
}

fn blank(text: &str, at: &mut usize) {
    while text.as_bytes().get(*at).is_some_and(|b| b" \t\r\n".contains(b)) {
        *at += 1;
    }
}

fn string(text: &str, at: &mut usize) -> Option<Range<usize>> {
    let (from, bytes) = (*at, text.as_bytes());
    *at += 1;
    while *bytes.get(*at)? != b'"' {
        *at += if bytes[*at] == b'\\' { 2 } else { 1 };
    }
    *at += 1;
    Some(from..*at)
}

/// Reads the value at `at`, in a text that is known to be good.
fn value(text: &str, at: &mut usize) -> Option<Node> {
    let bytes = text.as_bytes();
    blank(text, at);
    let from = *at;
    let of = match bytes.get(from)? {
        open @ (b'{' | b'[') => {
            let (mut members, mut items): (Vec<(String, usize, Node)>, Vec<Node>) = (vec![], vec![]);
            let close = if *open == b'{' { b'}' } else { b']' };
            *at += 1;
            blank(text, at);
            while *bytes.get(*at)? != close {
                if *open == b'{' {
                    let name = string(text, at)?;
                    blank(text, at);
                    *at += 1; // the colon
                    let key: String = serde_json::from_str(&text[name.clone()]).ok()?;
                    if members.iter().any(|(k, ..)| *k == key) {
                        return None;
                    }
                    members.push((key, name.start, value(text, at)?));
                } else {
                    items.push(value(text, at)?);
                }
                blank(text, at);
                if *bytes.get(*at)? == b',' {
                    *at += 1;
                    blank(text, at);
                }
            }
            *at += 1;
            if *open == b'{' { Of::Object(members) } else { Of::Array(items) }
        }
        b'"' => {
            string(text, at)?;
            Of::Plain
        }
        _ => {
            while bytes.get(*at).is_some_and(|b| !b" \t\r\n,]}".contains(b)) {
                *at += 1;
            }
            Of::Plain
        }
    };
    Some(Node { at: from..*at, of })
}

impl Node {
    fn member(&self, name: &str) -> Option<&Node> {
        let Of::Object(members) = &self.of else { return None };
        members.iter().find(|(k, ..)| k == name).map(|(.., node)| node)
    }

    /// Where each part of the object or list is, with its name.
    fn parts(&self) -> Vec<Range<usize>> {
        match &self.of {
            Of::Object(members) => members.iter().map(|(_, from, node)| *from..node.at.end).collect(),
            Of::Array(items) => items.iter().map(|n| n.at.clone()).collect(),
            Of::Plain => vec![],
        }
    }

    /// The text with `new` as the last part of this object or list, set apart as the parts before.
    fn with(&self, text: &str, name: Option<&str>, new: &Value) -> String {
        let parts = self.parts();
        let last = parts.last();
        let open = self.at.start + 1;
        // What is before the last part: a line of its own and its indent, or not.
        let gap = last.map_or("", |last| {
            let from = parts.iter().rev().nth(1).map_or(open, |p| p.end);
            text[from..last.start].trim_start_matches(|c: char| c.is_whitespace() && c != '\n' && c != '\r').trim_start_matches(',')
        });
        let gap = if gap.chars().all(char::is_whitespace) { gap } else { "" };
        let line = gap.rsplit_once('\n').map(|(_, indent)| indent);
        let mut body = match line {
            Some(indent) => {
                let step = if indent.contains('\t') { "\t" } else { "  " };
                let end = if gap.contains("\r\n") { "\r\n" } else { "\n" };
                pretty(new, step).replace('\n', &format!("{end}{indent}"))
            }
            None => new.to_string(),
        };
        if let Some(name) = name {
            body = format!("{}: {body}", json!(name));
        }
        let at = last.map_or(open, |l| l.end);
        format!("{}{}{}{body}{}", &text[..at], if last.is_some() { "," } else { "" }, gap, &text[at..])
    }

    /// The text without the part `n` and the comma that set it apart.
    fn less(&self, text: &str, n: usize) -> String {
        let parts = self.parts();
        let gone = match n {
            0 if parts.len() > 1 => parts[0].start..parts[1].start,
            0 => self.at.start + 1..parts[0].end,
            _ => parts[n - 1].end..parts[n].end,
        };
        format!("{}{}", &text[..gone.start], &text[gone.end..])
    }

    fn place(&self, name: &str) -> Option<usize> {
        let Of::Object(members) = &self.of else { return None };
        members.iter().position(|(k, ..)| k == name)
    }
}

fn pretty(value: &Value, step: &str) -> String {
    let mut out = vec![];
    let form = serde_json::ser::PrettyFormatter::with_indent(step.as_bytes());
    let written = value.serialize(&mut serde_json::Serializer::with_formatter(&mut out, form));
    written.ok().and_then(|()| String::from_utf8(out).ok()).unwrap_or_else(|| value.to_string())
}

/// The place of `entry` in the event's list, the last one if there are several.
fn entry_in(text: &str, list: &Node, entry: &Value) -> Option<usize> {
    list.parts().iter().rposition(|p| serde_json::from_str::<Value>(&text[p.clone()]).is_ok_and(|v| v == *entry))
}

/// The settings `text` with `entry` as the last of the event's list. None: they are not of the
/// form that has such a list.
fn added(text: Option<&str>, entry: &Value) -> Option<(String, Made)> {
    let list = json!([entry]);
    let Some(text) = text else {
        return Some((format!("{}\n", pretty(&json!({"hooks": {EVENT: list}}), "  ")), Made::File));
    };
    let root = parse(text).filter(|n| matches!(n.of, Of::Object(_)))?;
    let Some(hooks) = root.member("hooks") else {
        return Some((root.with(text, Some("hooks"), &json!({EVENT: list})), Made::Hooks));
    };
    if !matches!(hooks.of, Of::Object(_)) {
        return None;
    }
    let Some(event) = hooks.member(EVENT) else {
        return Some((hooks.with(text, Some(EVENT), &list), Made::Event));
    };
    if !matches!(event.of, Of::Array(_)) {
        return None;
    }
    if entry_in(text, event, entry).is_some() {
        return Some((text.into(), Made::Entry));
    }
    Some((event.with(text, None, entry), Made::Entry))
}

#[derive(Debug, PartialEq)]
enum Left {
    /// The entry is not in it.
    Same,
    Text(String),
    /// Nothing but what was made for the entry.
    None,
}

/// The settings `text` without `entry` and without what was `made` for it and is empty now. None:
/// the text can't be read for certain.
fn without(text: &str, entry: &Value, made: Made) -> Option<Left> {
    let is_empty = |n: &Node| n.parts().is_empty();
    let root = parse(text)?;
    let Some(event) = root.member("hooks").and_then(|h| h.member(EVENT)) else { return Some(Left::Same) };
    let Some(n) = entry_in(text, event, entry) else { return Some(Left::Same) };
    let mut text = event.less(text, n);
    for (level, name) in [(Made::Event, EVENT), (Made::Hooks, "hooks")] {
        let root = parse(&text)?;
        let holder = if level == Made::Event { root.member("hooks")? } else { &root };
        if made < level || !is_empty(holder.member(name)?) {
            return Some(Left::Text(text));
        }
        text = holder.less(&text, holder.place(name)?);
    }
    Some(if made == Made::File && is_empty(&parse(&text)?) { Left::None } else { Left::Text(text) })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry() -> Value {
        json!({"hooks": [{"type": "command", "command": "x agent-event claude-code", "timeout": 3600}]})
    }

    /// Settings as people have them.
    const FORMS: [&str; 16] = [
        "{}",
        "{ }\n",
        "{\n}\n",
        "{\"model\":\"opus\"}",
        "{\n  \"model\": \"opus\",\n  \"b\": 1.50\n}\n",
        "{\r\n\t\"model\": \"é\",\r\n\t\"list\": [1, 2]\r\n}\r\n",
        "{\"hooks\":{}}",
        "{\n  \"hooks\": {},\n  \"z\": \"} ] \\\" ,\"\n}",
        "{\n  \"hooks\": {\n    \"Stop\": []\n  }\n}\n",
        "{\"hooks\": {\"PermissionRequest\": []}, \"a\": null}",
        "{\n    \"hooks\": {\n        \"PermissionRequest\": [\n            {\"matcher\": \"Bash\", \"hooks\": []}\n        ],\n        \"Stop\": [{}]\n    }\n}\n",
        "{\"hooks\":{\"PermissionRequest\":[{\"hooks\":[]},{\"a\":1}]}}",
        "{\n  \"hooks\": {\n    \"PermissionRequest\": [\n      {\n        \"hooks\": []\n      },\n      {\n        \"hooks\": [1]\n      }\n    ]\n  }\n}",
        "  {\"a\"  :  1 , \"b\" : [ ] }  ",
        "{\"a\": 1,\n \"b\": 2}",
        "{\n  \"unicode\": \"\\u00e9\\\\\",\n  \"hooks\" : { \"Stop\" : [ ] , \"X\" : [ ] }\n}",
    ];

    #[test]
    fn an_entry_goes_in_and_out_without_a_trace() {
        for form in FORMS {
            let (with, made) = added(Some(form), &entry()).unwrap();
            let (before, after): (Value, Value) = (serde_json::from_str(form).unwrap(), serde_json::from_str(&with).expect(&with));
            let list = after["hooks"][EVENT].as_array().unwrap();
            assert_eq!(list.last(), Some(&entry()), "{with}");
            // Nothing else is another.
            let mut less = after.clone();
            less["hooks"][EVENT].as_array_mut().unwrap().pop();
            if made >= Made::Event {
                less["hooks"].as_object_mut().unwrap().remove(EVENT);
            }
            if made >= Made::Hooks {
                less.as_object_mut().unwrap().remove("hooks");
            }
            assert_eq!(less, before, "{with}");
            assert_eq!(without(&with, &entry(), made), Some(Left::Text(form.into())), "{with}");
            assert_eq!(without(form, &entry(), made), Some(Left::Same));
            // One that is there is not added again.
            assert_eq!(added(Some(&with), &entry()).unwrap(), (with.clone(), Made::Entry));
            // What was added since stays.
            let (more, _) = added(Some(&with), &json!({"mine": 1})).unwrap();
            let Some(Left::Text(left)) = without(&more, &entry(), made) else { panic!("{more}") };
            let left: Value = serde_json::from_str(&left).expect(&left);
            assert_eq!(left["hooks"][EVENT].as_array().unwrap().last(), Some(&json!({"mine": 1})));
        }
        let (whole, made) = added(None, &entry()).unwrap();
        assert_eq!((made, without(&whole, &entry(), made)), (Made::File, Some(Left::None)));
    }

    #[test]
    fn an_entry_is_set_out_as_its_neighbours() {
        let (with, _) = added(Some("{\n  \"model\": \"opus\"\n}\n"), &json!({"a": 1})).unwrap();
        assert_eq!(with, "{\n  \"model\": \"opus\",\n  \"hooks\": {\n    \"PermissionRequest\": [\n      {\n        \"a\": 1\n      }\n    ]\n  }\n}\n");
        assert_eq!(added(Some("{\"a\":1}"), &json!({"a": 1})).unwrap().0, "{\"a\":1,\"hooks\": {\"PermissionRequest\":[{\"a\":1}]}}");
    }

    #[test]
    fn settings_that_cannot_be_read_for_certain_are_left_alone() {
        for bad in ["", "[]", "// note\n{}", "{\"a\":1,}", "{\"hooks\":[]}", "{\"hooks\":{\"PermissionRequest\":{}}}", "{\"a\":1,\"a\":2}", "{\"hooks\":{},\"h\\u006foks\":{}}", "\u{feff}{}"] {
            assert_eq!(added(Some(bad), &entry()), None, "{bad}");
        }
    }

    struct Box(PathBuf);

    impl Box {
        fn new(tag: &str) -> Box {
            let dir = std::env::temp_dir().join(format!("hooks-{tag}-{}-{}", std::process::id(), crate::util::now()));
            std::fs::create_dir_all(dir.join("home/.claude")).unwrap();
            std::fs::create_dir_all(dir.join("state")).unwrap();
            Box(dir.canonicalize().unwrap())
        }

        fn at(&self, what: &str) -> PathBuf {
            self.0.join(what)
        }

        fn with<T>(&self, program: &str, what: impl FnOnce(&Hooks) -> T) -> T {
            what(&Hooks { home: &self.at("home"), state_dir: &self.at("state"), program: Path::new(program), elsewhere: false })
        }

        fn read(&self) -> Option<String> {
            std::fs::read_to_string(self.at("home/.claude/settings.json")).ok()
        }
    }

    impl Drop for Box {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn a_hook_comes_and_goes_with_what_a_phone_is_allowed() {
        let b = Box::new("life");
        let file = b.at("home/.claude/settings.json");
        assert_eq!(b.with("/p/x", |h| (h.found(), h.settle(true), h.settle(false))), (vec![(Agent::Claude, false)], vec![], vec![]));
        assert_eq!(b.read(), None, "nothing is added by itself");

        // No file at first: none afterwards.
        assert_eq!(b.with("/p/x", |h| (h.add(), h.found(), h.add())), (vec![], vec![(Agent::Claude, true)], vec![]));
        assert_eq!(b.read().unwrap().matches("agent-event").count(), 1);
        assert_eq!(b.with("/p/x", |h| h.settle(false)), []);
        assert!(!file.exists() && !b.at("state").join(NOTES).exists());

        let mine = "{\n  \"env\": {\"TOKEN\": \"secret\"}\n}\n";
        std::fs::write(&file, mine).unwrap();
        #[cfg(unix)]
        std::fs::set_permissions(&file, std::os::unix::fs::PermissionsExt::from_mode(0o640)).unwrap();
        b.with("/p/x", |h| h.add());
        assert!(!std::fs::read_to_string(b.at("state").join(NOTES)).unwrap().contains("secret"));
        // Beacon is elsewhere after an update.
        assert_eq!(b.with("/q/x", |h| h.settle(true)), []);
        assert!(b.read().unwrap().contains("/q/x") && !b.read().unwrap().contains("/p/x"));
        // Uninstalled, and installed again while the phone is allowed.
        b.with("", |h| h.remove(true));
        assert_eq!(b.read().unwrap(), mine);
        b.with("/q/x", |h| h.settle(true));
        assert!(b.read().unwrap().contains("agent-event"));
        // The person takes it out: it stays out until it is asked for again.
        std::fs::write(&file, mine).unwrap();
        assert_eq!(b.with("/q/x", |h| (h.found(), h.settle(true))), (vec![(Agent::Claude, false)], vec![]));
        assert_eq!(b.with("/z/x", |h| h.settle(true)), []);
        assert_eq!(b.read().unwrap(), mine);
        b.with("/z/x", |h| h.add());
        b.with("/z/x", |h| h.settle(false));
        assert_eq!(b.read().unwrap(), mine);
        #[cfg(unix)]
        assert_eq!(std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(&file).unwrap().permissions()) & 0o777, 0o640);
        assert_eq!(std::fs::read_dir(b.at("home/.claude")).unwrap().count(), 1, "no copy or temporary file is left");
    }

    #[test]
    fn an_edit_that_was_cut_short_is_finished() {
        let b = Box::new("cut");
        std::fs::write(b.at("home/.claude/settings.json"), "{}").unwrap();
        let cut = |b: &Box| {
            let path = b.at("state").join(NOTES);
            let mut notes: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
            notes[0]["state"] = json!("adding");
            std::fs::write(&path, notes.to_string()).unwrap();
        };
        // After the file was written, and before.
        for written in [true, false] {
            b.with("/p/x", |h| h.add());
            cut(&b);
            if !written {
                std::fs::write(b.at("home/.claude/settings.json"), "{}").unwrap();
            }
            assert_eq!(b.with("/p/x", |h| (h.settle(true), h.found())), (vec![], vec![(Agent::Claude, true)]));
            assert_eq!(b.read().unwrap().matches("agent-event").count(), 1);
            b.with("/p/x", |h| h.settle(false));
            assert_eq!(b.read().unwrap(), "{}");
        }
    }

    #[test]
    fn one_the_person_took_out_stays_out_after_an_uninstall() {
        let b = Box::new("hand");
        let file = b.at("home/.claude/settings.json");
        std::fs::write(&file, "{}").unwrap();
        b.with("/p/x", |h| h.add());
        std::fs::write(&file, "{}").unwrap();
        // As Windows's installer does before each install.
        assert_eq!(b.with("", |h| h.remove(true)), []);
        assert_eq!(b.with("/p/x", |h| h.settle(true)), []);
        assert_eq!(b.read().unwrap(), "{}");
        // Uninstalled twice, it is still the uninstall that took it out.
        b.with("/p/x", |h| h.add());
        b.with("", |h| (h.remove(true), h.remove(true)));
        b.with("/p/x", |h| h.settle(true));
        assert!(b.read().unwrap().contains("agent-event"));
    }

    /// Beacon ends between taking an entry out and what comes next: the edit of the settings that
    /// follows fails here, and the note is all that the next start has.
    #[test]
    fn an_entry_that_is_out_for_a_moment_is_still_known() {
        let b = Box::new("between");
        let file = b.at("home/.claude/settings.json");
        std::fs::write(&file, "{}").unwrap();
        b.with("/p/x", |h| h.add());
        let note = b.with("/p/x", |h| h.notes()).remove(0);
        // The program moved, or Beacon is being uninstalled.
        b.with("/q/x", |h| h.move_out(Agent::Claude, &note)).unwrap();
        assert_eq!(b.read().unwrap(), "{}");
        assert_eq!(b.with("/q/x", |h| (h.settle(true), h.found())), (vec![], vec![(Agent::Claude, true)]));
        assert!(b.read().unwrap().contains("/q/x"));

        // The new entry can't be added: it is tried again at the next start.
        let big = format!("{{\"a\":\"{}\"}}", "x".repeat(SETTINGS as usize - 300));
        std::fs::write(&file, &big).unwrap();
        b.with("/p/x", |h| h.add());
        assert_eq!(b.with("/p/x", |h| h.found()), vec![(Agent::Claude, true)]);
        assert_eq!(b.with(&format!("/{}/x", "q".repeat(300)), |h| h.settle(true)), [(Agent::Claude, Why::Place)]);
        assert_eq!(b.read().unwrap(), big);
        assert_eq!(b.with("/p/x", |h| (h.settle(true), h.found())), (vec![], vec![(Agent::Claude, true)]));
        b.with("/p/x", |h| h.settle(false));
        assert_eq!(b.read().unwrap(), big);
        assert!(!b.at("state").join(NOTES).exists());
    }

    #[test]
    fn what_was_added_can_always_be_taken_out() {
        let b = Box::new("large");
        let file = b.at("home/.claude/settings.json");
        let of = |size: usize| format!("{{\"a\":\"{}\"}}", "x".repeat(size - 8));
        std::fs::write(&file, of(100)).unwrap();
        b.with("/p/x", |h| h.add());
        let takes = b.read().unwrap().len() - 100;
        b.with("/p/x", |h| h.settle(false));
        for (size, fits) in [(SETTINGS as usize - takes, true), (SETTINGS as usize - takes + 1, false), (SETTINGS as usize, false)] {
            std::fs::write(&file, of(size)).unwrap();
            assert_eq!(b.with("/p/x", |h| h.add()), if fits { vec![] } else { vec![(Agent::Claude, Why::Place)] });
            assert_eq!(b.read().unwrap().contains("agent-event"), fits);
            assert_eq!(b.with("/p/x", |h| h.settle(false)), []);
            assert_eq!(b.read().unwrap(), of(size));
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_link_is_followed_inside_the_home_only() {
        let b = Box::new("link");
        let (link, inside, outside) = (b.at("home/.claude/settings.json"), b.at("home/dots.json"), b.at("other.json"));
        for (to, fine) in [(&inside, true), (&outside, false)] {
            std::fs::write(to, "{}").unwrap();
            let _ = std::fs::remove_file(&link);
            std::os::unix::fs::symlink(to, &link).unwrap();
            assert_eq!(b.with("/p/x", |h| h.add()).is_empty(), fine);
            assert!(std::fs::symlink_metadata(&link).unwrap().is_symlink());
            assert_eq!(std::fs::read_to_string(to).unwrap().contains("agent-event"), fine);
            b.with("/p/x", |h| h.settle(false));
            assert_eq!(std::fs::read_to_string(to).unwrap(), "{}");
        }
    }

    #[test]
    fn the_command_holds_odd_folders() {
        let b = Box::new("command");
        let hooks = Hooks { home: &b.at("home"), state_dir: Path::new("/it's here"), program: Path::new("/my apps/x"), elsewhere: true };
        let run = &hooks.entry(Agent::Claude)["hooks"][0];
        if OS == Os::Windows {
            assert_eq!((&run["command"], &run["args"]), (&json!("/my apps/x"), &json!(["agent-event", "claude-code", "--state-dir", "/it's here"])));
        } else {
            assert_eq!(run["command"], r"'/my apps/x' agent-event claude-code --state-dir '/it'\''s here' 2>/dev/null || true");
        }
        assert_eq!((&run["timeout"], &hooks.entry(Agent::Qwen)["hooks"][0]["timeout"]), (&json!(3600), &json!(60000)));
    }
}
