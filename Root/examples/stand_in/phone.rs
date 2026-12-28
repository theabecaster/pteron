//! The phone and Beacon. The phone's side is written from `08-wire.md` and doesn't use what the
//! root program seals with.

use hpke::{Deserializable, Kem as _, OpModeR, Serializable};
use pteron_root::format::{Account, Asked, Request, Word};
use pteron_root::frame::{frame, Frames};
use pteron_root::pairing::{random, PublicKey};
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
    /// A new phone, paired with this computer for `account`, as `pteron-root pair` will do it.
    pub fn pair(account: &str) -> Phone {
        let system = ring::rand::SystemRandom::new();
        let made = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &system).unwrap();
        let approve = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, made.as_ref(), &system).unwrap();
        let (read, read_public) = Kem::gen_keypair();
        let key = ComputerKey::generate();
        let (computer, (uid, gid)) = (key.public(), ids(account));
        let pairing = Pairing {
            random: random().unwrap(),
            computer: random().unwrap(),
            key,
            account: Account { uid, name: account.into() },
            group: group().into(),
            approve_key: PublicKey(approve.public_key().as_ref().try_into().unwrap()),
            read_key: PublicKey(read_public.to_bytes().into()),
        };
        let folder = std::path::Path::new(PAIRING).parent().unwrap();
        let _ = std::fs::DirBuilder::new().mode(0o700).create(folder);
        let new = folder.join("new");
        let _ = std::fs::remove_file(&new);
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&new).unwrap();
        file.write_all(&pairing.encode()).unwrap();
        std::fs::rename(&new, PAIRING).unwrap();

        let state = format!("/home/{account}/.local/state/rex-duo-helper");
        std::fs::create_dir_all(&state).unwrap();
        let path = format!("{state}/root.sock");
        let _ = std::fs::remove_file(&path);
        let beacon = UnixListener::bind(&path).unwrap();
        beacon.set_nonblocking(true).unwrap();
        for own in [&path, &state, &format!("/home/{account}/.local/state"), &format!("/home/{account}/.local")] {
            chown(own, Some(uid), Some(gid)).unwrap();
        }
        Phone { approve, read, computer, id: pairing.computer, account: pairing.account, beacon }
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
        let stream = self.beacon.as_mut()?;
        let mut part = [0; 4096];
        loop {
            if let Some(found) = self.frames.take().unwrap() {
                return Some(found);
            }
            match stream.read(&mut part) {
                Ok(0) | Err(_) => return None,
                Ok(count) => self.frames.add(&part[..count]),
            }
        }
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
        asked.request
    }

    /// The word the phone gets for its approval. Nothing for an empty answer.
    pub fn word(&mut self, request: &Request) -> Option<Word> {
        let sealed = self.answer().filter(|sealed| !sealed.is_empty())?;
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
