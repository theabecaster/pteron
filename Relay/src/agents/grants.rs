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
//! A grant is a part of the phone's registration (`Device::grant`) and goes with it. It names what
//! it allows, so that a later feature is one more name and not another way to ask. Codes, seals,
//! keys and signatures are never logged.

use crate::setup::{is_nonce, unhex};
use crate::util::{base64_decode, Json};
use ring::hmac;
use ring::signature::{UnparsedPublicKey, ED25519};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::Path;

/// The agent's last answer (`last_answer`).
pub const ANSWERS: &str = "answers";
/// What an agent waits with, and answering it (`choices`, `choice_answer`).
pub const CHOICES: &str = "choices";
/// An entry of Beacon's in the settings of the agents that need one for that (hooks.rs). It goes
/// with `CHOICES` only.
pub const HOOKS: &str = "hooks";
/// Everything a grant can allow.
pub const NAMES: [&str; 3] = [ANSWERS, CHOICES, HOOKS];

const SEAL_DOMAIN: &str = "rexduo-agents-allow-v1";
const ANSWER_DOMAIN: &str = "rexduo-agents-answer-v1";
const CHOICES_DOMAIN: &str = "rexduo-agents-choices-v1";
const CHOICE_ANSWER_DOMAIN: &str = "rexduo-agents-choice-answer-v1";
const CODE_FILE: &str = "agents_code.json";
/// What the file says that its code is for.
const CODE_FOR: &str = "allow-agents";
/// How long a code can be used, in seconds.
pub const CODE_LIFETIME: f64 = 600.0;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Grant {
    /// The public half of the phone's key, base64.
    pub key: String,
    pub allows: Vec<String>,
    /// When it began to count (`platform::since_boot`): only a turn that began after it is this
    /// phone's to read. In memory only; one out of the file counts from when it was read.
    #[serde(skip, default = "crate::platform::since_boot")]
    pub since: f64,
}

impl Grant {
    /// One that counts from now.
    pub fn new(key: &str, allows: Vec<String>) -> Grant {
        Grant { key: key.into(), allows, since: crate::platform::since_boot() }
    }

    /// Whether the phone's key made `signature` over `message`.
    pub fn signed(&self, message: &str, signature: &str) -> bool {
        let Some((key, signature)) = base64_decode(&self.key).zip(base64_decode(signature)) else { return false };
        UnparsedPublicKey::new(&ED25519, key).verify(message.as_bytes(), &signature).is_ok()
    }
}

/// The two ends of a request, as the Rex server names them.
#[derive(Clone, Copy)]
pub struct Ends<'a> {
    pub helper: &'a str,
    pub requester: &'a str,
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

/// Which open requests a phone asks for.
#[derive(Clone, Debug, PartialEq)]
pub enum Which {
    /// Those of a pane, after its session.
    Pane(String, String),
    One(String),
}

/// What the signature of `choices` covers.
pub fn choices_message(which: &Which, ends: Ends) -> Option<String> {
    match which {
        Which::Pane(session, block) => lines(&[CHOICES_DOMAIN, ends.helper, ends.requester, &format!("pane:{session}"), block]),
        Which::One(id) => lines(&[CHOICES_DOMAIN, ends.helper, ends.requester, &format!("ask:{id}")]),
    }
}

/// What the signature of `choice_answer` covers: `answer` by its SHA-256.
pub fn choice_answer_message(id: &str, action: &str, answer: &str, ends: Ends) -> Option<String> {
    lines(&[CHOICE_ANSWER_DOMAIN, ends.helper, ends.requester, id, action, &crate::util::sha256_hex(answer.as_bytes())])
}

/// A public key as a phone sends it: base64 of 32 bytes.
pub fn is_key(key: &str) -> bool {
    key.len() <= 44 && base64_decode(key).is_some_and(|k| k.len() == 32) && !key.chars().any(char::is_whitespace)
}

/// Keeps `code`, made at `now` (`platform::since_boot`), in the place of an earlier one.
pub fn store_code(state_dir: &Path, code: &str, now: f64) -> Result<(), String> {
    if !is_nonce(code) {
        return Err("the code is not 64 lowercase hex digits".into());
    }
    crate::setup::keep(state_dir, CODE_FILE, &json!({"for": CODE_FOR, "code": code, "made": now}))
}

/// The code kept at `now`, for a Beacon that `started` then, with its lock. One past its time or
/// from before that start is removed. It blocks.
fn held(state_dir: &Path, started: f64, now: f64) -> Option<(std::fs::File, String)> {
    crate::setup::held(state_dir, CODE_FILE, |data| {
        let kept: Value = serde_json::from_slice(data).ok()?;
        let made = kept.get("made")?.as_f64()?;
        let good = kept.str("for") == Some(CODE_FOR) && made > started && (0.0..CODE_LIFETIME).contains(&(now - made));
        kept.str("code").filter(|c| good && is_nonce(c)).map(String::from)
    })
}

/// Whether `seal` was made with the code kept here, over `message`. The code is used up then:
/// one that can't be removed is not taken. It blocks.
pub fn unseal(state_dir: &Path, message: &str, seal: &str, started: f64, now: f64) -> bool {
    let Some((_lock, code)) = held(state_dir, started, now) else { return false };
    let Some((code, seal)) = unhex(&code).zip(base64_decode(seal)) else { return false };
    hmac::verify(&hmac::Key::new(hmac::HMAC_SHA256, &code), message.as_bytes(), &seal).is_ok() && std::fs::remove_file(state_dir.join(CODE_FILE)).is_ok()
}

