//! Root commands, from `pteron-sudo` to a phone and back (relay/root.rs), with the test in the
//! place of `pteron-sudo`, of the root program behind it and of the phone. What they say is out of
//! the fixtures that the root program and CryptoKit wrote (`Root/fixtures`).

use super::*;
use crate::platform::{Door, LocalStream};
use crate::util::base64url;
use std::pin::Pin;
use std::task::{Context, Poll};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const SENT: &str = r#"{"apns_id":"x"}"#;
const NOTHING: &[u8] = &[];

/// A message of the fixtures by its name.
fn made(name: &str) -> Vec<u8> {
    fixture(include_str!("../../../../Root/fixtures/rust.json"), name)
}

fn fixture(file: &str, name: &str) -> Vec<u8> {
    let all: Value = serde_json::from_str(file).unwrap();
    crate::setup::unhex(all[name].as_str().unwrap()).unwrap()
}

/// This computer, with a Rex and a gateway of the test's, and two phones of Alex's.
struct Room {
    dir: PathBuf,
    r: Arc<Relay>,
    seen: SeenLog,
}

impl Room {
    async fn new(tag: &str, answers: Vec<crate::net::testing::Canned>) -> Room {
        // Short, for the path of a socket.
        let dir = temp(&format!("r-{tag}")).canonicalize().unwrap();
        let (rex, away) = FakeRex::start().await;
        let here = rex.also_at(&dir.join("s"));
        let (base, seen) = serve(answers).await;
        let r = relay_sensing(vec![Some(here), Some(away)], &dir, false, Sender::Gateway, &[&base], Arc::new(TestSense::default()));
        for id in ["a1b2c3d4", "b1b2c3d4"] {
            let mut d = phone(id, &base);
            d.push_version = crate::push::ROOTS;
            r.store.lock().unwrap().register(d).unwrap();
        }
        for s in r.servers.iter().rev() {
            tokio::spawn(r.clone().run_server(s.clone()));
            assert!(until(|| s.st.lock().unwrap().checked).await);
            s.st.lock().unwrap().client_id = Some("client:helper".into());
        }
        r.root_open(Door::at(dir.join("root.sock")));
        assert!(r.root.is_open());
        Room { dir, r, seen }
    }

    /// The same, with Alex's first phone paired.
    async fn paired(tag: &str, answers: Vec<crate::net::testing::Canned>) -> Room {
        let room = Room::new(tag, answers).await;
        room.pairs(&alex()).await;
        room
    }

    async fn pairs(&self, who: &Requester) {
        self.pairs_through(0, who).await;
    }

    async fn pairs_through(&self, server: usize, who: &Requester) {
        let mut computer = self.pairing().await;
        for (asks, says) in [("phone_pair", "commitment"), ("phone_reply", "offer"), ("phone_confirm", ""), ("phone_is_paired", "sealed_paired")] {
            let says = if says.is_empty() { vec![] } else { made(says) };
            assert_eq!(self.carried_by(server, &mut computer, "root_pair", asks, who, &says).await, Ok(says.clone()), "{asks}");
        }
        drop(computer);
        self.is_free().await;
    }

    /// `pteron-sudo` comes and says what it wants.
    async fn sudo(&self, kind: u8, body: &[u8]) -> LocalStream {
        let mut io = LocalStream::connect(self.dir.join("root.sock")).await.unwrap();
        tells(&mut io, kind, body).await;
        io
    }

    /// It asks for a command, and Beacon says that the phone was told.
    async fn asks(&self) -> LocalStream {
        let mut io = self.sudo(1, &[0, 0, 18, 213]).await;
        assert_eq!(hears(&mut io).await, Some((1, vec![])));
        io
    }

    /// A pairing begins at the computer.
    async fn pairing(&self) -> LocalStream {
        let io = self.sudo(2, NOTHING).await;
        assert!(until(|| self.r.root.is_taken()).await);
        io
    }

    async fn says(&self, action: &str, message: &[u8], who: &Requester) -> Result<Vec<u8>, String> {
        self.says_to(0, action, json!({"message": base64url(message)}), who).await
    }

    async fn says_to(&self, server: usize, action: &str, args: Value, who: &Requester) -> Result<Vec<u8>, String> {
        let reply = self.r.act(&self.r.servers[server], action, &args, who).await.0;
        let reply = reply.map_err(|e| e["code"].as_str().unwrap().to_string())?;
        assert_eq!(reply.as_object().unwrap().len(), 1);
        Ok(crate::util::base64_decode(reply["message"].as_str().unwrap()).unwrap())
    }

    /// The phone says a message of the fixtures, and `io` answers it with `answer`.
    async fn carried(&self, io: &mut LocalStream, action: &str, message: &str, who: &Requester, answer: &[u8]) -> Result<Vec<u8>, String> {
        self.carried_by(0, io, action, message, who, answer).await
    }

    async fn carried_by(&self, server: usize, io: &mut LocalStream, action: &str, message: &str, who: &Requester, answer: &[u8]) -> Result<Vec<u8>, String> {
        let message = made(message);
        let computer = async {
            assert_eq!(hears(io).await, Some((3, message.clone())));
            tells(io, 3, answer).await;
        };
        tokio::join!(self.says_to(server, action, json!({"message": base64url(&message)}), who), computer).0
    }

    /// What the first messages of a pairing bring, until the phone has the offer.
    async fn offered(&self, who: &Requester) -> LocalStream {
        let mut computer = self.pairing().await;
        for (asks, says) in [("phone_pair", "commitment"), ("phone_reply", "offer")] {
            assert_eq!(self.carried(&mut computer, "root_pair", asks, who, &made(says)).await, Ok(made(says)));
        }
        computer
    }

    /// The phones in the file.
    fn kept(&self) -> Vec<String> {
        let kept: Vec<Value> = serde_json::from_slice(&std::fs::read(self.file()).unwrap()).unwrap();
        kept.iter().map(|p| p["device_id"].as_str().unwrap().to_string()).collect()
    }

