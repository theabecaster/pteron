//! The phone and Beacon. The phone's side is written from `08-wire.md` and doesn't use what the
//! root program seals with.

use crate::app::{Read as _, Write as _, OLDEST};
use hpke::{Deserializable, Kem as _, OpModeR, Serializable};
use pteron_root::format::{Account, Asked, Request, Word};
use pteron_root::frame::{frame, Frames};
use pteron_root::pairing::{random, Offer, PublicKey};
use pteron_root::phone::FromPhone;
use pteron_root::seal::ComputerKey;
use pteron_root::stored::Pairing;
use ring::signature::{EcdsaKeyPair, KeyPair, ECDSA_P256_SHA256_FIXED_SIGNING};
use std::io::{Read, Write};
use std::os::unix::fs::{chown, DirBuilderExt, OpenOptionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

type Kem = hpke::kem::DhP256HkdfSha256;
type Kdf = hpke::kdf::HkdfSha256;
type Aead = hpke::aead::AesGcm256;

pub const PAIRING: &str = "/var/lib/pteron-root/pairing";
pub const SUDO: &str = "/usr/local/bin/pteron-sudo";

/// How long Beacon waits for an answer (`ANSWER` in Relay/src/relay/root.rs).
const BEACON: Duration = Duration::from_secs(8);

pub struct Phone {
    approve: EcdsaKeyPair,
    read: <Kem as hpke::Kem>::PrivateKey,
    computer: PublicKey,
    id: [u8; 16],
    pub account: Account,
    beacon: UnixListener,
}

/// A call of `pteron-sudo` that is under way, with Beacon's end of it.
pub struct Call<'a> {
    pub phone: &'a Phone,
    pub child: Child,
    beacon: Option<UnixStream>,
    frames: Frames,
    pub number: u32,
}

#[derive(Debug)]
pub struct End {
    pub code: i32,
    pub out: String,
    pub err: String,
}

pub fn ids(account: &str) -> (u32, u32) {
    let passwd = std::fs::read_to_string("/etc/passwd").unwrap();
    let line = passwd.lines().find(|l| l.split(':').next() == Some(account)).unwrap();
    let field = |i| line.split(':').nth(i).unwrap().parse().unwrap();
    (field(2), field(3))
}

/// The administrators' group of this system.
pub fn group() -> &'static str {
    let groups = std::fs::read_to_string("/etc/group").unwrap();
    if groups.lines().any(|l| l.starts_with("sudo:")) { "sudo" } else { "wheel" }
}

