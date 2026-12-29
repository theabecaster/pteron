//! What a phone calls a server it reaches over SSH (`known_as`), and the registration it takes over from
//! its days on Tailscale.

use super::*;

const NAME: &str = "pteron-computer:6B29FC40-CA47-1067-B31D-00DD010662DA";
const OTHER: &str = "pteron-computer:0E984725-C51C-4BF4-9960-E1C80E27ABA0";
/// Where a server is, which is also what Beacon itself calls one without Tailscale.
const HERE: &str = "unix:/home/alex/.local/state/rex/run/server.sock";

/// The identity a phone has over SSH in the account Beacon runs in.
fn own() -> String {
    format!("peer:{}", crate::platform::user_id())
}

/// Reached at `at`, and named as Beacon names it without Tailscale.
fn place(s: &Server, at: &str) {
    let mut st = s.st.lock().unwrap();
    (st.endpoint, st.name) = (Endpoint::parse(at), at.into());
}

fn args(gateway: &str, known_as: Value) -> Value {
    let mut args = register_args();
    (args["gateway"], args["known_as"]) = (json!(gateway), known_as);
    args
}

async fn asks(r: &Relay, s: &Server, args: &Value, identity: &str) -> Result<Value, Value> {
    r.act(s, "register_push", args, &app("a1b2c3d4", Some(identity))).await.0
}

fn question(server: &str) -> PushIntent {
    let mut i = desk_event(PushCategory::Blocked, "claude");
    i.block.server = server.into();
    i
}

/// A relay with a server for each address, at a gateway that takes all.
async fn relay_at(tag: &str, places: &[&str]) -> (Arc<Relay>, SeenLog, PathBuf, String) {
    let dir = temp(tag);
    let (base, seen) = serve(vec![canned(200, "{}")]).await;
    let r = relay_watching(vec![None; places.len()], &dir, false, Sender::Gateway, &[&base]);
    for (s, at) in r.servers.iter().zip(places) {
        place(s, at);
    }
    (r, seen, dir, base)
}

/// `server` and `thread-id` of every push.
fn names(seen: &SeenLog) -> Vec<(String, String)> {
    let text = |v: &Value| v.as_str().unwrap().to_string();
    bodies(seen).iter().map(|b| (text(&b["payload"]["server"]), text(&b["payload"]["aps"]["thread-id"]))).collect()
}

fn both(name: &str) -> (String, String) {
    (name.into(), name.into())
}

#[tokio::test]
async fn a_push_names_the_server_as_the_phone_does_and_nothing_else_changes() {
    let (r, seen, dir, base) = relay_at("known-golden", &[HERE]).await;
    let s = r.servers[0].clone();
    // Another phone on the same Beacon, which gave no name.
    r.store().register(phone("ffff0000", &base)).unwrap();
    asks(&r, &s, &args(&base, json!(NAME)), &own()).await.unwrap();
    desk_push(&r, &question(HERE), false, &[], moment(0.0)).await;
    assert_eq!(names(&seen), [both(HERE), both(NAME)]);
    let mut all = bodies(&seen);
    let golden = json!({
        "aps": {"alert": {"title": "Claude · Rex", "body": "Which database?"}, "category": "AGENT_BLOCKED",
            "interruption-level": "time-sensitive", "sound": "default", "thread-id": NAME},
        "server": NAME, "session_id": "session:1", "block_id": "block:b1",
    });
    assert_eq!(all[1]["payload"], golden);
    // The path has the account's name, and none of it leaves for this phone.
    assert!(!all[1].to_string().contains("alex"), "{}", all[1]);
    let named = all.pop().unwrap();
    let mut plain = all.pop().unwrap();
    (plain["payload"]["server"], plain["payload"]["aps"]["thread-id"]) = (json!(NAME), json!(NAME));
    assert_eq!(plain, named);

    // One without words, and a test, whose stack is its own.
    r.act(&s, "set_push_private", &json!({"private": true}), &app("a1b2c3d4", Some(&own()))).await.0.unwrap();
    let mut done = desk_event(PushCategory::Done, "claude");
    (done.block.server, done.block.block_id) = (HERE.into(), "block:b2".into());
    desk_push(&r, &done, false, &[], moment(60.0)).await;
    r.act(&s, "send_test", &json!({}), &app("a1b2c3d4", Some(&own()))).await.0.unwrap();
    let all = names(&seen);
    assert_eq!(all[all.len() - 2..], [both(NAME), (NAME.into(), crate::push::TEST_THREAD.into())]);
    std::fs::remove_dir_all(dir).unwrap();
}

