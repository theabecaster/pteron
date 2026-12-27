//! The final answer of the last turn, out of the end of a session's file.
//!
//! Each agent's rows are read from the last one back. A row that is known to say nothing of the
//! conversation is passed over; the first other one has to be the end of a turn that ended well,
//! or there is no answer. So a turn that has begun since, that failed, or whose rows have a form
//! this doesn't know (an agent changes them in an update) gives nothing, and never an older
//! answer. Of the answer only its text is taken: thoughts, tool calls and their output stay.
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

/// The end of a session's file, as whole lines.
pub struct Tail {
    data: Vec<u8>,
    /// It starts with the file's first line.
    whole: bool,
}

#[derive(Debug, PartialEq)]
pub struct Answer {
    pub text: String,
    /// When the agent wrote it, in seconds since 1970.
    pub at: f64,
}

impl Tail {
    /// None while the file is being written to, or when its last line has no end yet.
    pub fn read(mut file: File) -> Option<Tail> {
        let before = file.metadata().ok()?;
        let from = before.len().saturating_sub(WINDOW);
        file.seek(SeekFrom::Start(from)).ok()?;
        let mut data = vec![];
        (&mut file).take(WINDOW).read_to_end(&mut data).ok()?;
        let after = file.metadata().ok()?;
        if data.len() as u64 != before.len() - from || after.len() != before.len() || after.modified().ok()? != before.modified().ok()? {
            return None;
        }
        Tail::of(data, from == 0)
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

    /// The answer the last turn ended with.
    pub fn answer(&self, agent: Agent) -> Option<Answer> {
        let answer = match agent {
            Agent::Claude => self.claude(),
            Agent::Codex => self.codex(),
            Agent::Pi => self.pi(),
            Agent::Qwen => self.qwen(),
        }?;
        (!answer.text.trim().is_empty()).then_some(answer)
    }

    /// Claude Code writes one row for each part of a message, all with the message's id. The rows
    /// of the conversation have an id of their own (`uuid`); its other notes, of which each
    /// version has more, have none.
    fn claude(&self) -> Option<Answer> {
        let mut answer: Option<(String, f64)> = None;
        let mut parts = vec![];
        for row in self.rows() {
            let row = row?;
            let kind = row.str("type")?;
            let talk = ["user", "assistant", "system", "attachment"].contains(&kind) || ["uuid", "parentUuid"].iter().any(|k| row.get(k).is_some());
            // A helper agent's rows are another conversation's.
            if !talk || row.bool("isSidechain") == Some(true) || (kind == "system" && row.str("subtype") == Some("turn_duration")) {
                continue;
            }
            let message = row.obj("message").filter(|_| kind == "assistant");
            let id = message.and_then(|m| m.str("id"));
            match &answer {
                Some((of, _)) if id != Some(of) => return finish(answer, parts),
                Some(_) => {}
                None => {
                    let ended = message?.str("stop_reason") == Some("end_turn") && row.bool("isApiErrorMessage") != Some(true) && message?.str("model") != Some("<synthetic>");
                    answer = Some((id.filter(|_| ended)?.to_string(), time(&row)?));
                }
            }
            let mut texts = texts(message?.get("content")?, &["thinking", "redacted_thinking"])?;
            texts.append(&mut parts);
            parts = texts;
        }
        // The message may have begun before what was read.
        finish(answer.filter(|_| self.whole), parts)
    }

    /// Codex ends each turn with a row that has its last message.
    fn codex(&self) -> Option<Answer> {
        for row in self.rows() {
            let row = row?;
            let event = row.obj("payload").filter(|_| row.str("type") == Some("event_msg"))?;
            match event.str("type")? {
                "token_count" | "thread_goal_updated" | "thread_settings_applied" => {}
                "task_complete" | "turn_complete" if event.get("error").is_none_or(Value::is_null) && event.text("turn_id").is_some() => {
                    return Some(Answer { text: event.str("last_agent_message")?.into(), at: time(&row)? });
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
                    return Some(Answer { text, at: time(&row)? });
                }
                _ => return None,
            }
        }
        None
    }

    /// Qwen Code writes one row for each reply of the model, and none that says that a turn
    /// ended: a reply that calls a tool is not the last.
    fn qwen(&self) -> Option<Answer> {
        const NOTES: [&str; 8] =
            ["ui_telemetry", "custom_title", "attribution_snapshot", "file_history_snapshot", "session_artifact_event", "session_artifact_snapshot", "branch_checkpoint", "memory_catalog_snapshot"];
        let mut answer = None;
        for row in self.rows() {
            let row = row?;
            let kind = row.str("type")?;
            if kind == "system" && row.str("subtype").is_some_and(|s| NOTES.contains(&s)) {
                continue;
            }
            if answer.is_some() {
                // A reply that goes on in a second row: which part is the answer can't be told.
                return answer.filter(|_| kind != "assistant");
            }
            let plain = kind == "assistant" && row.bool("isSidechain") != Some(true) && ["subtype", "agentId"].iter().all(|k| row.get(k).is_none_or(Value::is_null));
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
            answer = Some(Answer { text, at: time(&row)? });
        }
        None
    }
}

fn finish(answer: Option<(String, f64)>, parts: Vec<String>) -> Option<Answer> {
    answer.map(|(_, at)| Answer { text: parts.join("\n\n"), at })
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

    pub fn claude(kind: &str, s: f64, message: Value) -> Value {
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
                json!({"type": "system", "subtype": "turn_duration", "uuid": "d", "timestamp": time_of(9.1), "durationMs": 8000}),
                json!({"type": "last-prompt", "lastPrompt": "secret", "sessionId": "x"}),
                json!({"type": "a-note-of-tomorrow", "sessionId": "x"}),
            ],
            Agent::Codex => vec![
                event(1.0, json!({"type": "task_started", "turn_id": "t1"})),
                json!({"type": "response_item", "timestamp": time_of(5.0), "payload": {"type": "function_call_output", "output": "secret"}}),
                event(8.9, json!({"type": "agent_message", "message": "The answer"})),
                event(9.0, json!({"type": "task_complete", "turn_id": "t1", "last_agent_message": "The answer"})),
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
                json!({"uuid": "u", "type": "system", "subtype": "ui_telemetry", "timestamp": time_of(9.1)}),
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
                    vec![json!({"type": "user", "message": {"role": "user", "content": "no id"}})],
                ]
            }
            Agent::Codex => {
                let began = event(20.0, json!({"type": "task_started", "turn_id": "t2"}));
                vec![
                    vec![began.clone()],
                    vec![began.clone(), event(21.0, json!({"type": "agent_message", "message": "Half of"}))],
                    vec![began.clone(), event(21.0, json!({"type": "turn_aborted", "turn_id": "t2"}))],
                    vec![began.clone(), event(21.0, json!({"type": "task_complete", "turn_id": "t2", "last_agent_message": null}))],
                    vec![began.clone(), event(21.0, json!({"type": "task_complete", "turn_id": "t2", "last_agent_message": "Half", "error": {"message": "x"}}))],
                    vec![began, event(21.0, json!({"type": "task_complete", "last_agent_message": "Whose?"}))],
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
                let mut helper = qwen("assistant", 21.0, json!([{"text": "A helper's"}]));
                helper["agentId"] = json!("h");
                vec![
                    vec![asked.clone()],
                    vec![asked.clone(), qwen("assistant", 21.0, json!([{"text": "Half of"}, {"functionCall": {"name": "shell"}}]))],
                    vec![asked.clone(), qwen("assistant", 21.0, json!([{"text": "Half of"}])), qwen("assistant", 22.0, json!([{"text": "it"}]))],
                    vec![asked.clone(), qwen("assistant", 21.0, json!([{"text": "x", "something_new": 1}]))],
                    vec![asked.clone(), qwen("assistant", 21.0, json!([{"text": "only thought", "thought": true}]))],
                    vec![asked.clone(), helper],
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
        Tail::of(data, true)?.answer(agent)
    }

    #[test]
    fn the_final_answer_and_nothing_else_of_the_turn() {
        for agent in Agent::ALL {
            let found = answer(agent, lines(&turn(agent))).unwrap_or_else(|| panic!("{agent:?}"));
            assert_eq!(found, Answer { text: "The answer".into(), at: seconds_of(&time_of(9.0)).unwrap() }, "{agent:?}");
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
        // A helper's rows in between belong to another conversation.
        let mut helper = claude_says("h1", 8.97, text("A helper's"), "end_turn");
        helper["isSidechain"] = json!(true);
        rows.insert(6, helper);
        assert_eq!(answer(Agent::Claude, lines(&rows)).unwrap().text, all.text);
        // What was read starts inside the message: there may be more of it before.
        let cut = Tail::of([b"half a row\n".to_vec(), lines(&rows[5..])].concat(), false).unwrap();
        assert_eq!(cut.answer(Agent::Claude), None);
        assert!(Tail::of([b"half a row\n".to_vec(), lines(&rows[3..])].concat(), false).unwrap().answer(Agent::Claude).is_some());
    }

    #[test]
    fn only_the_end_of_a_huge_file_is_read() {
        let path = std::env::temp_dir().join(format!("answer-huge-{}-{}", std::process::id(), crate::util::now()));
        let before = json!({"type": "event_msg", "payload": {"type": "agent_message", "message": "x".repeat(WINDOW as usize + 10)}});
        std::fs::write(&path, lines(&[vec![before.clone()], turn(Agent::Codex)].concat())).unwrap();
        let tail = Tail::read(File::open(&path).unwrap()).unwrap();
        assert!(tail.data.len() < 10_000 && !tail.whole);
        assert_eq!(tail.answer(Agent::Codex).unwrap().text, "The answer");
        // One line longer than all that is read.
        std::fs::write(&path, lines(&[turn(Agent::Codex), vec![before]].concat())).unwrap();
        assert!(Tail::read(File::open(&path).unwrap()).is_none_or(|t| t.answer(Agent::Codex).is_none()));
        std::fs::remove_file(path).unwrap();
    }
}
