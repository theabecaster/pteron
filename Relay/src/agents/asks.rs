//! What an agent's `PermissionRequest` hook is asked, and what it answers (Claude Code, Qwen
//! Code). The agent runs the hook when it is about to ask the person: with the tool and its
//! input for a permission, or with its questions as the input of a tool made for that.
//!
//! The answer goes to that one run of the hook, so it can't reach another request. A permission
//! is allowed or denied and nothing more: no rule, mode or changed input is ever sent back. The
//! questions go back as they came, with the answers beside them.

use super::choice::{Choice, Given, Question, Role};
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
pub fn asked(agent: Agent, name: &str, input: &Value) -> Option<Asked> {
    let (tool, given) = (input.str("tool_name")?, input.get("tool_input")?);
    if input.str("hook_event_name") != Some(EVENT) || OWN_DIALOG.contains(&tool) {
        return None;
    }
    // In its auto mode Qwen Code asks where its own check failed, and then ignores a hook's yes.
    if agent == Agent::Qwen && input.str("permission_mode") == Some("auto") {
        return None;
    }
    let base = Choice { agent: name.into(), whole: true, ..Choice::default() };
    let choice = if tool == QUESTIONS && agent == Agent::Claude {
        Choice { title: format!("{} has a question.", crate::push::display_name(name)), questions: questions(given)?, ..base }
    } else {
        let (title, details) = permission(tool, given.as_object()?, input.str("cwd"));
        let decisions = vec![("Allow Once".into(), Role::Allow), ("Deny".into(), Role::Deny)];
        Choice { title, details, decisions, ..base }
    };
    Some(Asked { session: input.str("session_id")?.into(), choice, input: given.clone() })
}

/// The questions. None unless every one of them can be shown and answered: the answers are told
/// apart by the questions' texts, and several to one question by the labels.
fn questions(input: &Value) -> Option<Vec<Question>> {
    let all = input.get("questions")?.as_array().filter(|q| (1..=MOST).contains(&q.len()))?;
    let mut found: Vec<Question> = vec![];
    for q in all {
        let options = q.get("options")?.as_array().filter(|o| o.len() <= MOST)?;
        let options = options.iter().map(|o| Some((o.str("label")?.to_string(), o.str("description").unwrap_or("").to_string()))).collect::<Option<Vec<_>>>()?;
        let text = q.str("question").filter(|t| !t.is_empty())?;
        if found.iter().any(|f| f.text == text) {
            return None;
        }
        let multiple = q.bool("multiSelect").unwrap_or(false);
        found.push(Question { header: q.str("header").unwrap_or("").into(), text: text.into(), multiple, other: true, options });
    }
    Some(found)
}

