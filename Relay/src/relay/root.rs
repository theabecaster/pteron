//! Root commands: carries what the root program of this computer (`Root/`) and the phone it is
//! paired with say to each other. A program of this user's asks for a command with `pteron-sudo`,
//! which knocks here; the phone comes with the actions `root_ask`, `root_answer` and `root_pair`.
//!
//! What goes by is sealed for the phone or signed by it. Beacon can neither read, change nor
//! approve it, and looks at one byte of what the phone says: the message's number, which says
//! what it is for. Who may come here is a matter of routing. What counts is what the root
//! program checks itself.
//!
//! One request or pairing waits at a time, and one message is under way at a time. Nothing of
//! them is kept, and the log has their sizes only. The one thing that is kept is which phone the
//! pairing was made with (`PHONE_FILE`): it is the one that is told of a request.

use super::*;
use crate::platform::{Door, Visitor};
use crate::util::{base64_decode, base64url};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot, OwnedSemaphorePermit, Semaphore};
use tokio::time::{timeout, Instant};

/// The most bytes the phone says at once, and the most that it is answered.
const FROM_PHONE: usize = 200;
const TO_PHONE: usize = 8273;
/// How long a program that knocks has to say what it wants.
const HELLO: Duration = Duration::from_secs(5);
/// How long it may take to read what it is told.
const WRITE: Duration = Duration::from_secs(5);
/// How long the phone waits for an answer. Rex gives up after 10 seconds.
const ANSWER: Duration = Duration::from_secs(8);
/// The most programs that are heard at once. All but one of them are told that no phone can be
/// asked.
const VISITS: usize = 4;
const PHONE_FILE: &str = "root_phone.json";

/// The numbers of the phone's messages that Beacon tells apart.
const REPLY: u8 = 5;
const IS_PAIRED: u8 = 7;

/// What a program waits with. The root program has its own limits, which are shorter: these are
/// for one that only holds the place.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Wants {
    Command,
    Pairing,
}

impl Wants {
    fn life(self) -> Duration {
        Duration::from_secs(match self {
            Wants::Command => 120,
            Wants::Pairing => 17 * 60,
        })
    }
}

/// A phone as its registration names it. This outlives the registration, which is made anew
/// whenever the phone has a new secret.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Phone {
    device_id: String,
    owner: String,
}

/// Something the phone said, on its way.
struct Message {
    bytes: Vec<u8>,
    back: oneshot::Sender<Vec<u8>>,
    /// Given back with the answer, also when the phone stopped waiting for it: answers have no
    /// number, so a late one would be taken for that to the next message.
    _turn: OwnedSemaphorePermit,
}

/// The program that waits.
struct Caller {
    wants: Wants,
    to: mpsc::UnboundedSender<Message>,
    turn: Arc<Semaphore>,
    /// The phone that a pairing is made with: the first that sent its keys.
    phone: Option<Phone>,
    /// A phone said something, so it knows of this.
    heard: bool,
}

pub(super) struct Root {
    /// The program that waits at the door, while it is open.
    door: Mutex<Option<JoinHandle<()>>>,
    caller: Mutex<Option<Caller>>,
    phone: Mutex<Option<Phone>>,
    file: PathBuf,
}

impl Root {
    pub fn new(state_dir: &std::path::Path) -> Root {
        let file = state_dir.join(PHONE_FILE);
        let phone = crate::platform::read_private(&file, 4096).and_then(|data| serde_json::from_slice(&data).ok());
        Root { door: Mutex::default(), caller: Mutex::default(), phone: Mutex::new(phone), file }
    }

    pub fn is_open(&self) -> bool {
        self.door.lock().unwrap().is_some()
    }

    pub fn close(&self) {
        if let Some(door) = self.door.lock().unwrap().take() {
            door.abort();
        }
    }

    /// Notes the phone that the root program is paired with now, in the place of an earlier one.
    fn keep(&self, phone: Phone) -> Result<(), String> {
        let mut kept = self.phone.lock().unwrap();
        if kept.as_ref() != Some(&phone) {
            crate::platform::write_private(&self.file, json!(phone).to_string().as_bytes()).map_err(|e| e.to_string())?;
            *kept = Some(phone);
        }
        Ok(())
    }
}

/// The place of the one that waits, for as long as this lives.
struct Place<'a>(&'a Root);

impl<'a> Place<'a> {
    fn take(root: &'a Root, wants: Wants, to: mpsc::UnboundedSender<Message>) -> Option<Place<'a>> {
        let mut caller = root.caller.lock().unwrap();
        if caller.is_some() {
            return None;
        }
        *caller = Some(Caller { wants, to, turn: Arc::new(Semaphore::new(1)), phone: None, heard: false });
        Some(Place(root))
    }

    fn was_heard(&self) -> bool {
        self.0.caller.lock().unwrap().as_ref().is_some_and(|c| c.heard)
    }
}

impl Drop for Place<'_> {
    fn drop(&mut self) {
        *self.0.caller.lock().unwrap() = None;
    }
}

