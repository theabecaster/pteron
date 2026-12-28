//! One plain line for a request, and what Beacon recognizes in it (docs/helper.md, "The line above
//! a request"). Fixed rules (explain/rules.rs) read the command itself: what the agent says of it
//! counts for nothing. Where no rule fits for certain the line is "Run a command".
//!
//! The line says what is asked for, not what will come of it, and nothing here says or hints that a
//! request does no harm: that nothing was found means only that.
//!
//! The reader knows a strict part of the shell's language and never runs anything. It goes over the
//! text once, without calling itself, and not at all over a text that is too long. What it doesn't
//! know makes a command `unclear`, but is still searched for programs that matter.

mod rules;

use super::choice::plain;

/// The longest command that is read, in bytes.
const LONGEST: usize = 8 << 10;
/// The most characters of the line, of a name in it and of a finding, and the most findings.
const TEXT: usize = 200;
const NAME: usize = 60;
const FINDING: usize = 80;
const FINDINGS: usize = 5;
/// So many blanks in a row can push the rest of a command out of sight.
pub const BLANKS: usize = 8;

/// The line for a tool whose name can't stand in one.
pub const NAMELESS: &str = "Use a tool";

/// Something Beacon recognized in a request.
#[derive(Clone, Debug, PartialEq)]
pub struct Finding {
    pub name: &'static str,
    pub text: String,
    /// It is allowed in the sheet only, not from a notification.
    pub sheet: bool,
}

/// What a request is about, for a notification that doesn't show it: "Wants to …".
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Kind {
    Command,
    Change,
    Write,
    Read,
    Page,
    Search,
    Network,
    #[default]
    Tool,
}

