//! Which phones may ask about this computer's agent sessions. Someone at the computer allows a
//! phone, once: any program that reaches Rex can call Beacon's actions, and an iPhone's name and
//! id are its own word, so neither is enough to be given what an agent wrote.
//!
//! 1. The app makes a code, 32 random bytes as 64 hex digits, and has `rex-duo-helper
//!    allow-agents` run in a pane of the computer, which keeps the code in the state folder for
//!    `CODE_LIFETIME` (`store_code`). It travels as the setup code does (setup.rs): in a private
//!    file, or on Windows typed with nothing shown.
//! 2. The app makes an ed25519 key that stays on the phone, and sends its public half with a seal
//!    only the holder of the code can make (`seal_message`). The code then has done its work.
//! 3. Every later request is signed with that key (`answer_message`). The Rex server's own ids of
//!    both clients are in what is signed, so another client can't use a request it saw.
//!
//! A grant lasts as long as the phone's registration by the same person. It names what it allows,
//! so that a later feature is one more name and not another way to ask. Taking one away is done
//! once it is on disk: until then it is tried again, and no phone is told so or registered.
//! Codes, seals, keys and signatures are never logged.

use super::Clock;
use crate::devices::{read_json, try_write_json, Device};
use crate::setup::{is_nonce, unhex};
use crate::util::{base64_decode, now_iso, Json};
use ring::hmac;
use ring::signature::{UnparsedPublicKey, ED25519};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// The agent's last answer (`last_answer`).
pub const ANSWERS: &str = "answers";
/// Everything a grant can allow.
pub const NAMES: [&str; 1] = [ANSWERS];

const SEAL_DOMAIN: &str = "rexduo-agents-allow-v1";
const ANSWER_DOMAIN: &str = "rexduo-agents-answer-v1";
const FILE: &str = "agents.json";
const CODE_FILE: &str = "agents_code.json";
/// The most bytes such a file has.
const CODE_FILE_LIMIT: u64 = 4096;
/// How long a code can be used, in seconds.
pub const CODE_LIFETIME: f64 = 600.0;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Grant {
    device_id: String,
    /// Who had registered the phone.
    owner: String,
    /// The public half of the phone's key, base64.
    key: String,
    allows: Vec<String>,
    allowed_at: String,
}

/// The two ends of a request, as the Rex server names them.
#[derive(Clone, Copy)]
pub struct Ends<'a> {
    pub helper: &'a str,
    pub requester: &'a str,
}

#[derive(Default)]
pub struct Grants {
    /// None: kept in memory only (a dry run).
    path: Option<PathBuf>,
    grants: Vec<Grant>,
    /// The file may still have what is not in `grants`.
    unsaved: bool,
}

impl Grants {
    pub fn load(state_dir: Option<&Path>) -> Grants {
        let path = state_dir.map(|d| d.join(FILE));
        Grants { grants: path.as_deref().map(read_json).unwrap_or_default(), path, unsaved: false }
    }

    fn save(&mut self) -> Result<(), String> {
        let saved = self.path.as_ref().map_or(Ok(()), |path| try_write_json(path, &self.grants));
        self.unsaved = saved.is_err();
        saved
    }

    /// Drops the grants that `keep` says no to, and those that could not be taken off the disk
    /// before. An error when they are not off it now.
    fn retain(&mut self, keep: impl Fn(&Grant) -> bool) -> Result<(), String> {
        let before = self.grants.len();
        self.grants.retain(keep);
        if self.unsaved || self.grants.len() != before { self.save() } else { Ok(()) }
    }

    /// Drops the grant of every phone that is not registered by the same person any more. An
    /// error while the disk still has one that was dropped.
    pub fn keep(&mut self, devices: &[Device]) -> Result<(), String> {
        self.retain(|g| devices.iter().any(|d| (&d.device_id, &d.owner) == (&g.device_id, &g.owner)))
    }

    /// Whether any phone is allowed `what`.
    pub fn any(&self, what: &str) -> bool {
        self.grants.iter().any(|g| g.allows.iter().any(|a| a == what))
    }

