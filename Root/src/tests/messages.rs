use super::app::{Read, Write};
use super::*;
use crate::approve::{approve, signed_bytes};
use crate::format::*;
use crate::pairing::*;
use crate::phone::FromPhone;

fn offer() -> Offer {
    let account = Account { uid: 1000, name: "sam".into() };
    Offer { computer: count(0), computer_name: "studio".into(), account, key: phone().1, random: [7; 32] }
}

fn reply() -> Reply {
    Reply { approve_key: phone().1, read_key: phone().1, random: [9; 32] }
}

#[test]
fn any_changed_field_changes_the_identity_and_ends_the_approval() {
    let (pair, key) = phone();
    let first = request();
    let signature = sign(&pair, &signed_bytes(first.identity().unwrap()));
    let changes: [fn(&mut Request); 11] = [
        |r| r.program_version = [1, 2, 4],
        |r| r.surroundings = 2,
        |r| r.computer[0] ^= 1,
        |r| r.account.uid = 0,
        |r| r.account.name = "sma".into(),
        |r| r.id[31] ^= 1,
        |r| r.file = "/usr/bin/apt-ge".into(),
        |r| r.arguments[3] = "ripgrepp".into(),
        |r| r.arguments.swap(1, 2),
        |r| r.arguments = vec!["apt-get".into(), "install".into(), "-yripgrep".into()],
        |r| r.arguments.truncate(3),
    ];
    for (i, change) in changes.iter().enumerate() {
        let mut other = first.clone();
        change(&mut other);
        assert_ne!(other.identity().unwrap(), first.identity().unwrap(), "change {i}");
        assert!(approve(other, &key, &signature).is_err(), "change {i}");
    }
    assert_eq!(approve(first.clone(), &key, &signature).unwrap().request(), &first);
}

#[test]
fn a_wrong_answer_gives_the_request_back_for_the_right_one() {
    let (pair, key) = phone();
    let (stranger, _) = phone();
    let identity = request().identity().unwrap();
    let good = sign(&pair, &signed_bytes(identity));
    let mut waiting = request();
    for wrong in [sign(&stranger, &signed_bytes(identity)), sign(&pair, &identity.0), [0; 64], [255; 64]] {
        waiting = approve(waiting, &key, &wrong).unwrap_err();
    }
    assert!(approve(waiting, &key, &good).is_ok());
}

#[test]
fn a_cut_or_longer_message_is_refused() {
    fn only_whole<T: std::fmt::Debug>(whole: &[u8], read: impl Fn(&[u8]) -> Result<T, Bad>) {
        read(whole).unwrap();
        for end in 0..whole.len() {
            assert!(read(&whole[..end]).is_err(), "cut at {end}");
        }
        assert_eq!(read(&[whole, &[0]].concat()).unwrap_err(), Bad::Length);
    }
    let whole = request().encode().unwrap();
    only_whole(&whole, Request::decode);
    only_whole(&Asked { seconds: 90, request: request() }.encode().unwrap(), Asked::decode);
    only_whole(&Word::Started.encode(), Word::decode);
    only_whole(&offer().encode(), Offer::decode);
    only_whole(&reply().encode(), Reply::decode);
    let about = request().identity().unwrap();
    let all = [
        FromPhone::Ask(count(64)), FromPhone::Approve { about, signature: [5; 64] }, FromPhone::Deny(about), FromPhone::Pair,
        FromPhone::Reply(reply()), FromPhone::Confirm([6; 64]), FromPhone::IsPaired,
    ];
    for message in all {
        only_whole(&message.encode(), FromPhone::decode);
        assert_eq!(FromPhone::decode(&message.encode()), Ok(message));
    }
    assert_eq!(FromPhone::decode(&[1, 8]), Err(Bad::Unknown));
    assert_eq!(FromPhone::decode(&[1, 0]), Err(Bad::Unknown));
    assert_eq!(Word::decode(&[1, 4]), Err(Bad::Unknown));
}

/// Messages every reader has to refuse, also the app's: `fixtures/refused.json`, as what comes
/// out of a sealed request, before `seconds` and the request are taken apart.
fn refused() -> Vec<(&'static str, Vec<u8>)> {
    let good = Asked { seconds: 75, request: request() }.encode().unwrap();
    let changed = |change: &dyn Fn(&mut Vec<u8>)| {
        let mut bytes = good.clone();
        change(&mut bytes);
        bytes
    };
    let at = |text: &[u8]| good.windows(text.len()).position(|w| w == text).unwrap();
    let (name, file, first, count, last) = (at(b"sam"), at(b"/usr"), at(b"install"), at(&[0, 4, 0, 0, 0, 7]), at(b"ripgrep"));
    let with = |change: &dyn Fn(&mut Request)| {
        // Written without the checks of `encode`, by changing the parts by hand.
        let mut r = request();
        change(&mut r);
        let mut w = good[..file - 4].to_vec();
        put(&mut w, r.file.as_bytes());
        w.extend((r.arguments.len() as u16).to_be_bytes());
        r.arguments.iter().for_each(|a| put(&mut w, a.as_bytes()));
        w
    };
    assert_eq!(with(&|_| ()), good);
    vec![
        ("nothing", vec![]),
        ("another protocol", changed(&|b| b[2] = 2)),
        ("over 90 seconds", changed(&|b| b[1] = 91)),
        ("one byte more", changed(&|b| b.push(0))),
        ("one byte less", changed(&|b| b.truncate(good.len() - 1))),
        ("a length past the end", changed(&|b| b[last - 4..last].copy_from_slice(&u32::MAX.to_be_bytes()))),
        ("more arguments than there are", changed(&|b| b[count + 1] = 5)),
        ("no arguments", with(&|r| r.arguments.clear())),
        ("an empty argument", with(&|r| r.arguments[3].clear())),
        ("a space in an argument", changed(&|b| b[first + 3] = b' ')),
        ("a line end in an argument", changed(&|b| b[first + 3] = b'\n')),
        ("a NUL in an argument", changed(&|b| b[first + 3] = 0)),
        ("a DEL in an argument", changed(&|b| b[first + 3] = 127)),
        ("no UTF-8", changed(&|b| b[first + 3] = 255)),
        ("a letter that looks like another", with(&|r| r.arguments[3] = "rіpgrep".into())),
        ("a mark that turns the text around", with(&|r| r.arguments[3] = "rip\u{202e}grep".into())),
        ("a space in the account", changed(&|b| b[name + 1] = b' ')),
        ("a file without a folder", with(&|r| r.file = "apt-get".into())),
        ("a file through ..", with(&|r| r.file = "/usr/bin/../bin/id".into())),
        ("a file through .", with(&|r| r.file = "/usr/./bin/id".into())),
        ("a file with an empty part", with(&|r| r.file = "/usr//bin/id".into())),
        ("a file with a slash at the end", with(&|r| r.file = "/usr/bin/".into())),
        ("only a slash", with(&|r| r.file = "/".into())),
        ("over 8000 bytes", with(&|r| r.arguments.push("x".repeat(MAX_REQUEST)))),
    ]
}

