//! One run of the pairing at the computer, against a phone with software keys.

use super::app::{Read, Write};
use super::*;
use crate::attempt::Attempt;
use crate::format::Account;
use crate::pairing::{Exchange, Offer, Reply};
use crate::phone::FromPhone;
use crate::stored::Administrator;

fn sam() -> Administrator {
    Administrator { uid: 1000, gid: 1000, name: "sam".into(), home: "/home/sam".into(), group: "wheel" }
}

fn attempt() -> Attempt {
    Attempt::new("studio\n", &sam()).unwrap()
}

/// A phone's reply, and the key that signs for it.
fn reply() -> (EcdsaKeyPair, Reply) {
    let (pair, approve_key) = phone();
    (pair, Reply { approve_key, read_key: phone().1, random: count(9) })
}

/// Up to the digits.
fn confirmed(attempt: &mut Attempt) -> (Exchange, Reply) {
    let (pair, reply) = reply();
    let commitment = attempt.hear(&FromPhone::Pair.encode());
    let offer = Offer::decode(&attempt.hear(&FromPhone::Reply(reply).encode())).unwrap();
    assert_eq!(offer.commitment().to_vec(), commitment);
    assert_eq!((offer.computer_name.as_str(), &offer.account), ("studio", &Account { uid: 1000, name: "sam".into() }));
    let exchange = Exchange::new(&offer, &reply);
    assert!(!attempt.is_confirmed());
    assert!(attempt.hear(&FromPhone::Confirm(sign(&pair, &exchange.signed_bytes())).encode()).is_empty());
    assert!(attempt.is_confirmed());
    (exchange, reply)
}

#[test]
fn the_right_digits_give_the_pairing_and_the_phone_hears_of_it_once_it_is_stored() {
    for change in [|code: String| code, |code: String| code.replace(' ', ""), |code: String| format!(" {code} \r\n")] {
        let mut attempt = attempt();
        let (exchange, reply) = confirmed(&mut attempt);
        let is_paired = FromPhone::IsPaired.encode();
        assert!(attempt.hear(&is_paired).is_empty());
        let pairing = attempt.typed(&change(exchange.code())).unwrap();
        assert_eq!((pairing.approve_key, pairing.read_key), (reply.approve_key, reply.read_key));
        assert_eq!((pairing.account.uid, pairing.account.name.as_str(), pairing.group.as_str()), (1000, "sam", "wheel"));
        assert!(attempt.hear(&is_paired).is_empty(), "it isn't stored yet");
        attempt.is_stored();
        assert_eq!(attempt.hear(&is_paired).len(), 65 + 1024 + 16);
    }
}

#[test]
fn one_entry_of_digits_counts_and_only_after_the_phone_signed() {
    let mut attempt = attempt();
    assert!(attempt.typed("0000 0000").is_none());
    let (exchange, _) = confirmed(&mut attempt);
    assert!(attempt.typed("").is_none());
    assert!(attempt.typed(&exchange.code()).is_none(), "a second entry counted");

    let mut early = self::attempt();
    let (_, reply) = reply();
    early.hear(&FromPhone::Pair.encode());
    let offer = Offer::decode(&early.hear(&FromPhone::Reply(reply).encode())).unwrap();
    assert!(early.typed(&Exchange::new(&offer, &reply).code()).is_none(), "without the phone's signature");
}

#[test]
fn one_reply_counts() {
    let mut attempt = attempt();
    let mut off_the_curve = reply().1;
    off_the_curve.read_key.0[40] ^= 1;
    assert!(attempt.hear(&FromPhone::Reply(off_the_curve).encode()).is_empty());
    let (exchange, _) = confirmed(&mut attempt);
    let (pair, other) = reply();
    assert!(attempt.hear(&FromPhone::Reply(other).encode()).is_empty());
    assert!(attempt.hear(&FromPhone::Pair.encode()).is_empty());
    // A signature by another key changes nothing, and nor does nonsense.
    attempt.hear(&FromPhone::Confirm(sign(&pair, &exchange.signed_bytes())).encode());
    attempt.hear(&[]);
    assert!(attempt.typed(&exchange.code()).is_some());
}

#[test]
fn a_signature_by_another_key_confirms_nothing() {
    let mut attempt = attempt();
    let (_, reply) = reply();
    attempt.hear(&FromPhone::Pair.encode());
    let offer = Offer::decode(&attempt.hear(&FromPhone::Reply(reply).encode())).unwrap();
    let stranger = phone().0;
    attempt.hear(&FromPhone::Confirm(sign(&stranger, &Exchange::new(&offer, &reply).signed_bytes())).encode());
    assert!(!attempt.is_confirmed());
}

#[test]
fn nothing_of_an_attempt_is_used_again() {
    let offers: Vec<Offer> = (0..2).map(|_| Offer::decode(&attempt().hear(&FromPhone::Reply(reply().1).encode())).unwrap()).collect();
    assert_ne!(offers[0].computer, offers[1].computer);
    assert_ne!(offers[0].key, offers[1].key);
    assert_ne!(offers[0].random, offers[1].random);
}

#[test]
fn a_host_name_that_cannot_be_shown_gives_way() {
    for host in ["", "my computer", "stüdio", &"x".repeat(65)] {
        let mut attempt = Attempt::new(host, &sam()).unwrap();
        assert_eq!(Offer::decode(&attempt.hear(&FromPhone::Reply(reply().1).encode())).unwrap().computer_name, "Linux-computer", "{host}");
    }
}

#[test]
fn only_an_administrator_with_a_name_that_can_be_shown_is_paired() {
    let passwd = "root:x:0:0::/root:/bin/sh\nsam:x:1000:1000::/home/sam:/bin/sh\nmia:x:1001:10::/home/mia:/bin/sh\nj m:x:1002:27::/:/bin/sh\nabe:x:1003:1003::/:/bin/sh\n";
    let group = "root:x:0:\nwheel:x:10:\nsudo:x:27:sam,root,j m\n";
    let sam = Administrator::find(1000, passwd, group).unwrap();
    assert_eq!((sam.name.as_str(), sam.gid, sam.home.as_str(), sam.group), ("sam", 1000, "/home/sam", "sudo"));
    assert_eq!(Administrator::find(1001, passwd, group).unwrap().group, "wheel");
    for uid in [0, 1002, 1003, 1004] {
        assert!(Administrator::find(uid, passwd, group).is_err(), "{uid}");
    }
    assert!(Administrator::find(1000, "", group).is_err() && Administrator::find(1000, passwd, "").is_err());
}
