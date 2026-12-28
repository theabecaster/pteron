//! Sealing against RFC 9180's own vectors and against CryptoKit.

use super::app::{Read, Write};
use super::*;
use crate::approve::{approve, signed_bytes};
use crate::format::{Asked, Bad, Reader, Word};
use crate::pairing::{Exchange, Offer, Reply};
use crate::phone::FromPhone;
use crate::seal::{self, info, pad, Aead, ComputerKey, Kdf, Kem, Kind, BLOCK, MAX_SEALED};
use hpke::{Deserializable, Kem as _, OpModeR, OpModeS, Serializable};
use serde_json::{Map, Value};

/// The phone's side of `seal`: what the app does with CryptoKit.
fn open(phone: &[u8], computer: &PublicKey, info: &[u8], about: &[u8], sealed: &[u8]) -> Result<Vec<u8>, Bad> {
    let (front, rest) = sealed.split_at_checked(65).ok_or(Bad::Length)?;
    let from = OpModeR::<Kem>::Auth(Deserializable::from_bytes(&computer.0).unwrap());
    let key = Deserializable::from_bytes(phone).unwrap();
    let front = Deserializable::from_bytes(front).map_err(|_| Bad::Seal)?;
    let padded = hpke::single_shot_open::<Aead, Kdf, Kem>(&from, &key, &front, info, rest, about).map_err(|_| Bad::Seal)?;
    unpad(&padded).map(<[u8]>::to_vec)
}

/// The message without its padding. Anything `pad` would not have written is refused.
fn unpad(padded: &[u8]) -> Result<&[u8], Bad> {
    let mut r = Reader(padded);
    let message = r.bytes()?;
    if padded.len() != (message.len() + 4).next_multiple_of(BLOCK) || r.0.iter().any(|&b| b != 0) {
        return Err(Bad::Length);
    }
    Ok(message)
}

struct Fixed(Vec<u8>);

impl hpke::rand_core::TryRng for Fixed {
    type Error = std::convert::Infallible;
    fn try_next_u32(&mut self) -> Result<u32, Self::Error> {
        unreachable!()
    }
    fn try_next_u64(&mut self) -> Result<u64, Self::Error> {
        unreachable!()
    }
    fn try_fill_bytes(&mut self, to: &mut [u8]) -> Result<(), Self::Error> {
        to.copy_from_slice(&self.0);
        Ok(())
    }
}
impl hpke::rand_core::TryCryptoRng for Fixed {}

/// `fixtures/rfc9180.json`: the case for this suite in Auth mode, from the RFC's machine-readable
/// vectors (github.com/cfrg/draft-irtf-cfrg-hpke, test-vectors.json), the first four messages.
#[test]
fn the_vectors_of_rfc_9180_pass_in_both_directions() {
    let v: Value = serde_json::from_str(include_str!("../../fixtures/rfc9180.json")).unwrap();
    let get = |v: &Value, name: &str| unhex(v[name].as_str().unwrap());
    assert_eq!((&v["mode"], &v["kem_id"], &v["kdf_id"], &v["aead_id"]), (&2.into(), &16.into(), &1.into(), &2.into()));
    let (computer, computer_public) = Kem::derive_keypair(&get(&v, "ikmS"));
    let (phone, phone_public) = Kem::derive_keypair(&get(&v, "ikmR"));
    assert_eq!(computer.to_bytes().to_vec(), get(&v, "skSm"));
    assert_eq!(computer_public.to_bytes().to_vec(), get(&v, "pkSm"));
    assert_eq!(phone.to_bytes().to_vec(), get(&v, "skRm"));
    assert_eq!(phone_public.to_bytes().to_vec(), get(&v, "pkRm"));

    let me = OpModeS::Auth((computer, computer_public.clone()));
    let mut random = Fixed(get(&v, "ikmE"));
    let (front, mut out) = hpke::setup_sender_with_rng::<Aead, Kdf, Kem>(&me, &phone_public, &get(&v, "info"), &mut random).unwrap();
    assert_eq!(front.to_bytes().to_vec(), get(&v, "enc"));
    let from = OpModeR::Auth(computer_public);
    let mut back = hpke::setup_receiver::<Aead, Kdf, Kem>(&from, &phone, &front, &get(&v, "info")).unwrap();
    for message in v["encryptions"].as_array().unwrap() {
        assert_eq!(out.seal(&get(message, "pt"), &get(message, "aad")).unwrap(), get(message, "ct"));
        assert_eq!(back.open(&get(message, "ct"), &get(message, "aad")).unwrap(), get(message, "pt"));
    }
    for export in v["exports"].as_array().unwrap() {
        let mut value = [0; 32];
        back.export(&get(export, "exporter_context"), &mut value).unwrap();
        assert_eq!(value.to_vec(), get(export, "exported_value"));
    }
}