#[test]
fn a_request_that_cannot_be_shown_or_started_is_refused() {
    let kept: serde_json::Value = serde_json::from_str(include_str!("../../fixtures/refused.json")).unwrap();
    let all = refused();
    assert_eq!(kept.as_object().unwrap().len(), all.len());
    for (name, bytes) in all {
        assert!(Asked::decode(&bytes).is_err(), "{name}");
        assert_eq!(kept[name], hex(&bytes), "{name}");
    }
    // The writer has the same rules.
    let cases: [(fn(&mut Request), Bad); 7] = [
        (|r| r.arguments.clear(), Bad::Text),
        (|r| r.arguments[1] = "a b".into(), Bad::Text),
        (|r| r.account.name.clear(), Bad::Text),
        (|r| r.account.name = "x".repeat(MAX_NAME + 1), Bad::Text),
        (|r| r.file = "apt-get".into(), Bad::Text),
        (|r| r.arguments.push("x".repeat(MAX_REQUEST)), Bad::TooLarge),
        (|r| r.arguments = vec!["x".into(); 70_000], Bad::TooLarge),
    ];
    for (i, (change, why)) in cases.into_iter().enumerate() {
        let mut r = request();
        change(&mut r);
        assert_eq!(r.encode(), Err(why), "case {i}");
    }
    let mut largest = request();
    let room = MAX_REQUEST - largest.encode().unwrap().len() - 4;
    largest.arguments.push("x".repeat(room));
    assert_eq!(Request::decode(&largest.encode().unwrap()).unwrap(), largest);
    largest.arguments[4].push('x');
    assert_eq!(largest.encode(), Err(Bad::TooLarge));
}

/// `cargo test write_refused -- --ignored` after a change to the list above.
#[test]
#[ignore = "writes fixtures/refused.json"]
fn write_refused() {
    let all: serde_json::Map<_, _> = refused().into_iter().map(|(name, bytes)| (name.into(), hex(&bytes).into())).collect();
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/fixtures/refused.json");
    std::fs::write(path, serde_json::to_string_pretty(&all).unwrap() + "\n").unwrap();
}

#[test]
fn a_swapped_value_shows_in_the_pairing() {
    let (pair, approve_key) = phone();
    let (offer, reply) = (offer(), Reply { approve_key, ..reply() });
    let honest = Exchange::new(&offer, &reply);
    let confirmation = sign(&pair, &honest.signed_bytes());
    assert!(honest.is_confirmed(&reply, &confirmation));
    let (_, key) = phone();
    let offers: [&dyn Fn(&mut Offer); 6] = [
        &|o| o.computer[0] ^= 1,
        &|o| o.computer_name = "studi0".into(),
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
        assert!(!exchange.is_confirmed(&reply, &confirmation), "offer {i}");
    }
    let replies: [&dyn Fn(&mut Reply); 3] = [&|r| r.approve_key = key, &|r| r.read_key = key, &|r| r.random[0] ^= 1];
    for (i, change) in replies.iter().enumerate() {
        let mut other = reply;
        change(&mut other);
        let exchange = Exchange::new(&offer, &other);
        assert_ne!(exchange, honest, "reply {i}");
        assert!(!exchange.is_confirmed(&other, &confirmation), "reply {i}");
    }
    // An approval's signature doesn't confirm a pairing, nor the other way round.
    let approval = sign(&pair, &signed_bytes(request().identity().unwrap()));
    assert!(!honest.is_confirmed(&reply, &approval));
    assert!(approve(request(), &reply.approve_key, &confirmation).is_err());
    // One key can't serve as both.
    let same = Reply { read_key: reply.approve_key, ..reply };
    assert_eq!(Reply::decode(&same.encode()), Err(Bad::Unknown));
    // A name that could look like another is refused.
    for name in ["", "stu dio", "studіo", "studio\n", &"x".repeat(MAX_NAME + 1)] {
        assert_eq!(Offer::decode(&Offer { computer_name: name.into(), ..offer.clone() }.encode()), Err(Bad::Text), "{name:?}");
    }
}