    fn file(&self) -> PathBuf {
        self.dir.join("root_phone.json")
    }

    /// Runs `during` while the file can't be written.
    async fn unsaved<T>(&self, during: impl std::future::Future<Output = T>) -> T {
        let (file, aside) = (self.file(), self.dir.join("aside"));
        std::fs::rename(&file, &aside).unwrap();
        std::fs::create_dir_all(file.join("in the way")).unwrap();
        let came = during.await;
        std::fs::remove_dir_all(&file).unwrap();
        std::fs::rename(&aside, &file).unwrap();
        came
    }

    /// The phones that a Beacon started now would have.
    fn after_a_restart(&self) -> Vec<String> {
        relay_with(&self.dir, false, Sender::Gateway, &[&devices(&self.r)[0].gateway]).root.phone_ids()
    }

    /// Whether this phone may ask for what waits, while nothing does.
    async fn may_ask(&self, who: &Requester) -> bool {
        match self.says("root_ask", &made("phone_ask"), who).await.unwrap_err().as_str() {
            "nothing_waits" => true,
            "not_allowed" => false,
            other => panic!("{other}"),
        }
    }

    /// The phones that were told, by their secrets.
    fn told(&self) -> Vec<String> {
        let mut told: Vec<String> = self.seen.lock().unwrap().iter().map(|s| s.header("authorization").unwrap().rsplit(SECRET).next().unwrap().to_string()).collect();
        told.sort();
        told
    }

    /// Waits until nobody waits here.
    async fn is_free(&self) {
        assert!(until(|| !self.r.root.is_taken()).await);
    }

    async fn end(self) {
        stopped(self.r).await;
        std::fs::remove_dir_all(self.dir).unwrap();
    }
}

fn alex() -> Requester {
    app("a1b2c3d4", Some(ALEX))
}

/// Alex's other phone.
fn other() -> Requester {
    app("b1b2c3d4", Some(ALEX))
}

async fn tells(io: &mut LocalStream, kind: u8, body: &[u8]) {
    io.write_all(&[&(1 + body.len() as u32).to_be_bytes(), &[kind][..], body].concat()).await.unwrap();
}

/// The next message, or None once Beacon has closed the connection.
async fn hears(io: &mut LocalStream) -> Option<(u8, Vec<u8>)> {
    let message = async {
        let mut count = [0; 4];
        io.read_exact(&mut count).await.ok()?;
        let mut rest = vec![0; u32::from_be_bytes(count) as usize];
        io.read_exact(&mut rest).await.ok()?;
        Some((rest[0], rest[1..].to_vec()))
    };
    tokio::time::timeout(Duration::from_secs(30), message).await.expect("Beacon says something, or closes")
}

/// Whether nothing comes for a moment.
async fn is_quiet(io: &mut LocalStream) -> bool {
    tokio::time::timeout(Duration::from_millis(100), io.read_u8()).await.is_err()
}

#[tokio::test]
async fn a_command_is_told_to_the_phone_and_its_approval_is_carried() {
    let room = Room::paired("a", vec![canned(200, SENT)]).await;
    capture_log();
    let began = now() as i64;
    let mut sudo = room.asks().await;
    let pushes = bodies(&room.seen);
    assert_eq!(pushes.len(), 1);
    assert_eq!(pushes[0]["payload"], json!({"aps": {"category": "ROOT_REQUEST"}, "server": DESK_SERVER}));
    assert!((began + 90..=now() as i64 + 90).contains(&pushes[0]["expiration"].as_i64().unwrap()));
    assert_eq!(pushes[0].as_object().unwrap().keys().collect::<Vec<_>>(), ["expiration", "payload", "priority", "push_type"]);
    assert_eq!(gateway_problem(&pushes[0], now() as i64), None);

    let sealed = made("sealed_request");
    assert_eq!(room.carried(&mut sudo, "root_ask", "phone_ask", &alex(), &sealed).await, Ok(sealed.clone()));
    // An approval without effect has an empty answer, and the request waits on.
    assert_eq!(room.carried(&mut sudo, "root_answer", "phone_approve", &alex(), NOTHING).await, Ok(vec![]));
    // `pteron-sudo` closes the connection right after the answer that holds `Started`.
    let (approval, who) = (made("phone_approve"), alex());
    let computer = async {
        assert_eq!(hears(&mut sudo).await, Some((3, approval.clone())));
        tells(&mut sudo, 3, &made("sealed_started")).await;
        drop(sudo);
    };
    assert_eq!(tokio::join!(room.says("root_answer", &approval, &who), computer).0, Ok(made("sealed_started")));
    room.is_free().await;
    for (action, message) in [("root_ask", "phone_ask"), ("root_answer", "phone_approve"), ("root_answer", "phone_deny")] {
        assert_eq!(room.says(action, &made(message), &alex()).await, Err("nothing_waits".into()));
    }
    assert_eq!(room.seen.lock().unwrap().len(), 1, "one push, whatever came of it");

    let log = captured_log();
    assert!(log.contains(&format!("root_ask from Alex's iPhone #a1b2c3d4: answered, {} bytes", sealed.len())), "{log}");
    for secret in [&sealed, &approval, &made("identity"), &made("sealed_started")] {
        assert!(!log.contains(&base64url(secret)[4..24]) && !log.contains(&crate::util::base64(secret)[4..24]));
    }
    assert!(!log.contains("4821"), "not even the request's number: {log}");
    room.end().await;
}