/// The request's buttons and where a tap goes depend on the same `server`.
#[test]
fn a_request_keeps_all_but_the_servers_name() {
    let mut m = PushMessage::compose(&question(HERE), &BlockContext::default()).stacked();
    for (whole, needed) in [(Some("ls\nIn ~/x".to_string()), true), (None, false)] {
        m.ask = Some(crate::push::Ask { id: "00112233445566ff".into(), whole, kind: None, needed });
        let (mut before, after) = (m.payload(), m.known_as(NAME).payload());
        (before["server"], before["aps"]["thread-id"]) = (json!(NAME), json!(NAME));
        assert_eq!(before, after);
        assert_eq!((after["ask"] == "00112233445566ff", after["opens"] == "pane"), (true, needed));
    }
    // A name longer than a stack's may be is still the server's.
    m.server = format!("unix:///{}", "x".repeat(300));
    assert_eq!(m.clone().stacked().known_as(NAME).thread_id, NAME);
}

#[tokio::test]
async fn one_phone_on_two_servers_gets_each_ones_own_name() {
    const THERE: &str = "unix:/home/alex/second.sock";
    let (r, seen, dir, base) = relay_at("known-two", &[HERE, THERE]).await;
    asks(&r, &r.servers[0], &args(&base, json!(NAME)), &own()).await.unwrap();
    asks(&r, &r.servers[1], &args(&base, json!(OTHER)), &own()).await.unwrap();
    assert_eq!(devices(&r).len(), 1);
    for at in [HERE, THERE] {
        desk_push(&r, &question(at), false, &[], moment(0.0)).await;
    }
    assert_eq!(names(&seen), [both(NAME), both(OTHER)]);
    // The names are in the file, and stay with the servers when one of them is called otherwise.
    let again = relay_watching(vec![None, None], &dir, false, Sender::Gateway, &[&base]);
    place(&again.servers[0], THERE);
    place(&again.servers[1], HERE);
    again.adopt_name(&again.servers[1], DESK_SERVER);
    desk_push(&again, &question(DESK_SERVER), false, &[], moment(60.0)).await;
    assert_eq!(names(&seen)[2..], [both(NAME)]);
    // One without a name takes back its own server's alone.
    asks(&again, &again.servers[0], &args(&base, Value::Null), &own()).await.unwrap();
    assert_eq!(devices(&again)[0].known_as.iter().collect::<Vec<_>>(), [(&HERE.to_string(), &NAME.to_string())]);
    assert_eq!(again.unregister(&again.servers[0], &json!({"device_id": "a1b2c3d4"}), &app("a1b2c3d4", Some(&own())), &own()), Ok(json!({"removed": true})));
    asks(&again, &again.servers[0], &args(&base, Value::Null), &own()).await.unwrap();
    assert!(devices(&again)[0].known_as.is_empty());
    assert!(!std::fs::read_to_string(dir.join("devices.json")).unwrap().contains("known_as"), "a phone without one is written as before");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_name_that_is_none_is_left_out_and_not_logged() {
    let (r, seen, dir, base) = relay_at("known-bad", &[HERE]).await;
    let s = r.servers[0].clone();
    capture_log();
    for bad in [json!(""), json!("zz bad"), json!("zz\nbad"), json!("zzbäd"), json!("z".repeat(129)), json!(7), json!({"zz": "bad"})] {
        asks(&r, &s, &args(&base, json!(NAME)), &own()).await.unwrap();
        asks(&r, &s, &args(&base, bad.clone()), &own()).await.unwrap();
        assert!(devices(&r)[0].known_as.is_empty(), "{bad}");
    }
    desk_push(&r, &question(HERE), false, &[], moment(0.0)).await;
    assert_eq!(names(&seen), [both(HERE)]);
    let log = captured_log();
    assert_eq!(log.matches("is not 1 to 128 visible ASCII characters").count(), 7);
    assert!(!log.contains("zz"), "{log}");
    asks(&r, &s, &args(&base, json!("z".repeat(128))), &own()).await.unwrap();
    assert_eq!(devices(&r)[0].known_as.len(), 1);
    std::fs::remove_dir_all(dir).unwrap();
}

/// Beacon goes on calling the server what it did, so what it holds is neither lost nor sent twice.
#[tokio::test]
async fn a_question_that_waits_while_the_phone_gives_a_name_goes_once_and_by_it() {
    let (r, seen, dir, base) = relay_at("known-held", &[HERE]).await;
    let s = r.servers[0].clone();
    asks(&r, &s, &args(&base, Value::Null), &own()).await.unwrap();
    desk_push(&r, &question(HERE), true, &[], moment(0.0)).await;
    assert_eq!((held(&r), sent(&seen)), (1, 0));
    asks(&r, &s, &args(&base, json!(NAME)), &own()).await.unwrap();
    // The same question told again finds the one that is held.
    desk_push(&r, &question(HERE), true, &[], moment(1.0)).await;
    assert_eq!((held(&r), r.holds.lock().unwrap().parked()[0].intent.block.server.as_str()), (1, HERE));
    r.release(Some(SendKind::Away)).await;
    r.release(Some(SendKind::Away)).await;
    assert_eq!((held(&r), names(&seen)), (0, vec![both(NAME)]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn only_beacons_own_user_on_this_computer_takes_over_a_phone() {
    let (r, _, dir, base) = relay_at("known-owner", &[HERE, "https://studio.example.ts.net"]).await;
    let (here, away) = (r.servers[0].clone(), r.servers[1].clone());
    asks(&r, &here, &args(&base, Value::Null), ALEX).await.unwrap();
    r.store().allow("a1b2c3d4", serde_json::from_value(json!({"allows": ["choices"], "key": "k"})).ok()).unwrap();
    assert!(devices(&r)[0].grant.is_some());
    let other_user = format!("peer:{}", crate::platform::user_id() + 1);
    let same_number = format!("tailscale:{}", crate::platform::user_id());
    for (s, who) in [(&here, other_user.as_str()), (&away, &own()), (&here, SAM), (&here, &same_number)] {
        assert_eq!(asks(&r, s, &args(&base, json!(NAME)), who).await.unwrap_err()["code"], "not_your_device", "{who}");
        let gone = r.act(s, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &app("a1b2c3d4", Some(who))).await.0;
        assert_eq!(gone.unwrap(), json!({"removed": false}), "{who}");
    }
    assert!(devices(&r)[0].owner == ALEX && devices(&r)[0].grant.is_some() && devices(&r)[0].known_as.is_empty());

    // The same phone with the same secret, now over SSH. What it was allowed was allowed to the other.
    asks(&r, &here, &args(&base, json!(NAME)), &own()).await.unwrap();
    let d = devices(&r)[0].clone();
    assert_eq!((devices(&r).len(), d.owner, d.grant), (1, own(), None));
    assert_eq!(r.act(&here, "push_presence", &json!({"active": false}), &app("a1b2c3d4", Some(&own()))).await.0.unwrap(), json!({"registered": true}));
    // Not back the same way.
    assert_eq!(asks(&r, &here, &args(&base, Value::Null), ALEX).await.unwrap_err()["code"], "not_your_device");
    // It may also only remove what the other made.
    r.store().register(phone("a1b2c3d4", &base)).unwrap();
    let gone = r.act(&here, "unregister_push", &json!({"device_id": "a1b2c3d4"}), &app("a1b2c3d4", Some(&own()))).await.0;
    assert_eq!((gone.unwrap(), devices(&r).len()), (json!({"removed": true}), 0));
    std::fs::remove_dir_all(dir).unwrap();
}

/// Over SSH the phone is a process of this computer, and that of an app a person could sit at.
#[test]
fn a_phone_over_ssh_is_nobody_at_the_desk() {
    let client = |platform: &str| {
        ClientSnapshot::parse(&json!({"client_id": "client:1", "connection_state": "connected", "info": {"kind": "app", "platform": platform},
            "principal": {"kind": "peer", "transport": "unix", "uid": 501, "gid": 20, "pid": 90}}))
        .unwrap()
    };
    let app = |_| Some(crate::desk::Process { path: "/Applications/Rex.app/Contents/MacOS/Rex".into(), uid: 501, ppid: 1, ..Default::default() });
    let sshd = |_| Some(crate::desk::Process { path: "/usr/libexec/sshd-session".into(), uid: 501, ppid: 1, ..Default::default() });
    assert!(is_local_desktop_app(&client("macos"), 501, &app));
    assert!(!is_local_desktop_app(&client("ios"), 501, &app) && !is_local_desktop_app(&client("macos"), 501, &sshd));
}