/// Everything of one exchange, made from three private keys: what is the same in every language.
fn messages(keys: &Map<String, Value>) -> (Map<String, Value>, Offer, Reply) {
    let public = |name: &str| {
        let key = ComputerKey::from_bytes(&unhex(keys[name].as_str().unwrap()).try_into().unwrap()).unwrap();
        key.public()
    };
    let r = request();
    let identity = r.identity().unwrap();
    let offer = Offer {
        computer: r.computer,
        computer_name: "studio".into(),
        account: r.account.clone(),
        key: public("computer_private"),
        random: [7; 32],
    };
    let reply = Reply { approve_key: public("approve_private"), read_key: public("read_private"), random: [9; 32] };
    let exchange = Exchange::new(&offer, &reply);
    let mut all = Map::new();
    let mut add = |name: &str, bytes: &[u8]| all.insert(name.into(), hex(bytes).into());
    add("computer_key", &offer.key.0);
    add("approve_key", &reply.approve_key.0);
    add("read_key", &reply.read_key.0);
    add("request", &r.encode().unwrap());
    add("identity", &identity.0);
    add("asked", &Asked { seconds: 75, request: r.clone() }.encode().unwrap());
    add("padded_asked", &pad(&Asked { seconds: 75, request: r.clone() }.encode().unwrap()));
    add("word_started", &Word::Started.encode());
    add("word_not_run", &Word::NotRun.encode());
    add("word_paired", &Word::Paired.encode());
    add("info_request", &info(Kind::Request, &r.computer, &r.account));
    add("info_word", &info(Kind::Word, &r.computer, &r.account));
    add("info_paired", &info(Kind::Paired, &r.computer, &r.account));
    add("question", &count::<16>(64));
    add("signed_approval", &signed_bytes(identity));
    add("offer", &offer.encode());
    add("commitment", &offer.commitment());
    add("reply", &reply.encode());
    add("exchange", &exchange.0);
    add("signed_pairing", &exchange.signed_bytes());
    add("phone_ask", &FromPhone::Ask(count(64)).encode());
    add("phone_deny", &FromPhone::Deny(identity).encode());
    add("phone_pair", &FromPhone::Pair.encode());
    add("phone_reply", &FromPhone::Reply(reply).encode());
    add("phone_is_paired", &FromPhone::IsPaired.encode());
    all.insert("code".into(), exchange.code().into());
    (all, offer, reply)
}

const RANDOM: [&str; 9] = [
    "computer_private", "approve_private", "read_private", "phone_approve", "phone_confirm", "sealed_request", "sealed_started",
    "sealed_not_run", "sealed_paired",
];