impl Phone {
    /// A new phone that is paired already: its pairing is written straight into the file.
    pub fn pair(account: &str) -> Phone {
        let mut phone = Phone::new(account);
        let key = ComputerKey::generate();
        let pairing = Pairing {
            random: random().unwrap(),
            computer: random().unwrap(),
            key,
            account: phone.account.clone(),
            group: group().into(),
            approve_key: phone.approve_key(),
            read_key: phone.read_key(),
        };
        (phone.computer, phone.id) = (pairing.key.public(), pairing.computer);
        let folder = std::path::Path::new(PAIRING).parent().unwrap();
        let _ = std::fs::DirBuilder::new().mode(0o700).create(folder);
        let new = folder.join("new");
        let _ = std::fs::remove_file(&new);
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&new).unwrap();
        file.write_all(&pairing.encode()).unwrap();
        std::fs::rename(&new, PAIRING).unwrap();
        phone
    }

    /// A phone with new keys that knows no computer, and Beacon of this account.
    pub fn new(account: &str) -> Phone {
        let system = ring::rand::SystemRandom::new();
        let made = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &system).unwrap();
        let approve = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, made.as_ref(), &system).unwrap();
        let (read, _) = Kem::gen_keypair();
        Phone {
            approve,
            read,
            computer: PublicKey([0; 65]),
            id: [0; 16],
            account: Account { uid: ids(account).0, name: account.into() },
            beacon: listen(account),
        }
    }

    /// Beacon is this phone's again, after another one had it.
    pub fn back(self) -> Phone {
        let beacon = listen(&self.account.name);
        Phone { beacon, ..self }
    }

    /// Whether this phone can read the request that waits.
    pub fn opens(&self, call: &mut Call) -> bool {
        let sealed = call.say(&FromPhone::Ask([3; 16]).encode()).expect("no answer");
        self.open(1, &[3; 16], &sealed).is_some()
    }

    fn approve_key(&self) -> PublicKey {
        PublicKey(self.approve.public_key().as_ref().try_into().unwrap())
    }

    fn read_key(&self) -> PublicKey {
        PublicKey(Kem::sk_to_pk(&self.read).to_bytes().into())
    }

    /// The connection of a pairing that waits.
    pub fn meets(&self) -> Meeting {
        let end = Instant::now() + Duration::from_secs(60);
        loop {
            if let Ok((stream, _)) = self.beacon.accept() {
                stream.set_nonblocking(false).unwrap();
                stream.set_read_timeout(Some(Duration::from_secs(60))).unwrap();
                let mut meeting = Meeting { stream, frames: Frames::default() };
                assert_eq!(hear(&mut meeting.stream, &mut meeting.frames), Some((2, vec![])));
                return meeting;
            }
            assert!(Instant::now() < end, "no pairing came for a minute");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// Nobody has connected.
    pub fn is_alone(&self) -> bool {
        self.beacon.accept().is_err()
    }

    pub fn reply(&self) -> Vec<u8> {
        [&[1, 5, 1], self.approve_key().0.as_slice(), &self.read_key().0, &random::<32>().unwrap()].concat()
    }

    /// The phone's side of a pairing, up to the digits that it shows.
    pub fn shows(&mut self, meeting: &mut Meeting) -> Shown {
        let commitment = meeting.say(&[1, 4]);
        let reply = self.reply();
        let offer = meeting.say(&reply);
        assert_eq!(sha(&[b"pteron-root-commit-v1\n", &offer]), commitment.as_slice());
        let known = Offer::decode(&offer).unwrap();
        assert_eq!(known.account, self.account);
        assert_eq!(known.computer_name, std::fs::read_to_string("/proc/sys/kernel/hostname").unwrap().trim());
        (self.computer, self.id) = (known.key, known.computer);
        let (offer_size, reply_size) = ((offer.len() as u32).to_be_bytes(), (reply.len() as u32 - 2).to_be_bytes());
        let exchange = sha(&[b"pteron-root-pair-v1\n", &offer_size, &offer, &reply_size, &reply[2..]]);
        let digits = u64::from_be_bytes(exchange[..8].try_into().unwrap()) % 100_000_000;
        let digits = format!("{:04} {:04}", digits / 10_000, digits % 10_000);
        let signed = [b"pteron-root-paired-v1\n".as_slice(), &exchange].concat();
        let signature = self.approve.sign(&ring::rand::SystemRandom::new(), &signed).unwrap();
        Shown { exchange, digits, confirm: [&[1, 6], signature.as_ref()].concat() }
    }

    /// Whether the computer says that this pairing is stored.
    pub fn is_paired(&self, meeting: &mut Meeting, shown: &Shown) -> bool {
        let sealed = meeting.say(&[1, 7]);
        !sealed.is_empty() && self.open(3, &shown.exchange, &sealed).expect("can't be opened") == [1, 3]
    }

    /// Runs `pteron-sudo` as the account, from a place and with surroundings that must not matter.
    pub fn call(&self, words: &[&str]) -> Call<'_> {
        self.call_as(&self.account.name, words)
    }

    pub fn call_as(&self, account: &str, words: &[&str]) -> Call<'_> {
        let (uid, gid) = ids(account);
        let mut command = Command::new(SUDO);
        command.args(words).uid(uid).gid(gid).current_dir("/tmp").env_clear();
        command.envs([
            ("HOME", format!("/home/{account}").as_str()),
            ("PATH", "/tmp/evil:/usr/bin"),
            ("APT_CONFIG", "/tmp/evil.conf"),
            ("DPKG_FORCE", "all"),
            ("LISTEN_FDS", "1"),
            ("SUDO_USER", "root"),
            ("LD_LIBRARY_PATH", "/tmp/evil"),
            ("XDG_STATE_HOME", "/tmp/evil"),
        ]);
        command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        Call { phone: self, child: command.spawn().unwrap(), beacon: None, frames: Frames::default(), number: 0 }
    }

    /// Opens a sealed message as the app does: with what it knows itself.
    fn open(&self, kind: u8, about: &[u8], sealed: &[u8]) -> Option<Vec<u8>> {
        let mut info = b"pteron-root-seal-v1\n".to_vec();
        info.extend([1, kind, 1]);
        info.extend(self.id);
        info.extend(self.account.uid.to_be_bytes());
        info.extend((self.account.name.len() as u32).to_be_bytes());
        info.extend(self.account.name.as_bytes());
        let (front, rest) = sealed.split_at_checked(65)?;
        let from = OpModeR::<Kem>::Auth(Deserializable::from_bytes(&self.computer.0).ok()?);
        let front = Deserializable::from_bytes(front).ok()?;
        let padded = hpke::single_shot_open::<Aead, Kdf, Kem>(&from, &self.read, &front, &info, rest, about).ok()?;
        let count = u32::from_be_bytes(padded[..4].try_into().ok()?) as usize;
        Some(padded[4..4 + count].to_vec())
    }

    pub fn open_request(&self, question: &[u8; 16], sealed: &[u8]) -> Request {
        Asked::decode(&self.open(1, question, sealed).expect("can't be opened")).unwrap().request
    }

    pub fn sign(&self, request: &Request) -> [u8; 64] {
        let signed = [b"pteron-root-approve-v1\n".as_slice(), &request.identity().unwrap().0].concat();
        self.approve.sign(&ring::rand::SystemRandom::new(), &signed).unwrap().as_ref().try_into().unwrap()
    }

    pub fn approval(&self, request: &Request) -> Vec<u8> {
        FromPhone::Approve { about: request.identity().unwrap(), signature: self.sign(request) }.encode()
    }
}