/// The largest message there is goes through, each way, and no byte more.
#[tokio::test]
async fn sizes_have_their_limits() {
    let room = Room::paired("b", vec![canned(200, SENT)]).await;
    let mut sudo = room.asks().await;
    let largest = vec![0xfb; 8273];
    assert_eq!(room.carried(&mut sudo, "root_ask", "phone_ask", &alex(), &largest).await, Ok(largest));
    for (action, message) in [
        ("root_ask", vec![]),
        ("root_ask", vec![1]),
        ("root_ask", [made("phone_ask"), vec![7; 183]].concat()),
        ("root_ask", made("phone_approve")),
        ("root_ask", made("phone_pair")),
        ("root_answer", made("phone_ask")),
        ("root_answer", made("phone_reply")),
        ("root_answer", vec![1, 0]),
        ("root_pair", made("phone_ask")),
        ("root_pair", made("phone_approve")),
        ("root_pair", made("phone_deny")),
        ("root_pair", vec![1, 8]),
    ] {
        assert_eq!(room.says(action, &message, &alex()).await, Err("bad_request".into()), "{action} {message:?}");
    }
    let ask = made("phone_ask");
    for args in [json!({}), json!({"message": 1}), json!({"message": "?"}), json!({"message": crate::util::base64(&ask) + "="}), json!({"message": base64url(&ask) + "\n"}), json!({"message": " ".repeat(1 << 20)})] {
        assert_eq!(room.says_to(0, "root_ask", args, &alex()).await, Err("bad_request".into()));
    }
    assert!(is_quiet(&mut sudo).await, "none of them was passed on");
    // The most that the phone may say.
    let who = alex();
    let longest = [ask, vec![7; 182]].concat();
    assert_eq!(longest.len(), 200);
    let (answer, ()) = tokio::join!(room.says("root_ask", &longest, &who), async {
        assert_eq!(hears(&mut sudo).await, Some((3, longest.clone())));
        // One byte more than any answer may have: the connection ends.
        sudo.write_all(&8275u32.to_be_bytes()).await.unwrap();
        assert_eq!(hears(&mut sudo).await, None);
    });
    assert_eq!(answer, Err("nothing_waits".into()));
    room.end().await;
}

#[tokio::test]
async fn only_the_paired_phone_of_its_account_is_let_in() {
    let room = Room::paired("c", vec![canned(200, SENT)]).await;
    let mut sudo = room.asks().await;
    assert_eq!(room.seen.lock().unwrap()[0].header("authorization"), Some(format!("Bearer {SECRET}a1b2c3d4").as_str()), "the paired phone is the one that is told");
    let tagged = Requester { tagged: true, ..alex() };
    for (action, message) in [("root_ask", "phone_ask"), ("root_answer", "phone_approve"), ("root_answer", "phone_deny")] {
        for (who, code) in [
            (app("b1b2c3d4", Some(ALEX)), "not_allowed"),
            (app("a1b2c3d4", Some(SAM)), "not_registered"),
            (app("c1b2c3d4", Some(ALEX)), "not_registered"),
            (app("a1b2c3d4", None), "refused"),
            (tagged.clone(), "not_allowed"),
        ] {
            assert_eq!(room.says(action, &made(message), &who).await, Err(code.into()), "{action} {who:?}");
        }
        // Through a server on another computer, which says itself who asks.
        assert_eq!(room.says_to(1, action, json!({"message": base64url(&made(message))}), &alex()).await, Err("not_available".into()));
    }
    // The same id, registered by another account since.
    let mut sams = devices(&room.r)[0].clone();
    sams.owner = SAM.into();
    let own = room.r.store.lock().unwrap().register(sams).map(|_| ());
    assert_eq!(own, Ok(()));
    assert_eq!(room.says("root_ask", &made("phone_ask"), &app("a1b2c3d4", Some(SAM))).await, Err("not_allowed".into()));
    assert!(is_quiet(&mut sudo).await, "nothing of that reached the computer");
    drop(sudo);
    let mut next = room.sudo(1, &[0, 0, 0, 1]).await;
    assert_eq!((hears(&mut next).await, hears(&mut next).await), (Some((2, vec![])), None), "and Sam's phone is told nothing");
    room.end().await;
}

#[tokio::test]
async fn a_pairing_is_made_with_one_phone_which_takes_the_place_of_the_last() {
    let room = Room::paired("d", vec![canned(200, SENT)]).await;
    let mut computer = room.pairing().await;
    assert!(is_quiet(&mut computer).await && room.seen.lock().unwrap().is_empty(), "no push for a pairing");
    // Nothing is stored before its keys: both may look.
    for who in [&alex(), &other()] {
        assert_eq!(room.carried(&mut computer, "root_pair", "phone_pair", who, &made("commitment")).await, Ok(made("commitment")));
    }
    assert_eq!(room.carried(&mut computer, "root_pair", "phone_reply", &other(), &made("offer")).await, Ok(made("offer")));
    for message in ["phone_pair", "phone_reply", "phone_confirm", "phone_is_paired"] {
        assert_eq!(room.says("root_pair", &made(message), &alex()).await, Err("not_allowed".into()), "{message}");
    }
    assert!(room.may_ask(&alex()).await && !room.may_ask(&other()).await, "a pairing is no command, and this one is not signed");
    // Both are in the file before the computer has the confirmation.
    let (confirm, who) = (made("phone_confirm"), other());
    let (confirmed, ()) = tokio::join!(room.says("root_pair", &confirm, &who), async {
        assert_eq!(hears(&mut computer).await, Some((3, confirm.clone())));
        assert_eq!((room.kept(), room.after_a_restart()), (vec!["a1b2c3d4".into(), "b1b2c3d4".into()], room.r.root.phone_ids()));
        tells(&mut computer, 3, NOTHING).await;
    });
    assert_eq!(confirmed, Ok(vec![]));
    // While the digits are not typed the answer is empty, and either may be the paired one.
    assert_eq!(room.carried(&mut computer, "root_pair", "phone_is_paired", &other(), NOTHING).await, Ok(vec![]));
    assert!(room.may_ask(&alex()).await && room.may_ask(&other()).await);
    // The root program is gone right after it has said that the pairing is made.
    let is_paired = made("phone_is_paired");
    let (paired, ()) = tokio::join!(room.says("root_pair", &is_paired, &who), async {
        assert_eq!(hears(&mut computer).await, Some((3, is_paired.clone())));
        tells(&mut computer, 3, &made("sealed_paired")).await;
        drop(computer);
    });
    assert_eq!(paired, Ok(made("sealed_paired")));
    room.is_free().await;
    assert!(!room.may_ask(&alex()).await && room.may_ask(&other()).await);
    drop(room.asks().await);
    assert_eq!(room.told(), ["b1b2c3d4"]);
    // It outlives this Beacon, holds no key, and is for this account only.
    let mode = std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(room.file()).unwrap().permissions());
    assert_eq!(mode & 0o777, 0o600);
    let kept: Value = serde_json::from_slice(&std::fs::read(room.file()).unwrap()).unwrap();
    assert_eq!(kept, json!([{"device_id": "b1b2c3d4", "owner": ALEX, "at": room.r.servers[0].at()}]));
    assert_eq!(room.after_a_restart(), ["b1b2c3d4"]);
    room.end().await;
}

