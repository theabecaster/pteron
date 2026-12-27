use crate::approve::{approve, signed_bytes};
use crate::format::*;
use crate::pairing::*;
use crate::seal::*;
use ring::signature::{EcdsaKeyPair, KeyPair, ECDSA_P256_SHA256_FIXED_SIGNING};

fn fixture(name: &str) -> String {
    let all: serde_json::Value = serde_json::from_str(include_str!("../fixtures/root.json")).unwrap();
    all[name].as_str().unwrap_or_else(|| panic!("no {name}")).to_string()
}

fn bytes(name: &str) -> Vec<u8> {
    let hex = fixture(name);
    (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()).collect()
}

fn count<const N: usize>(from: u8) -> [u8; N] {
    std::array::from_fn(|i| from + i as u8)
}

fn request() -> Request {
    Request {
        program_version: [1, 2, 3],
        surroundings: 1,
        computer: count(0),
        account: Account { uid: 1000, name: "sam".into() },
        id: count(32),
        file: "/usr/bin/systemctl".into(),
        arguments: vec!["reboot".into(), "--".into(), "é".into()],
        folder: "/srv/app".into(),
        input: b"yes\n".to_vec(),
        reach: Reach::Full,
        changeable: vec!["/srv/app".into()],
    }
}

/// A software key in place of the phone's, and its public half.
fn phone() -> (EcdsaKeyPair, PublicKey) {
    let random = ring::rand::SystemRandom::new();
    let made = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &random).unwrap();
    let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, made.as_ref(), &random).unwrap();
    let key = PublicKey(pair.public_key().as_ref().try_into().unwrap());
    (pair, key)
}

fn sign(pair: &EcdsaKeyPair, message: &[u8]) -> Vec<u8> {
    pair.sign(&ring::rand::SystemRandom::new(), message).unwrap().as_ref().to_vec()
}

#[test]
fn both_languages_write_the_same_messages() {
    let r = request();
    assert_eq!(r.encode().unwrap(), bytes("request"));
    assert_eq!(Request::decode(&bytes("request")).unwrap(), r);
    let identity = r.identity().unwrap();
    assert_eq!(identity.0.to_vec(), bytes("identity"));
    assert_eq!(signed_bytes(identity), bytes("signed_approval"));
    assert_eq!(info(Kind::Request, &r.computer, &r.account), bytes("info_request"));
    assert_eq!(info(Kind::Word, &r.computer, &r.account), bytes("info_word"));
    assert_eq!(pad(&bytes("request")), bytes("padded_request"));
    for (name, word) in [
        ("word_waiting", Word::Waiting { question: count(64), seconds: 75 }),
        ("word_started", Word::Started),
        ("word_exited", Word::Exited(100)),
        ("word_killed", Word::Killed(15)),
        ("word_cancelled", Word::Cancelled),
        ("word_refused", Word::Refused),
    ] {
        assert_eq!(word.encode(), bytes(name), "{name}");
        assert_eq!(Word::decode(&bytes(name)), Ok(word), "{name}");
    }
}

#[test]
fn a_signature_made_by_cryptokit_approves_the_request() {
    let key = PublicKey(bytes("approve_key").try_into().unwrap());
    let approved = approve(request(), &key, &bytes("approval")).unwrap();
    assert_eq!(approved.request(), &request());
}

#[test]
fn any_changed_field_changes_the_identity_and_ends_the_approval() {
    let (pair, key) = phone();
    let first = request();
    let signature = sign(&pair, &signed_bytes(first.identity().unwrap()));
    let changes: [fn(&mut Request); 12] = [
        |r| r.program_version = [1, 2, 4],
        |r| r.surroundings = 2,
        |r| r.computer[0] ^= 1,
        |r| r.account.uid = 0,
        |r| r.account.name = "sma".into(),
        |r| r.id[31] ^= 1,
        |r| r.file = "/usr/bin/systemct".into(),
        |r| r.arguments = vec!["reboot".into(), "--é".into()],
        |r| r.folder = "/srv".into(),
        |r| r.input = b"yes".to_vec(),
        |r| r.reach = Reach::Plain,
        |r| r.changeable.clear(),
    ];
    for (i, change) in changes.iter().enumerate() {
        let mut other = first.clone();
        change(&mut other);
        assert_ne!(other.identity().unwrap(), first.identity().unwrap(), "change {i}");
        assert!(approve(other, &key, &signature).is_err(), "change {i}");
    }
    assert!(approve(first, &key, &signature).is_ok());
}

