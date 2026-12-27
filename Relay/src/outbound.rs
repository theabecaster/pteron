//! How Beacon reaches the internet: directly, or through the proxy this computer is set to
//! use. (proxy.rs is something else: it carries a phone's browser to a dev server here.)
//!
//! Two things go this way: requests to the push gateway and downloads of releases, both
//! through `net::Exchange`. A Rex server is always connected to directly (`direct`).
//!
//! - **Which proxy.** `https_proxy`, then `all_proxy` (either case), then the system's own
//!   setting: macOS's network settings, Windows's internet settings of this user. It is looked
//!   up for every connection, so a laptop that changes networks needs no restart. Only an
//!   `http://` proxy is used, with CONNECT; TLS runs through it from end to end. A script that
//!   picks a proxy (PAC) is not run.
//! - **Never through a proxy:** this computer, a name without a dot, and anything on the
//!   tailnet, whatever the settings say; then what `no_proxy` and the system's exceptions name.
//! - **A proxy that doesn't work.** Every Beacon up to 0.9.0 went directly whatever the
//!   settings said, so a computer with a stale one (a debugging proxy that quit, a variable
//!   from another network) got its pushes, and still has to. When a connection through the
//!   proxy fails before the request began, the same request tries once directly, and for a
//!   while (`HOLD`) the direct way goes first. That is at most two ways for a request (and one
//!   connection more when trust.rs reads this computer's certificates); when both fail the
//!   caller waits as it always did. Going directly gives nothing away: TLS checks
//!   the same server, and a network that forbids it refuses it.
//!
//! A proxy's address can hold a password. No text made here has any part of the address in it:
//! a message says which setting it came from and what went wrong.

use crate::info;
use crate::net::Url;
use crate::platform::SystemProxy;
use crate::tailscale::is_tailnet;
use crate::trust::{unknown_authority, Trust};
use crate::util::{aside, base64};
use std::collections::HashMap;
use std::future::Future;
use std::net::{IpAddr, Ipv6Addr, SocketAddr, ToSocketAddrs};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_rustls::client::TlsStream;

#[cfg(test)]
pub mod testing;

/// How long the first of two ways gets, from its first packet to the end of the TLS
/// handshake: half of what a push has in all (`gateway::TIMEOUT`), so the other gets its turn.
const FIRST_WAY: Duration = Duration::from_secs(5);
/// How long the direct way goes first after the proxy failed.
const HOLD: Duration = Duration::from_secs(15 * 60);
/// How long the look for a name that leads to this computer or the tailnet may take.
const LOOKUP: Duration = Duration::from_secs(1);
/// How long a connection waits for the system to say what its settings are. They take a few
/// milliseconds; when they take longer, the ones read last count.
const READING: Duration = Duration::from_secs(1);
/// A way that a caller gave up on after this long counts as one that failed.
const SILENT: Duration = Duration::from_secs(2);
/// The largest answer to CONNECT that is read.
const ANSWER_LIMIT: usize = 16 << 10;

// MARK: The settings

/// A proxy to ask with CONNECT.
#[derive(Clone, PartialEq, Eq)]
struct Proxy {
    /// A name, or an address without brackets.
    host: String,
    port: u16,
    /// `user:password` in base64, as the header wants it.
    login: Option<String>,
    /// The setting it came from, which is all a message says about it.
    from: &'static str,
}

impl std::fmt::Debug for Proxy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Proxy({})", self.from)
    }
}

/// `%41` as `A`. A `%` that starts no such pair stays.
fn unescaped(s: &str) -> Vec<u8> {
    let b = s.as_bytes();
    let hex = |i: usize| b.get(i).and_then(|c| (*c as char).to_digit(16)).map(|d| d as u8);
    let (mut out, mut i) = (Vec::with_capacity(b.len()), 0);
    while i < b.len() {
        match (b[i], hex(i + 1), hex(i + 2)) {
            (b'%', Some(high), Some(low)) => {
                out.push(high << 4 | low);
                i += 3;
            }
            (c, ..) => {
                out.push(c);
                i += 1;
            }
        }
    }
    out
}

/// `host`, `host:port`, `[v6]` or `[v6]:port`, the host without brackets.
fn host_and_port(s: &str) -> Option<(&str, Option<u16>)> {
    let (host, port) = match s.strip_prefix('[') {
        Some(rest) => {
            let (host, after) = rest.split_once(']')?;
            host.parse::<Ipv6Addr>().ok()?;
            (host, after)
        }
        // More than one colon without brackets is an address alone.
        None if s.parse::<Ipv6Addr>().is_ok() => (s, ""),
        None => s.split_at(s.find(':').unwrap_or(s.len())),
    };
    let port = match port {
        "" | ":" => None,
        p => Some(p.strip_prefix(':')?.parse().ok().filter(|p| *p != 0)?),
    };
    Some((host, port))
}

impl Proxy {
    /// `[http://][user[:password]@]host[:port][/]`. None for anything else: another scheme
    /// (`https`, `socks5`), or an address with something after the host, which is most often a
    /// password with a `/`, `?` or `#` in it that should have been written `%2F`.
    fn parse(s: &str, from: &'static str) -> Option<Proxy> {
        let s = s.trim();
        let rest = match s.split_once("://") {
            Some((scheme, rest)) if scheme.eq_ignore_ascii_case("http") => rest,
            Some(_) => return None,
            None => s,
        };
        let rest = rest.strip_suffix('/').unwrap_or(rest);
        if rest.contains(['/', '?', '#']) {
            return None;
        }
        let (login, address) = match rest.rsplit_once('@') {
            Some((login, address)) => (Some(login), address),
            None => (None, rest),
        };
        let (host, port) = host_and_port(address)?;
        let host_ok = !host.is_empty() && host.bytes().all(|b| b.is_ascii_alphanumeric() || b".-_:".contains(&b));
        if !host_ok {
            return None;
        }
        let login = login.filter(|l| !l.is_empty()).map(|l| {
            let (user, password) = l.split_once(':').unwrap_or((l, ""));
            base64(&[&unescaped(user), &b":"[..], &unescaped(password)].concat())
        });
        Some(Proxy { host: host.to_ascii_lowercase(), port: port.unwrap_or(80), login, from })
    }
}

/// One host, or a group of them, that is reached without the proxy.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Hosts {
    All,
    /// The name and every name below it.
    Below(String),
    /// A name or an address in which `*` stands for anything.
    Like(String),
    /// The addresses that share this many leading bits.
    Net(IpAddr, u32),
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Rule {
    hosts: Hosts,
    /// None: every port.
    port: Option<u16>,
}

