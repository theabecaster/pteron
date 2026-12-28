//! The final answer of the last turn, out of the end of a session's file.
//!
//! Only what was written since the turn began is read, from the last row back. A row that is
//! known to say nothing of the conversation is passed over; the first other one has to be the
//! end of a turn that ended well, or there is no answer. So a turn that has begun since, that
//! failed, that has a helper agent's rows at its end, or whose rows have a form this doesn't
//! know (an agent changes them in an update) gives nothing, and never an older answer. Of the
//! answer only its text is taken: thoughts, tool calls and their output stay.
//!
//! Where the forms come from: Codex, Pi and Qwen Code are open source. Claude Code's files are
//! not documented; only the names and types of their fields were looked at.

use super::Agent;
use crate::policy::seconds_of;
use crate::util::Json;
use serde_json::Value;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};

/// How much of the end of a file is read.
pub const WINDOW: u64 = 2 << 20;
/// The most rows of one message. One with more is not read.
const PARTS: usize = 1000;
/// Rows of Claude Code beside the conversation. They have no id of their own.
const CLAUDE_NOTES: [&str; 17] = [
    "last-prompt",
    "ai-title",
    "custom-title",
    "tag",
    "agent-name",
    "agent-color",
    "agent-setting",
    "pr-link",
    "bridge-session",
    "file-history-snapshot",
    "file-history-delta",
    "attribution-snapshot",
    "mode",
    "permission-mode",
    "worktree-state",
    "cost-state",
    "atis-latch",
];
/// What it notes of its requests to the model: which way they go, what is in one, and the tools it
/// has used. The conversation has rows of its own beside them.
const CLAUDE_REQUESTS: [&str; 5] = ["api-request-route", "api-request-shape", "api-request-blob", "api-request", "tools-used"];

/// The end of a session's file, as whole lines.
pub struct Tail {
    data: Vec<u8>,
    /// It starts where it was to start, and not later because that was too much.
    whole: bool,
}

#[derive(Debug, PartialEq)]
pub struct Answer {
    pub text: String,
    /// When the agent wrote it, in seconds since 1970.
    pub at: f64,
    /// When the agent says that the turn began, if it does.
    pub began: Option<f64>,
}

impl Tail {
    /// What was written after the first `start` bytes. None while the file is being written to,
    /// when its last line has no end yet, or when it is shorter than that.
    pub fn read(mut file: &File, start: u64) -> Option<Tail> {
        let before = file.metadata().ok().filter(|m| m.len() >= start)?;
        let from = before.len().saturating_sub(WINDOW).max(start);
        file.seek(SeekFrom::Start(from)).ok()?;
        let mut data = vec![];
        file.take(WINDOW).read_to_end(&mut data).ok()?;
        let after = file.metadata().ok()?;
        if data.len() as u64 != before.len() - from || after.len() != before.len() || after.modified().ok()? != before.modified().ok()? {
            return None;
        }
        Tail::of(data, from == start)
    }

    fn of(mut data: Vec<u8>, whole: bool) -> Option<Tail> {
        if data.pop() != Some(b'\n') {
            return None;
        }
        if !whole {
            let first = data.iter().position(|b| *b == b'\n')?;
            data.drain(..=first);
        }
        Some(Tail { data, whole })
    }