#[test]
fn a_wrong_answer_gives_the_request_back_for_the_right_one() {
    let (pair, key) = phone();
    let (stranger, _) = phone();
    let signed = signed_bytes(request().identity().unwrap());
    let good = sign(&pair, &signed);
    let bare = sign(&pair, &request().identity().unwrap().0);
    let mut waiting = request();
    for wrong in [sign(&stranger, &signed), bare, good[..63].to_vec(), vec![0; 64], vec![]] {
        waiting = approve(waiting, &key, &wrong).unwrap_err();
    }
    assert!(approve(waiting, &key, &good).is_ok());
}

#[test]
fn a_cut_or_longer_message_is_refused() {
    fn only_whole<T: std::fmt::Debug>(whole: &[u8], read: impl Fn(&[u8]) -> Result<T, Bad>) {
        assert!(read(whole).is_ok());
        for end in 0..whole.len() {
            assert!(read(&whole[..end]).is_err(), "cut at {end}");
        }
        assert_eq!(read(&[whole, &[0]].concat()).unwrap_err(), Bad::Length);
        let mut newer = whole.to_vec();
        newer[0] = 2;
        assert_eq!(read(&newer).unwrap_err(), Bad::Unknown);
    }
    only_whole(&bytes("request"), Request::decode);
    only_whole(&bytes("word_waiting"), Word::decode);
    only_whole(&bytes("word_exited"), Word::decode);
    only_whole(&bytes("offer"), Offer::decode);
    only_whole(&bytes("reply"), Reply::decode);
    // A length or a count that promises more than there is.
    let mut long = bytes("request");
    long[29..33].copy_from_slice(&u32::MAX.to_be_bytes());
    assert_eq!(Request::decode(&long), Err(Bad::Length));
}

#[test]
fn a_request_that_cannot_be_shown_or_started_is_refused() {
    let cases: [(fn(&mut Request), Bad); 13] = [
        (|r| r.arguments.clear(), Bad::Text),
        (|r| r.arguments[0].clear(), Bad::Text),
        (|r| r.arguments[1] = "a\0b".into(), Bad::Text),
        (|r| r.account.name.clear(), Bad::Text),
        (|r| r.file = "systemctl".into(), Bad::Text),
        (|r| r.file = "/usr/bin/../bin/id".into(), Bad::Text),
        (|r| r.file = "/usr//bin/id".into(), Bad::Text),
        (|r| r.folder = "/srv/".into(), Bad::Text),
        (|r| r.folder = "/srv/./app".into(), Bad::Text),
        (|r| r.input = vec![0; MAX_INPUT + 1], Bad::TooLarge),
        (|r| r.arguments.push("x".repeat(MAX_CONTENT)), Bad::TooLarge),
        (|r| r.changeable = vec!["/a".into(); MAX_CHANGEABLE + 1], Bad::TooLarge),
        (|r| r.arguments = vec!["x".into(); 10_000], Bad::TooLarge),
    ];
    for (i, (change, why)) in cases.into_iter().enumerate() {
        let mut r = request();
        change(&mut r);
        assert_eq!(r.encode(), Err(why), "case {i}");
    }
    let mut largest = request();
    largest.input = vec![255; MAX_INPUT];
    largest.folder = "/".into();
    assert_eq!(Request::decode(&largest.encode().unwrap()).unwrap(), largest);
    // The same rules hold for bytes from elsewhere.
    let mut raw = bytes("request");
    let at = raw.windows(6).position(|w| w == b"reboot").unwrap();
    raw[at] = 0;
    assert_eq!(Request::decode(&raw), Err(Bad::Text));
    raw[at] = 0xff;
    assert_eq!(Request::decode(&raw), Err(Bad::Text));
}