/// The root program may never get the confirmation then, so nothing has changed.
#[tokio::test]
async fn a_pairing_stops_when_the_new_phone_cannot_be_saved() {
    let room = Room::paired("m", vec![canned(200, SENT)]).await;
    let mut computer = room.offered(&other()).await;
    room.unsaved(async {
        assert_eq!(room.says("root_pair", &made("phone_confirm"), &other()).await, Err("not_saved".into()));
        assert_eq!(hears(&mut computer).await, None, "the computer gets no confirmation, and the attempt is over");
        room.is_free().await;
    })
    .await;
    assert_eq!(room.says("root_pair", &made("phone_confirm"), &other()).await, Err("nothing_waits".into()));
    assert!(room.may_ask(&alex()).await && !room.may_ask(&other()).await);
    assert_eq!((room.kept(), room.after_a_restart()), (vec!["a1b2c3d4".into()], vec!["a1b2c3d4".into()]));
    drop(room.asks().await);
    room.is_free().await;
    assert_eq!(room.told(), ["a1b2c3d4"]);
    // And the next attempt goes through.
    room.pairs(&other()).await;
    assert_eq!(room.kept(), ["b1b2c3d4"]);
    room.end().await;
}

/// The connection breaks after the confirmation, so nobody here knows which phone the root program
/// has. The approval that it takes shows it.
#[tokio::test]
async fn both_phones_are_told_until_one_of_them_shows_that_it_is_the_paired_one() {
    for (tag, paired, not) in [("n", alex(), other()), ("o", other(), alex())] {
        let room = Room::paired(tag, vec![canned(200, SENT)]).await;
        let mut computer = room.offered(&other()).await;
        assert_eq!(room.carried(&mut computer, "root_pair", "phone_confirm", &other(), NOTHING).await, Ok(vec![]));
        drop(computer);
        room.is_free().await;
        assert_eq!(room.after_a_restart(), ["a1b2c3d4", "b1b2c3d4"]);
        let mut sudo = room.asks().await;
        assert_eq!(room.told(), ["a1b2c3d4", "b1b2c3d4"]);
        // Neither a request that is read nor an approval without effect says who is paired.
        for who in [&paired, &not] {
            assert_eq!(room.carried(&mut sudo, "root_ask", "phone_ask", who, &made("sealed_request")).await, Ok(made("sealed_request")));
        }
        assert_eq!(room.carried(&mut sudo, "root_answer", "phone_approve", &not, NOTHING).await, Ok(vec![]));
        assert_eq!(room.kept().len(), 2);
        assert_eq!(room.carried(&mut sudo, "root_answer", "phone_approve", &paired, &made("sealed_started")).await, Ok(made("sealed_started")));
        let id = paired.device_id().unwrap();
        assert_eq!((room.kept(), room.r.root.phone_ids()), (vec![id.to_string()], vec![id.to_string()]));
        drop(sudo);
        room.is_free().await;
        assert!(room.may_ask(&paired).await && !room.may_ask(&not).await);
        room.end().await;
    }
}

#[tokio::test]
async fn a_pairing_that_is_made_counts_though_its_end_cannot_be_saved() {
    let room = Room::paired("p", vec![canned(200, SENT)]).await;
    let mut computer = room.offered(&other()).await;
    assert_eq!(room.carried(&mut computer, "root_pair", "phone_confirm", &other(), NOTHING).await, Ok(vec![]));
    let paired = room.unsaved(room.carried(&mut computer, "root_pair", "phone_is_paired", &other(), &made("sealed_paired"))).await;
    assert_eq!(paired, Ok(made("sealed_paired")), "the root program says it once only");
    drop(computer);
    room.is_free().await;
    assert!(!room.may_ask(&alex()).await && room.may_ask(&other()).await);
    assert_eq!(room.after_a_restart(), ["a1b2c3d4", "b1b2c3d4"], "with the new phone among them");
    // The next approval saves it.
    let mut sudo = room.asks().await;
    assert_eq!(room.carried(&mut sudo, "root_answer", "phone_approve", &other(), &made("sealed_started")).await, Ok(made("sealed_started")));
    assert_eq!(room.kept(), ["b1b2c3d4"]);
    room.end().await;
}