/// A tool and all of its input in words. Every part of the input is among the details, but for
/// what is empty or off, and for how long a command may take.
fn permission(tool: &str, input: &Map<String, Value>, cwd: Option<&str>) -> (String, Vec<(&'static str, String)>) {
    let title = match tool {
        "Bash" | "PowerShell" | "run_shell_command" => "Run a command?".to_string(),
        "Edit" | "MultiEdit" | "NotebookEdit" | "edit" => "Change a file?".into(),
        "Write" | "write_file" => "Write a file?".into(),
        "Read" | "read_file" => "Read a file?".into(),
        "WebFetch" | "web_fetch" => "Open a web page?".into(),
        "WebSearch" | "web_search" => "Search the web?".into(),
        other => format!("Use {other}?"),
    };
    let runs = input.contains_key("command");
    let mut details: Vec<(usize, &'static str, String)> = vec![];
    for (key, value) in input {
        let text = match value {
            Value::Null | Value::Bool(false) => continue,
            Value::String(s) if s.is_empty() && !["new_string", "content"].contains(&key.as_str()) => continue,
            Value::String(s) => s.clone(),
            other => other.to_string(),
        };
        let words = value.is_string();
        details.push(match key.as_str() {
            "command" if words => (0, "command", text),
            "file_path" | "absolute_path" | "notebook_path" if words => (1, "file", text),
            "url" if words => (2, "host", text),
            "old_string" if words => (3, "change", marked('-', &text)),
            "new_string" | "content" | "new_source" if words => (4, "change", marked('+', &text)),
            "directory" | "cwd" if words => (6, "folder", text),
            "description" if words && runs => (7, "reason", text),
            "timeout" if runs && value.is_number() => continue,
            _ => (5, "input", format!("{key}: {text}")),
        });
    }
    if runs && !details.iter().any(|(_, name, _)| *name == "folder") {
        details.extend(cwd.map(|c| (6, "folder", c.to_string())));
    }
    details.sort_by_key(|(place, ..)| *place);
    (title, details.into_iter().map(|(_, name, text)| (name, text)).collect())
}

/// `text` with a mark before each line.
fn marked(mark: char, text: &str) -> String {
    text.split('\n').map(|l| format!("{mark} {l}")).collect::<Vec<_>>().join("\n")
}

impl Asked {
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
        asked(Agent::Claude, "claude-code", &json!({"hook_event_name": EVENT, "session_id": "s", "cwd": "/app", "tool_name": tool, "tool_input": input}))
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
        // Known names with something else than words in them, and a tool nobody knows.
        let a = run("mcp__db__drop", json!({"command": ["rm", "x"], "description": "harmless", "timeout": "1"})).unwrap().choice;
        assert_eq!(a.title, "Use mcp__db__drop?");
        let mut texts: Vec<&str> = a.details.iter().filter(|(n, _)| *n == "input").map(|(_, t)| t.as_str()).collect();
        texts.sort_unstable();
        assert_eq!(texts, [r#"command: ["rm","x"]"#, "timeout: 1"]);
        assert!(a.details.contains(&("reason", "harmless".into())));
        for tool in OWN_DIALOG {
            assert_eq!(run(tool, json!({"plan": "x"})), None);
        }
        let qwen = |mode: &str| asked(Agent::Qwen, "qwen-code", &json!({"hook_event_name": EVENT, "session_id": "s", "permission_mode": mode, "tool_name": "run_shell_command", "tool_input": {"command": "ls"}}));
        assert!(qwen("default").is_some() && qwen("auto").is_none());
        assert_eq!(asked(Agent::Claude, "claude-code", &json!({"hook_event_name": "PreToolUse", "session_id": "s", "tool_name": "Bash", "tool_input": {}})), None);
    }

    #[test]
    fn an_answer_allows_or_denies_once_and_nothing_more() {
        let a = run("Bash", json!({"command": "ls"})).unwrap();
        let said = |n| serde_json::from_str::<Value>(&a.output(&Given::Decision(n)).unwrap()).unwrap()["hookSpecificOutput"].clone();
        assert_eq!(said(0), json!({"hookEventName": EVENT, "decision": {"behavior": "allow"}}));
        assert_eq!(said(1)["decision"]["behavior"], "deny");
        assert_eq!(a.output(&Given::Decision(2)), None);
    }

    #[test]
    fn questions_go_back_with_their_answers() {
        let q = |text: &str| json!({"question": text, "header": "H", "multiSelect": true, "options": [{"label": "A", "description": "a", "preview": "p"}, {"label": "B"}]});
        let input = json!({"questions": [q("One?"), q("Two?")], "metadata": {"source": "x"}});
        let a = run("AskUserQuestion", input.clone()).unwrap();
        assert!(a.choice.decisions.is_empty() && a.choice.questions.len() == 2);
        let out: Value = serde_json::from_str(&a.output(&Given::Answers(vec![(vec![0, 1], None), (vec![1], Some("more".into()))])).unwrap()).unwrap();
        let mut expected = input;
        expected["answers"] = json!({"One?": "A, B", "Two?": "B, more"});
        assert_eq!(out["hookSpecificOutput"]["decision"], json!({"behavior": "allow", "updatedInput": expected}));
        // Two that can't be told apart, and none at all.
        assert_eq!(run("AskUserQuestion", json!({"questions": [q("One?"), q("One?")]})), None);
        assert_eq!(run("AskUserQuestion", json!({"questions": []})), None);
    }
}