#[test]
fn each_kind_computer_and_account_is_bound_apart() {
    let sam = Account { uid: 1000, name: "sam".into() };
    let all = [
        info(Kind::Request, &count(0), &sam),
        info(Kind::Word, &count(0), &sam),
        info(Kind::Request, &count(1), &sam),
        info(Kind::Request, &count(0), &Account { uid: 1001, name: "sam".into() }),
        info(Kind::Request, &count(0), &Account { uid: 1000, name: "sa".into() }),
    ];
    for (i, a) in all.iter().enumerate() {
        assert!(all[i + 1..].iter().all(|b| a != b));
    }
    let identity = request().identity().unwrap();
    assert_eq!(associated_data(Some(identity)), identity.0);
    assert!(associated_data(None).is_empty());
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
    assert_eq!(pad(&Word::Started.encode()).len(), pad(&Word::Exited(1).encode()).len());
    let mut dirty = pad(b"x");
    *dirty.last_mut().unwrap() = 1;
    assert_eq!(unpad(&dirty), Err(Bad::Length));
    assert_eq!(unpad(&[]), Err(Bad::Length));
}

#[test]
fn both_languages_show_the_same_pairing_code() {
    let offer = Offer::decode(&bytes("offer")).unwrap();
    let reply = Reply::decode(&bytes("reply")).unwrap();
    assert_eq!((offer.computer_name.as_str(), offer.account.uid), ("Studio", 1000));
    assert_eq!(offer.encode(), bytes("offer"));
    assert_eq!(reply.encode(), bytes("reply"));
    assert_eq!(offer.commitment().to_vec(), bytes("commitment"));
    let exchange = Exchange::new(&offer, &reply);
    assert_eq!(exchange.code(), fixture("code"));
    assert_eq!(exchange.signed_bytes(), bytes("signed_pairing"));
    assert!(exchange.is_confirmed(&reply, &bytes("confirmation")));
}

#[test]
fn a_swapped_value_shows_in_the_pairing() {
    let offer = Offer::decode(&bytes("offer")).unwrap();
    let reply = Reply::decode(&bytes("reply")).unwrap();
    let honest = Exchange::new(&offer, &reply);
    let (_, key) = phone();
    let offers: [&dyn Fn(&mut Offer); 6] = [
        &|o| o.computer[0] ^= 1,
        &|o| o.computer_name = "Studi0".into(),
        &|o| o.account.uid = 0,
        &|o| o.account.name = "eve".into(),
        &|o| o.key = key,
        &|o| o.random[0] ^= 1,
    ];
    for (i, change) in offers.iter().enumerate() {
        let mut other = offer.clone();
        change(&mut other);
        assert_ne!(other.commitment(), offer.commitment(), "offer {i}");
        let exchange = Exchange::new(&other, &reply);
        assert_ne!(exchange, honest, "offer {i}");
        assert!(!exchange.is_confirmed(&reply, &bytes("confirmation")), "offer {i}");
    }
    let replies: [&dyn Fn(&mut Reply); 3] = [&|r| r.approve_key = key, &|r| r.read_key = key, &|r| r.random[0] ^= 1];
    for (i, change) in replies.iter().enumerate() {
        let mut other = reply;
        change(&mut other);
        let exchange = Exchange::new(&offer, &other);
        assert_ne!(exchange, honest, "reply {i}");
        assert!(!exchange.is_confirmed(&other, &bytes("confirmation")), "reply {i}");
    }
    // An approval's signature doesn't confirm a pairing, and one key can't serve as both.
    assert!(!honest.is_confirmed(&reply, &bytes("approval")));
    let same = Reply { read_key: reply.approve_key, ..reply };
    assert_eq!(Reply::decode(&same.encode()), Err(Bad::Unknown));
}