    /// What this phone, registered by `owner`, is allowed.
    pub fn allowed(&self, device_id: &str, owner: &str) -> Vec<String> {
        self.find(device_id, owner).map(|g| g.allows.clone()).unwrap_or_default()
    }

    fn find(&self, device_id: &str, owner: &str) -> Option<&Grant> {
        self.grants.iter().find(|g| g.device_id == device_id && g.owner == owner)
    }

    /// Notes a grant, in the place of the phone's last one.
    pub fn add(&mut self, device_id: &str, owner: &str, key: &str, allows: &[String]) -> Result<(), String> {
        let before = self.grants.clone();
        self.grants.retain(|g| g.device_id != device_id);
        self.grants.push(Grant { device_id: device_id.into(), owner: owner.into(), key: key.into(), allows: allows.to_vec(), allowed_at: now_iso() });
        self.save().inspect_err(|_| self.grants = before)
    }

    /// Takes the phone's grant away. An error while the disk still has it.
    pub fn revoke(&mut self, device_id: &str, owner: &str) -> Result<(), String> {
        self.retain(|g| g.device_id != device_id || g.owner != owner)
    }

    /// The key of the phone's grant when it allows `what` and made `signature` over `message`.
    pub fn check(&self, device_id: &str, owner: &str, what: &str, message: &str, signature: &str) -> Option<String> {
        let grant = self.find(device_id, owner).filter(|g| g.allows.iter().any(|a| a == what))?;
        let (key, signature) = (base64_decode(&grant.key)?, base64_decode(signature)?);
        UnparsedPublicKey::new(&ED25519, key).verify(message.as_bytes(), &signature).ok()?;
        Some(grant.key.clone())
    }

    /// Whether the phone's grant is still the one with `key`, and allows `what`.
    pub fn stands(&self, device_id: &str, owner: &str, what: &str, key: &str) -> bool {
        self.find(device_id, owner).is_some_and(|g| g.key == key && g.allows.iter().any(|a| a == what))
    }
}

/// Lines joined by `\n` with none at the end. None when one of them could be read as two.
fn lines(parts: &[&str]) -> Option<String> {
    let plain = parts.iter().all(|p| !p.is_empty() && p.len() <= 500 && !p.chars().any(char::is_control));
    plain.then(|| parts.join("\n"))
}

/// What the seal of `allow_agents` covers. `allows` is in the order it was sent.
pub fn seal_message(allows: &[String], key: &str, device_id: &str, ends: Ends) -> Option<String> {
    lines(&[SEAL_DOMAIN, &allows.join(","), key, device_id, ends.helper, ends.requester])
}

/// What the signature of `last_answer` covers. The root record's id is empty and has the word
/// `root` here: no other id is taken for it, since each comes after `id:`.
pub fn answer_message(ask: &super::Ask, ends: Ends) -> Option<String> {
    let record = if ask.record.is_empty() { "root".to_string() } else { format!("id:{}", ask.record) };
    lines(&[ANSWER_DOMAIN, ends.helper, ends.requester, &ask.session, &ask.block, &record, &ask.at])
}

/// A public key as a phone sends it: base64 of 32 bytes.
pub fn is_key(key: &str) -> bool {
    key.len() <= 44 && base64_decode(key).is_some_and(|k| k.len() == 32) && !key.chars().any(char::is_whitespace)
}

/// Keeps `code`, given at `now`, in the state folder, in the place of an earlier one.
pub fn store_code(state_dir: &Path, code: &str, now: Clock) -> Result<(), String> {
    if !is_nonce(code) {
        return Err("the code is not 64 lowercase hex digits".into());
    }
    let kept = json!({"code": code, "given": now});
    crate::platform::create_state_dir(state_dir)
        .and_then(|()| crate::platform::write_private(&state_dir.join(CODE_FILE), kept.to_string().as_bytes()))
        .map_err(|e| format!("could not keep the code: {e}"))
}