/// The first bits of an address, to compare networks by. An IPv4 address has 32.
fn bits(ip: IpAddr) -> (u128, u32) {
    match ip {
        IpAddr::V4(ip) => (u128::from(u32::from(ip)) << 96, 32),
        IpAddr::V6(ip) => (ip.into(), 128),
    }
}

/// `10.0.0.0/8`, `fd00::/8`, and as macOS writes it `169.254/16`; or one address.
fn network(s: &str) -> Option<Hosts> {
    let (address, length) = match s.split_once('/') {
        Some((address, length)) => (address, Some(length.parse::<u32>().ok()?)),
        None => (s, None),
    };
    let address = address.strip_prefix('[').and_then(|a| a.strip_suffix(']')).unwrap_or(address);
    let ip = match address.parse::<IpAddr>() {
        Ok(ip) => ip,
        Err(_) if length.is_some() && address.split('.').count() < 4 => {
            let missing = 4 - address.split('.').count();
            IpAddr::V4(format!("{address}{}", ".0".repeat(missing)).parse().ok()?)
        }
        Err(_) => return None,
    };
    let most = bits(ip).1;
    let length = length.unwrap_or(most);
    (length <= most).then_some(Hosts::Net(ip, length))
}

impl Rule {
    /// An entry of `no_proxy`: `*`, an address, a network, or a name, which stands for the
    /// names below it too, with or without the `.` or `*.` some write before it.
    fn from_variable(entry: &str) -> Option<Rule> {
        Rule::parse(entry, |name| {
            let name = name.strip_prefix("*.").or(name.strip_prefix('.')).unwrap_or(name);
            if name.contains('*') { Hosts::Like(name.into()) } else { Hosts::Below(name.into()) }
        })
    }

    /// An entry of the system's list, where a name stands for itself alone and `*` for
    /// anything. Windows's `<local>` needs no rule: a name without a dot never uses the proxy.
    fn from_system(entry: &str) -> Option<Rule> {
        let entry = entry.trim();
        let entry = entry.split_once("://").map_or(entry, |(_, rest)| rest);
        if entry.starts_with('<') {
            return None;
        }
        Rule::parse(entry, |name| Hosts::Like(name.into()))
    }

    fn parse(entry: &str, name: impl Fn(&str) -> Hosts) -> Option<Rule> {
        let entry = entry.trim().to_ascii_lowercase();
        if entry == "*" {
            return Some(Rule { hosts: Hosts::All, port: None });
        }
        if let Some(hosts) = network(&entry) {
            return Some(Rule { hosts, port: None });
        }
        let (host, port) = host_and_port(&entry)?;
        let host = host.strip_suffix('.').unwrap_or(host);
        if host.is_empty() {
            return None;
        }
        Some(Rule { hosts: network(host).unwrap_or_else(|| name(host)), port })
    }

    /// `host` in lowercase, without brackets or a final dot.
    fn covers(&self, host: &str, port: u16) -> bool {
        if self.port.is_some_and(|p| p != port) {
            return false;
        }
        match &self.hosts {
            Hosts::All => true,
            // An address is no name: `2.7` does not cover `192.0.2.7`.
            Hosts::Below(name) => {
                host.strip_suffix(name.as_str()).is_some_and(|before| before.is_empty() || before.ends_with('.')) && host.parse::<IpAddr>().is_err()
            }
            Hosts::Like(pattern) => like(pattern, host),
            Hosts::Net(net, length) => host.parse::<IpAddr>().is_ok_and(|ip| {
                let ((net, most), (ip, same)) = (bits(*net), bits(ip.to_canonical()));
                most == same && (net ^ ip).checked_shr(128 - length).unwrap_or(0) == 0
            }),
        }
    }
}

/// True when `text` is `pattern`, in which `*` stands for any run of characters.
fn like(pattern: &str, text: &str) -> bool {
    let Some((start, rest)) = pattern.split_once('*') else { return pattern == text };
    let Some(mut text) = text.strip_prefix(start) else { return false };
    let mut parts: Vec<&str> = rest.split('*').collect();
    let end = parts.pop().unwrap_or("");
    for part in parts {
        match text.find(part) {
            Some(at) => text = &text[at + part.len()..],
            None => return false,
        }
    }
    text.ends_with(end)
}

/// What the variables and the system say now.
#[derive(Debug, Default)]
struct Settings {
    proxy: Option<Proxy>,
    skip: Vec<Rule>,
    /// The settings that name a proxy Beacon can't use.
    unusable: Vec<&'static str>,
}

impl Settings {
    /// `variable` reads an environment variable, `system` the system's own setting. A blank
    /// variable counts as none.
    fn read(variable: &dyn Fn(&str) -> Option<String>, system: &dyn Fn() -> Option<SystemProxy>) -> Settings {
        let get = |name: &'static str| variable(name).filter(|v| !v.trim().is_empty());
        let mut out = Settings::default();
        let mut refused = None;
        for name in ["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"] {
            // On Windows both spellings are one variable.
            let Some(value) = get(name).filter(|v| refused.as_ref() != Some(v)) else { continue };
            out.proxy = Proxy::parse(&value, name);
            if out.proxy.is_some() {
                break;
            }
            out.unusable.push(name);
            refused = Some(value);
        }
        if out.proxy.is_none() {
            const FROM: &str = "the system's settings";
            if let Some(system) = system() {
                out.proxy = Proxy::parse(&system.address, FROM);
                if out.proxy.is_none() {
                    out.unusable.push(FROM);
                }
                out.skip.extend(system.except.iter().filter_map(|e| Rule::from_system(e)));
            }
        }
        if out.proxy.is_some() {
            let list = get("no_proxy").or_else(|| get("NO_PROXY")).unwrap_or_default();
            out.skip.extend(list.split([',', ' ', '\t']).filter_map(Rule::from_variable));
        }
        out
    }
}

/// True for an address that is this computer or on the tailnet.
fn at_home(ip: IpAddr) -> bool {
    let ip = ip.to_canonical();
    ip.is_loopback() || is_tailnet(ip)
}

/// True for a host that never goes through a proxy, by its name alone.
fn never(host: &str) -> bool {
    if let Ok(ip) = host.parse::<IpAddr>() {
        return at_home(ip) || ip.is_unspecified();
    }
    let last = host.rsplit('.').next().unwrap_or("");
    // A name without a dot is this computer or one near it, `ts.net` is the tailnet. No name
    // ends in a part that starts with a digit: that is an address in an odd form (`127.1`).
    last == host || last == "localhost" || last.starts_with(|c: char| c.is_ascii_digit()) || host == "ts.net" || host.ends_with(".ts.net")
}

