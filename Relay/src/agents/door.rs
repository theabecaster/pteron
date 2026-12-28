//! `rex-duo-helper agent-event <agent>`, which an agent runs as its hook (hooks.rs), and the door
//! at which the running Beacon hears it (`platform::Door`).
//!
//! The command passes on what the agent gave it and prints what Beacon answers. Whatever else
//! happens it prints nothing and ends with 0, and the agent asks at the computer as it would
//! without a hook: no Beacon, one that is slow to say that it is there, one that ends meanwhile.
//!
//! One request per connection, each message a line of JSON:
//! hook `{"agent", "block", "input"}`; Beacon `{"held": true}` at once, and `{"output": "…"}` when
//! there is an answer, or it closes; hook `{"printed": true}`.

use crate::util::Json;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::path::Path;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};

/// The most bytes of a message.
const MESSAGE: u64 = 1 << 20;
/// How long Beacon has to say that it is there.
const THERE: Duration = Duration::from_millis(500);
/// How long the agent has to give the command its input, and the command to pass it on.
const INPUT: Duration = Duration::from_secs(2);
/// How long the command has to print an answer.
const PRINT: Duration = Duration::from_secs(2);
/// How often the command looks whether the agent still waits for it.
const LOOK: Duration = Duration::from_secs(1);

/// The next line of `io`. None: there is none, or it is no JSON or too long.
async fn line(io: &mut (impl AsyncBufReadExt + Unpin)) -> Option<Value> {
    let mut data = vec![];
    io.take(MESSAGE).read_until(b'\n', &mut data).await.ok()?;
    data.ends_with(b"\n").then(|| serde_json::from_slice(&data).ok())?
}

async fn say(io: &mut (impl AsyncWrite + Unpin), message: Value) -> std::io::Result<()> {
    io.write_all(format!("{message}\n").as_bytes()).await?;
    io.flush().await
}

// MARK: The command

/// Runs the hook of `agent`. `state_dir`: that of the Beacon it asks.
/// None: it printed nothing.
pub async fn command(agent: &str, state_dir: &Path) -> Option<()> {
    let input = crate::util::aside("input", || {
        let mut data = vec![];
        std::io::stdin().lock().take(MESSAGE).read_to_end(&mut data).ok()?;
        serde_json::from_slice::<Value>(&data).ok()
    })?;
    let input = tokio::time::timeout(INPUT, input).await.ok()?.ok()??;
    let block = std::env::var("REX_BLOCK").ok()?;
    let started_by = crate::platform::parent_id();
    let came = async {
        let io = crate::platform::knock(state_dir).await.ok()?;
        let mut io = BufReader::new(io);
        say(&mut io, json!({"agent": agent, "block": block, "input": input})).await.ok()?;
        (line(&mut io).await?.bool("held") == Some(true)).then_some(io)
    };
    let mut io = tokio::time::timeout(THERE, came).await.ok()??;
    let answer = {
        let answer = line(&mut io);
        tokio::pin!(answer);
        loop {
            tokio::select! {
                answer = &mut answer => break answer?,
                () = tokio::time::sleep(LOOK) => if crate::platform::parent_id() != started_by { return None },
            }
        }
    };
    let mut out = std::io::stdout();
    out.write_all(answer.str("output")?.as_bytes()).and_then(|()| out.flush()).ok()?;
    let _ = tokio::time::timeout(PRINT, say(&mut io, json!({"printed": true}))).await;
    Some(())
}

// MARK: Beacon's side

/// What a hook came with.
pub struct Request {
    pub agent: String,
    /// The pane by the hook's environment: a hint, never the proof.
    pub block: String,
    pub input: Value,
}

/// A hook that waits for its answer.
pub struct Visit<T> {
    io: BufReader<T>,
}

impl<T: AsyncRead + AsyncWrite + Unpin> Visit<T> {
    /// Hears what the hook came with, and says that Beacon is there.
    pub async fn hear(io: T) -> Option<(Request, Visit<T>)> {
        let mut io = BufReader::new(io);
        let message = tokio::time::timeout(INPUT, line(&mut io)).await.ok()??;
        let get = |k: &str| message.str(k).filter(|v| v.len() <= 200).map(String::from);
        let request = Request { agent: get("agent")?, block: get("block")?, input: message.get("input")?.clone() };
        say(&mut io, json!({"held": true})).await.ok()?;
        Some((request, Visit { io }))
    }

    /// Returns when the hook has gone.
    pub async fn gone(&mut self) {
        // It says nothing before it is given its answer.
        let _ = self.io.read(&mut [0u8; 1]).await;
    }

    /// Gives the hook its answer. True: it printed it. False: it was gone before. None: it can't
    /// be told.
    pub async fn give(mut self, output: &str) -> Option<bool> {
        if say(&mut self.io, json!({"output": output})).await.is_err() {
            return Some(false);
        }
        let printed = tokio::time::timeout(PRINT, line(&mut self.io)).await.ok()??;
        (printed.bool("printed") == Some(true)).then_some(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::{knock, Door};

    #[tokio::test]
    async fn a_program_of_this_user_comes_through_the_door_and_is_told_an_answer() {
        let dir = std::env::temp_dir().join(format!("door-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        assert!(knock(&dir).await.is_err());
        let mut door = Door::open(&dir).unwrap();
        for n in 0..2 {
            let hook = async {
                let mut io = BufReader::new(knock(&dir).await.unwrap());
                say(&mut io, json!({"agent": "a", "block": "b", "input": n})).await.unwrap();
                let held = line(&mut io).await.unwrap();
                let answer = line(&mut io).await.unwrap();
                say(&mut io, json!({"printed": true})).await.unwrap();
                (held, answer)
            };
            let beacon = async {
                let (io, pid) = door.next().await.unwrap();
                let (request, visit) = Visit::hear(io).await.unwrap();
                assert_eq!((pid, request.agent.as_str(), request.block.as_str(), request.input), (std::process::id(), "a", "b", json!(n)));
                visit.give("yes").await
            };
            assert_eq!(tokio::join!(hook, beacon), ((json!({"held": true}), json!({"output": "yes"})), Some(true)));
        }
        // A hook that ends is noticed.
        let (gone, visit) = tokio::join!(async { drop(knock(&dir).await.unwrap()) }, async { door.next().await.unwrap() });
        assert_eq!((gone, Visit::hear(visit.0).await.is_none()), ((), true));
        drop(door);
        assert!(knock(&dir).await.is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