    /// The rows from the last one back, each None when it is not a JSON object.
    fn rows(&self) -> impl Iterator<Item = Option<Value>> + '_ {
        self.data.rsplit(|b| *b == b'\n').map(|line| serde_json::from_slice::<Value>(line).ok().filter(Value::is_object))
    }

    /// The answer the last turn of `session` ended with.
    pub fn answer(&self, agent: Agent, session: &str) -> Option<Answer> {
        let answer = match agent {
            Agent::Claude => self.claude(session),
            Agent::Codex => self.codex(),
            Agent::Pi => self.pi(),
            Agent::Qwen => self.qwen(session),
        }?;
        (!answer.text.trim().is_empty()).then_some(answer)
    }

    /// Claude Code writes one row for each part of a message, all with the message's id.
    fn claude(&self, session: &str) -> Option<Answer> {
        // The message's id and time, and its texts from the last one back.
        let mut answer: Option<(String, f64)> = None;
        let mut parts = vec![];
        for (n, row) in self.rows().enumerate() {
            let row = row?;
            let kind = row.str("type")?;
            let is_request = CLAUDE_REQUESTS.contains(&kind);
            if is_request || CLAUDE_NOTES.contains(&kind) {
                // Rows of the conversation, a helper's, or a session taken back to an earlier turn.
                let foreign = ["uuid", "parentUuid", "agentId", "isSidechain", "explicit", "rewound"].iter().any(|k| row.get(k).is_some());
                let anothers = is_request && row.get("sessionId").is_some_and(|s| s.as_str() != Some(session));
                // A request's row may hold a message that was sent.
                if foreign || anothers || (!is_request && row.get("message").is_some()) {
                    return None;
                }
                continue;
            }
            let own = row.bool("isSidechain") == Some(false) && row.str("sessionId") == Some(session) && row.str("uuid").is_some() && row.get("agentId").is_none_or(Value::is_null);
            if !own || !["user", "assistant", "system", "attachment"].contains(&kind) {
                return None;
            }
            if answer.is_none() && after_the_end(&row, kind) {
                continue;
            }
            if kind != "assistant" {
                return finish(answer, parts);
            }
            let message = row.obj("message")?;
            let id = message.str("id")?;
            if answer.as_ref().is_some_and(|(of, _)| id != of) {
                return finish(answer, parts);
            }
            if n >= PARTS {
                return None;
            }
            let texts = texts(message.get("content")?, &["thinking", "redacted_thinking"])?;
            // Every row that gives some of the answer, and the last one, which ends the turn.
            if answer.is_none() || !texts.is_empty() {
                let ended = message.str("role") == Some("assistant") && message.str("stop_reason") == Some("end_turn");
                let real = row.get("isApiErrorMessage").is_none_or(|e| e == &Value::Bool(false)) && message.str("model").is_some_and(|m| m != "<synthetic>");
                if !(ended && real) {
                    return None;
                }
            }
            if answer.is_none() {
                answer = Some((id.to_string(), time(&row)?));
            }
            parts.extend(texts.into_iter().rev());
        }
        // The message may have begun before what was read.
        finish(answer.filter(|_| self.whole), parts)
    }

    /// Codex ends each turn with a row that has its last message, and when the turn began. A
    /// version that leaves that out has no answer: Rex may have told of a side chat's turn, while
    /// this one is the conversation's.
    fn codex(&self) -> Option<Answer> {
        for row in self.rows() {
            let row = row?;
            let event = row.obj("payload").filter(|_| row.str("type") == Some("event_msg"))?;
            match event.str("type")? {
                "token_count" | "thread_goal_updated" | "thread_settings_applied" => {}
                "task_complete" | "turn_complete" if event.get("error").is_none_or(Value::is_null) && event.text("turn_id").is_some() => {
                    return Some(Answer { text: event.str("last_agent_message")?.into(), at: time(&row)?, began: Some(event.int("started_at")? as f64) });
                }
                _ => return None,
            }
        }
        None
    }

    fn pi(&self) -> Option<Answer> {
        for row in self.rows() {
            let row = row?;
            match row.str("type")? {
                "usage" | "label" | "session_info" | "model_change" | "thinking_level_change" | "custom" | "compaction" => {}
                "message" => {
                    let message = row.obj("message").filter(|m| m.str("role") == Some("assistant") && m.str("stopReason") == Some("stop"))?;
                    let text = texts(message.get("content")?, &["thinking"])?.join("\n\n");
                    return Some(Answer { text, at: time(&row)?, began: None });
                }
                _ => return None,
            }
        }
        None
    }

    /// Qwen Code writes one row for each reply of the model, and none that says that a turn
    /// ended: a reply that calls a tool is not the last.
    fn qwen(&self, session: &str) -> Option<Answer> {
        const NOTES: [&str; 8] =
            ["ui_telemetry", "custom_title", "attribution_snapshot", "file_history_snapshot", "session_artifact_event", "session_artifact_snapshot", "branch_checkpoint", "memory_catalog_snapshot"];
        let mut answer = None;
        for row in self.rows() {
            let row = row?;
            let kind = row.str("type")?;
            let helpers = !row.get("isSidechain").is_none_or(|s| s == &Value::Bool(false)) || ["agentId", "backgroundTurn"].iter().any(|k| !row.get(k).is_none_or(Value::is_null));
            if helpers || row.str("sessionId") != Some(session) {
                return None;
            }
            if kind == "system" && row.str("subtype").is_some_and(|s| NOTES.contains(&s)) {
                continue;
            }
            if answer.is_some() {
                // A reply that goes on in a second row: which part is the answer can't be told.
                return answer.filter(|_| kind != "assistant");
            }
            let plain = kind == "assistant" && row.get("subtype").is_none_or(Value::is_null);
            let mut text = String::new();
            for part in row.obj("message").filter(|_| plain)?.get("parts")?.as_array()? {
                let fields = part.as_object()?;
                if !fields.keys().all(|k| ["text", "thought", "thoughtSignature"].contains(&k.as_str())) {
                    return None;
                }
                match fields.get("thought") {
                    None | Some(Value::Bool(false)) => text.push_str(part.str("text")?),
                    Some(_) => {}
                }
            }
            answer = Some(Answer { text, at: time(&row)?, began: None });
        }
        None
    }
}