/// True for the hosts this project uses itself: they are on the internet, so nothing has to be
/// looked up before the proxy is asked for them. DNS often knows no outside name behind a proxy.
fn is_public(host: &str) -> bool {
    crate::update::DOWNLOAD_HOSTS.contains(&host) || Url::parse(crate::auth::DEFAULT_GATEWAY).is_some_and(|u| u.host == host)
}

// MARK: Connecting

type Tls = TlsStream<TcpStream>;
type Look = dyn Fn() -> Settings + Send + Sync;

/// The settings as they were last read, when the last reading began, and whether it goes on.
#[derive(Default)]
struct Known {
    settings: Arc<Settings>,
    begun: Option<Instant>,
    reading: bool,
}

/// The proxy that failed last, and when.
type Failed = Option<(Proxy, Instant)>;

/// Held while the first of two ways is tried. A caller with less time than `FIRST_WAY` drops
/// the connection in the middle of it; then `next` is noted, which puts the other way first
/// for the next request. Without this such a caller would meet the same silent proxy each time.
struct Trying<'a> {
    failed: &'a Mutex<Failed>,
    next: Failed,
    since: Instant,
    over: bool,
}

impl Drop for Trying<'_> {
    fn drop(&mut self) {
        if !self.over && self.since.elapsed() >= SILENT {
            *locked(self.failed) = self.next.take();
        }
    }
}

pub struct Outbound {
    look: Arc<Look>,
    known: Arc<Mutex<Known>>,
    /// Held while one connection waits for a reading, so that another waits for the same one.
    turn: tokio::sync::Mutex<()>,
    trust: Trust,
    /// `FIRST_WAY`; less in tests.
    first_way: Duration,
    failed: Mutex<Failed>,
    /// The last thing the log said about each setting, so that it is said once.
    said: Mutex<HashMap<&'static str, String>>,
    /// Tests: names that stand for a server on this computer, as DNS would have it.
    #[cfg(test)]
    names: HashMap<String, SocketAddr>,
}

fn locked<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// TLS over `tcp` to `host`, which `roots` have to vouch for.
async fn handshake(host: &str, tcp: TcpStream, alpn: &[u8], roots: Arc<rustls::RootCertStore>) -> std::io::Result<Tls> {
    let _ = tcp.set_nodelay(true);
    let name = rustls::pki_types::ServerName::try_from(host.to_string()).map_err(std::io::Error::other)?;
    let mut config = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .map_err(std::io::Error::other)?
        .with_root_certificates(roots)
        .with_no_client_auth();
    config.alpn_protocols = vec![alpn.to_vec()];
    tokio_rustls::TlsConnector::from(Arc::new(config)).connect(name, tcp).await
}

/// The addresses of `host`, looked up aside: a look-up nobody waits for any more must not keep
/// the program from ending.
async fn resolve(host: &str, port: u16) -> std::io::Result<Vec<SocketAddr>> {
    let at = (host.to_string(), port);
    let look = aside("look up", move || at.to_socket_addrs().map(Iterator::collect)).ok_or(std::io::ErrorKind::Other)?;
    look.await.map_err(std::io::Error::other)?
}

/// Asks the proxy at the other end of `tcp` for a connection to `host`.
async fn tunnel(mut tcp: TcpStream, host: &str, port: u16, login: Option<&str>) -> Result<TcpStream, String> {
    let to = if host.contains(':') { format!("[{host}]:{port}") } else { format!("{host}:{port}") };
    let mut ask = format!("CONNECT {to} HTTP/1.1\r\nHost: {to}\r\nUser-Agent: {}\r\n", crate::gateway::USER_AGENT);
    if let Some(login) = login {
        ask += &format!("Proxy-Authorization: Basic {login}\r\n");
    }
    ask += "\r\n";
    tcp.write_all(ask.as_bytes()).await.map_err(|e| format!("the proxy hung up: {e}"))?;
    let mut answer = vec![];
    let end = loop {
        if answer.len() > ANSWER_LIMIT {
            return Err("the proxy's answer is too large".into());
        }
        if let Some(at) = answer.windows(4).position(|w| w == b"\r\n\r\n") {
            break at + 4;
        }
        let mut chunk = [0u8; 2048];
        match tcp.read(&mut chunk).await {
            Ok(0) => return Err("the proxy hung up without an answer".into()),
            Ok(n) => answer.extend_from_slice(&chunk[..n]),
            Err(e) => return Err(format!("the proxy hung up: {e}")),
        }
    };
    let mut headers = [httparse::EMPTY_HEADER; 64];
    let mut parsed = httparse::Response::new(&mut headers);
    let status = match parsed.parse(&answer[..end]) {
        Ok(httparse::Status::Complete(_)) => parsed.code,
        _ => None,
    };
    match status {
        // The server says nothing before TLS begins, so nothing may follow the answer.
        Some(200..=299) if answer.len() == end => Ok(tcp),
        Some(200..=299) => Err("the proxy sent more than an answer".into()),
        Some(407) => Err("the proxy asks for a login it accepts (407)".into()),
        Some(s) => Err(format!("the proxy refused the connection ({s})")),
        None => Err("the proxy's answer is not HTTP".into()),
    }
}

impl Default for Outbound {
    fn default() -> Outbound {
        let look = || Settings::read(&|name| std::env::var(name).ok(), &crate::platform::system_proxy);
        Outbound::new(Arc::new(look), Trust::new(Arc::new(crate::platform::certificate_authorities)))
    }
}

impl Outbound {
    fn new(look: Arc<Look>, trust: Trust) -> Outbound {
        Outbound {
            look,
            known: Arc::default(),
            turn: tokio::sync::Mutex::new(()),
            trust,
            first_way: FIRST_WAY,
            failed: Mutex::new(None),
            said: Mutex::default(),
            #[cfg(test)]
            names: Default::default(),
        }
    }

    async fn dial(&self, host: &str, port: u16) -> std::io::Result<TcpStream> {
        #[cfg(test)]
        if let Some(at) = self.names.get(host) {
            return TcpStream::connect(at).await;
        }
        TcpStream::connect((host, port)).await
    }

    /// TLS to `host` over the connection `dial` makes. When nobody Beacon believes vouches for
    /// the server and this computer's certificates were not asked yet, once more with them.
    async fn secure<F: Future<Output = Result<TcpStream, String>>>(&self, host: &str, alpn: &[u8], dial: impl Fn() -> F) -> Result<Tls, String> {
        let roots = self.trust.roots();
        match handshake(host, dial().await?, alpn, roots.clone()).await {
            Err(e) if unknown_authority(&e) && self.trust.more_than(&roots).await => {
                handshake(host, dial().await?, alpn, self.trust.roots()).await.map_err(|e| e.to_string())
            }
            r => r.map_err(|e| e.to_string()),
        }
    }