/// The connection of a program that knocked. A message is the length of what follows (`u32`, big
/// end first), its type and its body.
struct Line<T> {
    io: T,
    came: Vec<u8>,
}

impl<T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin> Line<T> {
    /// The next message. None: the other end is gone, or says what can't be one. What came is
    /// kept if this is dropped before it is done.
    async fn next(&mut self) -> Option<(u8, Vec<u8>)> {
        loop {
            if let Some(front) = self.came.first_chunk::<4>() {
                let count = u32::from_be_bytes(*front) as usize;
                if !(1..=1 + TO_PHONE).contains(&count) {
                    return None;
                }
                if self.came.len() >= 4 + count {
                    let whole: Vec<u8> = self.came.drain(..4 + count).collect();
                    return Some((whole[4], whole[5..].to_vec()));
                }
            }
            let mut part = [0; 4096];
            match self.io.read(&mut part).await {
                Ok(0) | Err(_) => return None,
                Ok(count) => self.came.extend(&part[..count]),
            }
        }
    }

    async fn say(&mut self, kind: u8, body: &[u8]) -> Option<()> {
        let message = [&(1 + body.len() as u32).to_be_bytes(), &[kind][..], body].concat();
        timeout(WRITE, self.io.write_all(&message)).await.ok()?.ok()
    }
}

/// The actions, on a computer that has this.
pub(super) fn declared() -> [Value; 3] {
    let action = |name: &str, title: &str, description: &str| {
        json!({
            "name": name, "kind": "client", "category": BEACON, "title": title, "description": description,
            "args": {"type": "object", "properties": {"message": {"type": "string", "description": "What the iPhone says to the root program, base64url."}}}
        })
    };
    [
        action("root_ask", "Read a Root Command That Waits", "The command that waits for approval, sealed for the iPhone that is paired for root commands."),
        action("root_answer", "Answer a Root Command", "Pass on that iPhone's signed approval, or its refusal."),
        action("root_pair", "Pair for Root Commands", "Pass on a message of a pairing that was started at this computer."),
    ]
}

/// The message in `args`, when it is one for `action`, and its number.
fn message(action: &str, args: &Value) -> Option<(Vec<u8>, u8)> {
    let text = args.str("message").filter(|m| m.len() <= FROM_PHONE.div_ceil(3) * 4)?;
    let bytes = base64_decode(text).filter(|b| b.len() <= FROM_PHONE && base64url(b) == text)?;
    let number = *bytes.get(1)?;
    let fits = match action {
        "root_ask" => number == 1,
        "root_answer" => (2..=3).contains(&number),
        _ => (4..=IS_PAIRED).contains(&number),
    };
    fits.then_some((bytes, number))
}

impl Relay {
    /// `root_ask`, `root_answer` and `root_pair`: hands one message of the phone to the program
    /// that waits, and its answer back.
    pub(super) async fn root(&self, s: &Server, action: &str, args: &Value, requester: &Requester, identity: &str) -> Result<Value, Value> {
        let outcome = self.root_carry(s, action, args, requester, identity).await;
        let (code, size) = match &outcome {
            Ok(answer) => ("answered", answer.len()),
            Err(e) => (e.str("code").unwrap_or(""), 0),
        };
        let line = format!("{action} from {}: {code}, {size} bytes", requester.who());
        // The phone asks for a pairing every other second.
        if action == "root_pair" {
            debug!("{line}");
        } else {
            info!("{line}");
        }
        outcome.map(|answer| json!({"message": base64url(&answer)}))
    }

    async fn root_carry(&self, s: &Server, action: &str, args: &Value, requester: &Requester, identity: &str) -> Result<Vec<u8>, Value> {
        let (device, _) = self.asks_about_agents(s, action, requester, identity)?;
        let phone = Phone { device_id: device.device_id, owner: device.owner };
        let Some((bytes, number)) = message(action, args) else { return Err(error("bad_request", "An argument is missing or wrong.")) };
        let not_allowed = || error("not_allowed", "This iPhone isn't paired for root commands with this computer.");
        let nothing_waits = || error("nothing_waits", "Nothing waits on this computer any more.");
        let wants = if action == "root_pair" { Wants::Pairing } else { Wants::Command };
        if wants == Wants::Command && self.root.phone.lock().unwrap().as_ref() != Some(&phone) {
            return Err(not_allowed());
        }
        let answer = {
            let mut caller = self.root.caller.lock().unwrap();
            let Some(caller) = caller.as_mut().filter(|c| c.wants == wants) else { return Err(nothing_waits()) };
            if caller.phone.as_ref().is_some_and(|p| *p != phone) {
                return Err(not_allowed());
            }
            let Ok(turn) = caller.turn.clone().try_acquire_owned() else {
                return Err(error("busy", "Another message is on its way. Try again."));
            };
            if number == REPLY {
                caller.phone = Some(phone.clone());
            }
            caller.heard = true;
            let (back, answer) = oneshot::channel();
            // If it is gone already, so is `back`.
            let _ = caller.to.send(Message { bytes, back, _turn: turn });
            answer
        };
        let answer = match timeout(ANSWER, answer).await {
            Err(_) => return Err(error("timed_out", "This computer didn't answer in time.")),
            Ok(Err(_)) => return Err(nothing_waits()),
            Ok(Ok(answer)) => answer,
        };
        // Only now is the pairing one: the digits were typed at the computer.
        if number == IS_PAIRED && !answer.is_empty() {
            self.root.keep(phone).map_err(|e| {
                info!("the phone for root commands could not be saved: {e}");
                not_saved()
            })?;
        }
        Ok(answer)
    }