#[tokio::test]
async fn there_are_never_more_than_two_phones_and_a_late_word_counts() {
    let room = Room::paired("q", vec![canned(200, SENT)]).await;
    let mut third = devices(&room.r)[0].clone();
    (third.device_id, third.push_secret) = ("c1b2c3d4".into(), format!("{SECRET}c1b2c3d4"));
    room.r.store.lock().unwrap().register(third).unwrap();
    let third = app("c1b2c3d4", Some(ALEX));
    // The second phone's attempt, whose end nobody heard, gives way to the third's. The one that
    // was paired before them stays.
    for (who, both) in [(&other(), ["a1b2c3d4", "b1b2c3d4"]), (&alex(), ["a1b2c3d4", "b1b2c3d4"]), (&third, ["a1b2c3d4", "c1b2c3d4"])] {
        let mut computer = room.offered(who).await;
        assert_eq!(room.carried(&mut computer, "root_pair", "phone_confirm", who, NOTHING).await, Ok(vec![]));
        assert_eq!((room.kept(), room.r.root.phone_ids()), (both.map(String::from).to_vec(), both.map(String::from).to_vec()));
        drop(computer);
        room.is_free().await;
    }
    // The word that it is paired comes after the phone stopped waiting for it.
    let mut computer = room.offered(&third).await;
    let ask = made("phone_is_paired");
    let (late, ()) = tokio::join!(room.says("root_pair", &ask, &third), async {
        assert_eq!(hears(&mut computer).await, Some((3, ask.clone())));
        tokio::time::pause();
    });
    tokio::time::resume();
    assert_eq!(late, Err("timed_out".into()));
    tells(&mut computer, 3, &made("sealed_paired")).await;
    drop(computer);
    room.is_free().await;
    assert_eq!((room.kept(), room.r.root.phone_ids()), (vec!["c1b2c3d4".into()], vec!["c1b2c3d4".into()]));
    // A file with more than two is none of Beacon's.
    std::fs::write(room.file(), json!(["a", "b", "c"].map(|id| json!({"device_id": id, "owner": ALEX, "at": ""}))).to_string()).unwrap();
    assert!(room.after_a_restart().is_empty());
    room.end().await;
}

#[tokio::test]
async fn one_message_is_under_way_and_a_late_answer_is_not_taken_for_the_next() {
    let room = Room::paired("e", vec![canned(200, SENT)]).await;
    let mut sudo = room.asks().await;
    let (ask, who) = (made("phone_ask"), alex());
    let (late, ()) = tokio::join!(room.says("root_ask", &ask, &who), async {
        assert_eq!(hears(&mut sudo).await, Some((3, ask.clone())));
        assert_eq!(room.says("root_answer", &made("phone_approve"), &alex()).await, Err("busy".into()));
        tokio::time::pause();
    });
    tokio::time::resume();
    assert_eq!(late, Err("timed_out".into()));
    // The answer still comes. Until then nothing else is passed on.
    assert_eq!(room.says("root_answer", &made("phone_deny"), &alex()).await, Err("busy".into()));
    assert!(is_quiet(&mut sudo).await);
    tells(&mut sudo, 3, b"late").await;
    assert!(until(|| room.r.root.is_idle()).await);
    assert_eq!(room.carried(&mut sudo, "root_ask", "phone_ask", &alex(), b"new").await, Ok(b"new".to_vec()));
    // An answer to nothing ends the connection: it would be taken for the next one's.
    tells(&mut sudo, 3, b"odd").await;
    assert_eq!(hears(&mut sudo).await, None);
    room.end().await;
}

#[tokio::test]
async fn one_program_waits_and_the_others_are_told_that_no_phone_can_be_asked() {
    let room = Room::paired("f", vec![canned(200, SENT)]).await;
    let mut sudo = room.asks().await;
    for (kind, body) in [(1, &[0, 0, 0, 2][..]), (2, NOTHING)] {
        let mut other = room.sudo(kind, body).await;
        assert_eq!((hears(&mut other).await, hears(&mut other).await), (Some((2, vec![])), None));
    }
    // Three that say nothing hold the rest of the room, and a fifth is let go at once.
    let mut silent = vec![];
    for _ in 0..3 {
        silent.push(LocalStream::connect(room.dir.join("root.sock")).await.unwrap());
    }
    let mut fifth = LocalStream::connect(room.dir.join("root.sock")).await.unwrap();
    let gone = tokio::time::timeout(Duration::from_secs(3), hears(&mut fifth)).await;
    assert_eq!(gone, Ok(None), "at once, and not after the time to say something");
    assert_eq!(room.carried(&mut sudo, "root_ask", "phone_ask", &alex(), b"x").await, Ok(b"x".to_vec()), "the first still waits");
    drop((silent, sudo));
    room.is_free().await;
    // What is no request is let go, and holds nobody up.
    for (kind, body) in [(1, NOTHING), (1, &[0; 5][..]), (2, &[0][..]), (3, &[1, 7][..]), (0, NOTHING)] {
        let mut odd = room.sudo(kind, body).await;
        assert_eq!(hears(&mut odd).await, None, "{kind} {body:?}");
    }
    for length in [0u32, 8275, u32::MAX] {
        let mut odd = LocalStream::connect(room.dir.join("root.sock")).await.unwrap();
        odd.write_all(&length.to_be_bytes()).await.unwrap();
        assert_eq!(hears(&mut odd).await, None, "{length}");
    }
    assert_eq!(room.seen.lock().unwrap().len(), 1, "only one of all these rang");
    drop(room.asks().await);
    room.end().await;
}

