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
//! pairing was made with (`PHONE_FILE`): it is the one that is told of a request. Two are kept
//! while it isn't known which of them the root program holds (`Root::add`).

use super::*;
use crate::platform::Door;
use crate::util::{base64_decode, base64url};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot, OwnedSemaphorePermit, Semaphore};
use tokio::time::{timeout, Instant};

/// The most bytes the phone says at once, and the most that it is answered.
const FROM_PHONE: usize = 200;
const TO_PHONE: usize = 8273;
/// How long a program that knocks has to say what it wants.
const HELLO: Duration = Duration::from_secs(5);
/// How long it may take to read what it is told.
const WRITE: Duration = Duration::from_secs(5);
/// How long the phone waits for an answer. Rex gives up after 10 seconds. The root program does
/// what takes long before it asks, so its word after an approval comes well within this
/// (`still_right` in Root/src/serve.rs).
const ANSWER: Duration = Duration::from_secs(8);
/// The most programs that are heard at once. All but one of them are told that no phone can be
/// asked.
const VISITS: usize = 4;
const PHONE_FILE: &str = "root_phone.json";

/// The numbers of the phone's messages that Beacon tells apart.
const APPROVE: u8 = 2;
const REPLY: u8 = 5;
const CONFIRM: u8 = 6;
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

/// A phone as its registration names it, and the Rex server it was paired through (`Server::at`): the app
/// pairs each of its computers for itself, and may have this one twice. This outlives the registration, which is made anew
/// whenever the phone has a new secret.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Phone {
    device_id: String,
    owner: String,
    at: String,
}

impl Phone {
    fn of(device: &Device, at: &str) -> Phone {
        Phone { device_id: device.device_id.clone(), owner: device.owner.clone(), at: at.into() }
    }
}

/// The phones that may be the paired one: none, one, or two.
struct Phones {
    list: Vec<Phone>,
    /// False: the file still names another one beside those of `list`.
    saved: bool,
}

/// Something the phone said, on its way.
struct Message {
    bytes: Vec<u8>,
    back: oneshot::Sender<Vec<u8>>,
    /// The phone that said it, if an answer that isn't empty shows that the root program is paired
    /// with this one: it answers an approval so only when the signature is right.
    proves: Option<Phone>,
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
    phones: Mutex<Phones>,
    file: PathBuf,
}

impl Root {
    pub fn new(state_dir: &std::path::Path) -> Root {
        let file = state_dir.join(PHONE_FILE);
        let list = crate::platform::read_private(&file, 4096).and_then(|data| serde_json::from_slice::<Vec<Phone>>(&data).ok());
        let list = list.filter(|l| l.len() <= 2).unwrap_or_default();
        Root { door: Mutex::default(), caller: Mutex::default(), phones: Mutex::new(Phones { list, saved: true }), file }
    }

    pub fn is_open(&self) -> bool {
        self.door.lock().unwrap().is_some()
    }

    pub fn close(&self) {
        if let Some(door) = self.door.lock().unwrap().take() {
            door.abort();
        }
    }

    /// Whether this may be the paired phone.
    fn knows(&self, phone: &Phone) -> bool {
        self.phones.lock().unwrap().list.contains(phone)
    }

    /// Notes a phone that is about to complete a pairing, beside the one that is paired until
    /// then. From here on the root program may take the new one at any moment, and Beacon may
    /// never hear of it. An attempt before this one that nobody heard the end of gives way: a
    /// phone that didn't hear it either has not stored its pairing, and can approve nothing.
    fn add(&self, phone: &Phone) -> std::io::Result<()> {
        let mut phones = self.phones.lock().unwrap();
        if !phones.list.contains(phone) {
            let list: Vec<Phone> = phones.list.first().into_iter().chain([phone]).cloned().collect();
            self.write(&list)?;
            *phones = Phones { list, saved: true };
        }
        Ok(())
    }

    /// The root program is paired with this phone, so with no other. If that can't be saved, the
    /// file still names this one too, and the next approval tries again.
    fn settle(&self, phone: Phone) {
        let mut phones = self.phones.lock().unwrap();
        if phones.saved && phones.list == [phone.clone()] {
            return;
        }
        let list = vec![phone];
        let saved = self.write(&list).inspect_err(|e| info!("the phone for root commands could not be saved: {e}")).is_ok();
        *phones = Phones { list, saved };
    }