/// Removes a code that is no good any more. It blocks.
pub fn sweep(state_dir: &Path, started: f64, now: f64) {
    let _ = held(state_dir, started, now);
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

        /// The one whose private key the app keeps as `raw`.
        pub fn kept(raw: &[u8]) -> Phone {
            Phone(Ed25519KeyPair::from_seed_unchecked(raw).unwrap())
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
    use std::path::PathBuf;

    const ENDS: Ends = Ends { helper: "client:helper", requester: "client:phone" };

    fn temp(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("grants-{tag}-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn is_empty(dir: &Path) -> bool {
        !dir.join(CODE_FILE).exists()
    }

    #[test]
    fn a_code_is_used_once_and_only_for_what_it_sealed() {
        let dir = temp("code");
        let allows = vec![ANSWERS.to_string()];
        let message = seal_message(&allows, &Phone::new(1).key(), "a1b2c3d4", ENDS).unwrap();
        assert_eq!(message, format!("rexduo-agents-allow-v1\nanswers\n{}\na1b2c3d4\nclient:helper\nclient:phone", Phone::new(1).key()));
        // Beacon started at second 50, and the code is made at 100.
        let opens = |seal: &str, now: f64| unseal(&dir, &message, seal, 50.0, now);
        let good = seal(CODE, &message);
        assert!(!opens(&good, 100.0), "no code was given here");
        store_code(&dir, CODE, 100.0).unwrap();
        let other = seal_message(&allows, &Phone::new(2).key(), "a1b2c3d4", ENDS).unwrap();
        for bad in [seal(CODE, &other), seal(&CODE.replace('0', "1"), &message), String::new(), "?".into()] {
            assert!(!opens(&bad, 101.0), "{bad}");
        }
        assert!(opens(&good, 99.0 + CODE_LIFETIME));
        assert!(!opens(&good, 99.5 + CODE_LIFETIME) && is_empty(&dir), "it is used up");
        // Past its time, from before Beacon's start, or from before the computer's: it is gone,
        // asked for or not.
        for (started, now) in [(50.0, 100.0 + CODE_LIFETIME), (100.0, 101.0), (120.0, 121.0), (5.0, 20.0)] {
            store_code(&dir, CODE, 100.0).unwrap();
            assert!(!unseal(&dir, &message, &good, started, now));
            assert!(is_empty(&dir), "{started} {now}");
            store_code(&dir, CODE, 100.0).unwrap();
            sweep(&dir, started, now);
            assert!(is_empty(&dir), "{started} {now}");
        }
        // A code that is for something else.
        crate::setup::keep(&dir, CODE_FILE, &json!({"for": "install", "code": CODE, "made": 100.0})).unwrap();
        assert!(!opens(&good, 101.0) && is_empty(&dir));
        assert!(store_code(&dir, "short", 100.0).is_err_and(|e| !e.contains("short")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_new_code_is_not_removed_in_the_place_of_an_old_one() {
        let dir = temp("replaced");
        store_code(&dir, CODE, 100.0).unwrap();
        let lock = crate::setup::lock(&dir).unwrap();
        let sweeps = std::thread::spawn({
            let dir = dir.clone();
            move || sweep(&dir, 50.0, 100.0 + CODE_LIFETIME)
        });
        std::thread::sleep(std::time::Duration::from_millis(200));
        assert!(!is_empty(&dir), "it waits for whoever has the lock");
        let new = json!({"for": CODE_FOR, "code": CODE, "made": 99.0 + CODE_LIFETIME});
        crate::platform::write_private(&dir.join(CODE_FILE), new.to_string().as_bytes()).unwrap();
        drop(lock);
        sweeps.join().unwrap();
        assert!(!is_empty(&dir));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn what_is_no_private_file_is_no_code_and_keeps_nobody_waiting() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let dir = temp("odd");
        let kept = dir.join(CODE_FILE);
        store_code(&dir, CODE, 100.0).unwrap();
        let elsewhere = dir.join("elsewhere");
        std::fs::rename(&kept, &elsewhere).unwrap();
        let odd: [&dyn Fn(); 4] = [
            &|| assert!(std::process::Command::new("mkfifo").args(["-m", "600"]).arg(&kept).status().unwrap().success()),
            &|| crate::platform::write_private(&kept, &[std::fs::read(&elsewhere).unwrap(), vec![b' '; 1 << 20]].concat()).unwrap(),
            &|| symlink(&elsewhere, &kept).unwrap(),
            &|| {
                std::fs::copy(&elsewhere, &kept).unwrap();
                std::fs::set_permissions(&kept, std::fs::Permissions::from_mode(0o644)).unwrap();
            },
        ];
        for (n, make) in odd.iter().enumerate() {
            make();
            let (done, waits) = std::sync::mpsc::channel();
            let dir = dir.clone();
            std::thread::spawn(move || done.send(held(&dir, 50.0, 101.0).is_some()));
            assert_eq!(waits.recv_timeout(std::time::Duration::from_secs(10)), Ok(false), "{n}");
            assert!(std::fs::symlink_metadata(&kept).is_err(), "{n}: it is gone");
        }
        std::fs::rename(&elsewhere, &kept).unwrap();
        assert!(held(&dir, 50.0, 101.0).is_some_and(|(_, code)| code == CODE));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_grant_answers_to_its_own_key() {
        let (mine, thief) = (Phone::new(1), Phone::new(2));
        let grant = Grant::new(&mine.key(), vec![ANSWERS.into()]);
        assert!(grant.signed("m", &mine.sign("m")));
        assert!(!grant.signed("m", &thief.sign("m")) && !grant.signed("n", &mine.sign("m")) && !grant.signed("m", ""));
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