/// The code kept at `now`. One past its time, one from before the clock was set, or a file that
/// is none, is removed. It blocks.
fn code(state_dir: &Path, now: Clock) -> Option<String> {
    let path = state_dir.join(CODE_FILE);
    std::fs::symlink_metadata(&path).ok()?;
    let kept = crate::platform::read_private(&path, CODE_FILE_LIMIT).and_then(|data| serde_json::from_slice::<Value>(&data).ok());
    let fresh = |k: &Value| k.get("given").and_then(|g| Clock::deserialize(g).ok()).and_then(|g| now.since(&g)).is_some_and(|age| age < CODE_LIFETIME);
    let code = kept.filter(fresh).and_then(|k| k.str("code").filter(|c| is_nonce(c)).map(String::from));
    if code.is_none() {
        forget_code(state_dir);
    }
    code
}

/// Whether `seal` was made with the code kept here, over `message`. The code is used up then:
/// one that can't be removed is not taken. It blocks.
pub fn unseal(state_dir: &Path, message: &str, seal: &str, now: Clock) -> bool {
    let Some((code, seal)) = code(state_dir, now).and_then(|c| unhex(&c)).zip(base64_decode(seal)) else { return false };
    hmac::verify(&hmac::Key::new(hmac::HMAC_SHA256, &code), message.as_bytes(), &seal).is_ok() && std::fs::remove_file(state_dir.join(CODE_FILE)).is_ok()
}

/// Removes a code past its time. It blocks.
pub fn sweep(state_dir: &Path, now: Clock) {
    let _ = code(state_dir, now);
}

/// Removes any code: one lasts no longer than the Beacon it was given to.
pub fn forget_code(state_dir: &Path) {
    let _ = std::fs::remove_file(state_dir.join(CODE_FILE));
}

#[cfg(test)]
pub mod testing {
    use super::*;
    use crate::util::base64;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    pub const CODE: &str = "0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0";

    /// A phone's key, as the app keeps one.
    pub struct Phone(Ed25519KeyPair);

    impl Phone {
        pub fn new(seed: u8) -> Phone {
            Phone(Ed25519KeyPair::from_seed_unchecked(&[seed; 32]).unwrap())
        }

        pub fn key(&self) -> String {
            base64(self.0.public_key().as_ref())
        }

        pub fn sign(&self, message: &str) -> String {
            base64(self.0.sign(message.as_bytes()).as_ref())
        }
    }

    pub fn seal(code: &str, message: &str) -> String {
        base64(hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, &unhex(code).unwrap()), message.as_bytes()).as_ref())
    }
}

#[cfg(test)]
mod tests {
    use super::testing::*;
    use super::*;

    const ENDS: Ends = Ends { helper: "client:helper", requester: "client:phone" };