    fn write(&self, list: &[Phone]) -> std::io::Result<()> {
        crate::platform::write_private(&self.file, json!(list).to_string().as_bytes())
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

impl<T: AsyncRead + AsyncWrite + Unpin> Line<T> {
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

/// Whether the phone can tell which computer the push `m` is from: by its own name for the server
/// (`Device::known_as`), or by a Tailscale address. A server without one goes by its socket, which says
/// nothing to a phone.
fn finds(d: &Device, m: &PushMessage) -> bool {
    d.known_as.contains_key(&m.at) || m.server.starts_with("https://")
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
        let phone = Phone::of(&device, &s.at());
        let Some((bytes, number)) = message(action, args) else { return Err(error("bad_request", "An argument is missing or wrong.")) };
        let not_allowed = || error("not_allowed", "This iPhone isn't paired for root commands with this computer.");
        let nothing_waits = || error("nothing_waits", "Nothing waits on this computer any more.");
        let wants = if action == "root_pair" { Wants::Pairing } else { Wants::Command };
        if wants == Wants::Command && !self.root.knows(&phone) {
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
            let pairs = caller.phone.is_some();
            if number == CONFIRM && pairs {
                if let Err(e) = self.root.add(&phone) {
                    info!("a pairing for root commands is stopped, the phone could not be saved: {e}");
                    // Without this end of the channel the program's connection is closed.
                    caller.to = mpsc::unbounded_channel().0;
                    return Err(not_saved());
                }
            }
            let proves = (number == APPROVE || number == IS_PAIRED && pairs).then_some(phone);
            caller.heard = true;
            let (back, answer) = oneshot::channel();
            // If it is gone already, so is `back`.
            let _ = caller.to.send(Message { bytes, back, proves, _turn: turn });
            answer
        };
        match timeout(ANSWER, answer).await {
            Err(_) => Err(error("timed_out", "This computer didn't answer in time.")),
            Ok(Err(_)) => Err(nothing_waits()),
            Ok(Ok(answer)) => Ok(answer),
        }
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
    pub(super) async fn root_visit(&self, io: impl AsyncRead + AsyncWrite + Unpin) -> Option<()> {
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
                    // It may have closed the connection with the phone's last answer still in it.
                    let _ = line.say(1, &[]).await;
                }
                message = messages.recv(), if asked.is_none() => {
                    let message = message?;
                    line.say(3, &message.bytes).await?;
                    asked = Some(message);
                }
                came = line.next() => {
                    let (3, body) = came? else { return None };
                    // One that no message asked for would be taken for the answer to the next.
                    let message = asked.take()?;
                    // Also when the phone doesn't wait for it any more.
                    if let Some(phone) = message.proves.filter(|_| !body.is_empty()) {
                        self.root.settle(phone);
                    }
                    let _ = message.back.send(body);
                }
                () = tokio::time::sleep_until(end) => return None,
            }
        }
    }

    /// The push that tells the phone `d` of a command, from the Rex server `s` of this computer. None: there is
    /// none to send now, or the phone could not tell which computer asks.
    pub(super) fn root_push(&self, d: &Device, s: &Server) -> Option<PushMessage> {
        if !s.is_here() {
            return None;
        }
        let st = s.st.lock().unwrap();
        let push = PushMessage::root(&st.name, &st.at());
        (s.conn.is_connected() && st.ready && finds(d, &push)).then_some(push)
    }

    /// Whether this push of a root command may go to this phone, as both are now: the phone is paired through
    /// the push's server, and can still find that one.
    pub(super) fn takes_root(&self, d: &Device, m: &PushMessage) -> bool {
        !d.paused && d.push_version >= ROOTS && self.root.knows(&Phone::of(d, &m.at)) && finds(d, m)
    }

    /// Tells the paired phone that a command waits, now or not at all, whether or not somebody is
    /// at the computer or has the app open. The push says nothing of the command, which Beacon
    /// doesn't know either. It comes from the server the phone was paired through, and from no other: the
    /// app has the pairing's keys for that one alone. While two may be the paired one, both are told.
    async fn tell_of_root(&self) -> bool {
        let phones = self.root.phones.lock().unwrap().list.clone();
        let pushes: Vec<(Device, PushMessage)> = phones
            .iter()
            .filter_map(|p| {
                let d = self.store().get(&p.device_id).cloned()?;
                let m = self.servers.iter().filter(|s| s.at() == p.at).find_map(|s| self.root_push(&d, s))?;
                self.takes_root(&d, &m).then_some((d, m))
            })
            .collect();
        if pushes.is_empty() {
            info!("no push of a root command: no phone can be asked through the Rex server it was paired through");
            return false;
        }
        let tell = async |push: Option<&(Device, PushMessage)>| {
            let Some((d, push)) = push else { return false };
            let sent = self.send_now(d, push).await;
            info!("push of a root command to {}: {}", d.who(), if sent { "sent" } else { "not sent" });
            sent
        };
        let (one, other) = tokio::join!(tell(pushes.first()), tell(pushes.get(1)));
        one || other
    }
}

/// What the tests look at.
#[cfg(all(test, unix))]
impl Root {
    pub fn phone_ids(&self) -> Vec<String> {
        self.phones.lock().unwrap().list.iter().map(|p| p.device_id.clone()).collect()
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
