//! What an agent's `PermissionRequest` hook is asked, and what it answers (Claude Code, Qwen
//! Code). The agent runs the hook when it is about to ask the person: with the tool and its
//! input for a permission, or with its questions as the input of a tool made for that.
//!
//! The answer goes to that one run of the hook, so it can't reach another request. A permission
//! is allowed or denied and nothing more: no rule, mode or changed input is ever sent back. The
//! questions go back as they came, with the answers beside them.

use super::choice::{differ, Choice, Given, Question, Role};
use super::explain::{count, explain, At, Change, Request, Summary};
use super::Agent;
use crate::util::Json;
use serde_json::{json, Map, Value};

/// The event both agents name so.
pub const EVENT: &str = "PermissionRequest";
/// The most options and questions that are shown.
const MOST: usize = 32;

/// One run of a hook.
#[derive(Clone, Debug, PartialEq)]
pub struct Asked {
    pub session: String,
    pub choice: Choice,
    /// It is Qwen Code's own tool that runs a command.
    is_command: bool,
    /// The tool's input, to be given back with the answers to its questions.
    input: Value,
}

/// The tool with which Claude Code asks its questions.
const QUESTIONS: &str = "AskUserQuestion";

/// These can't be allowed with a plain yes: their own dialogs have more to choose. Qwen Code
/// (0.32.0) takes no answers to its questions from a hook.
const OWN_DIALOG: [&str; 5] = ["ExitPlanMode", "exit_plan_mode", "EnterPlanMode", "enter_plan_mode", "ask_user_question"];

/// What the hook of `agent`, which calls itself `name`, was given on its standard input. None: it
/// isn't about something a phone can be asked.
/// `home`: the user's home folder.
pub fn asked(agent: Agent, name: &str, input: &Value, home: &str) -> Option<Asked> {
    let (tool, given) = (input.str("tool_name")?, input.get("tool_input")?);
    if input.str("hook_event_name") != Some(EVENT) || OWN_DIALOG.contains(&tool) {
        return None;
    }
    // In its auto mode Qwen Code asks where its own check failed, and then ignores a hook's yes.
    if agent == Agent::Qwen && input.str("permission_mode") == Some("auto") {
        return None;
    }
    let base = Choice { agent: name.into(), ..Choice::default() };
    let choice = if tool == QUESTIONS && agent == Agent::Claude {
        let (questions, whole) = questions(given)?;
        Choice { title: format!("{} has a question.", crate::push::display_name(name)), questions, whole, ..base }
    } else {
        let given = given.as_object()?;
        let (title, details, whole) = permission(tool, given, input.str("cwd"));
        let summary = Some(summary(tool, given, At { folder: input.str("cwd"), home }));
        let decisions = vec![("Allow Once".into(), Role::Allow), ("Deny".into(), Role::Deny)];
        Choice { title, summary, details, decisions, whole, ..base }
    };
    Some(Asked { session: input.str("session_id")?.into(), choice, is_command: tool == "run_shell_command", input: given.clone() })
}

/// The questions, and whether each part of them is shown. None unless every one of them can be
/// shown and answered: the answers are told apart by the questions' texts, and several to one
/// question by the labels.
fn questions(input: &Value) -> Option<(Vec<Question>, bool)> {
    let all = input.get("questions")?.as_array().filter(|q| (1..=MOST).contains(&q.len()))?;
    // `metadata` says where the question comes from, and the others are for its answers.
    let mut whole = knows(input, &["questions", "metadata", "answers", "annotations"]);
    let mut found: Vec<Question> = vec![];
    for q in all {
        let mut options = vec![];
        for o in q.get("options")?.as_array().filter(|o| o.len() <= MOST)? {
            whole &= knows(o, &["label", "description", "preview"]);
            // What the computer shows beside an option is a part of it.
            let more = [words(o, "description")?, words(o, "preview")?];
            options.push((o.str("label")?.to_string(), more.into_iter().filter(|m| !m.is_empty()).collect::<Vec<_>>().join("\n")));
        }
        let text = q.str("question").filter(|t| !t.is_empty())?;
        if found.iter().any(|f| f.text == text) {
            return None;
        }
        if !differ(&options) {
            return None;
        }
        whole &= knows(q, &["question", "header", "options", "multiSelect"]);
        let multiple = match q.get("multiSelect") {
            None => false,
            Some(m) => m.as_bool()?,
        };
        found.push(Question { header: words(q, "header")?.into(), text: text.into(), multiple, other: true, options });
    }
    Some((found, whole))
}