    /// TLS to `host` without a proxy, whatever the settings say.
    pub async fn direct(&self, host: &str, port: u16, alpn: &[u8]) -> Result<Tls, String> {
        self.secure(host, alpn, || async { self.dial(host, port).await.map_err(|e| e.to_string()) }).await
    }

    async fn through(&self, proxy: &Proxy, host: &str, port: u16, alpn: &[u8]) -> Result<Tls, String> {
        let dial = || async {
            let tcp = self.dial_proxy(proxy).await.map_err(|e| format!("the proxy can't be reached: {e}"))?;
            tunnel(tcp, host, port, proxy.login.as_deref()).await
        };
        self.secure(host, alpn, dial).await
    }

    /// What the variables and the system say now. Read aside, since a system that does not
    /// answer would hold up everything Beacon does; never twice at once, and connections that
    /// wait together share one reading.
    async fn settings(&self) -> Arc<Settings> {
        let asked = Instant::now();
        let _turn = self.turn.lock().await;
        let (look, known) = (self.look.clone(), self.known.clone());
        {
            let mut k = locked(&self.known);
            if k.reading || k.begun.is_some_and(|at| at >= asked) {
                return k.settings.clone();
            }
            k.reading = true;
            k.begun = Some(Instant::now());
        }
        let reading = aside("proxy settings", move || {
            let settings = Arc::new(look());
            let mut k = locked(&known);
            k.settings = settings;
            k.reading = false;
        });
        match reading {
            Some(reading) => drop(tokio::time::timeout(READING, reading).await),
            None => locked(&self.known).reading = false,
        }
        locked(&self.known).settings.clone()
    }

    /// The proxy a connection to `host` goes through, or None for a direct one.
    async fn proxy_for(&self, host: &str, port: u16) -> Option<Proxy> {
        let host = host.strip_suffix('.').unwrap_or(host).to_ascii_lowercase();
        if never(&host) {
            return None;
        }
        let settings = self.settings().await;
        for from in &settings.unusable {
            self.say(from, format!("the proxy from {from} is not used: only http:// proxy addresses are"));
        }
        let proxy = settings.proxy.clone()?;
        if settings.skip.iter().any(|r| r.covers(&host, port)) {
            return None;
        }
        // Someone's own gateway can have any name and still be on the tailnet. A name that is
        // unknown here can't be reached directly, which is common behind a proxy; one that takes
        // too long could be anything, and is not given to the proxy.
        if !is_public(&host) {
            let found = tokio::time::timeout(LOOKUP, self.addresses(&host, port)).await.ok()?;
            if found.into_iter().any(at_home) {
                return None;
            }
        }
        Some(proxy)
    }

    async fn addresses(&self, host: &str, port: u16) -> Vec<IpAddr> {
        #[cfg(test)]
        if !self.names.is_empty() {
            // The stand-ins are on this computer, which would rule every proxy out.
            return self.names.get(&format!("{host} is at")).map(|a| a.ip()).into_iter().collect();
        }
        resolve(host, port).await.map(|all| all.iter().map(|a| a.ip()).collect()).unwrap_or_default()
    }

    async fn dial_proxy(&self, proxy: &Proxy) -> std::io::Result<TcpStream> {
        #[cfg(test)]
        if self.names.contains_key(&proxy.host) {
            return self.dial(&proxy.host, proxy.port).await;
        }
        TcpStream::connect(&resolve(&proxy.host, proxy.port).await?[..]).await
    }

    /// TLS to `host`, through the proxy when there is one for it. The proxy goes first, or the
    /// direct way while the proxy is noted as `failed`. The other way starts when the first
    /// failed or took `first_way`; the first goes on beside it, since it may only be slow, and
    /// the first connection made is the one that counts.
    pub async fn connect(&self, host: &str, port: u16, alpn: &[u8]) -> Result<Tls, String> {
        let Some(proxy) = self.proxy_for(host, port).await else {
            return self.direct(host, port, alpn).await;
        };
        let note = |failed: bool| *locked(&self.failed) = failed.then(|| (proxy.clone(), Instant::now()));
        let held = locked(&self.failed).as_ref().is_some_and(|(p, at)| *p == proxy && at.elapsed() < HOLD);
        let does_not_work = |why: &str| self.say(proxy.from, format!("the proxy from {} does not work ({why}): trying without it", proxy.from));
        let next = (!held).then(|| (proxy.clone(), Instant::now()));
        let mut trying = Trying { failed: &self.failed, next, since: Instant::now(), over: false };

        let (direct, through) = (self.direct(host, port, alpn), self.through(&proxy, host, port, alpn));
        let first_way = tokio::time::sleep(self.first_way);
        tokio::pin!(direct, through, first_way);
        // Why a way failed, once it did, and whether both were started.
        let (mut no_direct, mut no_proxy) = (None, None);
        let mut both = false;
        loop {
            // One is always enabled: `first_way` until both were started, and from then on each
            // way that has not failed, of which there is one or the loop ended.
            tokio::select! {
                biased;
                tls = &mut direct, if no_direct.is_none() && (held || both) => match tls {
                    Ok(tls) => {
                        trying.over = true;
                        if both {
                            note(true);
                        }
                        if !held {
                            does_not_work(no_proxy.as_deref().unwrap_or(&format!("no answer in {} s", self.first_way.as_secs())));
                        }
                        return Ok(tls);
                    }
                    Err(e) => no_direct = Some(e),
                },
                tls = &mut through, if no_proxy.is_none() && (!held || both) => match tls {
                    Ok(tls) => {
                        trying.over = true;
                        note(false);
                        self.say(proxy.from, format!("connecting through the proxy from {}", proxy.from));
                        return Ok(tls);
                    }
                    Err(e) => no_proxy = Some(e),
                },
                () = &mut first_way, if !both => {}
            }
            if let (Some(direct), Some(proxy)) = (&no_direct, &no_proxy) {
                // The next request has both ways again, the proxy first.
                note(false);
                if !held {
                    does_not_work(proxy);
                }
                return Err(format!("{direct}; through the proxy: {proxy}"));
            }
            if !both {
                both = true;
                trying.over = true;
                // Noted before the second way: a caller that gives up in the middle of it
                // starts with that one next time.
                note(!held);
            }
        }
    }

