//! Finds the Rex server on this machine without any configuration, before every connection
//! attempt:
//!
//! 1. `REX_SERVER`, which Rex sets in its own terminals.
//! 2. The default local socket: macOS `~/Library/Application Support/rex/server.sock`,
//!    Linux `$XDG_RUNTIME_DIR/rex/server.sock` (`/run/user/<uid>/rex/server.sock`).
//! 3. `rex --autostart=false server status --json` (never starts a server): its `endpoint`,
//!    else its Tailscale HTTPS URL.
//!
//! Windows has no socket file to look for: there step 3 comes before the default pipe,
//! `\\.\pipe\rex-<SID>`, and its CLI is `rex.com` (`rex.exe` is the app).

use crate::config::home;
use crate::platform::{is_executable, Os, OS};
use crate::util::Json;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Where a Rex server listens: its local Unix socket, its named pipe on this computer
/// (Windows; the pipe's name, without `\\.\pipe\`), or an HTTP(S) address such as its
/// Tailscale URL.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Endpoint {
    Unix(PathBuf),
    Pipe(String),
    Url { secure: bool, host: String, port: u16, raw: String },
}

/// The pipe `\\.\pipe\<name>`, or `//./pipe/<name>` as a URL writes it (with any number of
/// slashes before the dot): its name. A pipe on another computer, or a name with a separator
/// in it, is none.
fn pipe_name(path: &str) -> Option<String> {
    let path = path.replace('/', "\\");
    let rest = path.trim_start_matches('\\').strip_prefix(".\\")?;
    let (word, name) = rest.split_once('\\')?;
    (word.eq_ignore_ascii_case("pipe") && !name.is_empty() && !name.contains('\\')).then(|| name.to_string())
}

/// The short form `unix:/path` written as `unix:///path`, which every Beacon reads. None for
/// any other address.
pub fn long_unix(s: &str) -> Option<String> {
    let (scheme, path) = s.split_once(':')?;
    (scheme.eq_ignore_ascii_case("unix") && path.starts_with('/') && !path.starts_with("//")).then(|| format!("unix://{path}"))
}

impl Endpoint {
    /// Parses `unix:///path/to/server.sock` (percent-encoded, as Rex prints it) or its short
    /// form `unix:/path/to/server.sock`, Rex for Windows's `npipe:////./pipe/<name>` or a bare
    /// `\\.\pipe\<name>`, or an `http(s)://` / `ws(s)://` address.
    pub fn parse(s: &str) -> Option<Endpoint> {
        let s = s.trim();
        if s.starts_with("\\\\") {
            return pipe_name(s).map(Endpoint::Pipe);
        }
        if let Some(long) = long_unix(s) {
            return Endpoint::parse(&long);
        }
        let (scheme, rest) = s.split_once("://")?;
        match scheme.to_ascii_lowercase().as_str() {
            "unix" => {
                let path = percent_decode(rest);
                (path.starts_with('/') && path.len() > 1).then(|| Endpoint::Unix(PathBuf::from(path)))
            }
            // Two slashes of the scheme, then the pipe's own `//./pipe/<name>`.
            "npipe" => pipe_name(&percent_decode(rest)).map(Endpoint::Pipe),
            sch @ ("http" | "https" | "ws" | "wss") => {
                let secure = sch == "https" || sch == "wss";
                let authority = rest.split(['/', '?', '#']).next()?;
                let authority = authority.rsplit('@').next()?;
                let (host, port) = if let Some(v6) = authority.strip_prefix('[') {
                    let (h, after) = v6.split_once(']')?;
                    (h.to_string(), after.strip_prefix(':').map(str::to_string))
                } else {
                    match authority.rsplit_once(':') {
                        Some((h, p)) => (h.to_string(), Some(p.to_string())),
                        None => (authority.to_string(), None),
                    }
                };
                if host.is_empty() {
                    return None;
                }
                let port = match port {
                    Some(p) => p.parse().ok()?,
                    None => if secure { 443 } else { 80 },
                };
                Some(Endpoint::Url { secure, host, port, raw: s.to_string() })
            }
            _ => None,
        }
    }