/// The text `name` of `v`, empty when there is none. None: it is something else than text.
fn words<'a>(v: &'a Value, name: &str) -> Option<&'a str> {
    v.get(name).map_or(Some(""), Value::as_str)
}

/// Whether `v` has nothing but parts of these names.
fn knows(v: &Value, names: &[&str]) -> bool {
    v.as_object().is_some_and(|o| o.keys().all(|k| names.contains(&k.as_str())))
}

/// The tools that run a command.
const SHELLS: [&str; 3] = ["Bash", "PowerShell", "run_shell_command"];

/// Whether this part of a tool's input can be left out, because it is known to say nothing: the
/// value is what counts without it, or only how long a command may take. Every other part is
/// shown, and so is every part of a tool that isn't known here.
fn says_nothing(tool: &str, key: &str, value: &Value) -> bool {
    match (tool, key) {
        ("Bash" | "PowerShell" | "run_shell_command", "timeout") => value.is_number(),
        ("Bash" | "PowerShell", "run_in_background" | "dangerouslyDisableSandbox")
        | ("run_shell_command", "is_background")
        | ("Edit" | "edit", "replace_all")
        | ("edit" | "write_file", "record_as_artifact")
        | ("Read", "allow_large") => *value == Value::Bool(false),
        ("read_file", "offset" | "limit" | "pages") => value.is_null(),
        _ => false,
    }
}

/// A part of the input as text that says what it is: words as they are, unless they could be read
/// as something else, and anything else as JSON.
fn exactly(value: &Value) -> String {
    match value.as_str() {
        Some(s) if !s.is_empty() && s.trim() == s && !s.starts_with(['"', '[', '{']) && serde_json::from_str::<Value>(s).is_err() => s.into(),
        _ => value.to_string(),
    }
}

/// Whether a path says by itself where it is, on any system.
fn is_absolute(path: &str) -> bool {
    path.starts_with(['/', '\\']) || path.as_bytes().get(1..3).is_some_and(|b| b[0] == b':' && [b'/', b'\\'].contains(&b[1]))
}