/// Reads what one language wrote: the same messages byte for byte, valid signatures, and every
/// sealed message opens only as what it is.
fn check(file: &str) {
    let kept: Value = serde_json::from_str(file).unwrap();
    let kept = kept.as_object().unwrap();
    let (made, offer, reply) = messages(kept);
    for (name, value) in &made {
        assert_eq!(kept.get(name), Some(value), "{name}");
    }
    assert_eq!(kept.len(), made.len() + RANDOM.len());
    let get = |name: &str| unhex(kept[name].as_str().unwrap());

    assert_eq!(Offer::decode(&get("offer")).unwrap(), offer);
    let FromPhone::Approve { about, signature } = FromPhone::decode(&get("phone_approve")).unwrap() else { panic!() };
    assert_eq!(about, request().identity().unwrap());
    assert!(approve(request(), &reply.approve_key, &signature).is_ok());
    let FromPhone::Confirm(signature) = FromPhone::decode(&get("phone_confirm")).unwrap() else { panic!() };
    assert!(Exchange::new(&offer, &reply).is_confirmed(&reply, &signature));

    let sealed = [
        ("sealed_request", "info_request", "question", "asked"),
        ("sealed_started", "info_word", "identity", "word_started"),
        ("sealed_not_run", "info_word", "identity", "word_not_run"),
        ("sealed_paired", "info_paired", "exchange", "word_paired"),
    ];
    for (name, ..) in sealed {
        for (_, info, about, inside) in sealed {
            let opened = open(&get("read_private"), &offer.key, &get(info), &get(about), &get(name));
            // Both words about a request open the same way; what they say differs.
            let same = sealed.iter().any(|s| s.0 == name && s.1 == info);
            assert_eq!(opened.is_ok(), same, "{name} as {info}");
            if sealed.iter().any(|s| s.0 == name && s.3 == inside) {
                assert_eq!(opened.unwrap(), get(inside), "{name}");
            }
        }
    }
}

#[test]
fn what_cryptokit_wrote_is_read_here() {
    check(include_str!("../../fixtures/swift.json"));
}

#[test]
fn what_rust_wrote_is_read_here() {
    check(include_str!("../../fixtures/rust.json"));
}

/// `cargo test write_fixtures -- --ignored` after a change to a message, then
/// `swift fixtures/fixtures.swift write` for the other half and `… check` for both. The keys are
/// made for the file and used nowhere else.
#[test]
#[ignore = "writes fixtures/rust.json"]
fn write_fixtures() {
    let keys = ["computer_private", "approve_private", "read_private"].map(|n| (n, ComputerKey::generate()));
    let mut all: Map<_, _> = keys.iter().map(|(n, k)| (n.to_string(), hex(&k.to_bytes()).into())).collect();
    let (made, offer, reply) = messages(&all);
    all.extend(made);
    let random = ring::rand::SystemRandom::new();
    let signing = &ECDSA_P256_SHA256_FIXED_SIGNING;
    let pair = EcdsaKeyPair::from_private_key_and_public_key(signing, &keys[1].1.to_bytes(), &reply.approve_key.0, &random).unwrap();
    let about = request().identity().unwrap();
    let approval = FromPhone::Approve { about, signature: sign(&pair, &signed_bytes(about)) };
    let confirmation = FromPhone::Confirm(sign(&pair, &Exchange::new(&offer, &reply).signed_bytes()));
    let (me, to, r) = (&keys[0].1, &reply.read_key, request());
    let made = [
        ("phone_approve", approval.encode()),
        ("phone_confirm", confirmation.encode()),
        ("sealed_request", seal::request(me, to, &count(64), &Asked { seconds: 75, request: r.clone() }).unwrap()),
        ("sealed_started", seal::word(me, to, &r, Word::Started).unwrap()),
        ("sealed_not_run", seal::word(me, to, &r, Word::NotRun).unwrap()),
        ("sealed_paired", seal::paired(me, &offer, &reply).unwrap()),
    ];
    all.extend(made.map(|(name, bytes)| (name.to_string(), hex(&bytes).into())));
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/fixtures/rust.json");
    std::fs::write(path, serde_json::to_string_pretty(&all).unwrap() + "\n").unwrap();
}

