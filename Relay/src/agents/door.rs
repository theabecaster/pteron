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
    let input = || {
        let mut data = vec![];
        std::io::stdin().lock().take(MESSAGE).read_to_end(&mut data).ok()?;
        serde_json::from_slice::<Value>(&data).ok()
    };
    let print = |output: String| {
        let mut out = std::io::stdout();
        out.write_all(output.as_bytes()).and_then(|()| out.flush()).is_ok()
    };
    let block = std::env::var("REX_BLOCK").ok()?;
    run(agent, &block, state_dir, input, print).await
}

/// `pass_on`, for as long as a hook of that agent may run.
async fn run(agent: &str, block: &str, state_dir: &Path, input: impl FnOnce() -> Option<Value> + Send + 'static, print: impl FnOnce(String) -> bool + Send + 'static) -> Option<()> {
    let life = super::hooks::life(super::hooks::named(agent)?);
    tokio::time::timeout(life, pass_on(agent, block, state_dir, input, print)).await.ok()?
}

/// Gives Beacon what `input` reads and `print` its answer, and tells it that this was done.
async fn pass_on(agent: &str, block: &str, state_dir: &Path, input: impl FnOnce() -> Option<Value> + Send + 'static, print: impl FnOnce(String) -> bool + Send + 'static) -> Option<()> {
    let input = tokio::time::timeout(INPUT, crate::util::aside("input", input)?).await.ok()?.ok()??;
    let started_by = crate::platform::parent();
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
                () = tokio::time::sleep(LOOK) => if crate::platform::parent() != started_by { return None },
            }
        }
    };
    let output = answer.str("output")?.to_string();
    let printed = tokio::time::timeout(PRINT, crate::util::aside("output", || print(output))?).await.ok()?.ok()?;
    if printed {
        let _ = tokio::time::timeout(PRINT, say(&mut io, json!({"printed": true}))).await;
    }
    printed.then_some(())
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
        tokio::time::timeout(INPUT, Self::heard(io)).await.ok()?
    }

    async fn heard(io: T) -> Option<(Request, Visit<T>)> {
        let mut io = BufReader::new(io);
        let message = line(&mut io).await?;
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
        if tokio::time::timeout(PRINT, say(&mut self.io, json!({"output": output}))).await.ok()?.is_err() {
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
        #[cfg(unix)]
        {
            use std::os::unix::fs::{FileTypeExt, PermissionsExt};
            let sockets: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path().metadata().unwrap()).filter(|m| m.file_type().is_socket()).collect();
            assert!(sockets.iter().all(|m| m.permissions().mode() & 0o777 == 0o600), "nobody else may knock");
        }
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

    /// The command itself, against Beacon's side as the system has it.
    #[tokio::test]
    async fn the_command_prints_an_answer_and_ends_without_one() {
        use std::sync::mpsc::channel;
        let dir = std::env::temp_dir().join(format!("door-command-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut door = Door::open(&dir).unwrap();
        let run = |input: Option<Value>, fine: bool| {
            let (to, printed) = channel();
            let command = pass_on("claude-code", "block:1", &dir, move || input, move |o| to.send(o).is_ok() && fine);
            async move { (command.await, printed.try_recv().ok()) }
        };
        // It printed the answer, and it couldn't.
        for (fine, told) in [(true, Some(true)), (false, None)] {
            let (command, given) = tokio::join!(run(Some(json!({"a": "é"})), fine), async {
                let (request, visit) = Visit::hear(door.next().await.unwrap().0).await.unwrap();
                assert_eq!((request.agent.as_str(), request.block.as_str(), request.input), ("claude-code", "block:1", json!({"a": "é"})));
                visit.give("{\"yes\": 1}").await
            });
            assert_eq!((command, given), ((fine.then_some(()), Some("{\"yes\": 1}".into())), told));
        }
        // Beacon lets it go, says nothing at all, or is not asked.
        let (command, ()) = tokio::join!(run(Some(json!(1)), true), async { drop(Visit::hear(door.next().await.unwrap().0).await.unwrap()) });
        assert_eq!(command, (None, None));
        let began = std::time::Instant::now();
        let (command, _silent) = tokio::join!(run(Some(json!(1)), true), door.next());
        assert!(command == (None, None) && began.elapsed() < Duration::from_secs(5));
        assert_eq!(run(None, true).await, (None, None));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Beacon says that it is there, and then nothing any more.
    #[tokio::test]
    async fn the_command_ends_by_itself_before_its_agent_stops_it() {
        use super::super::{hooks, Agent};
        let dir = std::env::temp_dir().join(format!("door-life-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut door = Door::open(&dir).unwrap();
        // Qwen Code has its hook on Linux only.
        for agent in [Agent::Qwen, Agent::Claude].into_iter().filter(|a| hooks::named(hooks::name(*a)).is_some()) {
            let life = hooks::life(agent);
            let (to, printed) = std::sync::mpsc::channel();
            let began = tokio::time::Instant::now();
            let command = tokio::time::timeout(life * 2, run(hooks::name(agent), "block:1", &dir, || Some(json!(1)), move |o| to.send(o).is_ok()));
            let ended = async {
                let end = command.await;
                (end, began.elapsed())
            };
            let silent = async {
                let held = Visit::hear(door.next().await.unwrap().0).await.unwrap();
                // Until the command has heard that.
                tokio::time::sleep(Duration::from_millis(100)).await;
                tokio::time::pause();
                held
            };
            let ((end, took), _held) = tokio::join!(ended, silent);
            tokio::time::resume();
            assert_eq!((end, printed.try_recv().ok()), (Ok(None), None));
            assert!(took >= life && took < life + Duration::from_secs(2), "{took:?}");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Whoever comes and does not read, or says nothing, is not waited for.
    #[tokio::test(start_paused = true)]
    async fn a_hook_is_not_waited_for_without_end() {
        let (_quiet, io) = tokio::io::duplex(64);
        assert!(Visit::hear(io).await.is_none());
        let (_deaf, io) = tokio::io::duplex(64);
        assert_eq!(Visit { io: BufReader::new(io) }.give(&"x".repeat(1000)).await, None);
        let (mut deaf, io) = tokio::io::duplex(64);
        deaf.write_all(b"{\"agent\":\"a\",\"block\":\"b\",\"input\":1}\n").await.unwrap();
        assert!(Visit::hear(io).await.is_some());
    }

    /// Beacon is done with a hook before that ends by itself, and that before its agent stops it.
    #[test]
    fn each_side_has_its_limit() {
        use super::super::{hooks, Agent};
        for (agent, most) in [(Agent::Claude, 3600), (Agent::Qwen, 60)] {
            assert!(hooks::patience(agent) + INPUT + THERE + PRINT + PRINT < hooks::life(agent) && hooks::life(agent) < Duration::from_secs(most));
        }
        assert!(crate::platform::parent().is_some());
        assert_eq!(crate::platform::parent(), crate::platform::parent());
    }
}