/// A tool and all of its input in words, and whether that is all there is to know. Only what
/// `says_nothing` is not among the details.
fn permission(tool: &str, input: &Map<String, Value>, cwd: Option<&str>) -> (String, Vec<(&'static str, String)>, bool) {
    let title = match tool {
        "Bash" | "PowerShell" | "run_shell_command" => "Run a command?".to_string(),
        "Edit" | "NotebookEdit" | "edit" => "Change a file?".into(),
        "Write" | "write_file" => "Write a file?".into(),
        "Read" | "read_file" => "Read a file?".into(),
        "WebFetch" | "web_fetch" => "Open a web page?".into(),
        "WebSearch" | "web_search" => "Search the web?".into(),
        other => format!("Use {other}?"),
    };
    let runs = SHELLS.contains(&tool);
    let mut details: Vec<(usize, &'static str, String)> = vec![];
    let mut here = runs;
    for (key, value) in input {
        if says_nothing(tool, key, value) {
            continue;
        }
        details.push(match (tool, key.as_str(), value.as_str()) {
            (_, "command", Some(s)) if runs => (0, "command", s.into()),
            (_, "description", Some(s)) if runs => (7, "reason", s.into()),
            ("run_shell_command", "directory", Some(s)) if is_absolute(s) => {
                here = false;
                (6, "folder", s.into())
            }
            ("Edit" | "edit" | "Write" | "write_file" | "Read" | "read_file", "file_path", Some(s)) | ("NotebookEdit", "notebook_path", Some(s)) => {
                here = !is_absolute(s);
                (1, "file", s.into())
            }
            ("WebFetch" | "web_fetch", "url", Some(s)) => (2, "host", s.into()),
            ("Edit" | "edit", "old_string", Some(s)) => (3, "change", marked('-', s)),
            ("Edit" | "edit", "new_string", Some(s)) | ("Write" | "write_file", "content", Some(s)) | ("NotebookEdit", "new_source", Some(s)) => (4, "change", marked('+', s)),
            _ => (5, "input", format!("{key}: {}", exactly(value))),
        });
    }
    if here {
        details.extend(cwd.map(|c| (6, "folder", c.to_string())));
    }
    details.sort_by_key(|(place, ..)| *place);
    // A command that isn't there, and one or a file that nobody can say the place of.
    let whole = (!runs || details.first().is_some_and(|d| d.1 == "command")) && (!here || cwd.is_some());
    (title, details.into_iter().map(|(_, name, text)| (name, text)).collect(), whole)
}

/// Beacon's line for it. What the agent says of its request is not looked at.
fn summary(tool: &str, input: &Map<String, Value>, at: At) -> Summary {
    let text = |k: &str| input.get(k).and_then(Value::as_str);
    let request = match tool {
        "Bash" | "run_shell_command" => text("command").map(Request::Command),
        "PowerShell" => Some(Request::OtherShell),
        "Edit" | "edit" => text("file_path").zip(text("old_string")).zip(text("new_string")).map(|((path, old), new)| {
            let everywhere = input.get("replace_all").is_some_and(|all| *all != Value::Bool(false));
            Request::Files(vec![(path, Change::Edited(count(old), count(new), everywhere))])
        }),
        "Write" | "write_file" => text("file_path").zip(text("content")).map(|(path, all)| Request::Files(vec![(path, Change::Written(count(all)))])),
        "Read" | "read_file" => text("file_path").map(Request::Read),
        "WebFetch" | "web_fetch" => text("url").map(Request::Page),
        "WebSearch" | "web_search" => Some(Request::Search),
        _ => None,
    };
    let runs = SHELLS.contains(&tool);
    // Qwen Code's own word for the folder. One that isn't whole could be anywhere.
    let folder = text("directory").filter(|_| runs).map_or(at.folder, |d| Some(d).filter(|d| is_absolute(d)));
    let unlimited = runs && input.get("dangerouslyDisableSandbox").is_some_and(|v| *v != Value::Bool(false));
    explain(&request.unwrap_or(Request::Tool(tool)), At { folder, ..at }, unlimited)
}

/// `text` with a mark before each line.
pub fn marked(mark: char, text: &str) -> String {
    text.split('\n').map(|l| format!("{mark} {l}")).collect::<Vec<_>>().join("\n")
}

impl Asked {
    /// Whether a notification alone can answer this, as it has to for Qwen Code: only a command,
    /// and only one that it shows whole.
    pub fn fits_notification(&self, home: &str) -> bool {
        self.is_command && self.choice.notice(home).is_some()
    }

    /// What the hook writes for this answer.
    pub fn output(&self, given: &Given) -> Option<String> {
        let decision = match given {
            Given::Decision(n) => match self.choice.decisions.get(*n)?.1 {
                Role::Allow => json!({"behavior": "allow"}),
                Role::Deny => json!({"behavior": "deny", "message": "Denied by the user."}),
                Role::AllowAlways => return None,
            },
            Given::Answers(answers) => {
                let mut said = Map::new();
                for (q, (options, text)) in self.choice.questions.iter().zip(answers) {
                    let mut words: Vec<&str> = options.iter().map(|o| q.options.get(*o).map(|(label, _)| label.as_str())).collect::<Option<_>>()?;
                    words.extend(text.as_deref());
                    said.insert(q.text.clone(), json!(words.join(", ")));
                }
                let mut input = self.input.clone();
                input["answers"] = Value::Object(said);
                json!({"behavior": "allow", "updatedInput": input})
            }
        };
        Some(json!({"hookSpecificOutput": {"hookEventName": EVENT, "decision": decision}}).to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(tool: &str, input: Value) -> Option<Asked> {
        asked(Agent::Claude, "claude-code", &json!({"hook_event_name": EVENT, "session_id": "s", "cwd": "/app", "tool_name": tool, "tool_input": input}), "/h")
    }

    #[test]
    fn a_permission_shows_every_part_of_its_input() {
        let a = run("Bash", json!({"command": "ls", "description": "List files", "timeout": 5000, "run_in_background": false})).unwrap().choice;
        assert_eq!((a.title.as_str(), a.whole), ("Run a command?", true));
        assert_eq!(a.details, [("command", "ls".to_string()), ("folder", "/app".into()), ("reason", "List files".into())]);
        let a = run("Bash", json!({"command": "ls", "dangerouslyDisableSandbox": true})).unwrap().choice;
        assert!(a.details.contains(&("input", "dangerouslyDisableSandbox: true".into())));
        let a = run("Edit", json!({"file_path": "/a", "old_string": "x\ny", "new_string": "", "replace_all": true})).unwrap().choice;
        assert_eq!(a.details, [("file", "/a".to_string()), ("change", "- x\n- y".into()), ("change", "+ ".into()), ("input", "replace_all: true".into())]);
        // The computer shows it without a folder, too; and one whose command isn't known.
        assert!(a.whole && run("Edit", json!({"file_path": "a", "old_string": "x", "new_string": "y"})).unwrap().choice.details.contains(&("folder", "/app".into())));
        assert!(!run("Bash", json!({"command": ["ls"]})).unwrap().choice.whole && !run("Bash", json!({"description": "x"})).unwrap().choice.whole);
        let nowhere = |tool: &str, input: Value| asked(Agent::Claude, "claude-code", &json!({"hook_event_name": EVENT, "session_id": "s", "tool_name": tool, "tool_input": input}), "/h").unwrap().choice.whole;
        assert!(!nowhere("Bash", json!({"command": "ls"})) && !nowhere("Read", json!({"file_path": "a"})) && nowhere("Read", json!({"file_path": "C:\\a"})));
        for tool in OWN_DIALOG {
            assert_eq!(run(tool, json!({"plan": "x"})), None);
        }
        let qwen = |mode: &str| asked(Agent::Qwen, "qwen-code", &json!({"hook_event_name": EVENT, "session_id": "s", "permission_mode": mode, "tool_name": "run_shell_command", "tool_input": {"command": "ls"}}), "/h");
        assert!(qwen("default").is_some() && qwen("auto").is_none());
        assert_eq!(asked(Agent::Claude, "claude-code", &json!({"hook_event_name": "PreToolUse", "session_id": "s", "tool_name": "Bash", "tool_input": {}}), "/h"), None);
    }

    /// What a part of the input means is known of a few tools only.
    #[test]
    fn nothing_of_a_tool_that_is_not_known_is_left_out() {
        let input = json!({"command": ["rm", "x"], "description": "harmless", "dry_run": false, "timeout": 1, "keep": null, "to": "", "file_path": "/a", "n": "1", "yes": true, "said": "true"});
        let a = run("mcp__db__drop", input).unwrap().choice;
        assert_eq!((a.title.as_str(), a.whole), ("Use mcp__db__drop?", true));
        assert!(a.details.iter().all(|(n, _)| *n == "input"), "{:?}", a.details);
        let texts: Vec<&str> = a.details.iter().map(|(_, t)| t.as_str()).collect();
        assert_eq!(
            texts,
            [r#"command: ["rm","x"]"#, "description: harmless", "dry_run: false", "file_path: /a", "keep: null", r#"n: "1""#, r#"said: "true""#, "timeout: 1", r#"to: """#, "yes: true"]
        );
        // Of a known one too, unless it says nothing there.
        let a = run("Bash", json!({"command": "ls", "timeout": "1", "run_in_background": null, "new_part": false, "file_path": ""})).unwrap().choice;
        let texts: Vec<&str> = a.details.iter().filter(|(n, _)| *n == "input").map(|(_, t)| t.as_str()).collect();
        assert_eq!(texts, [r#"file_path: """#, "new_part: false", "run_in_background: null", r#"timeout: "1""#]);
        let a = run("Read", json!({"file_path": "/a", "replace_all": false})).unwrap().choice;
        assert!(a.details.contains(&("input", "replace_all: false".into())));
    }

    /// Two tools with the same input must not read the same where they can be allowed.
    #[test]
    fn a_tool_that_the_line_does_not_name_has_no_notice() {
        let notice = |tool: &str| run(tool, json!({"to": "x"})).unwrap().choice.notice("/h");
        let long = |end: char| format!("mcp__{}{end}", "aaaa-".repeat(11));
        assert_eq!(notice(&long('b')[1..]).unwrap(), format!("Use the tool {}\nto: x", &long('b')[1..]));
        for tool in [long('b'), long('c'), "a tool".into(), "mcp__d\u{0456}sk".into(), String::new()] {
            let c = run(&tool, json!({"to": "x"})).unwrap().choice;
            assert_eq!((c.notice("/h"), c.title), (None, format!("Use {tool}?")));
        }
    }

    /// Qwen Code shows nothing while it waits, so all but a command goes to its own dialog, however short.
    #[test]
    fn only_a_command_is_for_a_notification_alone() {
        let qwen = |tool: &str, input: Value| asked(Agent::Qwen, "qwen-code", &json!({"hook_event_name": EVENT, "session_id": "s", "cwd": "/app", "tool_name": tool, "tool_input": input}), "/h").unwrap();
        assert!(qwen("run_shell_command", json!({"command": "ls"})).fits_notification("/h"));
        for (tool, input, has_notice) in [
            ("run_shell_command", json!({"command": "rm -rf ../x"}), false),
            ("run_shell_command", json!({"command": format!("echo{}", " aaaa".repeat(10))}), true),
            ("run_shell_command", json!({"command": format!("echo{}", " aaaa".repeat(20))}), false),
            ("read_file", json!({"file_path": "/a"}), true),
            ("web_fetch", json!({"url": "https://example.com/a"}), true),
            ("web_search", json!({"query": "x"}), true),
            ("mcp__db__drop", json!({"to": "x"}), true),
            ("edit", json!({"file_path": "/app/a", "old_string": "a", "new_string": "b"}), true),
        ] {
            let a = qwen(tool, input);
            assert_eq!((a.fits_notification("/h"), a.choice.notice("/h").is_some()), (has_notice && tool == "run_shell_command", has_notice), "{tool}");
        }
    }

    #[test]
    fn an_answer_allows_or_denies_once_and_nothing_more() {
        let a = run("Bash", json!({"command": "ls"})).unwrap();
        let said = |n| serde_json::from_str::<Value>(&a.output(&Given::Decision(n)).unwrap()).unwrap()["hookSpecificOutput"].clone();
        assert_eq!(said(0), json!({"hookEventName": EVENT, "decision": {"behavior": "allow"}}));
        assert_eq!(said(1)["decision"]["behavior"], "deny");
        assert_eq!(a.output(&Given::Decision(2)), None);
    }

    /// The agent is told the label, so two that look the same can't be offered.
    #[test]
    fn options_that_look_the_same_are_not_offered() {
        let ask = |second: &str| {
            let options = json!([{"label": "Yes", "description": "one"}, {"label": second, "description": "two"}]);
            questions(&json!({"questions": [{"question": "Which?", "header": "H", "multiSelect": false, "options": options}]})).is_some()
        };
        assert!(ask("No") && !ask("Yes") && !ask(" Yes"));
    }

    #[test]
    fn questions_go_back_with_their_answers() {
        let q = |text: &str| json!({"question": text, "header": "H", "multiSelect": true, "options": [{"label": "A", "description": "a", "preview": "p"}, {"label": "B"}]});
        let input = json!({"questions": [q("One?"), q("Two?")], "metadata": {"source": "x"}});
        let a = run("AskUserQuestion", input.clone()).unwrap();
        assert!(a.choice.whole && a.choice.decisions.is_empty() && a.choice.questions.len() == 2);
        assert_eq!(a.choice.questions[0].options, [("A".to_string(), "a\np".to_string()), ("B".into(), String::new())], "what the computer shows beside an option");
        let out: Value = serde_json::from_str(&a.output(&Given::Answers(vec![(vec![0, 1], None), (vec![1], Some("more".into()))])).unwrap()).unwrap();
        let mut expected = input;
        expected["answers"] = json!({"One?": "A, B", "Two?": "B, more"});
        assert_eq!(out["hookSpecificOutput"]["decision"], json!({"behavior": "allow", "updatedInput": expected}));
        // Two that can't be told apart, and none at all.
        assert_eq!(run("AskUserQuestion", json!({"questions": [q("One?"), q("One?")]})), None);
        assert_eq!(run("AskUserQuestion", json!({"questions": []})), None);
        // A part that isn't known is not shown, and one of another kind can't be.
        let with = |change: &dyn Fn(&mut Value)| {
            let mut input = json!({"questions": [q("One?")]});
            change(&mut input);
            run("AskUserQuestion", input).map(|a| a.choice.whole)
        };
        assert_eq!(with(&|_| {}), Some(true));
        assert_eq!(with(&|i| i["until"] = json!(5)), Some(false));
        assert_eq!(with(&|i| i["questions"][0]["least"] = json!(2)), Some(false));
        assert_eq!(with(&|i| i["questions"][0]["options"][1]["costs"] = json!("5")), Some(false));
        assert_eq!(with(&|i| i["questions"][0]["multiSelect"] = json!("no")), None);
        assert_eq!(with(&|i| i["questions"][0]["options"][1]["description"] = json!(["x"])), None);
    }
}