/// The command is not asked for, at once, and `pteron-sudo` says so.
#[tokio::test]
async fn without_a_phone_that_can_be_told_the_request_ends() {
    async fn refused(room: &Room, why: &str) {
        let mut sudo = room.sudo(1, &[0, 0, 0, 1]).await;
        assert_eq!((hears(&mut sudo).await, hears(&mut sudo).await), (Some((2, vec![])), None), "{why}");
        room.is_free().await;
    }
    let room = Room::new("g", vec![canned(200, SENT)]).await;
    refused(&room, "no phone is paired").await;
    room.pairs(&alex()).await;
    room.r.store.lock().unwrap().set_paused("a1b2c3d4", true).unwrap();
    refused(&room, "its notifications are paused").await;
    room.r.store.lock().unwrap().set_paused("a1b2c3d4", false).unwrap();
    let with = |version: u64| {
        let mut store = room.r.store.lock().unwrap();
        let mut d = store.get("a1b2c3d4").unwrap().clone();
        d.push_version = version;
        store.register(d).unwrap();
    };
    with(crate::push::CHOOSES);
    refused(&room, "its app is from before this").await;
    with(crate::push::ROOTS);
    assert_eq!(room.seen.lock().unwrap().len(), 0);
    // The phone's allowance of pushes, which a program that goes on asking uses up.
    for _ in 0..10 {
        drop(room.asks().await);
        room.is_free().await;
    }
    refused(&room, "too many pushes").await;
    assert_eq!(room.seen.lock().unwrap().len(), 10);
    room.r.store.lock().unwrap().remove("a1b2c3d4").unwrap();
    refused(&room, "it is not registered any more").await;
    room.end().await;

    // A gateway from before this, one that holds what it must not, and none.
    let odd = [(400, r#"{"error":"invalid_request"}"#), (202, HELD), (502, r#"{"error":"apns_unreachable"}"#), (429, r#"{"error":"rate_limited"}"#)];
    let room = Room::paired("h", odd.iter().map(|(status, body)| canned(*status, body)).collect()).await;
    for (n, (status, _)) in odd.iter().enumerate() {
        refused(&room, &format!("the gateway answers {status}")).await;
        assert_eq!(room.seen.lock().unwrap().len(), n + 1, "it is asked once");
    }
    room.end().await;
}

/// The phone has the push before the gateway's answer is here, or in its place.
#[tokio::test]
async fn a_phone_that_came_already_is_not_sent_away_by_a_late_fault() {
    let after = Arc::new(tokio::sync::Notify::new());
    let mut late = canned(502, r#"{"error":"apns_unreachable"}"#);
    late.after = Some(after.clone());
    let room = Room::paired("i", vec![late]).await;
    let mut sudo = room.sudo(1, &[0, 0, 0, 1]).await;
    assert!(until(|| room.seen.lock().unwrap().len() == 1).await);
    assert_eq!(room.carried(&mut sudo, "root_ask", "phone_ask", &alex(), b"x").await, Ok(b"x".to_vec()));
    after.notify_one();
    assert_eq!(hears(&mut sudo).await, Some((1, vec![])));
    assert_eq!(room.carried(&mut sudo, "root_answer", "phone_deny", &alex(), NOTHING).await, Ok(vec![]));
    room.end().await;
}

/// Beacon's end of a connection that the program closes once `closed` is true: nothing can be
/// written to it any more, and what the program said last is still in it.
struct Closing {
    io: LocalStream,
    closed: Arc<AtomicBool>,
}

impl tokio::io::AsyncRead for Closing {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context, buf: &mut tokio::io::ReadBuf) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_read(cx, buf)
    }
}

impl tokio::io::AsyncWrite for Closing {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context, bytes: &[u8]) -> Poll<std::io::Result<usize>> {
        if self.closed.load(Ordering::SeqCst) {
            return Poll::Ready(Err(std::io::ErrorKind::BrokenPipe.into()));
        }
        Pin::new(&mut self.io).poll_write(cx, bytes)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(cx)
    }
}

/// The command runs and `pteron-sudo` has closed the connection before the gateway answers, and
/// Beacon hears of the gateway first.
#[tokio::test]
async fn a_late_gateway_does_not_cost_the_phone_the_last_answer() {
    for (tag, status) in [("r", 200), ("s", 502)] {
        let after = Arc::new(tokio::sync::Notify::new());
        let late = crate::net::testing::Canned { after: Some(after.clone()), ..canned(status, SENT) };
        let room = Room::paired(tag, vec![late]).await;
        capture_log();
        let ((mut sudo, io), closed) = (LocalStream::pair().unwrap(), Arc::new(AtomicBool::new(false)));
        let (r, beacons) = (room.r.clone(), Closing { io, closed: closed.clone() });
        tokio::spawn(async move { r.root_visit(beacons).await });
        tells(&mut sudo, 1, &[0, 0, 0, 1]).await;
        assert!(until(|| room.seen.lock().unwrap().len() == 1).await);
        let (approval, who) = (made("phone_approve"), alex());
        let (answer, ()) = tokio::join!(room.says("root_answer", &approval, &who), async {
            assert_eq!(hears(&mut sudo).await, Some((3, approval.clone())));
            closed.store(true, Ordering::SeqCst);
            after.notify_one();
            assert!(until(|| captured_log().contains("push of a root command to")).await);
            tells(&mut sudo, 3, &made("sealed_started")).await;
            drop(sudo);
        });
        assert_eq!(answer, Ok(made("sealed_started")), "{status}");
        room.end().await;
    }
}

/// The phone's wish of the moment counts, not that of when the push was begun.
#[tokio::test]
async fn a_push_is_not_sent_to_a_phone_that_may_not_get_it_any_more() {
    let room = Room::paired("t", vec![canned(200, SENT)]).await;
    let before = devices(&room.r)[0].clone();
    let push = async || room.r.hand_over(&PushMessage::root(DESK_SERVER, &room.r.servers[0].at()), &before).await;
    let now = |change: &dyn Fn(&mut Device)| {
        let mut d = before.clone();
        change(&mut d);
        room.r.store.lock().unwrap().register(d).unwrap();
    };
    room.r.store.lock().unwrap().set_paused("a1b2c3d4", true).unwrap();
    assert!(matches!(push().await, SendResult::Failed(_)), "paused");
    room.r.store.lock().unwrap().set_paused("a1b2c3d4", false).unwrap();
    now(&|d| d.push_version = crate::push::CHOOSES);
    assert!(matches!(push().await, SendResult::Failed(_)), "an older app");
    now(&|d| d.owner = SAM.into());
    assert!(matches!(push().await, SendResult::Failed(_)), "another account");
    assert!(room.seen.lock().unwrap().is_empty());
    now(&|_| ());
    assert!(matches!(push().await, SendResult::Sent(_)));
    room.end().await;
}