/// Beacon's socket of this account.
fn listen(account: &str) -> UnixListener {
    let (uid, gid) = ids(account);
    let state = format!("/home/{account}/.local/state/rex-duo-helper");
    std::fs::create_dir_all(&state).unwrap();
    let path = format!("{state}/root.sock");
    let _ = std::fs::remove_file(&path);
    let beacon = UnixListener::bind(&path).unwrap();
    beacon.set_nonblocking(true).unwrap();
    for own in [&path, &state, &format!("/home/{account}/.local/state"), &format!("/home/{account}/.local")] {
        chown(own, Some(uid), Some(gid)).unwrap();
    }
    beacon
}

/// Beacon's end of a pairing.
pub struct Meeting {
    stream: UnixStream,
    frames: Frames,
}

/// What the phone has after Face ID.
pub struct Shown {
    exchange: [u8; 32],
    pub digits: String,
    pub confirm: Vec<u8>,
}

impl Meeting {
    pub fn say(&mut self, message: &[u8]) -> Vec<u8> {
        self.stream.write_all(&frame(3, message)).unwrap();
        let (kind, body) = hear(&mut self.stream, &mut self.frames).expect("no answer");
        assert_eq!(kind, 3);
        body
    }

    /// Beacon says that it can reach no phone.
    pub fn no_phone(mut self) {
        self.stream.write_all(&frame(2, &[])).unwrap();
    }
}

fn sha(parts: &[&[u8]]) -> [u8; 32] {
    ring::digest::digest(&ring::digest::SHA256, &parts.concat()).as_ref().try_into().unwrap()
}

/// The next frame. Nothing if the other end is gone.
fn hear(stream: &mut UnixStream, frames: &mut Frames) -> Option<(u8, Vec<u8>)> {
    let mut part = [0; 4096];
    loop {
        if let Some(found) = frames.take().unwrap() {
            return Some(found);
        }
        match stream.read(&mut part) {
            Ok(0) | Err(_) => return None,
            Ok(count) => frames.add(&part[..count]),
        }
    }
}