    /// Opens the door, on a computer that can have the root program. Not in a dry run beside the
    /// Beacon whose state folder this is: it would take that one's door away.
    pub(super) fn root_start(self: &Arc<Self>) {
        if self.dry_run && self.state_is_usual {
            return;
        }
        if let Some(door) = crate::platform::root_door(&self.state_dir) {
            self.root_open(door);
        }
    }

    /// From now on programs of this user's can knock at `door`.
    pub(super) fn root_open(self: &Arc<Self>, door: std::io::Result<Door>) {
        match door {
            Ok(door) => *self.root.door.lock().unwrap() = Some(tokio::spawn(self.clone().root_welcome(door))),
            Err(e) => info!("root commands can't be asked for: {e}"),
        }
    }

    async fn root_welcome(self: Arc<Self>, mut door: Door) {
        let room = Arc::new(Semaphore::new(VISITS));
        loop {
            match door.next().await {
                Ok((io, _)) => {
                    if let Ok(place) = room.clone().try_acquire_owned() {
                        let me = self.clone();
                        tokio::spawn(async move {
                            me.root_visit(io).await;
                            drop(place);
                        });
                    }
                }
                Err(e) => {
                    debug!("a program could not come in for a root command: {e}");
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
            }
        }
    }

    /// One program that asks for a command or a pairing, until it goes. When this ends, so does
    /// what it asked for, unless the root program has an approval by then.
    async fn root_visit(&self, io: Visitor) -> Option<()> {
        let mut line = Line { io, came: vec![] };
        let wants = match timeout(HELLO, line.next()).await.ok()?? {
            (1, number) if number.len() == 4 => Wants::Command,
            (2, nothing) if nothing.is_empty() => Wants::Pairing,
            _ => return None,
        };
        let (to, mut messages) = mpsc::unbounded_channel();
        let Some(place) = Place::take(&self.root, wants, to) else {
            debug!("a root command is refused: another one waits");
            return line.say(2, &[]).await;
        };
        let end = Instant::now() + wants.life();
        // Of a pairing no phone is told: the person has it in hand.
        let mut told = wants == Wants::Pairing;
        let telling = self.tell_of_root();
        tokio::pin!(telling);
        let mut asked: Option<Message> = None;
        loop {
            tokio::select! {
                sent = &mut telling, if !told => {
                    told = true;
                    // The phone may have come before the gateway said what became of the push.
                    if !sent && !place.was_heard() {
                        return line.say(2, &[]).await;
                    }
                    line.say(1, &[]).await?;
                }
                Some(message) = messages.recv(), if asked.is_none() => {
                    line.say(3, &message.bytes).await?;
                    asked = Some(message);
                }
                came = line.next() => {
                    let (3, body) = came? else { return None };
                    // One that no message asked for would be taken for the answer to the next.
                    let _ = asked.take()?.back.send(body);
                }
                () = tokio::time::sleep_until(end) => return None,
            }
        }
    }

    /// Tells the paired phone that a command waits, now or not at all, whether or not somebody is
    /// at the computer or has the app open. The push says nothing of the command, which Beacon
    /// doesn't know either.
    async fn tell_of_root(&self) -> bool {
        let phone = self.root.phone.lock().unwrap().clone();
        let device = phone.and_then(|p| self.store().get(&p.device_id).filter(|d| d.owner == p.owner).cloned());
        let Some(device) = device.filter(|d| !d.paused && d.push_version >= ROOTS) else {
            info!("no push of a root command: no phone can be asked");
            return false;
        };
        // The phone finds the computer by its server, and comes through that.
        let server = self.servers.iter().find(|s| s.is_here() && s.conn.is_connected()).map(|s| s.st.lock().unwrap().name.clone());
        let Some(server) = server else {
            info!("no push of a root command: Rex is not connected");
            return false;
        };
        let sent = self.send_now(&device, &PushMessage::root(&server)).await;
        info!("push of a root command to {}: {}", device.who(), if sent { "sent" } else { "not sent" });
        sent
    }
}

/// What the tests look at.
#[cfg(all(test, unix))]
impl Root {
    pub fn phone_id(&self) -> Option<String> {
        self.phone.lock().unwrap().as_ref().map(|p| p.device_id.clone())
    }

    /// Whether a program waits.
    pub fn is_taken(&self) -> bool {
        self.caller.lock().unwrap().is_some()
    }

    /// Whether no message is under way.
    pub fn is_idle(&self) -> bool {
        self.caller.lock().unwrap().as_ref().is_none_or(|c| c.turn.available_permits() == 1)
    }
}