impl Kind {
    pub fn wants(self) -> &'static str {
        match self {
            Kind::Command => "Wants to run a command. Open to read it.",
            Kind::Change => "Wants to change a file. Open to read it.",
            Kind::Write => "Wants to write a file. Open to read it.",
            Kind::Read => "Wants to read a file. Open to read it.",
            Kind::Page => "Wants to open a web page. Open to read it.",
            Kind::Search => "Wants to search the web. Open to read it.",
            Kind::Network => "Wants to reach the network. Open to read it.",
            Kind::Tool => "Wants to use a tool. Open to read it.",
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Summary {
    pub kind: Kind,
    pub text: String,
    /// Those of the kind `sheet` first.
    pub findings: Vec<Finding>,
}

/// Where a request would run.
#[derive(Clone, Copy)]
pub struct At<'a> {
    pub folder: Option<&'a str>,
    /// The user's home folder, for `~`.
    pub home: &'a str,
}

/// A file that would change.
pub enum Change<'a> {
    /// So many lines go and so many come. True: everywhere the text is.
    Edited(usize, usize, bool),
    /// With so many lines.
    Written(usize),
    Deleted,
    MovedTo(&'a str),
}

/// What is asked for.
pub enum Request<'a> {
    Command(&'a str),
    /// A command of a shell there are no rules for.
    OtherShell,
    /// Of a command that Codex runs through a shell. Only the line is about what is in its quotes.
    Codex(&'a str),
    Host(&'a str),
    Files(Vec<(&'a str, Change<'a>)>),
    Read(&'a str),
    Page(&'a str),
    Search,
    Tool(&'a str),
}

/// The line and the findings. `unlimited`: it asks to run without the limits the agent has.
pub fn explain(request: &Request, at: At, unlimited: bool) -> Summary {
    let mut found = Found { at, all: vec![] };
    if unlimited {
        found.note("unlimited", "Asks to run without its usual limits".into(), true);
    }
    let (kind, line, fallback) = match request {
        Request::Command(c) => (Kind::Command, command(c, false, &mut found), "Run a command"),
        Request::Codex(c) => (Kind::Command, command(c, true, &mut found), "Run a command"),
        Request::OtherShell => {
            found.unclear();
            (Kind::Command, None, "Run a command")
        }
        Request::Host(host) => (Kind::Network, is_host(host).then(|| format!("Connect to {host}")), "Connect to another computer"),
        Request::Files(files) => (if let [(_, Change::Written(_))] = files[..] { Kind::Write } else { Kind::Change }, changed(files, &mut found), "Change files"),
        Request::Read(path) => (Kind::Read, found.shown(path).map(|p| format!("Read {p}")), "Read a file"),
        Request::Page(url) => (Kind::Page, host_of(url).map(|h| format!("Open a page at {h}")), "Open a web page"),
        Request::Search => (Kind::Search, None, "Search the web"),
        Request::Tool(name) => (Kind::Tool, is_name(name).then(|| format!("Use the tool {name}")), NAMELESS),
    };
    let text = line.filter(|l| l.chars().count() <= TEXT).unwrap_or_else(|| fallback.into());
    let mut findings = found.all;
    findings.sort_by_key(|f| !f.sheet);
    findings.truncate(FINDINGS);
    Summary { kind, text, findings }
}

// MARK: What is found

struct Found<'a> {
    at: At<'a>,
    all: Vec<Finding>,
}

impl Found<'_> {
    fn note(&mut self, name: &'static str, text: String, sheet: bool) {
        if !self.all.iter().any(|f| f.name == name) {
            self.all.push(Finding { name, text, sheet });
        }
    }

    fn unclear(&mut self) {
        self.note("unclear", "Hard to check. Read it closely.".into(), true);
    }

    /// `words` and the folder's own name, for a finding. One that would be too long names no folder.
    fn of_folder(&self, words: &str) -> String {
        let own = self.at.folder.and_then(|f| if f == self.at.home { Some("~".into()) } else { f.rsplit(['/', '\\']).find(|n| !n.is_empty()).and_then(name) });
        let text = own.map(|own| format!("{words} {own}")).filter(|t| t.chars().count() <= FINDING);
        text.unwrap_or_else(|| format!("{words} this folder"))
    }

    /// Something at `path`, by what runs in `from`, is deleted.
    fn deletes(&mut self, path: &str, from: Option<&str>) {
        let (Some(folder), Some(there)) = (self.at.folder.and_then(|f| resolved(f, None, self.at.home)), resolved(path, from, self.at.home)) else {
            return self.note("deletes_outside", "Deletes files, and it isn't known where".into(), true);
        };
        // All that is in a folder is as good as the folder.
        let there = if let [folders @ .., last] = &there[..] { if last.chars().all(|c| c == '*' || c == '.') { folders } else { &there[..] } } else { &there[..] };
        let text = if there.last().is_some_and(|n| n == ".git") {
            "Deletes the project's history".into()
        } else if there == folder {
            self.of_folder("Deletes all of")
        } else if !there.starts_with(&folder[..]) {
            self.of_folder("Deletes outside")
        } else {
            return;
        };
        self.note("deletes_outside", text, true);
    }

    /// Something at `path` is written or changed.
    fn changes(&mut self, path: &str, from: Option<&str>) {
        let Some(folder) = self.at.folder.and_then(|f| resolved(f, None, self.at.home)) else { return };
        if !resolved(path, from, self.at.home).is_some_and(|there| there.starts_with(&folder)) {
            let text = self.of_folder("Changes files outside");
            self.note("outside", text, false);
        }
    }

    /// A path of a tool as the line has it: from the folder on where it is in there.
    fn shown(&self, path: &str) -> Option<String> {
        let within = |folder: &str| path.strip_prefix(folder).and_then(|rest| rest.strip_prefix(['/', '\\'])).filter(|rest| !rest.is_empty());
        if let Some(rest) = self.at.folder.filter(|f| f.len() > 1).and_then(within) {
            return name(rest);
        }
        name(&tilde(path, self.at.home))
    }
}

/// `path` with `~` for the home folder.
pub fn tilde(path: &str, home: &str) -> String {
    match path.strip_prefix(home).filter(|_| home.len() > 1) {
        Some("") => "~".into(),
        Some(rest) if rest.starts_with(['/', '\\']) => format!("~{rest}"),
        _ => path.into(),
    }
}

/// The folders on the way to `path` and its own name, from the root on, as text: links are not
/// followed. None: where it is can't be told.
fn resolved(path: &str, from: Option<&str>, home: &str) -> Option<Vec<String>> {
    let is_root = |p: &str| p.starts_with(['/', '\\']) || p.as_bytes().get(1) == Some(&b':');
    let whole = match path.strip_prefix('~') {
        Some(rest) if rest.is_empty() || rest.starts_with('/') => format!("{home}{rest}"),
        Some(_) => return None,
        None if is_root(path) => path.into(),
        None => format!("{}/{path}", from?),
    };
    if !is_root(&whole) {
        return None;
    }
    let mut found: Vec<String> = vec![];
    for part in whole.split(['/', '\\']) {
        match part {
            "" | "." => {}
            ".." => drop(found.pop()),
            part => found.push(part.into()),
        }
    }
    Some(found)
}

// MARK: Names

/// A name as the line has it. None: it is too long, or it could be read as something else.
fn name(text: &str) -> Option<String> {
    let odd = |c: char| c.is_control() || matches!(c, '"' | '“' | '”');
    if text.is_empty() || text.chars().count() > NAME || text.contains(odd) || plain(text) != text {
        return None;
    }
    // Where it ends has to be seen.
    let plain = text.chars().all(|c| !c.is_whitespace() && c != ',');
    Some(if plain { text.into() } else { format!("\"{text}\"") })
}

/// Several of them: up to three by name, more by number.
fn names(all: &[&str], one: &str, more: &str) -> Option<String> {
    let known: Option<Vec<String>> = all.iter().map(|n| name(n)).collect();
    Some(match (all.len(), known) {
        (0, _) => return None,
        (1, Some(n)) => n[0].clone(),
        (2, Some(n)) => format!("{} and {}", n[0], n[1]),
        (3, Some(n)) => format!("{}, {} and {}", n[0], n[1], n[2]),
        (1, None) => format!("1 {one}"),
        (n, _) => format!("{n} {more}"),
    })
}

/// The name of a tool.
fn is_name(text: &str) -> bool {
    (1..=NAME).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-.:".contains(&b))
}

/// A host as it has to be for a person to know it: nothing that only looks like one.
fn is_host(text: &str) -> bool {
    let (host, port) = text.split_once(':').unwrap_or((text, "1"));
    let fine = |part: &str| !part.is_empty() && !part.starts_with('-') && !part.ends_with('-') && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-');
    host.len() <= NAME && host.split('.').all(fine) && port.len() <= 5 && !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit())
}

/// The host of a web address.
fn host_of(url: &str) -> Option<&str> {
    let rest = url.strip_prefix("https://").or_else(|| url.strip_prefix("http://"))?;
    let host = rest.split(['/', '?', '#']).next()?;
    (is_host(host) && !rest.contains('\\')).then_some(host)
}

fn lines(n: usize) -> String {
    format!("{n} line{}", if n == 1 { "" } else { "s" })
}

/// How many lines a text has.
pub fn count(text: &str) -> usize {
    text.strip_suffix('\n').unwrap_or(text).split('\n').filter(|_| !text.is_empty()).count()
}

fn changed(files: &[(&str, Change)], found: &mut Found) -> Option<String> {
    let from = found.at.folder;
    for (path, change) in files {
        match change {
            Change::Deleted => found.deletes(path, from),
            Change::MovedTo(to) => {
                found.changes(path, from);
                found.changes(to, from);
            }
            _ => found.changes(path, from),
        }
    }
    let [(path, change)] = files else { return Some(format!("Change {} files", files.len())).filter(|_| !files.is_empty()) };
    let path = found.shown(path)?;
    Some(match change {
        Change::Edited(out, new, everywhere) => format!("Change {path}: {} out, {} in{}", lines(*out), lines(*new), if *everywhere { ", everywhere they are" } else { "" }),
        Change::Written(n) => format!("Write the file {path}, {}", lines(*n)),
        Change::Deleted => format!("Delete {path}"),
        Change::MovedTo(to) => format!("Change {path} and move it to {}", found.shown(to)?),
    })
}

// MARK: Reading a command

/// A word of a command, as its program would be given it.
#[derive(Clone, Debug, Default, PartialEq)]
struct Word {
    text: String,
    /// A variable is in it, so the text isn't what the program gets.
    varies: bool,
    /// It has several lines.
    lines: bool,
    /// Some of it is in quotes or marked.
    quoted: bool,
    /// It begins as `NAME=` does, whatever is in quotes after that.
    assigns: bool,
}

/// What stands after a command.
#[derive(Clone, Copy, Debug, PartialEq)]
enum After {
    /// The end, or `;`.
    End,
    And,
    Or,
    Pipe,
    /// `&`.
    Beside,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Way {
    Over,
    Append,
    From,
}

#[derive(Debug, PartialEq)]
struct Part {
    words: Vec<Word>,
    /// Where its output goes, or its input is from. What goes nowhere isn't here.
    files: Vec<(Way, Word)>,
    after: After,
}

struct Read {
    parts: Vec<Part>,
    /// All of it is understood.
    clear: bool,
    /// The words that follow each place where a command stands within another.
    within: Vec<String>,
}

/// Reads a command. What isn't understood counts as text or as the end of a command, so that the
/// programs after it are still found.
fn read(text: &str) -> Read {
    let mut r = Read { parts: vec![], clear: true, within: vec![] };
    let mut part = Part { words: vec![], files: vec![], after: After::End };
    let mut word: Option<Word> = None;
    let mut to: Option<Way> = None;
    let mut rest = text;
    let mut blanks = 0;
    // Ends the word that is being read.
    fn end(word: &mut Option<Word>, part: &mut Part, to: &mut Option<Way>) {
        let Some(w) = word.take() else { return };
        match to.take() {
            Some(way) => part.files.push((way, w)),
            None => part.words.push(w),
        }
    }
    while let Some(c) = rest.chars().next() {
        let next = &rest[c.len_utf8()..];
        blanks = if c == ' ' || c == '\t' { blanks + 1 } else { 0 };
        r.clear &= blanks < BLANKS;
        let step = |r: &mut Read, part: &mut Part, word: &mut Option<Word>, to: &mut Option<Way>, after: After| {
            end(word, part, to);
            // Something has to stand before it, and after a redirect.
            r.clear &= !part.words.is_empty() && to.take().is_none();
            let done = std::mem::replace(part, Part { words: vec![], files: vec![], after: After::End });
            if !done.words.is_empty() || !done.files.is_empty() {
                r.parts.push(Part { after, ..done });
            }
        };
        rest = match c {
            ' ' | '\t' => {
                end(&mut word, &mut part, &mut to);
                next
            }
            '\'' => {
                let (inside, after) = next.split_once('\'').unwrap_or_else(|| {
                    r.clear = false;
                    (next, "")
                });
                let w = word.get_or_insert_default();
                w.text.push_str(inside);
                w.lines |= inside.contains('\n');
                w.quoted = true;
                r.clear &= !has_blanks(inside);
                after
            }
            '"' => {
                let w = word.get_or_insert_default();
                w.quoted = true;
                in_quotes(next, w, &mut r.clear, &mut r.within)
            }
            '\\' => {
                let Some(marked) = next.chars().next().filter(|c| *c != '\n') else {
                    r.clear = false;
                    rest = next;
                    continue;
                };
                let w = word.get_or_insert_default();
                w.text.push(marked);
                w.quoted = true;
                &next[marked.len_utf8()..]
            }
            '$' => {
                let named = next.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_');
                r.clear &= named;
                if next.starts_with('(') {
                    r.within.push(first(&next[1..]));
                }
                let w = word.get_or_insert_default();
                w.text.push('$');
                w.varies = true;
                next
            }
            '&' if next.starts_with('&') => {
                step(&mut r, &mut part, &mut word, &mut to, After::And);
                &next[1..]
            }
            '|' if next.starts_with('|') => {
                step(&mut r, &mut part, &mut word, &mut to, After::Or);
                &next[1..]
            }
            ';' | '|' | '&' => {
                r.clear &= !(c == '&' && next.starts_with('>')) && !(c == '|' && next.starts_with('&'));
                let after = match c {
                    ';' => After::End,
                    '|' => After::Pipe,
                    _ => After::Beside,
                };
                step(&mut r, &mut part, &mut word, &mut to, after);
                next
            }
            '>' | '<' => {
                let errors = word.take_if(|w| c == '>' && w.text == "2" && !w.quoted).is_some();
                // Another number names a way out that no line tells of.
                r.clear &= !word.as_ref().is_some_and(|w| !w.quoted && w.text.bytes().all(|b| b.is_ascii_digit()));
                end(&mut word, &mut part, &mut to);
                r.clear &= to.is_none();
                if next.starts_with('(') {
                    r.within.push(first(&next[1..]));
                }
                let nowhere = |rest: &'_ str| rest.trim_start_matches(' ').strip_prefix("/dev/null").filter(|r| r.is_empty() || r.starts_with([' ', ';', '|', '&'])).map(str::len);
                if errors {
                    match (next.strip_prefix("&1"), nowhere(next)) {
                        (Some(rest), _) if rest.is_empty() || rest.starts_with([' ', ';', '|', '&']) => rest,
                        (_, Some(left)) => &next[next.len() - left..],
                        _ => {
                            r.clear = false;
                            next
                        }
                    }
                } else if c == '<' {
                    r.clear &= !next.starts_with(['<', '>', '&', '(']);
                    to = Some(Way::From);
                    next
                } else if let Some(left) = nowhere(next) {
                    &next[next.len() - left..]
                } else if let Some(rest) = next.strip_prefix('>') {
                    r.clear &= !rest.starts_with(['>', '&', '|', '(']);
                    to = Some(Way::Append);
                    rest
                } else {
                    r.clear &= !next.starts_with(['&', '|', '(']);
                    to = Some(Way::Over);
                    next
                }
            }
            '\n' | '\r' | '(' | ')' | '`' => {
                r.clear = false;
                if c == '`' {
                    r.within.push(first(next));
                }
                step(&mut r, &mut part, &mut word, &mut to, After::End);
                next
            }
            // By itself this pair is text, by which `find` and `xargs` know a place.
            '{' if next.starts_with('}') => {
                word.get_or_insert_default().text.push_str("{}");
                &next[1..]
            }
            // Braces make words of one, and a comment says what nothing does.
            '{' | '}' => {
                r.clear = false;
                end(&mut word, &mut part, &mut to);
                next
            }
            '#' | '=' if word.is_none() => {
                r.clear = false;
                word.get_or_insert_default().text.push(c);
                next
            }
            c => {
                let w = word.get_or_insert_default();
                let name = w.text.strip_suffix('+').unwrap_or(&w.text);
                w.assigns |= c == '=' && !w.quoted && !w.varies && !name.starts_with(|c: char| c.is_ascii_digit()) && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_');
                w.text.push(c);
                next
            }
        };
    }
    end(&mut word, &mut part, &mut to);
    r.clear &= to.is_none();
    if !part.words.is_empty() || !part.files.is_empty() {
        r.clear &= !part.words.is_empty();
        r.parts.push(part);
    } else if r.parts.last().is_some_and(|p| ![After::End, After::Beside].contains(&p.after)) {
        r.clear = false;
    }
    r
}

/// Reads on after a double quote, and gives what follows the one that ends it.
fn in_quotes<'a>(text: &'a str, word: &mut Word, clear: &mut bool, within: &mut Vec<String>) -> &'a str {
    let mut rest = text;
    let mut blanks = 0;
    while let Some(c) = rest.chars().next() {
        let next = &rest[c.len_utf8()..];
        blanks = if c == ' ' || c == '\t' { blanks + 1 } else { 0 };
        *clear &= blanks < BLANKS;
        rest = match c {
            '"' => return next,
            '\\' if next.starts_with(['$', '`', '"', '\\']) => {
                word.text.push_str(&next[..1]);
                &next[1..]
            }
            '$' => match message(next) {
                Some((text, after)) => {
                    word.text.push_str(text);
                    word.lines = true;
                    after
                }
                None => {
                    *clear &= next.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_');
                    if next.starts_with('(') {
                        within.push(first(&next[1..]));
                    }
                    word.text.push('$');
                    word.varies = true;
                    next
                }
            },
            '`' => {
                *clear = false;
                within.push(first(next));
                next
            }
            c => {
                // A backslash before the end of a line joins two.
                *clear &= !(c == '\\' && next.starts_with('\n'));
                word.lines |= c == '\n';
                word.text.push(c);
                next
            }
        };
    }
    *clear = false;
    rest
}

/// The text of `$(cat <<'EOF' … EOF)`, by which Claude Code gives a message of several lines, and what
/// follows it. In it nothing stands for something else.
fn message(after_dollar: &str) -> Option<(&str, &str)> {
    let (mark, rest) = after_dollar.strip_prefix("(cat <<'")?.split_once("'\n")?;
    (!mark.is_empty() && mark.len() <= 20 && mark.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')).then_some(())?;
    let (text, rest) = rest.split_once(&format!("\n{mark}\n"))?;
    Some((text, rest.trim_start_matches([' ', '\n']).strip_prefix(')')?))
}

/// The word that begins here, up to a blank.
fn first(text: &str) -> String {
    text.trim_start().split(|c: char| c.is_whitespace() || c == ')').next().unwrap_or("").chars().take(NAME).collect()
}

fn has_blanks(text: &str) -> bool {
    let mut run = 0;
    text.chars().any(|c| {
        run = if c == ' ' || c == '\t' { run + 1 } else { 0 };
        run >= BLANKS
    })
}

// MARK: The line of a command

/// The shells that Codex starts a command with.
const CODEX_SHELLS: [&str; 5] = ["/bin/bash", "/bin/zsh", "/bin/sh", "/usr/bin/bash", "/usr/bin/zsh"];
/// What may stand before a program and change nothing that a line says.
const SETTINGS: [&str; 5] = ["CI", "NO_COLOR", "FORCE_COLOR", "RUST_BACKTRACE", "NODE_ENV"];

/// The line of a command, if every part of it is known.
fn command(text: &str, codex: bool, found: &mut Found) -> Option<String> {
    if text.len() > LONGEST {
        found.unclear();
        rules::Look::new(found, None).search(text);
        return Some("Run a long command".into());
    }
    let mut r = read(text);
    let mut seen = plain(text) == text;
    if codex && r.clear {
        // Its own shell, and in its one word what is asked for.
        if let [Part { words, files, .. }] = &r.parts[..] {
            if let ([shell, flag, inner], true) = (&words[..], files.is_empty()) {
                if CODEX_SHELLS.contains(&shell.text.as_str()) && flag.text == "-lc" && !inner.varies {
                    let inner = inner.text.clone();
                    seen &= plain(&inner) == inner;
                    r = read(&inner);
                }
            }
        }
    }
    // `cd x && …`: the rest runs there. It is still measured against the folder that was asked for.
    let mut folder = found.at.folder.map(String::from);
    let mut into = None;
    let mut parts = &r.parts[..];
    if let [Part { words, files, after: After::And }, more @ ..] = parts {
        if let ([cd, to], true, false) = (&words[..], files.is_empty(), more.is_empty()) {
            if cd.text == "cd" && !to.varies && !to.lines && !to.text.starts_with('-') {
                folder = resolved(&to.text, folder.as_deref(), found.at.home).map(|p| format!("/{}", p.join("/")));
                into = Some(name(&to.text));
                parts = more;
            }
        }
    }
    let mut look = rules::Look::new(found, folder);
    look.clear = r.clear && seen;
    look.over(parts, &r.within);
    let (clear, notes) = (look.clear, look.notes);
    if !clear {
        found.unclear();
    }
    let line = if clear { line(parts, into) } else { None };
    if line.is_none() {
        for (name, text) in notes {
            found.note(name, text.into(), false);
        }
    }
    let runs = parts.iter().filter(|p| p.after != After::Pipe).count();
    line.or_else(|| (clear && runs > 1).then(|| format!("Run {runs} commands")))
}

/// `into`: the folder it goes into first, None in it when that can't be named.
fn line(parts: &[Part], into: Option<Option<String>>) -> Option<String> {
    let mut said: Vec<String> = vec![];
    let mut before: Option<&Part> = None;
    for pipe in parts.split_inclusive(|p| p.after != After::Pipe) {
        if said.len() == 3 || !matches!(pipe.last()?.after, After::End | After::And) {
            return None;
        }
        said.push(rules::pipe(pipe, before)?);
        before = pipe.first();
    }
    let end = match into {
        None => String::new(),
        Some(folder) => format!(", in {}", folder?),
    };
    let small = |s: &str| format!("{}{}", s[..1].to_ascii_lowercase(), &s[1..]);
    let text = match &said[..] {
        [a] => a.clone(),
        [a, b] => format!("{a}, then {}", small(b)),
        [a, b, c] => format!("{a}, {}, then {}", small(b), small(c)),
        _ => return None,
    };
    Some(text + &end)
}

#[cfg(test)]
mod tests;