    /// True when both name one server: the same socket file (through any links), the same
    /// pipe (Windows names pipes in any case), or the same scheme, host and port.
    pub fn same(&self, other: &Endpoint) -> bool {
        match (self, other) {
            (Endpoint::Unix(a), Endpoint::Unix(b)) => {
                let real = |p: &PathBuf| p.canonicalize().unwrap_or_else(|_| p.clone());
                real(a) == real(b)
            }
            (Endpoint::Pipe(a), Endpoint::Pipe(b)) => a.eq_ignore_ascii_case(b),
            (Endpoint::Url { secure: s1, host: h1, port: p1, .. }, Endpoint::Url { secure: s2, host: h2, port: p2, .. }) => {
                s1 == s2 && p1 == p2 && h1.eq_ignore_ascii_case(h2)
            }
            _ => false,
        }
    }

    /// Short name for log lines.
    pub fn short(&self) -> String {
        match self {
            Endpoint::Unix(_) | Endpoint::Pipe(_) => "local".into(),
            Endpoint::Url { host, .. } => host.clone(),
        }
    }
}

impl std::fmt::Display for Endpoint {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Endpoint::Unix(p) => write!(f, "unix:{}", p.display()),
            Endpoint::Pipe(name) => write!(f, "npipe:////./pipe/{name}"),
            Endpoint::Url { raw, .. } => f.write_str(raw),
        }
    }
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Some(v) = std::str::from_utf8(&b[i + 1..i + 3]).ok().and_then(|h| u8::from_str_radix(h, 16).ok()) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Rex's default local endpoint on this OS: its socket, or on Windows the pipe named for this
/// user's SID (None when the SID can't be read).
#[cfg(target_os = "macos")]
pub fn default_endpoint() -> Option<Endpoint> {
    Some(Endpoint::Unix(home().join("Library/Application Support/rex/server.sock")))
}

#[cfg(target_os = "linux")]
pub fn default_endpoint() -> Option<Endpoint> {
    let runtime = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).unwrap_or_else(crate::platform::fallback_runtime_dir);
    Some(Endpoint::Unix(runtime.join("rex/server.sock")))
}

#[cfg(windows)]
pub fn default_endpoint() -> Option<Endpoint> {
    Some(Endpoint::Pipe(format!("rex-{}", crate::platform::user_sid()?)))
}

/// Where the rex CLI usually lives. Background jobs get no shell PATH.
pub fn cli_candidates() -> Vec<PathBuf> {
    let h = home();
    let path = std::env::var_os("PATH").unwrap_or_default();
    let on_path = std::env::split_paths(&path).filter(|p| p.is_absolute());
    match OS {
        Os::Mac | Os::Linux => {
            let mut paths: Vec<PathBuf> = on_path.map(|p| p.join("rex")).collect();
            if OS == Os::Mac {
                paths.push(h.join(
                    "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
                ));
                paths.push("/opt/homebrew/bin/rex".into());
            }
            paths.extend([
                "/usr/local/bin/rex".into(),
                h.join(".local/bin/rex"),
                h.join("bin/rex"),
                "/usr/bin/rex".into(),
            ]);
            paths
        }
        // `rex.com` is the console CLI; `rex.exe` beside it is the app. Rex's own installer
        // puts both in the local app data; WinGet links them, an MSI puts them in Program Files.
        Os::Windows => {
            let local = std::env::var_os("LOCALAPPDATA").map(PathBuf::from).filter(|p| p.is_absolute());
            let programs = std::env::var_os("ProgramFiles").map(PathBuf::from).filter(|p| p.is_absolute());
            let mut paths: Vec<PathBuf> = on_path.map(|p| p.join("rex.com")).collect();
            if let Some(local) = local {
                paths.push(local.join(r"Superlogical\Rex\rex.com"));
                paths.push(local.join(r"Microsoft\WinGet\Links\rex.com"));
            }
            if let Some(programs) = programs {
                paths.push(programs.join(r"Rex Server\rex.com"));
            }
            paths
        }
    }
}