    fn temp(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("grants-{tag}-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn phone(id: &str, owner: &str) -> Device {
        Device::new(id, "https://push.example.com", "s", "sandbox", owner)
    }

    #[test]
    fn a_code_is_used_once_and_only_for_what_it_sealed() {
        let dir = temp("code");
        let allows = vec![ANSWERS.to_string()];
        let message = seal_message(&allows, &Phone::new(1).key(), "a1b2c3d4", ENDS).unwrap();
        assert_eq!(message, format!("rexduo-agents-allow-v1\nanswers\n{}\na1b2c3d4\nclient:helper\nclient:phone", Phone::new(1).key()));
        let at = |s: f64| Clock { wall: 1_000_000.0 + s, boot: 50.0 + s };
        assert!(!unseal(&dir, &message, &seal(CODE, &message), at(0.0)), "no code was given here");
        store_code(&dir, CODE, at(0.0)).unwrap();
        let other = seal_message(&allows, &Phone::new(2).key(), "a1b2c3d4", ENDS).unwrap();
        for bad in [seal(CODE, &other), seal(&CODE.replace('0', "1"), &message), String::new(), "?".into()] {
            assert!(!unseal(&dir, &message, &bad, at(1.0)), "{bad}");
        }
        assert!(unseal(&dir, &message, &seal(CODE, &message), at(CODE_LIFETIME - 1.0)));
        assert!(!unseal(&dir, &message, &seal(CODE, &message), at(CODE_LIFETIME - 0.5)), "it is used up");
        assert!(std::fs::read_dir(&dir).unwrap().next().is_none());
        // Past its time it is gone, asked for or not, however the clock was set meanwhile, and so
        // is one from before the clock was set or the computer started again.
        let set = |s: f64, by: f64| Clock { wall: at(s).wall + by, ..at(s) };
        for now in [at(CODE_LIFETIME), set(CODE_LIFETIME + 60.0, -120.0), set(5.0, -4.0), set(5.0, 60.0), Clock { boot: 3.0, ..at(1.0) }] {
            store_code(&dir, CODE, at(0.0)).unwrap();
            sweep(&dir, now);
            assert!(std::fs::read_dir(&dir).unwrap().next().is_none(), "{now:?}");
        }
        store_code(&dir, CODE, at(0.0)).unwrap();
        sweep(&dir, set(5.0, 1.0));
        assert!(dir.join(CODE_FILE).exists(), "a clock that is a little off");
        assert!(store_code(&dir, "short", at(0.0)).is_err_and(|e| !e.contains("short")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn what_is_no_private_file_is_no_code_and_keeps_nobody_waiting() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let dir = temp("odd");
        let (kept, now) = (dir.join(CODE_FILE), Clock::now());
        store_code(&dir, CODE, now).unwrap();
        let good = std::fs::read(&kept).unwrap();
        let elsewhere = dir.join("elsewhere");
        let odd: [&dyn Fn(); 4] = [
            &|| assert!(std::process::Command::new("mkfifo").args(["-m", "600"]).arg(&kept).status().unwrap().success()),
            &|| std::fs::write(&kept, [good.clone(), vec![b' '; CODE_FILE_LIMIT as usize]].concat()).unwrap(),
            &|| symlink(&elsewhere, &kept).unwrap(),
            &|| {
                std::fs::write(&kept, &good).unwrap();
                std::fs::set_permissions(&kept, std::fs::Permissions::from_mode(0o644)).unwrap();
            },
        ];
        std::fs::rename(&kept, &elsewhere).unwrap();
        for (n, make) in odd.iter().enumerate() {
            make();
            if n == 1 {
                std::fs::set_permissions(&kept, std::fs::Permissions::from_mode(0o600)).unwrap();
            }
            let (done, waits) = std::sync::mpsc::channel();
            let dir = dir.clone();
            std::thread::spawn(move || done.send(code(&dir, now)));
            assert_eq!(waits.recv_timeout(std::time::Duration::from_secs(10)), Ok(None), "{n}");
            assert!(std::fs::symlink_metadata(&kept).is_err(), "{n}: it is gone");
        }
        assert!(elsewhere.exists());
        std::fs::rename(&elsewhere, &kept).unwrap();
        assert_eq!(code(&dir, now).as_deref(), Some(CODE));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_grant_answers_to_its_own_key_and_to_no_other_word() {
        let dir = temp("grant");
        let (mine, thief) = (Phone::new(1), Phone::new(2));
        let mut grants = Grants::load(Some(&dir));
        assert!(!dir.join(FILE).exists(), "nothing is written before someone allows it");
        grants.add("a1b2c3d4", "tailscale:1", &mine.key(), &[ANSWERS.into()]).unwrap();
        let grants = Grants::load(Some(&dir));
        let check = |id: &str, owner: &str, what: &str, message: &str, signature: String| grants.check(id, owner, what, message, &signature).is_some();
        assert!(check("a1b2c3d4", "tailscale:1", ANSWERS, "m", mine.sign("m")));
        assert!(!check("a1b2c3d4", "tailscale:1", ANSWERS, "m", thief.sign("m")), "the same account and id with another key");
        assert!(!check("a1b2c3d4", "tailscale:1", ANSWERS, "n", mine.sign("m")));
        assert!(!check("a1b2c3d4", "tailscale:1", "choices", "m", mine.sign("m")));
        assert!(!check("a1b2c3d4", "tailscale:2", ANSWERS, "m", mine.sign("m")));
        assert!(!check("ffff0000", "tailscale:1", ANSWERS, "m", mine.sign("m")));
        assert!(!check("a1b2c3d4", "tailscale:1", ANSWERS, "m", "".into()));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_grant_goes_with_the_registration() {
        let dir = temp("gone");
        let key = Phone::new(1).key();
        let mut grants = Grants::load(Some(&dir));
        let allow = |g: &mut Grants| g.add("a1b2c3d4", "tailscale:1", &key, &[ANSWERS.into()]).unwrap();
        allow(&mut grants);
        grants.keep(&[phone("a1b2c3d4", "tailscale:1")]).unwrap();
        assert!(grants.stands("a1b2c3d4", "tailscale:1", ANSWERS, &key) && !grants.stands("a1b2c3d4", "tailscale:1", ANSWERS, "another"));
        // The same phone, registered by someone else.
        grants.keep(&[phone("a1b2c3d4", "tailscale:2")]).unwrap();
        assert!(grants.allowed("a1b2c3d4", "tailscale:1").is_empty() && Grants::load(Some(&dir)).grants.is_empty());
        allow(&mut grants);
        grants.revoke("a1b2c3d4", "tailscale:2").unwrap();
        assert_eq!(grants.allowed("a1b2c3d4", "tailscale:1"), [ANSWERS]);
        grants.revoke("a1b2c3d4", "tailscale:1").unwrap();
        assert!(Grants::load(Some(&dir)).grants.is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// What is on disk can't be written while a folder has the name of the temporary file.
    #[test]
    fn a_removal_is_done_once_it_is_on_disk() {
        let dir = temp("removal");
        let key = Phone::new(1).key();
        let shut = dir.join(FILE).with_extension("json.tmp");
        let on_disk = || Grants::load(Some(&dir)).any(ANSWERS);
        let mut grants = Grants::load(Some(&dir));
        let mine = [phone("a1b2c3d4", "tailscale:1")];
        let removals: [&dyn Fn(&mut Grants) -> Result<(), String>; 2] = [&|g| g.revoke("a1b2c3d4", "tailscale:1"), &|g| g.keep(&[])];
        for remove in removals {
            for retry in removals {
                grants.add("a1b2c3d4", "tailscale:1", &key, &[ANSWERS.into()]).unwrap();
                std::fs::create_dir_all(shut.join("in the way")).unwrap();
                assert!(remove(&mut grants).is_err() && remove(&mut grants).is_err(), "asked again, it is still not done");
                assert!(!grants.any(ANSWERS) && on_disk(), "but nobody is served");
                assert!(grants.keep(&mine).is_err(), "nor is the phone's next registration");
                assert!(grants.add("a1b2c3d4", "tailscale:1", &key, &[ANSWERS.into()]).is_err() && !grants.any(ANSWERS));
                std::fs::remove_dir_all(&shut).unwrap();
                retry(&mut grants).unwrap();
                assert!(!on_disk());
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn what_is_signed_can_be_read_in_one_way_only() {
        let ask = |session: &str, record: &str| super::super::Ask { session: session.into(), block: "block:1".into(), record: record.into(), at: "2026-12-26T10:00:00Z".into() };
        let said = |session: &str, record: &str| answer_message(&ask(session, record), ENDS);
        assert_eq!(said("session:1", "").unwrap(), "rexduo-agents-answer-v1\nclient:helper\nclient:phone\nsession:1\nblock:1\nroot\n2026-12-26T10:00:00Z");
        assert_eq!(said("session:1", "root").unwrap().lines().nth(5), Some("id:root"));
        assert!(said("session:1\nblock:2", "").is_none() && said("", "").is_none() && said(&"s".repeat(501), "").is_none());
        assert!(is_key(&Phone::new(1).key()));
        assert!(!is_key("") && !is_key("AAAA") && !is_key(&format!("{}\n", Phone::new(1).key())));
    }
}
