//! Sending a push: one `POST <gateway>/v1/push` per phone, with the secret that phone minted
//! for this helper. The gateway holds the APNs key and the phone's token; the helper holds
//! neither.

use crate::devices::Device;
use crate::info;
use crate::net::{Exchange, Url};
use crate::policy::PushCategory;
use crate::presence::{lease_outcome, LeaseAnswer};
use crate::push::PushMessage;
use crate::util::{now, Json};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

pub const USER_AGENT: &str = concat!("rex-duo-helper/", env!("CARGO_PKG_VERSION"));
/// For the whole request, connect to last byte.
pub const TIMEOUT: Duration = Duration::from_secs(10);
/// How long APNs keeps a push for a phone that is off.
const KEEP_SECONDS: i64 = 3600;
/// The same for a root command, which waits no longer than this. The gateway counts it by its own
/// clock.
const ROOT_KEEP_SECONDS: i64 = 90;

#[derive(Clone, Debug, PartialEq)]
pub enum SendResult {
    /// With Apple's id for the push, when the gateway passed one on.
    Sent(Option<String>),
    /// 410: Apple dropped the phone's token and the gateway deleted the phone with all its
    /// secrets. Forget the registration; the phone has to register again.
    Gone(String),
    /// 202: the gateway held the push (`hold_if_desk`): the person is at a desk that shows the
    /// agent's server. Nothing reached the phone; ask again after these seconds.
    Held(u64),
    /// 401 in the gateway's own words: it does not know this secret. Once can be a fault on
    /// its side, so the relay gives the secret up only when it hears this twice, a minute
    /// apart (`devices::Strikes`).
    Unauthorized,
    /// 429: an allowance is used up, with the seconds the gateway asks to wait
    /// (`Retry-After`), when it says. The push reached no phone.
    Limited(String, Option<u32>),
    /// The push did not get through for a reason that may pass: no network, no answer in time,
    /// a fault at the gateway or at Apple.
    Lost(Loss),
    /// 400 to a finish that names its report: an older gateway doesn't know that. The relay sends
    /// it once more without, if the agent is still finished (`Relay::send_one`).
    Unnamed,
    /// Nothing was sent: the phone is not registered with that secret any more.
    Unregistered,
    /// The push was refused for what it is. Sending it again would bring the same answer.
    Failed(String),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Loss {
    pub why: String,
    /// The request went out and nobody said what came of it, so the phone may have the push.
    pub maybe: bool,
    /// The seconds the gateway asks to wait, when it says.
    pub after: Option<u32>,
}

impl SendResult {
    fn lost(why: impl Into<String>, maybe: bool) -> SendResult {
        SendResult::Lost(Loss { why: why.into(), maybe, after: None })
    }
}

/// The body of `POST /v1/push`: the APNs payload as push.rs builds it, and what used to be
/// the APNs headers.
pub fn push_body(m: &PushMessage, now: f64) -> Value {
    let mut body = json!({
        "payload": m.payload(),
        "push_type": "alert",
        "priority": m.priority(),
        "expiration": now as i64 + if m.root.is_some() { ROOT_KEEP_SECONDS } else { KEEP_SECONDS },
    });
    if m.root == Some(true) {
        body["private"] = json!(true);
    }
    if let Some(c) = &m.collapse_id {
        body["collapse_id"] = json!(c);
    }
    if let Some(tags) = m.hold_if_desk.as_ref().filter(|t| !t.is_empty()) {
        body["hold_if_desk"] = json!(tags);
    }
    body
}

/// What a dry run logs in place of sending: all of the push but `at`, which is never logged, and
/// the text and the id of a request that can be answered, which no log has either.
pub fn describe(m: &PushMessage) -> String {
    let mut h = format!("priority={}", m.priority());
    if let Some(c) = &m.collapse_id {
        h += &format!(" collapse-id={c}");
    }
    if let Some(tags) = m.hold_if_desk.as_ref().filter(|t| !t.is_empty()) {
        h += &format!(" hold-if-desk={}", tags.len());
    }
    let mut payload = m.payload();
    if let Some(fields) = payload.as_object_mut() {
        fields.remove("at");
        fields.remove("ask");
    }
    if m.ask.is_some() {
        payload["aps"]["alert"] = json!({"characters": payload["aps"]["alert"]["body"].as_str().unwrap_or("").chars().count()});
    }
    format!("{h} payload={payload}")
}

/// What the gateway's answer means for this phone.
pub fn outcome(status: u16, body: &[u8], retry_after: Option<&str>) -> SendResult {
    let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
    // Short machine words only (`unregistered`, `BadDeviceToken`, a UUID), never free text, and
    // nothing as long as a secret.
    let word = |k: &str| {
        v.str(k).filter(|s| (1..=40).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-'))
    };
    let code = word("error").unwrap_or("error");
    let after = retry_after.and_then(|s| s.trim().parse::<u32>().ok());
    match status {
        200 => SendResult::Sent(word("apns_id").map(String::from)),
        202 if v.get("held").and_then(Value::as_bool) == Some(true) => {
            SendResult::Held(v.get("retry_after").and_then(Value::as_u64).filter(|s| (1..=3600).contains(s)).unwrap_or(60))
        }
        // Every 401 of the gateway has exactly this `error`. A 401 from something in between
        // (a proxy, a sign-in page) says nothing about the secret.
        401 if v.str("error") == Some("unauthorized") => SendResult::Unauthorized,
        401 => SendResult::lost("something that is not the gateway answered 401", false),
        410 => SendResult::Gone(word("reason").unwrap_or("unregistered").into()),
        429 => {
            let wait = after.map(|s| format!(", retry after {s} s")).unwrap_or_default();
            SendResult::Limited(format!("the gateway is rate limiting (429{wait})"), after)
        }
        s => {
            let why = match word("reason") {
                Some(reason) => format!("gateway answered {s} {code}: {reason}"),
                None => format!("gateway answered {s} {code}"),
            };
            // Apple's verdict on the push itself (400, 404, 405, 413) stays what it is. Any
            // other fault behind a 5xx may pass.
            let verdict = matches!(v.get("status").and_then(Value::as_u64), Some(400 | 404 | 405 | 413));
            if s < 500 || verdict {
                return SendResult::Failed(why);
            }
            // Only Apple's refusal, and the gateway's word that it failed before it asked Apple,
            // say that the push went nowhere.
            SendResult::Lost(Loss { why, maybe: !matches!(code, "apns_error" | "not_sent"), after })
        }
    }
}

/// What a phone is to get, as it is registered at the moment of the call.
#[derive(Clone, Debug)]
pub struct Gets {
    /// Names and words are kept out of its notifications.
    pub private: bool,
    /// It may still answer the request that the push names, and that is still open. For a root command:
    /// it may still be told of one (`Relay::takes_root`).
    pub answers: bool,
    /// The request may have its buttons: the phone's app offers them only where all of it is shown
    /// (`SHOWS_WHOLE`), and no other is open in the same pane, since which of several a button would answer
    /// can't be seen.
    pub buttons: bool,
    /// What it calls the server the push is from (`Device::known_as`).
    pub known_as: Option<String>,
}

/// Asked right before each single request. None: the phone isn't registered any more with the
/// secret the push would go with.
pub type AtLast<'a> = &'a (dyn Fn() -> Option<Gets> + Sync);

impl Gets {
    /// The push as the phone is to get it. None: it is no use without its buttons (`Ask::needed`), and
    /// this phone can't have them.
    fn of(&self, m: &PushMessage) -> Option<PushMessage> {
        let mut m = if self.private { m.private() } else { m.clone() };
        if !self.answers && (m.root.is_some() || m.ask.take().is_some_and(|ask| ask.needed)) {
            return None;
        }
        if let Some(ask) = m.ask.as_mut().filter(|_| !self.buttons) {
            ask.whole = None;
        }
        let is_bare = m.ask.as_ref().is_some_and(|ask| ask.needed) && m.payload()["aps"]["category"] != crate::push::CHOICE;
        (!is_bare).then_some(m)
    }

    /// The push under the phone's name for its server.
    fn named(&self, m: &PushMessage) -> PushMessage {
        self.known_as.as_ref().map_or_else(|| m.clone(), |name| m.known_as(name))
    }
}

/// Why a push about a request was not sent.
const NOT_ASKED: &str = "the request is over, or it can't be answered from there";

pub enum Sender {
    Gateway,
    /// `--dry-run`: logs what would be sent and makes no network call.
    DryRun,
    /// `--dry-run --send-local`: sends to a gateway on this machine (`http://127.0.0.1…`), as
    /// a test runs one, and logs everything else as `DryRun` does. Nothing leaves the machine.
    DryRunLocal,
}

impl Sender {
    /// True when this sender sends to `d`'s gateway for real.
    fn reaches(&self, d: &Device) -> bool {
        match self {
            Sender::Gateway => true,
            Sender::DryRun => false,
            Sender::DryRunLocal => Url::parse(&d.gateway).is_some_and(|u| u.is_loopback()),
        }
    }

    /// True for a sender that asks a gateway at all (a dry run's answers are made up).
    pub fn asks(&self) -> bool {
        !matches!(self, Sender::DryRun)
    }

    /// The lease of one desk for `d`'s phone, for `ttl` seconds (0 removes it). A dry run that
    /// can't reach the gateway pretends it was stored and writes nothing.
    pub async fn lease(&self, d: &Device, tag: &str, ttl: u32) -> LeaseAnswer {
        if !self.reaches(d) {
            crate::debug!("DRY-RUN lease -> {} ttl={ttl}", d.who());
            return LeaseAnswer::Stored;
        }
        put_presence(d, tag, ttl).await
    }

    /// Sends `m` to `d`'s phone, as its app can use it (`PushMessage::for_version`), and without
    /// names and words when its user wants none (`PushMessage::private`). Every push goes through
    /// here, whatever it is about, and so does what a dry run logs.
    pub async fn send(&self, m: &PushMessage, d: &Device, last: AtLast<'_>) -> SendResult {
        let m = m.for_version(d.push_version);
        if self.reaches(d) {
            return post(m, d, last).await;
        }
        let Some(gets) = last() else { return SendResult::Unregistered };
        let Some(m) = &gets.of(&m) else { return SendResult::Failed(NOT_ASKED.into()) };
        match self {
            Sender::Gateway => unreachable!("the gateway is always reached"),
            Sender::DryRun | Sender::DryRunLocal => {
                info!(
                    "DRY-RUN push -> {} [{}] via {} {}",
                    d.device_name.as_deref().unwrap_or("?"),
                    d.environment,
                    Url::parse(&d.gateway).map(|u| u.host).unwrap_or_default(),
                    describe(&gets.named(m))
                );
                SendResult::Sent(None)
            }
        }
    }
}

/// `PUT <gateway>/v1/presence`: one desk's lease, with the phone's secret. One request, no
/// retry: the next look sends it again if it still matters.
async fn put_presence(d: &Device, tag: &str, ttl: u32) -> LeaseAnswer {
    let Some(url) = Url::parse(&format!("{}/v1/presence", d.gateway)) else {
        return LeaseAnswer::Retry("bad gateway address".into());
    };
    let body = json!({"desk": tag, "ttl": ttl}).to_string();
    let headers = [
        ("Authorization", format!("Bearer {}", d.push_secret)),
        ("Content-Type", "application/json".to_string()),
        ("User-Agent", USER_AGENT.to_string()),
    ];
    let exchange = async {
        let x = Exchange::open("PUT", &url, &headers, Some(body.as_bytes())).await?;
        let (status, retry_after) = (x.status, x.header("retry-after").map(String::from));
        let body = x.body(16 << 10).await.unwrap_or_default();
        Ok::<_, String>(lease_outcome(status, &body, retry_after.as_deref()))
    };
    match tokio::time::timeout(TIMEOUT, exchange).await {
        Ok(Ok(a)) => a,
        Ok(Err(e)) => LeaseAnswer::Retry(format!("could not reach the gateway: {e}")),
        Err(_) => LeaseAnswer::Retry("the gateway did not answer in 10 s".into()),
    }
}

/// Said once per run: a gateway refused a push that names an open request.
static ASKLESS_AGAIN_LOGGED: AtomicBool = AtomicBool::new(false);
/// Said once per run: a gateway refused a push that names its report's time.
static UNTIMED_AGAIN_LOGGED: AtomicBool = AtomicBool::new(false);
/// Said once per run: a gateway refused a question that names its wait.
static PLAIN_AGAIN_LOGGED: AtomicBool = AtomicBool::new(false);

/// One request, no retry here: what a lost push is worth is the relay's to say (a question
/// waits in `Holds` and goes again; nothing else does). The one exception is a question that
/// names its wait and gets a 400, since a gateway refuses a push with a field it doesn't know:
///
/// 1. with `at`, it goes once more without it, and keeps its actions unless its record has no
///    name (`PushMessage::without_at`);
/// 2. refused again, or without `at` from the start, it goes once more as the question every
///    gateway takes, without `record`, `fp` and the category with actions. The phone then
///    shows it with no actions, which is better than not at all.
///
/// A finish that names its report and gets a 400 is the relay's to send again (`Unnamed`).
///
/// A question whose push names an open request (`PushMessage::ask`) goes once more before all that,
/// as the question it was without. So one send is four requests at most, and whatever the last one
/// brings stands.
async fn post(mut m: PushMessage, d: &Device, last: AtLast<'_>) -> SendResult {
    loop {
        let (status, result) = post_once(&mut m, d, last).await;
        if let Some(ask) = m.ask.as_ref().filter(|_| status == Some(400)) {
            if ask.needed {
                return result;
            }
            if !ASKLESS_AGAIN_LOGGED.swap(true, Ordering::Relaxed) {
                info!("the gateway refused a push about a request that can be answered (400): sending such pushes again as plain questions");
            }
            m.ask = None;
            continue;
        }
        let Some(wait) = m.wait.as_ref().filter(|_| status == Some(400)) else { return result };
        if wait.at.is_some() {
            if !UNTIMED_AGAIN_LOGGED.swap(true, Ordering::Relaxed) {
                info!("the gateway refused a push that names its report (400): sending such pushes again without that");
            }
            if m.category == PushCategory::Done {
                return SendResult::Unnamed;
            }
            m = m.without_at();
        } else {
            if !PLAIN_AGAIN_LOGGED.swap(true, Ordering::Relaxed) {
                info!("the gateway refused a question that names its wait (400): sending such questions again without it");
            }
            m = m.without_wait();
        }
    }
}

/// One request and what came of it, with the status when the gateway answered. Whether the phone
/// wants names and words, and what it calls the server, is asked once the gateway is reached, and `m` is left
/// as it went out but for that name.
async fn post_once(m: &mut PushMessage, d: &Device, last: AtLast<'_>) -> (Option<u16>, SendResult) {
    let Some(url) = Url::parse(&format!("{}/v1/push", d.gateway)) else {
        return (None, SendResult::Failed("bad gateway address".into()));
    };
    let headers = [
        ("Authorization", format!("Bearer {}", d.push_secret)),
        ("Content-Type", "application/json".to_string()),
        ("User-Agent", USER_AGENT.to_string()),
    ];
    let (mut began, mut refused) = (false, None);
    let mut body = || {
        let Some(gets) = last() else {
            refused = Some(SendResult::Unregistered);
            return Err("not registered any more".into());
        };
        let Some(wanted) = gets.of(m) else {
            refused = Some(SendResult::Failed(NOT_ASKED.into()));
            return Err(NOT_ASKED.into());
        };
        *m = wanted;
        began = true;
        // `m` keeps Beacon's own name, for a request that may follow.
        Ok(Some(push_body(&gets.named(m), now()).to_string().into_bytes()))
    };
    let exchange = async {
        let x = Exchange::open_with("POST", &url, &headers, &mut body).await?;
        let (status, retry_after) = (x.status, x.header("retry-after").map(String::from));
        // An answer that isn't the gateway's small JSON still tells the status.
        let body = x.body(16 << 10).await.unwrap_or_default();
        Ok::<_, String>((Some(status), outcome(status, &body, retry_after.as_deref())))
    };
    let came = tokio::time::timeout(TIMEOUT, exchange).await;
    match (came, refused) {
        (Ok(Ok(r)), _) => r,
        (_, Some(refused)) => (None, refused),
        (Ok(Err(e)), _) => (None, SendResult::lost(format!("could not reach the gateway: {e}"), began)),
        (Err(_), _) => (None, SendResult::lost("the gateway did not answer in 10 s", began)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::testing::{canned, serve, Canned, NOWHERE};
    use crate::policy::{BlockRef, PushIntent};
    use crate::push::BlockContext;

    const SECRET: &str = "S3cr3tS3cr3tS3cr3tS3cr3tS3cr3tS3cr3tS3cr3t0";

    /// A registered phone that wants its words.
    fn words() -> Option<Gets> {
        Some(Gets { private: false, answers: true, buttons: true, known_as: None })
    }

    fn message(category: PushCategory) -> PushMessage {
        let r = BlockRef { server: "https://rex.example.ts.net".into(), at: String::new(), session_id: "session:1".into(), block_id: "block:01a1".into() };
        let mut i = PushIntent::new(category, r);
        i.state = Some("blocked".into());
        i.record_id = Some("rec".into());
        i.agent = Some("claude".into());
        i.text = Some("Which DB?".into());
        PushMessage::compose(&i, &BlockContext { window_id: Some("window:w1".into()), ..Default::default() })
    }

    fn phone(base: &str) -> Device {
        let mut d = Device::new("a1b2c3d4", base, SECRET, "sandbox", "tailscale:12345");
        d.device_name = Some("Alex's iPhone".into());
        d
    }

    /// Against a deployed gateway, by hand (it is skipped otherwise):
    /// `PTERON_GATEWAY=https://… PTERON_PUSH_SECRET=… cargo test live_gateway -- --ignored`,
    /// with the secret of a registration whose token no device has. Apple refuses that token,
    /// so the gateway answers 410 and nothing is delivered. It proves this client against the
    /// real TLS endpoint, which the local server in the other tests can't.
    #[tokio::test]
    #[ignore]
    async fn live_gateway_refuses_a_dead_token() {
        let base = std::env::var("PTERON_GATEWAY").expect("PTERON_GATEWAY");
        let secret = std::env::var("PTERON_PUSH_SECRET").expect("PTERON_PUSH_SECRET");
        let d = Device::new("a1b2c3d4", &base, &secret, "sandbox", "tailscale:12345");
        let first = Sender::Gateway.send(&message(PushCategory::Blocked), &d, &words).await;
        assert!(matches!(first, SendResult::Gone(_)), "{first:?}");
        // The gateway deleted the registration: the secret is now unknown.
        let second = Sender::Gateway.send(&message(PushCategory::Blocked), &d, &words).await;
        assert_eq!(second, SendResult::Unauthorized);
    }

    #[test]
    fn body_is_the_contract() {
        let m = message(PushCategory::Blocked);
        let b = push_body(&m, 1000.9);
        assert_eq!(b["payload"], m.payload());
        assert_eq!(b["payload"]["aps"]["category"], "AGENT_BLOCKED");
        assert_eq!(b["payload"]["aps"]["interruption-level"], "time-sensitive");
        assert_eq!(b["payload"]["aps"]["thread-id"], "block:01a1");
        assert_eq!(b["payload"]["window_id"], "window:w1");
        assert_eq!(b["push_type"], "alert");
        assert_eq!(b["priority"], 10);
        assert_eq!(b["expiration"], 4600);
        assert_eq!(b["collapse_id"], m.collapse_id.clone().unwrap());
        let keys: Vec<&str> = b.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(keys, ["collapse_id", "expiration", "payload", "priority", "push_type"]);
        // Passive pushes go at priority 5; a notice has no collapse id.
        assert_eq!(push_body(&message(PushCategory::Done), 0.0)["priority"], 5);
        assert!(push_body(&message(PushCategory::Notice), 0.0).get("collapse_id").is_none());
    }

    #[test]
    fn outcomes() {
        assert_eq!(outcome(200, br#"{"apns_id":"abc-1"}"#, None), SendResult::Sent(Some("abc-1".into())));
        assert_eq!(outcome(200, br#"{"apns_id":""}"#, None), SendResult::Sent(None));
        assert_eq!(outcome(200, b"", None), SendResult::Sent(None));
        assert_eq!(outcome(401, br#"{"error":"unauthorized","message":"unknown secret"}"#, None), SendResult::Unauthorized);
        // A 401 that is not the gateway's own JSON is a fault on the way, not a verdict.
        for other in [&b""[..], b"<html>Sign in</html>", b"unauthorized", br#"{"error":"Unauthorized"}"#, br#"{"error":"forbidden"}"#, br#"{"message":"unauthorized"}"#, br#"["unauthorized"]"#] {
            assert!(matches!(outcome(401, other, None), SendResult::Lost(_)), "{}", String::from_utf8_lossy(other));
        }
        assert_eq!(
            outcome(410, br#"{"error":"unregistered","reason":"BadDeviceToken"}"#, None),
            SendResult::Gone("BadDeviceToken".into())
        );
        assert_eq!(outcome(410, b"gone", None), SendResult::Gone("unregistered".into()));
        assert_eq!(
            outcome(429, br#"{"error":"rate_limited"}"#, Some("42")),
            SendResult::Limited("the gateway is rate limiting (429, retry after 42 s)".into(), Some(42))
        );
        assert_eq!(
            outcome(502, br#"{"error":"apns_error","status":403,"reason":"InvalidProviderToken"}"#, None),
            SendResult::lost("gateway answered 502 apns_error: InvalidProviderToken", false)
        );
        // Apple refused the push itself: the same push again would fare the same.
        assert!(matches!(outcome(502, br#"{"error":"apns_error","status":400,"reason":"BadCollapseId"}"#, None), SendResult::Failed(_)));
        assert!(matches!(outcome(503, b"", Some("30")), SendResult::Lost(Loss { after: Some(30), .. })));
        assert_eq!(outcome(413, br#"{"error":"payload_too_large"}"#, None), SendResult::Failed("gateway answered 413 payload_too_large".into()));
        assert_eq!(outcome(500, b"<html>", None), SendResult::lost("gateway answered 500 error", true));
        assert_eq!(outcome(500, br#"{"error":"not_sent"}"#, None), SendResult::lost("gateway answered 500 not_sent", false));
        assert_eq!(outcome(500, br#"{"error":"internal_error"}"#, None), SendResult::lost("gateway answered 500 internal_error", true));
        // Free text from the other end stays out of the log.
        assert_eq!(outcome(500, br#"{"error":"two words"}"#, None), SendResult::lost("gateway answered 500 error", true));
        // A push the gateway held (its 202 for `hold_if_desk`) reached no phone: not Sent, so
        // nothing counts it as shown, and a held question stays held.
        assert_eq!(outcome(202, br#"{"held":true,"retry_after":60}"#, None), SendResult::Held(60));
        assert_eq!(outcome(202, br#"{"held":true,"retry_after":90}"#, None), SendResult::Held(90));
        assert_eq!(outcome(202, br#"{"held":true}"#, None), SendResult::Held(60));
        assert_eq!(outcome(202, br#"{"held":true,"retry_after":99999}"#, None), SendResult::Held(60));
        // A 202 that does not say it held the push is no hold.
        assert!(matches!(outcome(202, b"{}", None), SendResult::Failed(_)));
    }

    #[tokio::test]
    async fn posts_what_the_contract_says() {
        let (base, seen) = serve(vec![canned(200, r#"{"apns_id":"11111111-2222"}"#)]).await;
        let m = message(PushCategory::Blocked);
        let r = Sender::Gateway.send(&m, &phone(&format!("{base}/gw")), &words).await;
        assert_eq!(r, SendResult::Sent(Some("11111111-2222".into())));
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        let q = &seen[0];
        assert_eq!((q.method.as_str(), q.path.as_str()), ("POST", "/gw/v1/push"));
        assert_eq!(q.header("authorization"), Some(format!("Bearer {SECRET}").as_str()));
        assert_eq!(q.header("content-type"), Some("application/json"));
        assert_eq!(q.header("user-agent"), Some(concat!("rex-duo-helper/", env!("CARGO_PKG_VERSION"))));
        let body: Value = serde_json::from_slice(&q.body).unwrap();
        assert_eq!(body["payload"], m.payload());
        assert_eq!(body["push_type"], "alert");
        assert_eq!(body["priority"], 10);
        assert_eq!(body["collapse_id"], m.collapse_id.clone().unwrap());
        let expiration = body["expiration"].as_i64().unwrap();
        assert!((expiration - now() as i64 - 3600).abs() < 30);
    }

    /// A question that names its wait, as the policy makes one.
    fn question() -> PushMessage {
        let mut i = PushIntent::new(PushCategory::Blocked, BlockRef { server: "https://rex.example.ts.net".into(), at: String::new(), session_id: "session:s1".into(), block_id: "block:01a1-b1".into() });
        i.state = Some("blocked".into());
        i.record_id = Some("claude".into());
        i.text = Some("Which DB?".into());
        i.fp = Some(crate::policy::fingerprint("blocked", None, Some("Which DB?")));
        PushMessage::compose(&i, &BlockContext { window_id: Some("window:w1".into()), ..Default::default() }).stacked()
    }

    #[tokio::test]
    async fn a_gateway_from_before_the_wait_gets_the_question_once_more_without_it() {
        crate::util::testing::capture_log();
        let (base, seen) = serve(vec![canned(400, r#"{"error":"invalid_request"}"#), canned(200, r#"{"apns_id":"11111111-2222"}"#)]).await;
        let m = question();
        assert_eq!(m.payload()["aps"]["category"], "AGENT_BLOCKED_ACT");
        let r = Sender::Gateway.send(&m, &phone(&base), &words).await;
        assert_eq!(r, SendResult::Sent(Some("11111111-2222".into())));
        let bodies: Vec<Value> = seen.lock().unwrap().iter().map(|q| serde_json::from_slice(&q.body).unwrap()).collect();
        assert_eq!(bodies.len(), 2);
        assert_eq!(bodies[0]["payload"], m.payload());
        // The second is the same push in every other way.
        let mut plain = m.payload();
        plain.as_object_mut().unwrap().remove("record");
        plain.as_object_mut().unwrap().remove("fp");
        plain["aps"]["category"] = json!("AGENT_BLOCKED");
        assert_eq!(bodies[1]["payload"], plain);
        assert_eq!((&bodies[1]["collapse_id"], &bodies[1]["priority"], &bodies[1]["push_type"]), (&bodies[0]["collapse_id"], &bodies[0]["priority"], &bodies[0]["push_type"]));
        assert!(bodies[1]["payload"].get("record").is_none() && bodies[1]["payload"].get("fp").is_none());

        // Refused again: that stands, and there is no third request.
        let (base, seen) = serve(vec![canned(400, r#"{"error":"invalid_request"}"#), canned(400, r#"{"error":"invalid_request"}"#), canned(200, "{}")]).await;
        assert_eq!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Failed("gateway answered 400 invalid_request".into()));
        assert_eq!(seen.lock().unwrap().len(), 2);
        // Whatever the second brings is the answer.
        let (base, seen) = serve(vec![canned(400, r#"{"error":"invalid_request"}"#), canned(410, r#"{"error":"unregistered","reason":"Unregistered"}"#)]).await;
        assert_eq!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Gone("Unregistered".into()));
        assert_eq!(seen.lock().unwrap().len(), 2);
        // Said once, however often it happens, and without a word of the push.
        let log = crate::util::testing::captured_log();
        assert!(log.matches("refused a question that names its wait").count() <= 1, "{log}");
        assert!(!log.contains("Which DB?") && !log.contains("claude"), "{log}");
    }

    const TIME: &str = "2026-12-26T10:00:00.123456Z";

    #[tokio::test]
    async fn a_finish_refused_for_naming_its_report_is_the_relays_to_send_again() {
        let mut i = PushIntent::new(PushCategory::Done, BlockRef { server: "https://rex.example.ts.net".into(), at: String::new(), session_id: "session:s1".into(), block_id: "block:01a1-b1".into() });
        i.state = Some("done".into());
        i.record_id = Some("claude".into());
        i.fp = Some(crate::policy::fingerprint("done", None, None));
        i.at = Some(TIME.into());
        let m = PushMessage::compose(&i, &BlockContext::default());
        let (base, seen) = serve(vec![canned(400, r#"{"error":"invalid_request"}"#), canned(200, "{}")]).await;
        let d = Device { push_version: crate::push::FINISH_REPLIES, ..phone(&base) };
        assert_eq!(Sender::Gateway.send(&m, &d, &words).await, SendResult::Unnamed);
        assert_eq!(Sender::Gateway.send(&m.without_wait(), &d, &words).await, SendResult::Sent(None));
        let payloads: Vec<Value> = seen.lock().unwrap().iter().map(|q| serde_json::from_slice::<Value>(&q.body).unwrap()["payload"].clone()).collect();
        assert_eq!(payloads, [m.payload(), m.without_wait().payload()]);
        assert_eq!((&payloads[0]["aps"]["category"], &payloads[1]["aps"]["category"]), (&json!("AGENT_DONE_ACT"), &json!("AGENT_DONE")));
    }

    /// `question`, with the time of its report.
    fn timed() -> PushMessage {
        let mut m = question();
        m.wait.as_mut().unwrap().at = Some(TIME.into());
        m
    }

    #[tokio::test]
    async fn a_gateway_from_before_the_reports_time_gets_the_question_with_its_actions() {
        crate::util::testing::capture_log();
        let refusal = || canned(400, r#"{"error":"invalid_request"}"#);
        let payloads = |seen: &std::sync::Mutex<Vec<crate::net::testing::Seen>>| -> Vec<Value> {
            seen.lock().unwrap().iter().map(|q| serde_json::from_slice::<Value>(&q.body).unwrap()["payload"].clone()).collect()
        };
        let m = timed();
        assert_eq!(m.payload()["at"], TIME);
        // Taken with it: one request.
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        assert_eq!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Sent(None));
        assert_eq!(payloads(&seen), [m.payload()]);
        // Refused: once more without it, and the actions stay.
        let (base, seen) = serve(vec![refusal(), canned(200, "{}")]).await;
        assert_eq!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Sent(None));
        assert_eq!(payloads(&seen), [m.payload(), question().payload()]);
        // A gateway from before the wait as well: then without the actions.
        let (base, seen) = serve(vec![refusal(), refusal(), canned(200, "{}")]).await;
        assert_eq!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Sent(None));
        assert_eq!(payloads(&seen), [m.payload(), question().payload(), question().without_wait().payload()]);
        // Three requests are the most, and any other answer ends it.
        let (base, seen) = serve(vec![refusal(), refusal(), refusal(), canned(200, "{}")]).await;
        assert!(matches!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Failed(_)));
        assert_eq!(seen.lock().unwrap().len(), 3);
        for (status, body) in [(413, r#"{"error":"payload_too_large"}"#), (429, r#"{"error":"rate_limited"}"#), (500, "boom")] {
            let (base, seen) = serve(vec![canned(status, body), canned(200, "{}")]).await;
            assert!(!matches!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Sent(_)), "{status}");
            assert_eq!(seen.lock().unwrap().len(), 1, "{status}");
            let (base, seen) = serve(vec![refusal(), canned(status, body), canned(200, "{}")]).await;
            assert!(!matches!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Sent(_)), "{status}");
            assert_eq!(seen.lock().unwrap().len(), 2, "{status}");
        }
        // The time is in no log, a dry run's included.
        assert_eq!(Sender::DryRun.send(&m, &phone("https://push.example.com"), &words).await, SendResult::Sent(None));
        let log = crate::util::testing::captured_log();
        assert!(log.contains("DRY-RUN push") && !log.contains("2026-12-26T10") && !log.contains("\"at\""), "{log}");
        assert!(log.matches("refused a question that names its report").count() <= 1, "{log}");
    }

    #[tokio::test]
    async fn a_record_without_a_name_has_actions_only_on_a_phone_that_knows_them() {
        crate::util::testing::capture_log();
        let mut m = timed();
        m.wait.as_mut().unwrap().record = String::new();
        let sent = |seen: &std::sync::Mutex<Vec<crate::net::testing::Seen>>| -> Vec<Value> {
            seen.lock().unwrap().iter().map(|q| serde_json::from_slice::<Value>(&q.body).unwrap()["payload"].clone()).collect()
        };
        let plain = question().without_wait().payload();
        for (version, expected) in [(0, &plain), (1, &plain), (2, &m.payload())] {
            let (base, seen) = serve(vec![canned(200, "{}")]).await;
            let d = Device { push_version: version, ..phone(&base) };
            assert_eq!(Sender::Gateway.send(&m, &d, &words).await, SendResult::Sent(None));
            assert_eq!(sent(&seen), [expected.clone()], "{version}");
        }
        // A gateway from before the time: once more, without the actions, and no third request.
        let refusal = || canned(400, r#"{"error":"invalid_request"}"#);
        let (base, seen) = serve(vec![refusal(), refusal(), canned(200, "{}")]).await;
        let d = Device { push_version: 2, ..phone(&base) };
        assert!(matches!(Sender::Gateway.send(&m, &d, &words).await, SendResult::Failed(_)));
        assert_eq!(sent(&seen), [m.payload(), plain]);
    }

    #[tokio::test]
    async fn nothing_else_is_ever_sent_twice() {
        // Any other answer to a question that names its wait: one request.
        for (status, body) in [(401, r#"{"error":"unauthorized"}"#), (413, r#"{"error":"payload_too_large"}"#), (429, r#"{"error":"rate_limited"}"#), (500, "boom"), (502, r#"{"error":"apns_error"}"#)] {
            let (base, seen) = serve(vec![canned(status, body), canned(200, "{}")]).await;
            assert!(!matches!(Sender::Gateway.send(&question(), &phone(&base), &words).await, SendResult::Sent(_)), "{status}");
            assert_eq!(seen.lock().unwrap().len(), 1, "{status}");
        }
        // A 400 for a push that names no wait: one request. There is nothing to leave out.
        for m in [question().without_wait(), message(PushCategory::Done), message(PushCategory::Notice), PushMessage::test("https://rex.example.ts.net", "")] {
            let (base, seen) = serve(vec![canned(400, r#"{"error":"invalid_request"}"#), canned(200, "{}")]).await;
            assert_eq!(Sender::Gateway.send(&m, &phone(&base), &words).await, SendResult::Failed("gateway answered 400 invalid_request".into()));
            assert_eq!(seen.lock().unwrap().len(), 1);
        }
    }

    #[tokio::test]
    async fn each_status_is_one_request() {
        let retry = Canned { headers: "Retry-After: 7\r\n".into(), ..canned(429, r#"{"error":"rate_limited"}"#) };
        let chunked = Canned { chunked: true, ..canned(410, r#"{"error":"unregistered","reason":"Unregistered"}"#) };
        let (base, seen) = serve(vec![
            canned(401, r#"{"error":"unauthorized","message":"x"}"#),
            chunked,
            retry,
            canned(500, "oops"),
            canned(502, r#"{"error":"apns_unreachable"}"#),
        ])
        .await;
        let (m, d) = (message(PushCategory::Blocked), phone(&base));
        assert_eq!(Sender::Gateway.send(&m, &d, &words).await, SendResult::Unauthorized);
        assert_eq!(Sender::Gateway.send(&m, &d, &words).await, SendResult::Gone("Unregistered".into()));
        assert_eq!(Sender::Gateway.send(&m, &d, &words).await, SendResult::Limited("the gateway is rate limiting (429, retry after 7 s)".into(), Some(7)));
        assert_eq!(Sender::Gateway.send(&m, &d, &words).await, SendResult::lost("gateway answered 500 error", true));
        assert_eq!(Sender::Gateway.send(&m, &d, &words).await, SendResult::lost("gateway answered 502 apns_unreachable", true));
        assert_eq!(seen.lock().unwrap().len(), 5, "one request per push, no retry");
    }

    #[tokio::test]
    async fn a_gateway_that_is_not_there_fails_the_push() {
        let base = format!("http://{NOWHERE}");
        let r = Sender::Gateway.send(&message(PushCategory::Notice), &phone(&base), &words).await;
        assert!(matches!(&r, SendResult::Lost(l) if l.why.starts_with("could not reach the gateway") && !l.maybe), "{r:?}");
    }

    /// What a push to `base` that got no answer says of the phone: whether it may have it.
    async fn may_have(base: &str) -> bool {
        match Sender::Gateway.send(&message(PushCategory::Blocked), &phone(base), &words).await {
            SendResult::Lost(l) => l.maybe,
            r => panic!("{r:?}"),
        }
    }

    /// A listener that does `then` with each connection.
    async fn listener<F: std::future::Future<Output = ()> + Send + 'static>(then: fn(tokio::net::TcpStream) -> F) -> u16 {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = l.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((io, _)) = l.accept().await {
                then(io).await;
            }
        });
        port
    }

    #[tokio::test]
    async fn a_push_whose_name_is_not_found_never_left() {
        assert!(!may_have("https://gateway.invalid").await);
    }

    #[tokio::test]
    async fn a_push_that_nobody_accepts_never_left() {
        assert!(!may_have(&format!("https://{NOWHERE}")).await);
    }

    #[tokio::test]
    async fn a_push_whose_tls_fails_never_left() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        // It takes the hello and answers with what is not TLS.
        let port = listener(|mut io| async move {
            let _ = io.read(&mut [0u8; 4096]).await;
            let _ = io.write_all(b"HTTP/1.1 400 Bad Request\r\n\r\n").await;
        })
        .await;
        assert!(!may_have(&format!("https://127.0.0.1:{port}")).await);
    }

    #[tokio::test]
    async fn a_push_that_went_out_and_got_no_answer_may_be_there() {
        use tokio::io::AsyncReadExt;
        let port = listener(|mut io| async move {
            let _ = io.read(&mut [0u8; 65536]).await;
        })
        .await;
        assert!(may_have(&format!("http://127.0.0.1:{port}")).await);
    }

    /// Between the look at what a phone may and the request there is time to take that back.
    #[tokio::test]
    async fn a_request_goes_only_to_a_phone_that_may_answer_it_at_the_last_moment() {
        use crate::push::Ask;
        let sent = async |needed: bool, last: AtLast<'_>| {
            let (base, seen) = serve(vec![canned(200, "{}")]).await;
            let mut m = question();
            m.ask = Some(Ask { id: "00112233445566ff".into(), whole: Some("secret-command".into()), kind: None, needed });
            let result = Sender::Gateway.send(&m, &Device { push_version: 4, ..phone(&base) }, last).await;
            let bodies: Vec<String> = seen.lock().unwrap().iter().map(|q| String::from_utf8(q.body.clone()).unwrap()).collect();
            (result, bodies)
        };
        let gets = |private, answers| move || Some(Gets { private, answers, buttons: true, known_as: None });
        let (result, bodies) = sent(true, &gets(false, true)).await;
        assert!(result == SendResult::Sent(None) && bodies[0].contains("secret-command") && bodies[0].contains("AGENT_CHOICE"));
        for private in [false, true] {
            let (result, bodies) = sent(false, &gets(private, false)).await;
            assert_eq!(result, SendResult::Sent(None));
            assert!(bodies.len() == 1 && !bodies[0].contains("secret-command") && !bodies[0].contains("\"ask\"") && bodies[0].contains("AGENT_BLOCKED"), "{bodies:?}");
            assert_eq!(sent(true, &gets(private, false)).await, (SendResult::Failed(NOT_ASKED.into()), vec![]));
        }
        // One that only its buttons can answer goes with them or not at all, and says that a tap opens the pane.
        assert!(bodies[0].contains("\"opens\":\"pane\""));
        for gets in [Gets { private: true, answers: true, buttons: true, known_as: None }, Gets { private: false, answers: true, buttons: false, known_as: None }] {
            assert_eq!(sent(true, &|| Some(gets.clone())).await, (SendResult::Failed(NOT_ASKED.into()), vec![]));
            let (_, bodies) = sent(false, &|| Some(gets.clone())).await;
            assert!(bodies.len() == 1 && bodies[0].contains("AGENT_PICK") && !bodies[0].contains("\"opens\""), "{bodies:?}");
        }
    }

    /// Whatever a request or its agent says stays out of a private notification, wherever it stands.
    #[tokio::test]
    async fn a_private_push_holds_nothing_of_a_request() {
        use crate::push::{Ask, Wait};
        let (base, seen) = serve(vec![canned(200, "{}"), canned(200, "{}")]).await;
        for whole in [Some("Secret01\nSecret02".to_string()), None] {
            let m = PushMessage {
                title: "Secret03".into(),
                subtitle: Some("Secret04".into()),
                body: "Secret05".into(),
                wait: Some(Wait { record: "Secret06".into(), fp: "Secret07".into(), at: Some("Secret08".into()) }),
                ask: Some(Ask { id: "00112233445566ff".into(), whole, kind: Some("Secret09"), needed: false }),
                ..question()
            };
            assert_eq!(Sender::Gateway.send(&m, &Device { push_version: 4, ..phone(&base) }, &|| Some(Gets { private: true, answers: true, buttons: true, known_as: None })).await, SendResult::Sent(None));
        }
        let bodies: Vec<String> = seen.lock().unwrap().iter().map(|q| String::from_utf8(q.body.clone()).unwrap()).collect();
        assert_eq!(bodies.len(), 2);
        for body in bodies {
            assert!(!body.contains("Secret") && body.contains("AGENT_PICK") && body.contains("00112233445566ff") && body.contains("An agent needs you."), "{body}");
        }
    }

    #[test]
    fn a_dry_run_tells_nothing_of_a_request() {
        let mut m = question();
        for whole in [None, Some("secret-command\nIn ~/secret-folder".to_string())] {
            m.body = "secret-body".into();
            m.ask = Some(crate::push::Ask { id: "00112233445566ff".into(), whole, kind: None, needed: false });
            let said = describe(&m);
            assert!(!said.contains("secret") && !said.contains("00112233445566ff") && said.contains(m.category_name()) && said.contains("characters"), "{said}");
        }
    }

    #[tokio::test]
    async fn a_dry_run_makes_no_request() {
        let (base, seen) = serve(vec![canned(200, "{}")]).await;
        assert_eq!(Sender::DryRun.send(&message(PushCategory::Blocked), &phone(&base), &words).await, SendResult::Sent(None));
        assert_eq!(Sender::DryRun.lease(&phone(&base), "tag", 600).await, LeaseAnswer::Stored);
        assert!(seen.lock().unwrap().is_empty());
        // With --send-local, a gateway on this machine is asked; any other is not.
        assert!(!Sender::DryRunLocal.reaches(&phone("https://push.example.com")));
        assert!(!Sender::DryRunLocal.reaches(&phone("http://127.0.0.1.evil.example")));
        assert_eq!(Sender::DryRunLocal.send(&message(PushCategory::Blocked), &phone("https://push.example.com"), &words).await, SendResult::Sent(None));
        assert_eq!(Sender::DryRunLocal.send(&message(PushCategory::Blocked), &phone(&base), &words).await, SendResult::Sent(None));
        assert_eq!(seen.lock().unwrap().len(), 1);
    }

    #[test]
    fn a_push_carries_hold_if_desk_only_when_it_names_a_desk() {
        let mut m = message(PushCategory::Blocked);
        assert!(push_body(&m, 0.0).get("hold_if_desk").is_none());
        m.hold_if_desk = Some(vec![]);
        assert!(push_body(&m, 0.0).get("hold_if_desk").is_none());
        m.hold_if_desk = Some(vec!["deskMacBook0000000000a".into()]);
        assert_eq!(push_body(&m, 0.0)["hold_if_desk"], json!(["deskMacBook0000000000a"]));
        assert!(describe(&m).contains("hold-if-desk=1"));
    }

    #[tokio::test]
    async fn a_lease_is_one_put_with_the_secret_and_its_answers_read_as_meant() {
        let retry = Canned { headers: "Retry-After: 30\r\n".into(), ..canned(429, r#"{"error":"rate_limited"}"#) };
        let (base, seen) = serve(vec![
            canned(200, r#"{"stored":true}"#),
            canned(200, r#"{"stored":false}"#),
            canned(404, r#"{"error":"not_found"}"#),
            retry,
            canned(503, r#"{"error":"presence_unavailable"}"#),
        ])
        .await;
        let d = phone(&format!("{base}/gw"));
        assert_eq!(Sender::Gateway.lease(&d, "deskMacBook0000000000a", 600).await, LeaseAnswer::Stored);
        assert_eq!(Sender::Gateway.lease(&d, "deskMacBook0000000000a", 0).await, LeaseAnswer::NotStored);
        assert_eq!(Sender::Gateway.lease(&d, "deskMacBook0000000000a", 600).await, LeaseAnswer::Absent);
        assert_eq!(Sender::Gateway.lease(&d, "deskMacBook0000000000a", 600).await, LeaseAnswer::Limited(30.0));
        assert!(matches!(Sender::Gateway.lease(&d, "deskMacBook0000000000a", 600).await, LeaseAnswer::Retry(_)));
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 5);
        let q = &seen[0];
        assert_eq!((q.method.as_str(), q.path.as_str()), ("PUT", "/gw/v1/presence"));
        assert_eq!(q.header("authorization"), Some(format!("Bearer {SECRET}").as_str()));
        let body: Value = serde_json::from_slice(&q.body).unwrap();
        assert_eq!(body, json!({"desk": "deskMacBook0000000000a", "ttl": 600}));
        assert_eq!(serde_json::from_slice::<Value>(&seen[1].body).unwrap()["ttl"], 0);
    }

    #[test]
    fn results_never_carry_the_secret() {
        let echo = format!(r#"{{"error":"{SECRET}","reason":"{SECRET}","message":"{SECRET}","apns_id":"ok"}}"#);
        for status in [200, 401, 410, 429, 500, 502] {
            let text = format!("{:?}", outcome(status, echo.as_bytes(), Some(SECRET)));
            assert!(!text.contains(SECRET), "{text}");
        }
        assert!(!describe(&message(PushCategory::Blocked)).contains(SECRET));
    }
}