pub async fn find() -> Option<Endpoint> {
    if let Some(ep) = std::env::var("REX_SERVER").ok().and_then(|s| Endpoint::parse(&s)) {
        return Some(ep);
    }
    match default_endpoint() {
        Some(Endpoint::Unix(sock)) if sock.exists() => Some(Endpoint::Unix(sock)),
        // A pipe is not a file to look for: Rex's CLI knows where its server is (also one
        // started with a runtime folder of its own), and the default pipe is the last resort.
        Some(pipe @ Endpoint::Pipe(_)) => Some(from_cli().await.unwrap_or(pipe)),
        _ => from_cli().await,
    }
}

async fn from_cli() -> Option<Endpoint> {
    let rex = cli_candidates().into_iter().find(|p| is_executable(p))?;
    let out = run(&rex, &["--autostart=false", "--timeout", "3s", "server", "status", "--json"]).await?;
    let status: serde_json::Value = serde_json::from_slice(&out).ok()?;
    if let Some(ep) = status.str("endpoint").and_then(Endpoint::parse) {
        match &ep {
            Endpoint::Unix(p) if !p.exists() => {} // fall through to Tailscale
            _ => return Some(ep),
        }
    }
    status.obj("tailscale")?.obj("https")?.text("url").and_then(|u| Endpoint::parse(&u))
}