/// The phone finds the computer by the server's name, so one that has none yet is no use.
#[tokio::test]
async fn the_server_of_a_push_is_set_up_and_has_a_name() {
    let room = Room::paired("u", vec![canned(200, SENT)]).await;
    let (first, second) = (&room.r.servers[0], &room.r.servers[1]);
    let refused = async |why: &str| {
        let mut sudo = room.sudo(1, &[0, 0, 0, 1]).await;
        assert_eq!((hears(&mut sudo).await, hears(&mut sudo).await), (Some((2, vec![])), None), "{why}");
        room.is_free().await;
    };
    second.st.lock().unwrap().name = "https://second.example.ts.net".into();
    first.st.lock().unwrap().ready = false;
    refused("its set-up is not complete, and the second is on another computer").await;
    second.st.lock().unwrap().endpoint = first.st.lock().unwrap().endpoint.clone();
    drop(room.asks().await);
    room.is_free().await;
    first.st.lock().unwrap().ready = true;
    first.st.lock().unwrap().name = String::new();
    drop(room.asks().await);
    room.is_free().await;
    second.st.lock().unwrap().ready = false;
    refused("the one that is set up has no name").await;
    first.st.lock().unwrap().name = "run/user/1000/rex/server.sock".into();
    refused("it has no Tailscale address and goes by its socket, and the phone gave it no name").await;
    assert_eq!(bodies(&room.seen).iter().map(|b| b["payload"]["server"].clone()).collect::<Vec<_>>(), ["https://second.example.ts.net"; 2]);
    room.end().await;
}

/// A computer that the phone reaches over SSH, by the phone's own name for it, which is read right before the
/// request as for every push.
#[tokio::test]
async fn a_push_names_the_computer_as_the_phone_does() {
    const NAME: &str = "pteron-computer:6B29FC40-CA47-1067-B31D-00DD010662DA";
    const SOCKET: &str = "unix:/home/alex/.local/state/rex/run/server.sock";
    let room = Room::paired("v", vec![canned(200, SENT)]).await;
    let first = &room.r.servers[0];
    let calls = |s: &Arc<Server>, name: Option<&str>| {
        let mut d = devices(&room.r).into_iter().find(|d| d.device_id == "a1b2c3d4").unwrap();
        d.known_as = name.map(|n| (s.at(), n.to_string())).into_iter().collect();
        room.r.store.lock().unwrap().register(d.clone()).unwrap();
        d
    };
    first.st.lock().unwrap().name = SOCKET.into();
    let named = calls(first, Some(NAME));
    let there = async || room.r.act(first, "helper_status", &json!({}), &alex()).await.0.unwrap().get("root").cloned();
    assert_eq!(there().await, Some(json!(std::env::consts::ARCH)));
    drop(room.asks().await);
    room.is_free().await;
    let body = bodies(&room.seen).remove(0);
    assert_eq!(body["payload"], json!({"aps": {"category": "ROOT_REQUEST"}, "server": NAME}));
    assert_eq!(gateway_problem(&body, now() as i64), None);

    // The name was taken back after the push was made: the path of the socket never leaves.
    let push = room.r.root_push(&named, first).unwrap();
    calls(first, None);
    assert!(matches!(room.r.hand_over(&push, &named).await, SendResult::Failed(_)));
    assert_eq!((there().await, room.seen.lock().unwrap().len()), (None, 1));
    // The name of a server on another computer is none for this one.
    calls(&room.r.servers[1], Some(NAME));
    assert_eq!(there().await, None);
    room.end().await;
}

/// The app has this computer twice, by two of its Rex servers. It has the keys of the pairing for the one it was
/// paired through, so a push from the other would open a computer that can't answer.
#[tokio::test]
async fn a_push_comes_from_the_server_the_phone_was_paired_through() {
    let room = Room::new("x", vec![canned(200, SENT)]).await;
    let (first, second) = (&room.r.servers[0], &room.r.servers[1]);
    second.st.lock().unwrap().endpoint = Endpoint::parse(&format!("unix:{}", room.dir.join("other").display()));
    let mut d = devices(&room.r).into_iter().find(|d| d.device_id == "a1b2c3d4").unwrap();
    d.known_as = [(first.at(), "pteron-computer:1".to_string()), (second.at(), "pteron-computer:2".to_string())].into();
    room.r.store.lock().unwrap().register(d).unwrap();
    let ask = json!({"message": base64url(&made("phone_ask"))});
    for (server, name) in [(1, "pteron-computer:2"), (0, "pteron-computer:1")] {
        room.pairs_through(server, &alex()).await;
        assert_eq!(room.kept(), ["a1b2c3d4"], "the same phone, and one pairing");
        drop(room.asks().await);
        room.is_free().await;
        let told: Vec<Value> = bodies(&room.seen).iter().map(|b| b["payload"]["server"].clone()).collect();
        assert_eq!(told.last().unwrap(), name);
        assert_eq!(told.len(), 2 - server, "one push for a command");
        assert_eq!(room.says_to(server, "root_ask", ask.clone(), &alex()).await, Err("nothing_waits".into()));
        assert_eq!(room.says_to(1 - server, "root_ask", ask.clone(), &alex()).await, Err("not_allowed".into()));
    }
    // Without that server there is none to ask, though the other is there.
    first.st.lock().unwrap().ready = false;
    let mut sudo = room.sudo(1, &[0, 0, 0, 1]).await;
    assert_eq!(hears(&mut sudo).await, Some((2, vec![])));
    assert_eq!(room.seen.lock().unwrap().len(), 2);
    room.end().await;
}