#[test]
fn a_sealed_message_opens_only_for_its_phone_from_its_computer_about_its_own() {
    let (computer, phone, other) = (ComputerKey::generate(), ComputerKey::generate(), ComputerKey::generate());
    let (r, question) = (request(), count(64));
    let right = info(Kind::Request, &r.computer, &r.account);
    let asked = Asked { seconds: 75, request: r.clone() };
    let sealed = seal::request(&computer, &phone.public(), &question, &asked).unwrap();
    let open_as = |key: &ComputerKey, from: &ComputerKey, info: &[u8], about: &[u8], bytes: &[u8]| open(&key.to_bytes(), &from.public(), info, about, bytes);
    assert_eq!(Asked::decode(&open_as(&phone, &computer, &right, &question, &sealed).unwrap()), Ok(asked.clone()));

    assert!(open_as(&other, &computer, &right, &question, &sealed).is_err(), "another phone");
    assert!(open_as(&phone, &other, &right, &question, &sealed).is_err(), "another computer's key");
    assert!(open_as(&phone, &computer, &right, &count::<16>(65), &sealed).is_err(), "an older question");
    let eve = Account { uid: 1001, name: "sam".into() };
    let short = Account { uid: 1000, name: "sa".into() };
    for wrong in [
        info(Kind::Word, &r.computer, &r.account), info(Kind::Paired, &r.computer, &r.account),
        info(Kind::Request, &count(1), &r.account), info(Kind::Request, &r.computer, &eve), info(Kind::Request, &r.computer, &short),
    ] {
        assert!(open_as(&phone, &computer, &wrong, &question, &sealed).is_err());
    }
    for at in (0..sealed.len()).step_by(7).chain([sealed.len() - 1]) {
        let mut bent = sealed.clone();
        bent[at] ^= 1;
        assert!(open_as(&phone, &computer, &right, &question, &bent).is_err(), "byte {at}");
    }
    assert!(open_as(&phone, &computer, &right, &question, &sealed[..sealed.len() - 1]).is_err());
    // The same message twice gives different bytes, and a word can't be sealed as another kind.
    assert_ne!(sealed, seal::request(&computer, &phone.public(), &question, &asked).unwrap());
    assert_eq!(seal::word(&computer, &phone.public(), &r, Word::Paired), Err(Bad::Unknown));
    // A key that is no point on the curve is refused, not used.
    assert_eq!(seal::word(&computer, &PublicKey([4; 65]), &r, Word::Started), Err(Bad::Unknown));
}

#[test]
fn padding_hides_the_length_and_comes_off_only_as_it_went_on() {
    for length in [0, 1, BLOCK - 4, BLOCK - 3, 3 * BLOCK] {
        let message = vec![7; length];
        let padded = pad(&message);
        assert_eq!(padded.len() % BLOCK, 0);
        assert_eq!(unpad(&padded), Ok(message.as_slice()), "{length}");
        assert!(unpad(&[padded.as_slice(), &[0; BLOCK]].concat()).is_err(), "{length}: a block too many");
    }
    let mut dirty = pad(b"x");
    *dirty.last_mut().unwrap() = 1;
    assert_eq!(unpad(&dirty), Err(Bad::Length));
    let (computer, phone) = (ComputerKey::generate(), ComputerKey::generate());
    let mut r = request();
    let short = seal::request(&computer, &phone.public(), &[0; 16], &Asked { seconds: 1, request: r.clone() }).unwrap();
    assert_eq!(short.len(), seal::word(&computer, &phone.public(), &r, Word::Started).unwrap().len());
    let room = crate::format::MAX_REQUEST - r.encode().unwrap().len() - 4;
    r.arguments.push("x".repeat(room));
    let longest = seal::request(&computer, &phone.public(), &[0; 16], &Asked { seconds: 1, request: r }).unwrap();
    assert_eq!(longest.len(), MAX_SEALED);
}