impl Call<'_> {
    /// Whether a request reaches Beacon. If so, Beacon says that the push is on its way.
    pub fn rings(&mut self) -> bool {
        if !self.reaches_beacon() {
            return false;
        }
        self.beacon.as_mut().unwrap().write_all(&frame(1, &[])).unwrap();
        true
    }

    pub fn reaches_beacon(&mut self) -> bool {
        let end = Instant::now() + Duration::from_secs(60);
        loop {
            // Looked at first, so that a call that ended can still have connected before.
            let ended = self.child.try_wait().unwrap().is_some();
            if let Ok((stream, _)) = self.phone.beacon.accept() {
                stream.set_nonblocking(false).unwrap();
                stream.set_read_timeout(Some(Duration::from_secs(60))).unwrap();
                self.beacon = Some(stream);
                let (kind, body) = self.hear().expect("no number");
                assert_eq!(kind, 1);
                self.number = u32::from_be_bytes(body.try_into().unwrap());
                return true;
            }
            if ended {
                return false;
            }
            assert!(Instant::now() < end, "nothing happened for a minute");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    pub fn beacon(&mut self) -> &mut UnixStream {
        self.beacon.as_mut().unwrap()
    }

    /// Beacon breaks off.
    pub fn hang_up(&mut self) {
        self.beacon = None;
    }

    fn hear(&mut self) -> Option<(u8, Vec<u8>)> {
        hear(self.beacon.as_mut()?, &mut self.frames)
    }

    pub fn send(&mut self, message: &[u8]) {
        let _ = self.beacon().write_all(&frame(3, message));
    }

    /// The answer to the last message, if there comes one.
    pub fn answer(&mut self) -> Option<Vec<u8>> {
        self.hear().map(|(kind, body)| {
            assert_eq!(kind, 3);
            body
        })
    }

    pub fn say(&mut self, message: &[u8]) -> Option<Vec<u8>> {
        self.send(message);
        self.answer()
    }

    /// The phone asks what waits, and checks that it is about its own computer and account.
    pub fn read(&mut self) -> Request {
        let question = random().unwrap();
        let sealed = self.say(&FromPhone::Ask(question).encode()).expect("no answer");
        let asked = Asked::decode(&self.phone.open(1, &question, &sealed).expect("can't be opened")).unwrap();
        assert!(asked.seconds <= 90);
        assert!(self.phone.open(1, &[0; 16], &sealed).is_none(), "opens for another question");
        assert_eq!((asked.request.computer, &asked.request.account), (self.phone.id, &self.phone.account));
        assert_eq!(asked.request.surroundings, 1);
        assert!(asked.request.program_version >= OLDEST, "too old for the app");
        asked.request
    }

    /// The word the phone gets for its approval. Nothing for an empty answer.
    pub fn word(&mut self, request: &Request) -> Option<Word> {
        let start = Instant::now();
        let sealed = self.answer().filter(|sealed| !sealed.is_empty())?;
        assert!(start.elapsed() < BEACON, "Beacon had given up by then: {:?}", start.elapsed());
        Some(Word::decode(&self.phone.open(2, &request.identity().unwrap().0, &sealed).expect("can't be opened")).unwrap())
    }

    /// Reads, signs, and lets the command run to its end.
    pub fn approve(mut self) -> End {
        self.start();
        self.end()
    }

    pub fn start(&mut self) -> Request {
        let request = self.read();
        self.send(&self.phone.approval(&request));
        assert_eq!(self.word(&request), Some(Word::Started));
        request
    }

    pub fn end(self) -> End {
        let done = self.child.wait_with_output().unwrap();
        let text = |bytes: &[u8]| String::from_utf8_lossy(bytes).into_owned();
        End { code: done.status.code().unwrap_or(-1), out: text(&done.stdout), err: text(&done.stderr) }
    }
}