/// The phone was paired through Tailscale and comes over SSH now: it is registered to another identity, and
/// what it was allowed doesn't go over (`is_own_user`). It has to be paired again.
#[tokio::test]
async fn a_phone_that_changed_its_way_here_is_paired_again() {
    let room = Room::paired("w", vec![canned(200, SENT)]).await;
    let own = format!("peer:{}", crate::platform::user_id());
    let mut d = devices(&room.r).into_iter().find(|d| d.device_id == "a1b2c3d4").unwrap();
    d.owner = own.clone();
    room.r.store.lock().unwrap().register(d).unwrap();
    let mut sudo = room.sudo(1, &[0, 0, 0, 1]).await;
    assert_eq!(hears(&mut sudo).await, Some((2, vec![])));
    room.is_free().await;
    let me = app("a1b2c3d4", Some(&own));
    assert_eq!(room.says("root_ask", &made("phone_ask"), &me).await, Err("not_allowed".into()));
    room.pairs(&me).await;
    drop(room.asks().await);
    room.end().await;
}

#[tokio::test]
async fn a_phone_without_words_has_the_computers_name_left_out() {
    let room = Room::paired("j", vec![canned(200, SENT)]).await;
    room.r.store.lock().unwrap().set_private("a1b2c3d4", ALEX, true).unwrap();
    drop(room.asks().await);
    let body = bodies(&room.seen).remove(0);
    assert_eq!((&body["private"], &body["payload"]), (&json!(true), &json!({"aps": {"category": "ROOT_REQUEST"}, "server": DESK_SERVER})));
    assert_eq!(gateway_problem(&body, now() as i64), None);
    room.end().await;
}

/// A computer that can't have the root program has nothing of this, and one that can says so to a
/// phone of its own only.
#[tokio::test]
async fn the_status_and_the_actions_say_whether_there_can_be_a_root_program() {
    let room = Room::new("k", vec![canned(200, SENT)]).await;
    let s = &room.r.servers[0];
    assert_eq!(status(&room.r, &alex()).await.get("root"), None, "not without knowing the server");
    let told = async |s: &Server, who: &Requester| room.r.act(s, "helper_status", &json!({}), who).await.0.unwrap().get("root").cloned();
    assert_eq!(told(s, &alex()).await, Some(json!(std::env::consts::ARCH)));
    assert_eq!(told(&room.r.servers[1], &alex()).await, None);
    assert_eq!(told(s, &app("c1b2c3d4", Some(ALEX))).await, None);
    assert_eq!(told(s, &Requester { tagged: true, ..alex() }).await, None);
    let address = std::mem::replace(&mut s.st.lock().unwrap().name, "run/user/1000/rex/server.sock".into());
    assert_eq!(told(s, &alex()).await, None, "no push could name this computer");
    s.st.lock().unwrap().name = address;
    assert_eq!(told(s, &alex()).await, Some(json!(std::env::consts::ARCH)));
    room.r.root.close();
    assert_eq!(told(s, &alex()).await, None);
    assert_eq!(room.says("root_pair", &made("phone_pair"), &alex()).await, Err("not_supported".into()));
    assert!(until(|| !room.dir.join("root.sock").exists()).await, "and nobody can knock");
    let names = |roots: bool| actions(roots).as_array().unwrap().iter().map(|a| a["name"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert_eq!(names(true)[..19], names(false));
    assert_eq!(names(true)[19..], ["root_ask", "root_answer", "root_pair"]);
    room.end().await;
}

/// The two writers of the fixtures and Beacon mean the same by a message's number.
#[tokio::test]
async fn every_message_of_the_phone_has_one_action() {
    let room = Room::new("l", vec![canned(200, SENT)]).await;
    room.pairs(&alex()).await;
    for file in [include_str!("../../../../Root/fixtures/rust.json"), include_str!("../../../../Root/fixtures/swift.json")] {
        for (name, of) in [
            ("phone_ask", "root_ask"),
            ("phone_approve", "root_answer"),
            ("phone_deny", "root_answer"),
            ("phone_pair", "root_pair"),
            ("phone_reply", "root_pair"),
            ("phone_confirm", "root_pair"),
            ("phone_is_paired", "root_pair"),
        ] {
            for action in ["root_ask", "root_answer", "root_pair"] {
                let code = if action == of { "nothing_waits" } else { "bad_request" };
                assert_eq!(room.says(action, &fixture(file, name), &alex()).await, Err(code.into()), "{name} {action}");
            }
        }
        for answer in ["sealed_request", "sealed_started", "sealed_not_run", "sealed_paired", "offer", "commitment"] {
            assert!(fixture(file, answer).len() <= 8273);
        }
    }
    room.end().await;
}

/// On Linux with systemd, and nowhere else. A dry run leaves the door of the Beacon beside it.
#[tokio::test]
async fn the_door_is_where_the_root_program_looks_for_it() {
    use std::os::unix::fs::PermissionsExt;
    let dir = temp("door");
    let door = dir.join("root.sock");
    let can = cfg!(target_os = "linux") && std::path::Path::new("/run/systemd/system").exists();
    let mut dry = relay_watching(vec![None], &dir, true, Sender::DryRun, &[GATEWAY]);
    Arc::get_mut(&mut dry).unwrap().state_is_usual = true;
    std::fs::write(&door, "another Beacon's").unwrap();
    dry.root_start();
    assert!(!dry.root.is_open());
    assert_eq!(std::fs::read(&door).unwrap(), b"another Beacon's");
    let r = relay_with(&dir, false, Sender::Gateway, &[GATEWAY]);
    r.root_start();
    assert_eq!(r.root.is_open(), can);
    if can {
        assert_eq!(std::fs::metadata(&door).unwrap().permissions().mode() & 0o777, 0o600);
        let mut sudo = LocalStream::connect(&door).await.unwrap();
        tells(&mut sudo, 1, &[0, 0, 0, 1]).await;
        assert_eq!(hears(&mut sudo).await, Some((2, vec![])), "no phone is paired");
    }
    std::fs::remove_dir_all(dir).unwrap();
}