/// `parts` from the last one back.
fn finish(answer: Option<(String, f64)>, mut parts: Vec<String>) -> Option<Answer> {
    parts.reverse();
    answer.map(|(_, at)| Answer { text: parts.join("\n\n"), at, began: None })
}

/// Whether a row of Claude Code's conversation only tells how the turn ended: how long it took,
/// what the hooks at its end did, and the instructions the model was given.
fn after_the_end(row: &Value, kind: &str) -> bool {
    match kind {
        "system" => ["turn_duration", "stop_hook_summary"].contains(&row.str("subtype").unwrap_or("")),
        "attachment" => row.obj("attachment").is_some_and(|a| match a.str("type") {
            // One that failed changes nothing. One that sends the agent on has another type.
            Some("hook_success" | "hook_non_blocking_error" | "hook_system_message") => a.str("hookEvent") == Some("Stop"),
            kind => kind == Some("prompt_snapshot"),
        }),
        _ => false,
    }
}

fn time(row: &Value) -> Option<f64> {
    row.str("timestamp").and_then(seconds_of)
}

/// The text blocks of a message. None when it has a block that is neither text nor one of
/// `passed`: a tool call, or something new.
fn texts(content: &Value, passed: &[&str]) -> Option<Vec<String>> {
    let mut texts = vec![];
    for block in content.as_array()? {
        match block.str("type")? {
            "text" => texts.push(block.str("text")?.to_string()),
            kind if passed.contains(&kind) => {}
            _ => return None,
        }
    }
    Some(texts)
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use serde_json::json;

    /// Second `s` of the invented turns, as each agent writes a time.
    pub fn time_of(s: f64) -> String {
        format!("2026-12-26T10:00:{s:06.3}Z")
    }

    /// A row of Claude Code's conversation `x` beside its messages.
    fn claude_tells(kind: &str, s: f64, more: Value) -> Value {
        let mut row = claude(kind, s, Value::Null);
        row.as_object_mut().unwrap().remove("message");
        row.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        row
    }

    fn claude(kind: &str, s: f64, message: Value) -> Value {
        json!({"type": kind, "uuid": format!("row-{s}"), "parentUuid": null, "isSidechain": false, "sessionId": "x", "timestamp": time_of(s), "message": message})
    }

    fn claude_says(id: &str, s: f64, block: Value, stop: &str) -> Value {
        claude("assistant", s, json!({"id": id, "role": "assistant", "model": "some-model", "content": [block], "stop_reason": stop}))
    }

    fn event(s: f64, payload: Value) -> Value {
        json!({"type": "event_msg", "timestamp": time_of(s), "payload": payload})
    }

    fn pi(s: f64, message: Value) -> Value {
        json!({"type": "message", "id": format!("{s}"), "parentId": null, "timestamp": time_of(s), "message": message})
    }

    fn qwen(kind: &str, s: f64, parts: Value) -> Value {
        json!({"uuid": format!("row-{s}"), "parentUuid": null, "sessionId": "x", "type": kind, "timestamp": time_of(s), "message": {"role": "any", "parts": parts}})
    }

    fn text(t: &str) -> Value {
        json!({"type": "text", "text": t})
    }

    /// One turn that ended at second 9 with "The answer", and thoughts and a tool call before.
    pub fn turn(agent: Agent) -> Vec<Value> {
        match agent {
            Agent::Claude => vec![
                claude("user", 1.0, json!({"role": "user", "content": "The question"})),
                claude_says("m1", 2.0, text("Let me look"), "tool_use"),
                claude_says("m1", 2.1, json!({"type": "tool_use", "id": "t", "name": "Bash", "input": {"command": "cat secret"}}), "tool_use"),
                claude("user", 3.0, json!({"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t", "content": "secret"}]})),
                claude_says("m2", 8.9, json!({"type": "thinking", "thinking": "secret thought", "signature": "secret"}), "end_turn"),
                claude_says("m2", 9.0, text("The answer"), "end_turn"),
                claude_tells("attachment", 9.02, json!({"attachment": {"type": "prompt_snapshot", "systemPrompt": ["secret"]}})),
                claude_tells("attachment", 9.05, json!({"attachment": {"type": "hook_success", "hookEvent": "Stop", "stdout": "secret"}})),
                claude_tells("attachment", 9.05, json!({"attachment": {"type": "hook_non_blocking_error", "hookEvent": "Stop", "stderr": "secret"}})),
                claude_tells("attachment", 9.05, json!({"attachment": {"type": "hook_system_message", "hookEvent": "Stop", "content": "secret"}})),
                claude_tells("system", 9.05, json!({"subtype": "stop_hook_summary"})),
                claude_tells("system", 9.1, json!({"subtype": "turn_duration", "durationMs": 8000})),
                json!({"type": "last-prompt", "lastPrompt": "secret", "sessionId": "x"}),
                json!({"type": "api-request-route", "provider": "some-provider", "credential": "key", "sessionId": "x"}),
            ],
            Agent::Codex => vec![
                event(1.0, json!({"type": "task_started", "turn_id": "t1"})),
                json!({"type": "response_item", "timestamp": time_of(5.0), "payload": {"type": "function_call_output", "output": "secret"}}),
                event(8.9, json!({"type": "agent_message", "message": "The answer"})),
                event(9.0, json!({"type": "task_complete", "turn_id": "t1", "last_agent_message": "The answer", "started_at": 1000})),
                event(9.1, json!({"type": "token_count", "info": null})),
            ],
            Agent::Pi => vec![
                json!({"type": "session", "id": "x", "timestamp": time_of(0.0), "cwd": "/secret"}),
                pi(1.0, json!({"role": "user", "content": "The question"})),
                pi(2.0, json!({"role": "assistant", "content": [{"type": "toolCall", "id": "t", "name": "bash", "arguments": {"command": "cat secret"}}], "stopReason": "toolUse"})),
                pi(3.0, json!({"role": "toolResult", "content": [text("secret")]})),
                pi(9.0, json!({"role": "assistant", "content": [{"type": "thinking", "thinking": "secret thought"}, text("The answer")], "stopReason": "stop"})),
                json!({"type": "label", "id": "l", "parentId": "x", "timestamp": time_of(9.1)}),
            ],
            Agent::Qwen => vec![
                qwen("user", 1.0, json!([{"text": "The question"}])),
                qwen("assistant", 2.0, json!([{"text": "Let me look"}, {"functionCall": {"name": "shell", "args": {"command": "cat secret"}}}])),
                qwen("tool_result", 3.0, json!([{"functionResponse": {"response": "secret"}}])),
                qwen("assistant", 9.0, json!([{"text": "secret thought", "thought": true}, {"text": "The "}, {"text": "answer"}])),
                json!({"uuid": "u", "sessionId": "x", "type": "system", "subtype": "ui_telemetry", "timestamp": time_of(9.1)}),
            ],
        }
    }

    /// How a second turn begins, and everything it may leave without an answer of its own.
    fn second_turns(agent: Agent) -> Vec<Vec<Value>> {
        match agent {
            Agent::Claude => {
                let asked = claude("user", 20.0, json!({"role": "user", "content": "Another"}));
                let mut failed = claude_says("m4", 21.0, text("API Error"), "end_turn");
                failed["isApiErrorMessage"] = json!(true);
                let mut made_up = claude_says("m4", 21.0, text("No response requested."), "end_turn");
                made_up["message"]["model"] = json!("<synthetic>");
                vec![
                    vec![asked.clone()],
                    vec![asked.clone(), claude_says("m3", 21.0, text("Half of"), "tool_use")],
                    vec![asked.clone(), claude("assistant", 21.0, json!({"id": "m3", "content": [text("Half of")], "stop_reason": null}))],
                    vec![asked.clone(), claude_says("m3", 21.0, text("Cut off"), "max_tokens")],
                    vec![asked.clone(), claude_says("m3", 21.0, json!({"type": "something_new"}), "end_turn")],
                    vec![asked.clone(), failed],
                    vec![asked.clone(), made_up],
                    vec![asked, claude("user", 21.0, json!({"role": "user", "content": [text("[Request interrupted by user]")]}))],
                    vec![claude("a-row-of-tomorrow", 20.0, json!({}))],
                    vec![json!({"type": "a-note-of-tomorrow", "sessionId": "x"})],
                    vec![json!({"type": "queue-operation", "operation": "enqueue", "sessionId": "x"})],
                    vec![json!({"type": "last-prompt", "lastPrompt": "x", "sessionId": "x", "rewound": true})],
                    vec![claude_tells("system", 20.0, json!({"subtype": "something_new"}))],
                    vec![claude_tells("attachment", 20.0, json!({"attachment": {"type": "hook_success", "hookEvent": "SessionStart"}}))],
                    // A hook that sends the agent on.
                    vec![claude_tells("attachment", 20.0, json!({"attachment": {"type": "hook_blocking_error", "hookEvent": "Stop"}}))],
                    vec![json!({"type": "api-request", "sessionId": "x", "agentId": "h"})],
                    vec![json!({"type": "api-request", "sessionId": "another"})],
                    vec![json!({"type": "last-prompt", "sessionId": "x", "message": {}})],
                    vec![json!({"type": "user", "message": {"role": "user", "content": "no id"}})],
                ]
            }
            Agent::Codex => {
                let began = event(20.0, json!({"type": "task_started", "turn_id": "t2"}));
                vec![
                    vec![began.clone()],
                    vec![began.clone(), event(21.0, json!({"type": "agent_message", "message": "Half of"}))],
                    vec![began.clone(), event(21.0, json!({"type": "turn_aborted", "turn_id": "t2"}))],
                    vec![began.clone(), event(21.0, json!({"type": "task_complete", "turn_id": "t2", "started_at": 1000, "last_agent_message": null}))],
                    vec![began.clone(), event(21.0, json!({"type": "task_complete", "turn_id": "t2", "started_at": 1000, "last_agent_message": "Half", "error": {"message": "x"}}))],
                    vec![began, event(21.0, json!({"type": "task_complete", "started_at": 1000, "last_agent_message": "Whose?"}))],
                    vec![event(21.0, json!({"type": "task_complete", "turn_id": "t2", "last_agent_message": "Since when?"}))],
                    vec![json!({"type": "response_item", "timestamp": time_of(20.0), "payload": {"type": "message", "role": "user"}})],
                    vec![event(20.0, json!({"type": "something_new"}))],
                ]
            }
            Agent::Pi => {
                let asked = pi(20.0, json!({"role": "user", "content": "Another"}));
                let ends = |stop: &str| pi(21.0, json!({"role": "assistant", "content": [text("Half of")], "stopReason": stop}));
                let mut all = vec![vec![asked.clone()], vec![json!({"type": "something_new"})], vec![asked.clone(), pi(21.0, json!({"role": "assistant", "content": [text("Half of")]}))]];
                all.extend(["toolUse", "length", "error", "aborted"].map(|stop| vec![asked.clone(), ends(stop)]));
                all.push(vec![asked, pi(21.0, json!({"role": "assistant", "content": [{"type": "something_new"}], "stopReason": "stop"}))]);
                all
            }
            Agent::Qwen => {
                let asked = qwen("user", 20.0, json!([{"text": "Another"}]));
                vec![
                    vec![asked.clone()],
                    vec![asked.clone(), qwen("assistant", 21.0, json!([{"text": "Half of"}, {"functionCall": {"name": "shell"}}]))],
                    vec![asked.clone(), qwen("assistant", 21.0, json!([{"text": "Half of"}])), qwen("assistant", 22.0, json!([{"text": "it"}]))],
                    vec![asked.clone(), qwen("assistant", 21.0, json!([{"text": "x", "something_new": 1}]))],
                    vec![asked.clone(), qwen("assistant", 21.0, json!([{"text": "only thought", "thought": true}]))],
                    vec![asked, qwen("tool_result", 21.0, json!([]))],
                    vec![json!({"type": "system", "subtype": "something_new"})],
                ]
            }
        }
    }

    pub fn lines(rows: &[Value]) -> Vec<u8> {
        rows.iter().flat_map(|r| format!("{r}\n").into_bytes()).collect()
    }

    fn answer(agent: Agent, data: Vec<u8>) -> Option<Answer> {
        Tail::of(data, true)?.answer(agent, "x")
    }

    #[test]
    fn the_final_answer_and_nothing_else_of_the_turn() {
        for agent in Agent::ALL {
            let found = answer(agent, lines(&turn(agent))).unwrap_or_else(|| panic!("{agent:?}"));
            assert_eq!(found, Answer { text: "The answer".into(), at: seconds_of(&time_of(9.0)).unwrap(), began: (agent == Agent::Codex).then_some(1000.0) }, "{agent:?}");
        }
    }

    #[test]
    fn the_rows_of_real_releases_give_their_turns_answer() {
        for (agent, name) in crate::agents::tests::RECORDED {
            let real = crate::agents::recorded(name);
            let rows = real["rows"].as_array().unwrap();
            let of = |rows: &[Value]| Tail::of(lines(rows), true).and_then(|t| t.answer(agent, "0a1b2c3d-0000-4000-8000-000000000001"));
            assert_eq!(of(rows).map(|a| a.text).as_deref(), Some("The answer"), "{name}");
            // While it is being written there is none, and never the text before the tool call.
            for n in 0..rows.len() {
                assert!(of(&rows[..n]).is_none_or(|a| a.text == "The answer"), "{name} {n}");
            }
            // Nor once the next turn has begun: again as this one did.
            let next = [rows.clone(), rows[..rows.len() / 2].to_vec()].concat();
            assert_eq!(of(&next), None, "{name}");
        }
    }

    #[test]
    fn a_later_turn_without_an_answer_never_gives_the_one_before() {
        for agent in Agent::ALL {
            for second in second_turns(agent) {
                let rows = [turn(agent), second.clone()].concat();
                assert_eq!(answer(agent, lines(&rows)), None, "{agent:?} {second:?}");
            }
        }
    }

    #[test]
    fn a_later_turn_with_an_answer_gives_its_own() {
        for agent in Agent::ALL {
            let second = String::from_utf8(lines(&turn(agent))).unwrap().replace("The answer", "The second").replace("answer\"", "second\"").replace("10:00:", "10:30:").replace("m2", "m9");
            let found = answer(agent, [lines(&turn(agent)), second.into_bytes()].concat()).unwrap();
            assert_eq!((found.text.as_str(), found.at), ("The second", seconds_of("2026-12-26T10:30:09Z").unwrap()), "{agent:?}");
        }
    }

    #[test]
    fn a_damaged_or_half_written_end_gives_nothing() {
        for agent in Agent::ALL {
            let good = lines(&turn(agent));
            for bad in [&b"{\"type\":\"us"[..], b"{\"type\":\"us\n", b"\n", b"[]\n", b"null\n", b"{}\n", b"\xff\xfe\n", b"\0\0\0\0\n"] {
                assert_eq!(answer(agent, [&good, bad].concat()), None, "{agent:?} {bad:?}");
            }
            assert_eq!(answer(agent, good[..good.len() - 1].to_vec()), None);
            assert_eq!(answer(agent, vec![]), None);
            assert_eq!(answer(agent, b"\n".to_vec()), None);
        }
    }

    #[test]
    fn a_message_in_several_rows_is_whole_or_not_given() {
        let mut rows = turn(Agent::Claude);
        rows.insert(5, claude_says("m2", 8.95, text("First part"), "end_turn"));
        let all = answer(Agent::Claude, lines(&rows)).unwrap();
        assert_eq!(all.text, "First part\n\nThe answer");
        // Each of its rows has to be as good as the last one.
        let damages: [&dyn Fn(&mut Value); 6] = [
            &|r| r["message"]["role"] = json!("user"),
            &|r| r["message"]["model"] = json!("<synthetic>"),
            &|r| r["message"]["stop_reason"] = json!("max_tokens"),
            &|r| r["message"]["id"] = json!(null),
            &|r| r["message"] = json!(null),
            &|r| r["isApiErrorMessage"] = json!(true),
        ];
        for (n, damage) in damages.iter().enumerate() {
            let mut bad = rows.clone();
            damage(&mut bad[5]);
            assert_eq!(answer(Agent::Claude, lines(&bad)), None, "{n}");
        }
        // What was read starts inside the message: there may be more of it before.
        let cut = Tail::of([b"half a row\n".to_vec(), lines(&rows[5..])].concat(), false).unwrap();
        assert_eq!(cut.answer(Agent::Claude, "x"), None);
        assert!(Tail::of([b"half a row\n".to_vec(), lines(&rows[3..])].concat(), false).unwrap().answer(Agent::Claude, "x").is_some());
    }

    #[test]
    fn a_row_that_may_be_a_helpers_or_another_sessions_ends_the_reading() {
        for agent in [Agent::Claude, Agent::Qwen] {
            let rows = turn(agent);
            let last = rows.iter().rposition(|r| r.str("type") == Some("assistant")).unwrap();
            // Right before the answer, the answer itself, and right after it.
            for at in [last - 1, last, last + 1] {
                for (field, marks) in [("isSidechain", vec![json!(true), json!("true"), json!(1)]), ("agentId", vec![json!("h"), json!(7)]), ("sessionId", vec![json!("another"), json!(null)])] {
                    for mark in marks {
                        let mut marked = rows.clone();
                        marked[at][field] = mark.clone();
                        assert_eq!(answer(agent, lines(&marked)), None, "{agent:?} {at} {field} {mark}");
                    }
                }
            }
        }
        // Claude Code says of every row whether it is one.
        let mut rows = turn(Agent::Claude);
        rows[5].as_object_mut().unwrap().remove("isSidechain");
        assert_eq!(answer(Agent::Claude, lines(&rows)), None);
        let mut rows = turn(Agent::Qwen);
        rows[3]["backgroundTurn"] = json!({"id": "b"});
        assert_eq!(answer(Agent::Qwen, lines(&rows)), None);
    }

    #[test]
    fn a_message_of_very_many_rows_is_read_in_a_line_or_not_at_all() {
        let of = |n: usize| {
            let rows: Vec<Value> = std::iter::once(claude("user", 1.0, json!({"role": "user", "content": "?"}))).chain((0..n).map(|i| claude_says("m2", 9.0, text(&i.to_string()), "end_turn"))).collect();
            answer(Agent::Claude, lines(&rows))
        };
        let all: Vec<String> = (0..PARTS).map(|i| i.to_string()).collect();
        assert_eq!(of(PARTS).unwrap().text, all.join("\n\n"));
        assert_eq!(of(PARTS + 1), None);
    }

    #[test]
    fn what_was_there_before_the_turn_is_not_read() {
        let path = std::env::temp_dir().join(format!("answer-from-{}-{}", std::process::id(), crate::util::now()));
        for agent in Agent::ALL {
            let first = lines(&turn(agent));
            std::fs::write(&path, &first).unwrap();
            let from = |start: usize| Tail::read(&File::open(&path).unwrap(), start as u64).and_then(|t| t.answer(agent, "x"));
            assert!(from(0).is_some());
            assert_eq!(from(first.len()), None, "{agent:?}: nothing new");
            assert_eq!(from(first.len() + 1), None, "{agent:?}: it is shorter than it was");
            std::fs::write(&path, [first.clone(), lines(&turn(agent))].concat()).unwrap();
            assert!(from(first.len()).is_some(), "{agent:?}");
        }
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn only_the_end_of_a_huge_file_is_read() {
        let path = std::env::temp_dir().join(format!("answer-huge-{}-{}", std::process::id(), crate::util::now()));
        let before = json!({"type": "event_msg", "payload": {"type": "agent_message", "message": "x".repeat(WINDOW as usize + 10)}});
        std::fs::write(&path, lines(&[vec![before.clone()], turn(Agent::Codex)].concat())).unwrap();
        let tail = Tail::read(&File::open(&path).unwrap(), 0).unwrap();
        assert!(tail.data.len() < 10_000 && !tail.whole);
        assert_eq!(tail.answer(Agent::Codex, "x").unwrap().text, "The answer");
        // One line longer than all that is read.
        std::fs::write(&path, lines(&[turn(Agent::Codex), vec![before]].concat())).unwrap();
        assert!(Tail::read(&File::open(&path).unwrap(), 0).is_none_or(|t| t.answer(Agent::Codex, "x").is_none()));
        std::fs::remove_file(path).unwrap();
    }
}