/// Runs a command; its stdout, or None if it failed or took over 5 s.
pub async fn run(path: &Path, args: &[&str]) -> Option<Vec<u8>> {
    let child = crate::tools::async_command(path)?
        .args(args)
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .ok()?;
    let out = tokio::time::timeout(Duration::from_secs(5), child.wait_with_output()).await.ok()?.ok()?;
    out.status.success().then_some(out.stdout)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_endpoints() {
        assert_eq!(
            Endpoint::parse("unix:///Users/me/Library/Application%20Support/rex/server.sock"),
            Some(Endpoint::Unix("/Users/me/Library/Application Support/rex/server.sock".into()))
        );
        assert_eq!(Endpoint::parse("unix:///run/user/1000/rex/server.sock").unwrap().to_string(), "unix:/run/user/1000/rex/server.sock");
        match Endpoint::parse("https://rex-box.example.ts.net/").unwrap() {
            Endpoint::Url { secure, host, port, .. } => {
                assert!(secure);
                assert_eq!(host, "rex-box.example.ts.net");
                assert_eq!(port, 443);
            }
            e => panic!("{e:?}"),
        }
        match Endpoint::parse("http://127.0.0.1:8765").unwrap() {
            Endpoint::Url { secure, port, .. } => assert!(!secure && port == 8765),
            e => panic!("{e:?}"),
        }
        assert_eq!(Endpoint::parse("login-server:///run/x.sock"), None);
        assert_eq!(Endpoint::parse("unix://"), None);
        assert_eq!(Endpoint::parse("nonsense"), None);
    }

    #[test]
    fn the_short_form_of_a_socket_is_its_long_form() {
        for (short, long) in [
            ("unix:/run/user/1000/rex/server.sock", "unix:///run/user/1000/rex/server.sock"),
            ("UNIX:/Users/me/Application%20Support/a%25b.sock", "unix:///Users/me/Application%20Support/a%25b.sock"),
            ("unix:/run/a://b.sock", "unix:///run/a://b.sock"),
        ] {
            let e = Endpoint::parse(short).unwrap();
            assert_eq!(Some(&e), Endpoint::parse(long).as_ref());
            assert!(e.same(&Endpoint::parse(long).unwrap()));
        }
        // What the log prints reads back.
        let e = Endpoint::parse("unix:///run/user/1000/rex/server.sock").unwrap();
        assert_eq!(Endpoint::parse(&e.to_string()), Some(e));
        for none in ["unix:", "unix:/", "unix:x", "unix://x", "unix:x/server.sock", "login-server:/run/x.sock"] {
            assert_eq!(Endpoint::parse(none), None, "{none:?}");
        }
    }

    #[test]
    fn two_spellings_of_one_server_are_the_same() {
        let p = |s: &str| Endpoint::parse(s).unwrap();
        assert!(p("https://Rex-Box.example.ts.net/").same(&p("https://rex-box.example.ts.net:443")));
        assert!(p("wss://rex-box.example.ts.net").same(&p("https://rex-box.example.ts.net")));
        assert!(!p("https://rex-box.example.ts.net").same(&p("http://rex-box.example.ts.net")));
        assert!(!p("https://rex-box.example.ts.net").same(&p("https://rex-box.example.ts.net:8443")));
        assert!(!p("https://rex-box.example.ts.net").same(&p("https://other.example.ts.net")));
        assert!(p("unix:///run/user/1000/rex/server.sock").same(&p("unix:///run/user/1000/rex/server%2Esock")));
        assert!(!p("unix:///run/user/1000/rex/server.sock").same(&p("unix:///run/user/1001/rex/server.sock")));
        assert!(!p("unix:///run/user/1000/rex/server.sock").same(&p("https://rex-box.example.ts.net")));
    }

    #[test]
    fn parses_rex_for_windows_pipes() {
        let sid = "S-1-5-21-1004336348-1177238915-682003330-1001";
        let pipe = Endpoint::Pipe(format!("rex-{sid}"));
        // As `REX_SERVER` and `server status --json` give it, and as Windows writes it.
        assert_eq!(Endpoint::parse(&format!("npipe:////./pipe/rex-{sid}")), Some(pipe.clone()));
        assert_eq!(Endpoint::parse(&format!(r"\\.\pipe\rex-{sid}")), Some(pipe.clone()));
        assert_eq!(Endpoint::parse(&format!("  \\\\.\\PIPE\\rex-{sid}\n")), Some(pipe.clone()));
        assert_eq!(Endpoint::parse("npipe://./pipe/rex-a%20b"), Some(Endpoint::Pipe("rex-a b".into())));
        // It prints as Rex prints it, and reads back the same.
        assert_eq!(pipe.to_string(), format!("npipe:////./pipe/rex-{sid}"));
        assert_eq!(Endpoint::parse(&pipe.to_string()), Some(pipe.clone()));
        assert_eq!(pipe.short(), "local");
        // Windows names pipes in any case.
        assert!(pipe.same(&Endpoint::Pipe(format!("REX-{}", sid.to_lowercase()))));
        assert!(!pipe.same(&Endpoint::Pipe("rex-other".into())));
        assert!(!pipe.same(&Endpoint::parse("unix:///run/user/1000/rex/server.sock").unwrap()));
        // Another computer's pipe, something else than a pipe, and no name.
        for none in [r"\\server\pipe\rex", "npipe:////server/pipe/rex", r"\\.\mailslot\rex", r"\\.\pipe\", "npipe:////./pipe/", r"\\.\pipe\a\b", "npipe:"] {
            assert_eq!(Endpoint::parse(none), None, "{none:?}");
        }
    }

    #[test]
    fn rexs_endpoint_is_where_this_system_has_it() {
        let local = default_endpoint().expect("this system's default");
        match crate::platform::OS {
            Os::Mac => assert_eq!(local, Endpoint::Unix(home().join("Library/Application Support/rex/server.sock"))),
            Os::Linux => assert!(matches!(&local, Endpoint::Unix(p) if p.is_absolute() && p.ends_with("rex/server.sock")), "{local:?}"),
            Os::Windows => assert!(matches!(&local, Endpoint::Pipe(name) if name.starts_with("rex-S-1-5-")), "{local:?}"),
        }
    }

    #[test]
    fn the_cli_is_looked_for_where_this_system_puts_it() {
        let paths = cli_candidates();
        assert!(!paths.is_empty() && paths.iter().all(|p| p.is_absolute()), "{paths:?}");
        let name = if crate::platform::OS == Os::Windows { "rex.com" } else { "rex" };
        assert!(paths.iter().all(|p| p.file_name().is_some_and(|n| n == name)), "{paths:?}");
    }

    #[cfg(unix)]
    #[test]
    fn a_program_is_a_file_someone_may_run() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("discovery-program-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("rex");
        std::fs::write(&file, "").unwrap();
        for (mode, runs) in [(0o644, false), (0o600, false), (0o755, true), (0o700, true), (0o001, true)] {
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(mode)).unwrap();
            assert_eq!(is_executable(&file), runs, "{mode:o}");
        }
        // A folder has the bits and is no program; nor is a name with nothing behind it.
        assert!(!is_executable(&dir));
        assert!(!is_executable(&dir.join("missing")));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