    /// Logs `text` unless it was the last thing said about the setting `from`.
    fn say(&self, from: &'static str, text: String) {
        let mut said = locked(&self.said);
        if said.get(from) != Some(&text) {
            info!("{text}");
            said.insert(from, text);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::testing::{proxy, Authority, Does};
    use super::*;
    use crate::net::Exchange;

    const HOST: &str = "gateway.example";

    fn variables(all: &'static [(&'static str, &'static str)]) -> impl Fn(&str) -> Option<String> {
        move |name| all.iter().find(|(n, _)| *n == name).map(|(_, v)| v.to_string())
    }

    fn settings(all: &'static [(&'static str, &'static str)]) -> Settings {
        Settings::read(&variables(all), &|| None)
    }

    /// The proxy as text a test can compare: `host:port login`.
    fn shown(p: &Option<Proxy>) -> Option<String> {
        p.as_ref().map(|p| format!("{}:{} {}", p.host, p.port, p.login.as_deref().unwrap_or("-")))
    }

    // MARK: The settings

    #[test]
    fn a_proxys_address() {
        let read = |s| shown(&Proxy::parse(s, "x"));
        for (text, want) in [
            ("http://proxy.corp:3128", "proxy.corp:3128 -"),
            (" HTTP://Proxy.Corp:3128/ ", "proxy.corp:3128 -"),
            ("proxy.corp:3128", "proxy.corp:3128 -"),
            ("http://proxy.corp", "proxy.corp:80 -"),
            ("http://[fd00::1]:3128", "fd00::1:3128 -"),
            ("http://[::1]", "::1:80 -"),
            ("http://me:secret@proxy.corp:3128", &format!("proxy.corp:3128 {}", base64(b"me:secret"))),
            ("me:secret@proxy.corp:3128", &format!("proxy.corp:3128 {}", base64(b"me:secret"))),
            // An `@` and escapes in the password.
            ("http://me:a@b%2Fc%zz%4@proxy.corp", &format!("proxy.corp:80 {}", base64(b"me:a@b/c%zz%4"))),
            ("http://me@proxy.corp", &format!("proxy.corp:80 {}", base64(b"me:"))),
        ] {
            assert_eq!(read(text).as_deref(), Some(want), "{text}");
        }
        for bad in [
            "https://proxy.corp:3128",
            "socks5://proxy.corp:1080",
            "socks5h://me:secret@proxy.corp",
            "",
            "http://",
            "http://:3128",
            "http://proxy.corp:0",
            "http://proxy.corp:99999",
            "http://proxy.corp:x",
            "http://proxy.corp/path",
            // A password with a `/` in it: what comes before must not pass for a host.
            "http://me:pa/ss@proxy.corp:3128",
            "http://me:pa?ss@proxy.corp:3128",
            "http://me:pa#ss@proxy.corp:3128",
            "http://proxy corp:80",
            "http://proxy.corp\r\nX: y",
            "http://[fd00::1:3128",
            "http://[proxy]:80",
            "http://prôxy.corp",
        ] {
            assert_eq!(read(bad), None, "{bad}");
        }
    }

    #[test]
    fn the_variables_come_before_the_system_and_an_unusable_one_is_passed_over() {
        let p = |all| settings(all).proxy.map(|p| (p.host, p.from));
        assert_eq!(p(&[]), None);
        assert_eq!(p(&[("https_proxy", "a"), ("HTTPS_PROXY", "b"), ("ALL_PROXY", "c")]), Some(("a".into(), "https_proxy")));
        assert_eq!(p(&[("https_proxy", " "), ("HTTPS_PROXY", "b")]), Some(("b".into(), "HTTPS_PROXY")));
        assert_eq!(p(&[("https_proxy", "socks5://a"), ("HTTPS_PROXY", "b")]), Some(("b".into(), "HTTPS_PROXY")));
        assert_eq!(settings(&[("https_proxy", "socks5://a"), ("HTTPS_PROXY", "socks5://a")]).unusable, ["https_proxy"]);
        assert_eq!(p(&[("all_proxy", "c")]), Some(("c".into(), "all_proxy")));
        // HTTP_PROXY is for plain http, which only ever goes to this computer.
        assert_eq!(p(&[("HTTP_PROXY", "a"), ("http_proxy", "a")]), None);

        let system = || Some(SystemProxy { address: "sys:8080".into(), except: vec!["a.example".into(), "<local>".into()] });
        let s = Settings::read(&variables(&[("ALL_PROXY", "socks5://me:secret@c")]), &system);
        assert_eq!(s.proxy.as_ref().map(|p| p.host.as_str()), Some("sys"));
        assert_eq!(s.unusable, ["ALL_PROXY"]);
        assert_eq!(s.skip.len(), 1);
        // NO_PROXY counts for the system's proxy too; the system's list only for its own.
        let s = Settings::read(&variables(&[("NO_PROXY", "b.example, c.example")]), &system);
        assert_eq!(s.skip.len(), 3);
        let s = Settings::read(&variables(&[("HTTPS_PROXY", "a")]), &system);
        assert!(s.skip.is_empty() && s.unusable.is_empty());
    }

    #[test]
    fn what_no_proxy_covers() {
        let covers = |list: &str, host: &str| list.split(',').filter_map(Rule::from_variable).any(|r| r.covers(host, 443));
        for (list, host) in [
            ("*", "github.com"),
            ("github.com", "github.com"),
            ("github.com", "api.github.com"),
            (".github.com", "api.github.com"),
            (".github.com", "github.com"),
            ("*.github.com", "api.github.com"),
            ("a.example, GitHub.com. ,b.example", "github.com"),
            ("github.com:443", "github.com"),
            ("git*.com", "github.com"),
            ("192.0.2.7", "192.0.2.7"),
            ("192.0.2.0/24", "192.0.2.7"),
            ("0.0.0.0/0", "192.0.2.7"),
            ("2001:db8::7", "2001:db8::7"),
            ("[2001:db8::7]", "2001:db8:0::7"),
            ("[2001:db8::7]:443", "2001:db8::7"),
            ("2001:db8::/32", "2001:db8::7"),
            ("192.0.2.7", "::ffff:192.0.2.7"),
        ] {
            assert!(covers(list, host), "{list} {host}");
        }
        for (list, host) in [
            ("", "github.com"),
            (" ,,", "github.com"),
            (".", "github.com"),
            ("github.com", "notgithub.com"),
            ("api.github.com", "github.com"),
            ("github.com:8443", "github.com"),
            ("github", "github.com"),
            ("com.example", "github.com"),
            ("192.0.2.0/24", "192.0.3.7"),
            ("192.0.2.7", "2001:db8::7"),
            ("0.0.0.0/0", "2001:db8::7"),
            ("::/0", "192.0.2.7"),
            ("192.0.2.0/33", "192.0.2.7"),
            ("192.0.2.0/x", "192.0.2.7"),
            ("2.7", "192.0.2.7"),
        ] {
            assert!(!covers(list, host), "{list} {host}");
        }
        // The system's lists: a name is that name alone.
        let covers = |entry: &str, host: &str| Rule::from_system(entry).is_some_and(|r| r.covers(host, 443));
        for (entry, host) in [("*.corp.example", "a.corp.example"), ("https://a.example", "a.example"), ("10.*", "10.1.2.3"), ("169.254/16", "169.254.9.9"), ("*.a.*.example", "x.a.b.example")] {
            assert!(covers(entry, host), "{entry} {host}");
        }
        for (entry, host) in [("corp.example", "a.corp.example"), ("*.corp.example", "corp.example"), ("<local>", "a.example"), ("*.a.*.example", "x.a.example"), ("ab*ba", "aba")] {
            assert!(!covers(entry, host), "{entry} {host}");
        }
    }

    #[test]
    fn this_computer_and_the_tailnet_never_use_a_proxy() {
        for host in [
            "localhost", "dev.localhost", "127.0.0.1", "127.9.9.9", "127.1", "::1", "::ffff:127.0.0.1", "0.0.0.0", "desk", "desk.example.ts.net",
            "100.64.0.1", "100.127.255.255", "::ffff:100.64.0.1", "fd7a:115c:a1e0::1",
        ] {
            assert!(never(host), "{host}");
        }
        for host in ["github.com", "ts.net.example", "notts.net", "localhost.example", "100.128.0.1", "192.0.2.7", "fd00::1"] {
            assert!(!never(host), "{host}");
        }
    }

    #[test]
    fn the_projects_own_hosts_need_no_look_up() {
        for host in ["github.com", "release-assets.githubusercontent.com"] {
            assert!(is_public(host));
        }
        assert!(is_public(&Url::parse(crate::auth::DEFAULT_GATEWAY).unwrap().host));
        assert!(!is_public(HOST));
    }

    // MARK: Connecting

    /// Beacon with the proxy `address`, trusting nobody new, with `names` in place of DNS.
    fn beacon(address: String, trusted: Option<&Authority>, names: &[(&str, SocketAddr)]) -> Outbound {
        let look = move || Settings::read(&|n| (n == "https_proxy").then(|| address.clone()), &|| None);
        let store: Vec<_> = trusted.iter().map(|a| a.root.clone()).collect();
        let mut out = Outbound::new(Arc::new(look), Trust::new(Arc::new(move || store.clone())));
        out.names = names.iter().map(|(n, a)| (n.to_string(), *a)).collect();
        // Never an outside lookup, even for a name with no stand-in.
        out.names.insert("unused".into(), SocketAddr::from(([127, 0, 0, 1], 9)));
        out
    }

    /// A port nobody listens on.
    async fn closed() -> SocketAddr {
        tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap()
    }

    /// Asks over a connection of Beacon's and returns the body, so the whole way is used.
    async fn ask(out: &Outbound) -> Result<String, String> {
        let mut tls = out.connect(HOST, 443, b"http/1.1").await?;
        tls.write_all(b"GET / HTTP/1.1\r\n\r\n").await.map_err(|e| e.to_string())?;
        let mut answer = String::new();
        tls.read_to_string(&mut answer).await.map_err(|e| e.to_string())?;
        Ok(answer.rsplit("\r\n").next().unwrap_or("").to_string())
    }

    #[tokio::test]
    async fn a_request_goes_through_the_proxy_with_its_login() {
        let ca = Authority::new();
        let (port, heads) = proxy(Does::Tunnel(ca.serve(HOST).await)).await;
        let nowhere = closed().await;
        let out = beacon(format!("http://me:secret@127.0.0.1:{port}"), Some(&ca), &[(HOST, nowhere)]);
        assert_eq!(ask(&out).await.unwrap(), "hello");
        let want = format!(
            "CONNECT {HOST}:443 HTTP/1.1\r\nHost: {HOST}:443\r\nUser-Agent: {}\r\nProxy-Authorization: Basic {}\r\n\r\n",
            crate::gateway::USER_AGENT,
            base64(b"me:secret")
        );
        // Twice: with the built-in authorities, then with this computer's.
        assert_eq!(*heads.lock().unwrap(), [want.clone(), want.clone()]);
        // They are known now, so the next request needs one connection.
        assert_eq!(ask(&out).await.unwrap(), "hello");
        assert_eq!(heads.lock().unwrap().len(), 3);
    }

    #[tokio::test]
    async fn without_a_proxy_the_computers_authorities_count_and_nobody_elses() {
        let ca = Authority::new();
        let at = ca.serve(HOST).await;
        let ask_trusting = |ca| async move { ask(&beacon(String::new(), ca, &[(HOST, at)])).await };
        assert_eq!(ask_trusting(Some(&ca)).await.unwrap(), "hello");
        for wrong in [None, Some(&Authority::new())] {
            assert_eq!(ask_trusting(wrong).await.unwrap_err().split(':').next(), Some("invalid peer certificate"));
        }
        // The right authority for another name.
        let other = ca.serve("other.example").await;
        let e = ask(&beacon(String::new(), Some(&ca), &[(HOST, other)])).await.unwrap_err();
        assert!(e.contains("not valid for name"), "{e}");
    }

    #[tokio::test]
    async fn what_never_uses_a_proxy_does_not_ask_it() {
        let ca = Authority::new();
        let (port, heads) = proxy(Does::Nothing).await;
        for host in ["localhost", "desk.example.ts.net", "mine.example"] {
            let at = ca.serve(host).await;
            let tailnet = SocketAddr::from(([100, 64, 0, 9], 443));
            let out = beacon(format!("http://127.0.0.1:{port}"), Some(&ca), &[(host, at), ("mine.example is at", tailnet)]);
            out.connect(host, 443, b"http/1.1").await.unwrap();
        }
        // A Rex server, whatever its name.
        let out = beacon(format!("http://127.0.0.1:{port}"), Some(&ca), &[(HOST, ca.serve(HOST).await)]);
        out.direct(HOST, 443, b"http/1.1").await.unwrap();
        assert!(heads.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn a_proxy_that_does_not_work_leaves_the_direct_way_and_is_left_alone_for_a_while() {
        let ca = Authority::new();
        let server = ca.serve(HOST).await;
        let stranger = Authority::new().serve(HOST).await;
        let mut huge = b"HTTP/1.1 200 OK\r\n".to_vec();
        huge.extend(b"X: y\r\n".repeat(100));
        huge.extend(b"\r\n");
        // Whole, but larger than anything a proxy says.
        let mut padded = b"HTTP/1.1 200 OK\r\nX: ".to_vec();
        padded.extend(vec![b'a'; ANSWER_LIMIT]);
        padded.extend(b"\r\n\r\n");
        for (does, why) in [
            (Does::Says(b"HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic\r\n\r\n".to_vec()), "(407)"),
            (Does::Says(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 6\r\n\r\nsecret".to_vec()), "(403)"),
            (Does::Says(b"HTTP/1.1 302 Found\r\nLocation: http://x/\r\n\r\n".to_vec()), "(302)"),
            (Does::Says(b"\x05\xff not http\r\n\r\n".to_vec()), "not HTTP"),
            (Does::Says(b"HTTP/1.1 200 OK\r\n\r\n\x16\x03\x03".to_vec()), "more than an answer"),
            (Does::Says(huge), "not HTTP"),
            (Does::Says(padded), "too large"),
            (Does::Endless, "too large"),
            // A proxy that opens every connection itself, with an authority nobody here knows.
            (Does::Tunnel(stranger), "invalid peer certificate"),
        ] {
            let (port, heads) = proxy(does).await;
            let out = beacon(format!("http://me:secret@127.0.0.1:{port}"), Some(&ca), &[(HOST, server)]);
            assert_eq!(ask(&out).await.unwrap(), "hello", "{why}");
            let said = locked(&out.said)["https_proxy"].clone();
            assert!(said.contains(why), "{said}");
            // The next requests go directly at once.
            let asked = heads.lock().unwrap().len();
            for _ in 0..3 {
                assert_eq!(ask(&out).await.unwrap(), "hello");
            }
            assert_eq!(heads.lock().unwrap().len(), asked, "{why}");
            // Later the proxy is asked again.
            locked(&out.failed).as_mut().unwrap().1 = Instant::now().checked_sub(HOLD).unwrap();
            assert_eq!(ask(&out).await.unwrap(), "hello");
            assert!(heads.lock().unwrap().len() > asked, "{why}");
        }
    }

    #[tokio::test]
    async fn a_silent_or_slow_proxy_costs_one_request_a_few_seconds() {
        let ca = Authority::new();
        let server = ca.serve(HOST).await;
        for does in [Does::Nothing, Does::Drips] {
            let (port, _) = proxy(does).await;
            let mut out = beacon(format!("http://127.0.0.1:{port}"), Some(&ca), &[(HOST, server)]);
            // The proxy that drips would be done after 19 s.
            out.first_way = Duration::from_secs(2);
            let began = Instant::now();
            assert_eq!(ask(&out).await.unwrap(), "hello");
            assert!(began.elapsed() >= out.first_way);
            let began = Instant::now();
            assert_eq!(ask(&out).await.unwrap(), "hello");
            assert!(began.elapsed() < out.first_way);
        }
    }

    #[tokio::test]
    async fn a_slow_proxy_that_is_the_only_way_gets_the_time_it_needs() {
        let ca = Authority::new();
        let (port, _) = proxy(Does::Late(Duration::from_millis(600), ca.serve(HOST).await)).await;
        // The direct way is refused at once, or nobody answers there.
        let (silent, _) = proxy(Does::Nothing).await;
        for direct in [closed().await, SocketAddr::from(([127, 0, 0, 1], silent))] {
            let mut out = beacon(format!("http://127.0.0.1:{port}"), Some(&ca), &[(HOST, direct)]);
            out.first_way = Duration::from_millis(300);
            // Once before, so that the certificates are read.
            assert_eq!(ask(&out).await.unwrap(), "hello");
            for _ in 0..3 {
                let began = Instant::now();
                assert_eq!(ask(&out).await.unwrap(), "hello");
                assert!(began.elapsed() < Duration::from_millis(850), "it goes on while the other way is tried");
                assert!(locked(&out.failed).is_none());
            }
            // Left alone since an earlier failure, it is second, and in front again after that.
            let settings = out.settings().await;
            *locked(&out.failed) = Some((settings.proxy.clone().unwrap(), Instant::now()));
            assert_eq!(ask(&out).await.unwrap(), "hello");
            assert!(locked(&out.failed).is_none());
        }
    }

    #[tokio::test]
    async fn a_slow_direct_way_is_not_given_up_for_a_proxy_that_does_not_work() {
        let ca = Authority::new();
        let (port, _) = proxy(Does::Nothing).await;
        // It listens, but its answers come late: a stand-in for a slow line.
        let server = ca.serve(HOST).await;
        let slow = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let at = slow.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut io, _)) = slow.accept().await {
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(600)).await;
                    let mut to = TcpStream::connect(server).await.unwrap();
                    let _ = tokio::io::copy_bidirectional(&mut io, &mut to).await;
                });
            }
        });
        let mut out = beacon(format!("http://127.0.0.1:{port}"), Some(&ca), &[(HOST, at)]);
        out.first_way = Duration::from_millis(300);
        for _ in 0..3 {
            assert_eq!(ask(&out).await.unwrap(), "hello");
            assert!(locked(&out.failed).is_some(), "the direct way stays in front");
        }
    }

    #[tokio::test]
    async fn a_name_nobody_waits_for_is_looked_up_aside() {
        let found = resolve("127.0.0.1", 80).await.unwrap();
        assert_eq!(found, [SocketAddr::from(([127, 0, 0, 1], 80))]);
    }

    #[tokio::test]
    async fn a_caller_with_less_time_goes_the_other_way_next() {
        let ca = Authority::new();
        let (port, heads) = proxy(Does::Nothing).await;
        let out = beacon(format!("http://127.0.0.1:{port}"), Some(&ca), &[(HOST, ca.serve(HOST).await)]);
        // Given up at once: that says nothing about the proxy.
        assert!(tokio::time::timeout(Duration::from_millis(200), ask(&out)).await.is_err());
        assert!(locked(&out.failed).is_none());
        assert!(tokio::time::timeout(SILENT + Duration::from_millis(200), ask(&out)).await.is_err());
        assert_eq!(heads.lock().unwrap().len(), 2);
        assert_eq!(ask(&out).await.unwrap(), "hello");
        assert_eq!(heads.lock().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn connections_that_wait_together_share_a_reading() {
        let reads = Arc::new(Mutex::new(0));
        let count = reads.clone();
        let look = move || {
            *locked(&count) += 1;
            std::thread::sleep(Duration::from_millis(100));
            settings(&[("https_proxy", "a.example")])
        };
        let out = Outbound { look: Arc::new(look), ..beacon(String::new(), None, &[]) };
        let all = futures_util::future::join_all((0..10).map(|_| out.proxy_for(HOST, 443))).await;
        assert!(all.iter().all(Option::is_some));
        assert!(*locked(&reads) <= 2, "{}", locked(&reads));
        // A later one reads again.
        let before = *locked(&reads);
        assert!(out.proxy_for(HOST, 443).await.is_some());
        assert_eq!(*locked(&reads), before + 1);
    }

    #[test]
    fn both_ways_fit_in_the_time_a_push_has() {
        // A connection waits for the reading that goes on and for the one after it.
        assert!(READING * 2 + LOOKUP + FIRST_WAY < crate::gateway::TIMEOUT);
    }

    #[tokio::test]
    async fn when_both_ways_fail_there_were_two_tries_and_the_next_request_has_both_again() {
        let ca = Authority::new();
        let (port, heads) = proxy(Does::Says(b"HTTP/1.1 502 Bad Gateway\r\n\r\n".to_vec())).await;
        let out = beacon(format!("http://127.0.0.1:{port}"), Some(&ca), &[(HOST, closed().await)]);
        for n in 1..=3 {
            let e = ask(&out).await.unwrap_err();
            assert!(e.contains("refused") && e.contains("; through the proxy: the proxy refused the connection (502)"), "{e}");
            assert_eq!(heads.lock().unwrap().len(), n);
        }
    }

    #[tokio::test]
    async fn a_network_that_needs_its_proxy_again_gets_it_back() {
        let ca = Authority::new();
        let (port, heads) = proxy(Does::Tunnel(ca.serve(HOST).await)).await;
        let out = beacon(format!("http://127.0.0.1:{port}"), Some(&ca), &[(HOST, closed().await)]);
        let now = (out.look)().proxy.unwrap();
        // It failed a moment ago, so the direct way goes first; that fails, and the same
        // request goes through the proxy.
        *locked(&out.failed) = Some((now.clone(), Instant::now()));
        assert_eq!(ask(&out).await.unwrap(), "hello");
        assert!(locked(&out.failed).is_none());
        assert_eq!(heads.lock().unwrap().len(), 2);
        // Another proxy that failed says nothing about this one.
        *locked(&out.failed) = Some((Proxy { port: 1, ..now }, Instant::now()));
        assert_eq!(ask(&out).await.unwrap(), "hello");
        assert_eq!(heads.lock().unwrap().len(), 3);
    }

    #[tokio::test(start_paused = true)]
    async fn a_system_that_does_not_answer_holds_no_connection_up_for_long() {
        let (release, wait) = std::sync::mpsc::channel::<()>();
        let wait = Mutex::new(wait);
        let reads = Arc::new(Mutex::new(0));
        let count = reads.clone();
        let out = beacon(String::new(), None, &[]);
        let look = move || {
            *locked(&count) += 1;
            let _ = locked(&wait).recv();
            settings(&[("https_proxy", "late.example")])
        };
        let out = Outbound { look: Arc::new(look), ..out };
        let began = tokio::time::Instant::now();
        for _ in 0..3 {
            assert_eq!(out.proxy_for(HOST, 443).await, None);
        }
        assert_eq!(began.elapsed().as_secs(), READING.as_secs());
        // What it says in the end counts from then on, also while it is silent again.
        release.send(()).unwrap();
        while locked(&out.known).reading {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(*locked(&reads), 1);
        assert_eq!(out.proxy_for(HOST, 443).await.unwrap().host, "late.example");
    }

    #[tokio::test]
    async fn settings_that_change_count_for_the_next_connection() {
        let ca = Authority::new();
        let server = ca.serve(HOST).await;
        let (port, heads) = proxy(Does::Tunnel(server)).await;
        let mut out = beacon(String::new(), Some(&ca), &[(HOST, server)]);
        let system = Arc::new(Mutex::new(None));
        let seen = system.clone();
        out.look = Arc::new(move || Settings::read(&|_| None, &|| locked(&seen).clone()));
        assert_eq!(ask(&out).await.unwrap(), "hello");
        assert_eq!(heads.lock().unwrap().len(), 0);
        let set = |except: &[&str]| Some(SystemProxy { address: format!("127.0.0.1:{port}"), except: except.iter().map(|e| e.to_string()).collect() });
        *locked(&system) = set(&[]);
        assert_eq!(ask(&out).await.unwrap(), "hello");
        assert_eq!(heads.lock().unwrap().len(), 1);
        *locked(&system) = set(&["*.example"]);
        assert_eq!(ask(&out).await.unwrap(), "hello");
        assert_eq!(heads.lock().unwrap().len(), 1);
    }

    #[tokio::test]
    async fn no_text_holds_any_part_of_a_proxys_address() {
        let login = base64(b"hunter:Pa55word");
        let secret = |text: &str| ["hunter", "Pa55word", "proxy-host", &login].iter().any(|s| text.contains(s));
        let nowhere = closed().await;
        let (port, _) = proxy(Does::Says(b"HTTP/1.1 407 hunter:Pa55word\r\nX: Pa55word\r\n\r\nPa55word".to_vec())).await;
        let asked = SocketAddr::from(([127, 0, 0, 1], port));
        for address in [
            "http://hunter:Pa55word@proxy-host.example:3128",
            "http://hunter:Pa55word@refused.example",
            "http://hunter:Pa55word@unknown host",
            "http://hunter:Pa/55word@proxy-host.example",
            "socks5://hunter:Pa55word@proxy-host.example",
            "hunter:Pa55word@proxy-host.example:x",
            "hunter:Pa55word",
        ] {
            let out = beacon(address.into(), None, &[(HOST, nowhere), ("proxy-host.example", asked), ("refused.example", nowhere)]);
            let e = ask(&out).await.unwrap_err();
            let settings = format!("{:?}", (out.look)());
            let said = locked(&out.said).values().cloned().collect::<Vec<_>>().join("\n");
            assert!(!said.is_empty(), "{address}");
            for text in [&e, &settings, &said] {
                assert!(!secret(text), "{address}: {text}");
            }
        }
    }

    /// Plain http goes to this computer alone and never near a proxy or a certificate.
    #[tokio::test]
    async fn plain_http_to_this_computer_is_as_it_was() {
        let (base, seen) = crate::net::testing::serve(vec![crate::net::testing::canned(200, "x")]).await;
        let url = Url::parse(&base).unwrap();
        assert_eq!(Exchange::open("GET", &url, &[], None).await.unwrap().body(9).await.unwrap(), b"x");
        assert_eq!(seen.lock().unwrap().len(), 1);
    }
}
