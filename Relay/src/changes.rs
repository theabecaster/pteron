//! `git_changes` and `git_diff`: what a pane's git repository has changed, for a registered
//! phone that asks.
//!
//! A repository can name programs for git to run: filters, diff drivers, hooks, a file system
//! monitor, a transport. The person who opened a folder in a terminal did not agree to any of
//! them, so none may run because a phone looked. Leaving them out one by one with flags is not
//! enough (`git status` and `git diff` start several whatever the flags say). So git never
//! works on the real repository here:
//!
//! 1. In the real repository only `git config --no-includes` and `git rev-parse` run, in this
//!    order. Neither reads the index, which is what starts the file system monitor and the
//!    filters. `rev-parse` follows the includes of the config, so what they name is checked
//!    first. No name the repository chose is given to git where it could be an option.
//! 2. Every other command runs on a private git folder (`Private`) in Beacon's state folder,
//!    with a copy of the index, the real objects read through `alternates`, and a config
//!    Beacon wrote. No config of the repository, the user or the system is read there. A
//!    `.gitattributes` can still name a driver, but the program behind the name is in a config.
//!
//! The real git folder is only read. A repository this can't rebuild exactly is answered with
//! `failed`: a wrong diff is worse than none.
//!
//! What this is not: a sandbox. git itself reads the repository's files with this user's
//! rights, so a fault in git's own parsing is not contained; the user's git in the same folder
//! has the same exposure. README, step 10, says the same.
//!
//! Paths, branches and lines leave this module only in an action's result. None is logged.

use crate::idle::Sense;
use crate::platform::GIT;
use crate::rex::Conn;
use crate::tools::{self, Fault, Ran};
use crate::util::{sha256_hex, Json};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashSet};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

/// How long one request may take. Rex waits 10 s for an answer.
const WAIT: Duration = Duration::from_secs(6);
/// How much of that the search for the base may take when the answer can do without it.
const BASE_WAIT: Duration = Duration::from_millis(1500);
/// The most files listed, over all pages.
const FILES: usize = 1000;
/// The most new files that are marked in the copied index, which is what counts their lines
/// and finds a rename made with plain `mv`.
const NEW_FILES: usize = 2000;
/// The most submodules named.
const SUBMODULES: usize = 20;
/// The most lines and bytes of one file's patch.
const LINES: usize = 5000;
const PATCH: usize = 256 * 1024;
/// The largest index that is copied, its shared part included.
const INDEX: u64 = 64 << 20;
/// The largest file of ignore rules or attributes that is copied.
const RULES: u64 = 1 << 20;
/// How much one git command may print.
const PRINT: usize = 16 << 20;
/// A file over this size is compared but not shown (`core.bigFileThreshold`).
const LARGE: u64 = 2 << 20;
/// The most config files that others include.
const INCLUDES: usize = 10;
/// The most object folders one repository borrows from.
const STORES: usize = 16;
/// What is kept free in a reply for the words around the result.
const ENVELOPE: usize = 4096;

/// Why there is no answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    BadRequest,
    NoFolder,
    NotRepository,
    NotYours,
    Denied,
    NoBase,
    Stale,
    Gone,
    TooLarge,
    Busy,
    TimedOut,
    /// The repository is made to read files that are not its own.
    Outside,
    /// A partial clone, and a git that fetches what is missing whatever it is told.
    Partial,
    Failed,
}

impl Refusal {
    /// The error's `code` and `message`.
    pub fn words(self) -> (&'static str, &'static str) {
        match self {
            Refusal::BadRequest => ("bad_request", "An argument is missing or wrong."),
            Refusal::NoFolder => ("no_folder", "The folder of this pane can't be told."),
            Refusal::NotRepository => ("not_repository", "This folder isn't in a Git repository."),
            Refusal::NotYours => ("not_yours", "This repository belongs to another user of this computer."),
            Refusal::Denied => ("denied", concat!(crate::beacon_name!(), " isn't allowed to read this folder.")),
            Refusal::NoBase => ("no_base", "There is no branch to compare with."),
            Refusal::Stale => ("stale", "The repository changed since the list was read."),
            Refusal::Gone => ("gone", "This file has no changes now."),
            Refusal::TooLarge => ("too_large", "This repository is too large to read this way."),
            Refusal::Busy => ("busy", "Another request is under way. Try again."),
            Refusal::TimedOut => ("timed_out", "Reading the changes took too long."),
            Refusal::Outside => ("failed", "This repository uses files outside its own folder, so its changes can't be read."),
            Refusal::Partial => ("failed", "This repository is a partial clone. Reading its changes needs a newer Git on this computer."),
            Refusal::Failed => ("failed", "The changes couldn't be read."),
        }
    }
}

type Answer<T> = Result<T, Refusal>;

/// The two actions as `client.keymap` declares them.
pub fn declared() -> [Value; 2] {
    let scope = || json!({"type": "string", "enum": ["uncommitted", "branch"], "description": "Compare the files on disk with the last commit, or with where the branch left its base."});
    [
        json!({
            "name": "git_changes", "kind": "client", "category": crate::brand::BEACON,
            "title": "List a Pane's Git Changes",
            "description": "The files that changed in the Git repository of the folder a pane's program is in. Nothing in the repository is run or written.",
            "args": {"type": "object", "properties": {
                "session": {"type": "string"},
                "block": {"type": "string", "description": "The pane."},
                "scope": scope(),
                "offset": {"type": "integer", "description": "The next page: the `next` of the page before."},
                "list": {"type": "string", "description": "The next page: the `list` of the page before."}
            }}
        }),
        json!({
            "name": "git_diff", "kind": "client", "category": crate::brand::BEACON,
            "title": "Show a File's Git Changes",
            "description": "The changed lines of one file that git_changes listed.",
            "args": {"type": "object", "properties": {
                "root": {"type": "string", "description": "As git_changes gave it."},
                "comparison": {"type": "string", "description": "As git_changes gave it."},
                "scope": scope(),
                "path": {"type": "string"},
                "old_path": {"type": "string", "description": "The name before, for a renamed file."}
            }}
        }),
    ]
}

/// What the files on disk are compared with.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Scope {
    /// The last commit.
    Uncommitted,
    /// The commit where this branch left its base.
    Branch,
}

impl Scope {
    fn parse(args: &Value) -> Answer<Scope> {
        match args.str("scope") {
            Some("uncommitted") => Ok(Scope::Uncommitted),
            Some("branch") => Ok(Scope::Branch),
            _ => Err(Refusal::BadRequest),
        }
    }

    fn name(self) -> &'static str {
        match self {
            Scope::Uncommitted => "uncommitted",
            Scope::Branch => "branch",
        }
    }
}

/// Answers the two actions, one request at a time.
#[derive(Clone)]
pub struct Changes {
    programs: Vec<PathBuf>,
    /// The user's home folder, whose git config says which repositories are safe to them.
    home: PathBuf,
    /// Holds one private git folder per request, and nothing when none is under way.
    dir: PathBuf,
    wait: Duration,
    /// Signs every `comparison`. It is another one after a start: the list is read again then.
    key: ring::hmac::Key,
    /// Who asks, from which phone and through which server. Empty outside of a request.
    who: String,
    turn: Arc<tokio::sync::Mutex<()>>,
    /// Where a test has git write what it does (trace2), the programs it starts among it.
    #[cfg(test)]
    trace: Option<PathBuf>,
}

impl Changes {
    pub fn new(state_dir: &Path) -> Changes {
        Changes {
            programs: GIT.iter().map(PathBuf::from).collect(),
            home: crate::config::home(),
            dir: state_dir.join("changes"),
            wait: WAIT,
            key: ring::hmac::Key::generate(ring::hmac::HMAC_SHA256, &ring::rand::SystemRandom::new()).expect("the system has random numbers"),
            who: String::new(),
            turn: Arc::default(),
            #[cfg(test)]
            trace: None,
        }
    }

    /// Whether this computer has a git to ask. Nothing is run.
    pub fn possible(&self) -> bool {
        self.program().is_some()
    }

    fn program(&self) -> Option<&PathBuf> {
        self.programs.iter().find(|p| std::fs::metadata(p).is_ok_and(|m| m.is_file()))
    }

    /// Removes what a Beacon that ended in the middle of a request left behind.
    pub fn sweep(&self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }

    /// The result of `action`. `conn` is the server that asked: it says which folder the pane
    /// is in, and how large an answer may be. `who` names the person, their phone and that
    /// server: only they can open a file of the list they get.
    pub async fn answer(&self, action: &str, args: &Value, conn: &Conn, sense: &dyn Sense, who: String) -> Answer<Value> {
        let room = conn.max_message().saturating_sub(ENVELOPE);
        let me = Changes { who, ..self.clone() };
        me.alone(async {
            let scope = Scope::parse(args)?;
            if action == "git_diff" {
                return me.diff(&File::parse(args)?, scope, room).await;
            }
            let (Some(session), Some(block)) = (args.str("session"), args.str("block")) else { return Err(Refusal::BadRequest) };
            let page = Page::parse(args)?;
            let reply = conn.call("com.superlogical.terminal.process", json!({"session_id": session, "block_id": block, "args": {}})).await;
            let folder = folder(&reply.map_err(|_| Refusal::NoFolder)?, sense)?;
            me.list(&folder, scope, &page, room).await
        })
        .await
    }

    /// Does `work` unless another request is under way, for as long as one may take. Dropping
    /// it then stops the git that runs and removes the private folder.
    async fn alone<T>(&self, work: impl std::future::Future<Output = Answer<T>>) -> Answer<T> {
        let _turn = self.turn.try_lock().map_err(|_| Refusal::Busy)?;
        tokio::time::timeout(self.wait, work).await.unwrap_or(Err(Refusal::TimedOut))
    }
}

/// The folder of the program in front of a pane, from Rex's `terminal.process`. The process has
/// to be this user's on this computer and in that folder as the system tells it: the server may
/// be another computer's, whose paths mean something else here.
fn folder(process: &Value, sense: &dyn Sense) -> Answer<PathBuf> {
    let front = process.obj("foreground").ok_or(Refusal::NoFolder)?;
    let (Some(pid), Some(cwd)) = (front.int("pid").and_then(|p| u32::try_from(p).ok()), front.str("cwd")) else { return Err(Refusal::NoFolder) };
    let ours = sense.process(pid).is_some_and(|p| p.uid == crate::platform::user_id());
    let there = ours && sense.invocation(pid).and_then(|i| i.cwd).as_deref() == Some(cwd);
    if there && Path::new(cwd).is_absolute() { Ok(cwd.into()) } else { Err(Refusal::NoFolder) }
}

/// Which part of the list is asked for.
#[derive(Default)]
struct Page {
    offset: usize,
    list: Option<String>,
}

impl Page {
    fn parse(args: &Value) -> Answer<Page> {
        let offset = args.int("offset").map_or(Ok(0), usize::try_from).map_err(|_| Refusal::BadRequest)?;
        let list = args.str("list").map(String::from);
        if offset > 0 && list.is_none() {
            return Err(Refusal::BadRequest);
        }
        Ok(Page { offset, list })
    }
}

/// One file of a list, as a phone names it.
struct File {
    root: PathBuf,
    comparison: String,
    path: String,
    old_path: Option<String>,
}

impl File {
    fn parse(args: &Value) -> Answer<File> {
        let get = |k: &str| args.str(k).map(String::from).ok_or(Refusal::BadRequest);
        let file = File { root: get("root")?.into(), comparison: get("comparison")?, path: get("path")?, old_path: args.str("old_path").map(String::from) };
        let names = [Some(&file.path), file.old_path.as_ref()];
        if !file.root.is_absolute() || !names.into_iter().flatten().all(|n| is_plain(n)) {
            return Err(Refusal::BadRequest);
        }
        Ok(file)
    }
}

/// A path inside the working tree as git names it, without a character that could be taken for
/// something else.
fn is_plain(path: &str) -> bool {
    path.len() <= 4096 && !path.chars().any(char::is_control) && path.split('/').all(|part| !matches!(part, "" | "." | ".."))
}

// MARK: Running git

/// Where a git command works.
enum Place<'a> {
    /// In the top folder of the real repository. Only `rev-parse` and `config`.
    Real(&'a Path),
    /// On a private git folder.
    Copy(&'a Private),
}

impl Changes {
    /// Runs git and hands what it prints to `take`.
    async fn stream(&self, place: &Place<'_>, args: &[&str], input: Option<&[u8]>, take: &mut (dyn FnMut(&[u8]) -> bool + Send)) -> Answer<Ran> {
        let mut git = self.program().and_then(tools::async_command).ok_or(Refusal::Failed)?;
        git.args(["--no-pager", "--literal-pathspecs"]).args(args);
        git.env_clear()
            .env("PATH", std::env::join_paths(crate::platform::tool_dirs()).unwrap_or_default())
            .env("LC_ALL", "C")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_OPTIONAL_LOCKS", "0")
            .env("GIT_NO_LAZY_FETCH", "1")
            .env("GIT_ALLOW_PROTOCOL", "none")
            .env("GIT_ATTR_NOSYSTEM", "1");
        let cwd = match place {
            Place::Real(cwd) => {
                git.env("HOME", &self.home);
                // The repository of this very folder or none: not one further up, of which
                // nothing was checked. Without a `:`, which `root_of` refuses.
                git.env("GIT_CEILING_DIRECTORIES", cwd.parent().unwrap_or(cwd));
                *cwd
            }
            Place::Copy(copy) => {
                git.env("HOME", copy.dir.join("home"))
                    .env("GIT_CONFIG_NOSYSTEM", "1")
                    .env("GIT_CONFIG_GLOBAL", if cfg!(windows) { "NUL" } else { "/dev/null" })
                    .env("GIT_DIR", &copy.dir)
                    .env("GIT_WORK_TREE", &copy.top);
                copy.top.as_path()
            }
        };
        git.current_dir(cwd);
        #[cfg(test)]
        if let Some(trace) = &self.trace {
            git.env("GIT_TRACE2_EVENT", trace);
        }
        match tools::ran(git, input, take).await {
            Ok(ran) => Ok(ran),
            Err(Fault::Stopped) => Err(Refusal::TooLarge),
            Err(Fault::Start(e)) => Err(match e.kind() {
                std::io::ErrorKind::PermissionDenied => Refusal::Denied,
                _ if !cwd.is_dir() => Refusal::NoFolder,
                _ => Refusal::Failed,
            }),
        }
    }

    /// Runs git and gives all it printed.
    async fn git(&self, place: &Place<'_>, args: &[&str], input: Option<&[u8]>) -> Answer<(Ran, Vec<u8>)> {
        let mut out = vec![];
        let ran = self
            .stream(place, args, input, &mut |piece| {
                out.extend_from_slice(piece);
                out.len() <= PRINT
            })
            .await?;
        Ok((ran, out))
    }

    /// The same for a command that has to succeed.
    async fn sure(&self, copy: &Private, args: &[&str], input: Option<&[u8]>) -> Answer<Vec<u8>> {
        let (ran, out) = self.git(&Place::Copy(copy), args, input).await?;
        if ran.ok { Ok(out) } else { Err(Refusal::Failed) }
    }

    /// The commit that the ref `name` of the real repository leads to, or with `as_name` the
    /// full name of the ref it stands for. None when there is none. A name can be the
    /// repository's own choice, and one such as `--shared-index-path` is an option that starts
    /// its file system monitor: so no name may be taken for an option.
    async fn rev(&self, top: &Path, as_name: bool, name: &str) -> Answer<Option<String>> {
        let how: &[&str] = if as_name { &["--symbolic-full-name"] } else { &[] };
        let (ran, out) = self.git(&Place::Real(top), &[&["rev-parse", "--verify", "--quiet"], how, &["--end-of-options", name]].concat(), None).await?;
        let line = String::from_utf8(out).map_err(|_| Refusal::Failed)?.trim_end_matches(['\r', '\n']).to_string();
        Ok((ran.ok && !line.is_empty()).then_some(line))
    }
}

// MARK: The real repository

/// The real repository, as `rev-parse` and `config` describe it.
#[derive(Clone)]
struct Repo {
    top: PathBuf,
    git_dir: PathBuf,
    index: PathBuf,
    objects: PathBuf,
    exclude: PathBuf,
    attributes: PathBuf,
    shallow: PathBuf,
    /// Commits are named with SHA-256.
    sha256: bool,
    /// The last commit. None before the first one.
    head: Option<String>,
    branch: Option<String>,
    settings: Settings,
}

/// What of the config changes what a diff shows.
#[derive(Clone, Debug, PartialEq)]
struct Settings {
    /// For the `[core]` section of the private config.
    core: BTreeMap<&'static str, &'static str>,
    /// The user's own ignore rules. None: which file holds them can't be told.
    ignore: Option<PathBuf>,
    /// The user's own attributes.
    attributes: PathBuf,
}

/// The keys that are read, as `config --get-regexp` matches them.
const KEYS: &str = r"^(core\.(repositoryformatversion|autocrlf|eol|filemode|symlinks|ignorecase|precomposeunicode|trustctime|checkstat|excludesfile|attributesfile)|extensions\..*|remote\..*\.promisor|include\.path|includeif\..*\.path)$";

/// The repository extensions that don't change how a copy has to be made.
const EXTENSIONS: [&str; 7] = ["objectformat", "refstorage", "worktreeconfig", "partialclone", "noop", "preciousobjects", "relativeworktrees"];

/// One value of a config.
#[derive(Clone, Debug)]
struct Entry {
    /// It counts only under a condition. Whether that holds is not worked out.
    conditional: bool,
    /// The repository's own config says it, not the user's or the system's.
    local: bool,
    /// The file it is in.
    file: PathBuf,
    key: String,
    /// None for a key without `=`, which means true.
    value: Option<String>,
}

impl Entry {
    /// The path it names. None for a spelling this does not know.
    fn path(&self, home: &Path) -> Option<PathBuf> {
        let value = self.value.as_deref().filter(|v| !v.is_empty())?;
        match value.strip_prefix("~/") {
            Some(rest) => Some(home.join(rest)),
            None if value.starts_with(['~', '%', ':']) => None,
            None => Some(self.file.parent()?.join(value)),
        }
    }

    /// Its value as git writes a boolean.
    fn boolean(&self) -> Answer<&'static str> {
        match self.value.as_deref().map(str::to_ascii_lowercase).as_deref() {
            None | Some("true" | "yes" | "on" | "1") => Ok("true"),
            Some("" | "false" | "no" | "off" | "0") => Ok("false"),
            _ => Err(Refusal::Failed),
        }
    }

    /// Its value, one of `words`, or a boolean.
    fn word(&self, words: &[&'static str]) -> Answer<&'static str> {
        let value = self.value.as_deref().unwrap_or("").to_ascii_lowercase();
        words.iter().find(|w| **w == value).map_or_else(|| self.boolean(), |w| Ok(*w))
    }
}

/// What the entries mean together: the last one of a key counts. Of those under a condition,
/// none may matter to a diff, but for where the ignore rules are. `ours` are the folders in
/// which the repository itself may name files.
fn settings(entries: &[Entry], home: &Path, ours: &[PathBuf]) -> Answer<Settings> {
    let mut s = Settings { core: BTreeMap::new(), ignore: Some(home.join(".config/git/ignore")), attributes: home.join(".config/git/attributes") };
    let foreign = |e: &Entry, path: &Path| e.local && path.symlink_metadata().is_ok() && !within(path, ours);
    let mut unknown = false;
    for e in entries {
        if e.key.starts_with("remote.") {
            continue;
        }
        if let Some(name) = e.key.strip_prefix("extensions.") {
            if e.local && !EXTENSIONS.contains(&name) {
                return Err(Refusal::Failed);
            }
            continue;
        }
        if e.conditional && e.key != "core.excludesfile" {
            return Err(Refusal::Failed);
        }
        let (name, value) = match e.key.as_str() {
            "core.repositoryformatversion" if e.local && !matches!(e.value.as_deref(), Some("0" | "1")) => return Err(Refusal::Failed),
            "core.repositoryformatversion" => continue,
            "core.excludesfile" => {
                // An empty value names no file, so no rules.
                s.ignore = if e.value.as_deref() == Some("") { Some(home.join(".config/git/none/none")) } else { e.path(home).filter(|p| !foreign(e, p)) };
                unknown |= e.conditional;
                continue;
            }
            "core.attributesfile" => {
                s.attributes = e.path(home).ok_or(Refusal::Failed)?;
                if foreign(e, &s.attributes) {
                    return Err(Refusal::Outside);
                }
                continue;
            }
            "core.autocrlf" => ("autocrlf", e.word(&["input"])?),
            "core.eol" => ("eol", e.word(&["lf", "crlf", "native"])?),
            "core.checkstat" => ("checkstat", e.word(&["default", "minimal"])?),
            "core.filemode" => ("filemode", e.boolean()?),
            "core.symlinks" => ("symlinks", e.boolean()?),
            "core.ignorecase" => ("ignorecase", e.boolean()?),
            "core.precomposeunicode" => ("precomposeunicode", e.boolean()?),
            "core.trustctime" => ("trustctime", e.boolean()?),
            _ => return Err(Refusal::Failed),
        };
        s.core.insert(name, value);
    }
    if unknown {
        s.ignore = None;
    }
    Ok(s)
}

/// What the regular file at `path` holds, when it has at most `most` bytes. None when nothing
/// is there. A link to such a file counts; a pipe or a device, which could hold this up or
/// never end, does not.
fn small(path: &Path, most: u64) -> Answer<Option<Vec<u8>>> {
    match std::fs::metadata(path) {
        Err(e) if matches!(e.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::NotADirectory) => Ok(None),
        Ok(m) if m.is_file() && m.len() <= most => std::fs::read(path).map(Some).map_err(|_| Refusal::Failed),
        _ => Err(Refusal::Failed),
    }
}

/// Whether `path`, with every link followed, is in one of `folders`.
fn within(path: &Path, folders: &[impl AsRef<Path>]) -> bool {
    let Ok(real) = path.canonicalize() else { return false };
    folders.iter().any(|f| f.as_ref().canonicalize().is_ok_and(|f| real.starts_with(f)))
}

/// Whether both name the same place.
fn same(a: &Path, b: &Path) -> bool {
    matches!((a.canonicalize(), b.canonicalize()), (Ok(a), Ok(b)) if a == b)
}

/// Whether the working tree `top` is `git_dir`'s own: its `.git` is that folder, or the file
/// that leads there. `core.worktree` can name any folder of the disk as the working tree.
fn owns(top: &Path, git_dir: &Path) -> bool {
    let dot = top.join(".git");
    if dot.is_dir() {
        return same(&dot, git_dir);
    }
    let Ok(Some(text)) = small(&dot, 8192) else { return false };
    let Some(to) = std::str::from_utf8(&text).ok().and_then(|t| t.strip_prefix("gitdir: ")) else { return false };
    same(&top.join(to.trim_end_matches(['\r', '\n'])), git_dir)
}

/// Whether every folder of objects this one borrows from, and those they borrow from, is in the
/// repository's own folder or in the user's home, and leads nowhere else by a link in it.
fn stores_are_ours(objects: &Path, common: &Path, home: &Path) -> Answer<bool> {
    let mut left = vec![objects.to_path_buf()];
    let mut seen = 0;
    while let Some(store) = left.pop() {
        seen += 1;
        if seen > STORES || !within(&store, &[common, home]) {
            return Ok(false);
        }
        for entry in std::fs::read_dir(&store).map_err(|_| Refusal::Failed)? {
            if entry.and_then(|e| e.file_type()).map_err(|_| Refusal::Failed)?.is_symlink() {
                return Ok(false);
            }
        }
        let Some(list) = small(&store.join("info/alternates"), RULES)? else { continue };
        // As git reads it: a line ends at a line feed and nothing else.
        for line in std::str::from_utf8(&list).map_err(|_| Refusal::Failed)?.split('\n') {
            match line.as_bytes().first() {
                None | Some(b'#') => {}
                // A quoted path: rare, and git's quoting is not read here.
                Some(b'"') => return Ok(false),
                Some(_) if line.chars().any(char::is_control) => return Ok(false),
                Some(_) => left.push(store.join(line)),
            }
        }
    }
    Ok(true)
}

/// The folder at or above `folder` that has a `.git`, all links followed.
fn root_of(folder: &Path) -> Answer<PathBuf> {
    let refusal = |e: std::io::Error, none: Refusal| match e.kind() {
        std::io::ErrorKind::NotFound => none,
        std::io::ErrorKind::PermissionDenied => Refusal::Denied,
        _ => Refusal::Failed,
    };
    let folder = folder.canonicalize().map_err(|e| refusal(e, Refusal::NoFolder))?;
    for top in folder.ancestors() {
        match std::fs::symlink_metadata(top.join(".git")) {
            // git takes a list of folders apart at each `:`.
            Ok(_) if top.to_str().is_none_or(|t| t.contains(if cfg!(windows) { ';' } else { ':' })) => return Err(Refusal::Failed),
            Ok(_) => return Ok(top.into()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(refusal(e, Refusal::Failed)),
        }
    }
    Err(Refusal::NotRepository)
}

/// Whether the git that says this `git version` can be told not to fetch what a partial clone
/// lacks: `GIT_NO_LAZY_FETCH` came with 2.45 and with fixes of the versions before.
fn fetches_only_when_asked(version: &str) -> bool {
    let mut numbers = version.trim_start_matches("git version ").split(['.', ' ', '-']).map_while(|n| n.trim().parse::<u32>().ok());
    let (Some(major), Some(minor), fix) = (numbers.next(), numbers.next(), numbers.next().unwrap_or(0)) else { return false };
    let since = match minor {
        39 | 43 => 4,
        40 | 42 => 2,
        41 | 44 => 1,
        _ => return (major, minor) >= (2, 45),
    };
    (major, fix) >= (2, since)
}

fn is_oid(s: &str) -> bool {
    matches!(s.len(), 40 | 64) && s.bytes().all(|b| b.is_ascii_hexdigit())
}

impl Changes {
    /// The repository around `folder`.
    async fn repo(&self, folder: &Path) -> Answer<Repo> {
        let root = root_of(folder)?;
        let entries = self.entries(&root, None).await?;
        // The folder of the repository's own config is the one all its worktrees share.
        let ours: Vec<PathBuf> = std::iter::once(root.clone()).chain(entries.iter().filter(|e| e.local).filter_map(|e| e.file.parent().map(Path::to_path_buf))).collect();
        let entries = self.included(&root, entries, &ours).await?;
        let partial = |e: &Entry| e.key == "extensions.partialclone" || e.key.starts_with("remote.");
        if entries.iter().any(partial) {
            let (_, version) = self.git(&Place::Real(&root), &["version"], None).await?;
            if !fetches_only_when_asked(&String::from_utf8_lossy(&version)) {
                return Err(Refusal::Partial);
            }
        }
        let args = [
            "rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir", "--git-path", "index", "--git-path", "objects",
            "--git-path", "info/exclude", "--git-path", "info/attributes", "--git-path", "shallow", "--git-path", "info/grafts", "--git-path", "HEAD",
            "--show-object-format", "--glob=refs/replace/",
        ];
        let (ran, out) = self.git(&Place::Real(&root), &args, None).await?;
        if !ran.ok {
            let says = |words: &str| ran.errors.contains(words);
            return Err(match () {
                _ if says("dubious ownership") => Refusal::NotYours,
                _ if says("Operation not permitted") || says("Permission denied") => Refusal::Denied,
                _ if says("not a git repository") || says("must be run in a work tree") => Refusal::NotRepository,
                _ => Refusal::Failed,
            });
        }
        // A path with a line break in it makes more lines than these, and so does a replaced
        // object: git would read another in its place, which the copy can't know.
        let text = String::from_utf8(out).map_err(|_| Refusal::Failed)?;
        let lines: Vec<&str> = text.lines().collect();
        let [top, git_dir, common, index, objects, exclude, attributes, shallow, grafts, head_file, format] = lines[..] else { return Err(Refusal::Failed) };
        let path = PathBuf::from;
        let (top, git_dir, common) = (path(top), path(git_dir), path(common));
        if !same(&top, &root) || !owns(&top, &git_dir) || path(grafts).exists() || !matches!(format, "sha1" | "sha256") {
            return Err(Refusal::Failed);
        }
        if !stores_are_ours(&path(objects), &common, &self.home)? {
            return Err(Refusal::Outside);
        }
        let head = self.rev(&top, false, "HEAD").await?;
        let branch = match &head {
            Some(head) if !is_oid(head) => return Err(Refusal::Failed),
            Some(_) => self.rev(&top, true, "HEAD").await?.ok_or(Refusal::Failed)?,
            None => unborn(&path(head_file), &common)?,
        };
        let settings = settings(&entries, &self.home, &ours)?;
        Ok(Repo {
            index: path(index),
            objects: path(objects),
            exclude: path(exclude),
            attributes: path(attributes),
            shallow: path(shallow),
            sha256: format == "sha256",
            branch: branch.strip_prefix("refs/heads/").map(String::from),
            head,
            settings,
            top,
            git_dir,
        })
    }

    /// The entries of the configs git reads in `top`, or of one `file`, without what they include.
    async fn entries(&self, top: &Path, file: Option<&Path>) -> Answer<Vec<Entry>> {
        let mut args = vec!["config", "-z", "--no-includes", "--show-scope", "--show-origin"];
        if let Some(file) = file {
            args.extend(["--file", file.to_str().ok_or(Refusal::Failed)?]);
        }
        args.extend(["--get-regexp", KEYS]);
        let (ran, out) = self.git(&Place::Real(top), &args, None).await?;
        // Without a match it fails and has nothing to say.
        if !ran.ok && !(out.is_empty() && ran.errors.is_empty()) {
            return Err(Refusal::Failed);
        }
        let text = String::from_utf8(out).map_err(|_| Refusal::Failed)?;
        let fields: Vec<&str> = text.split_terminator('\0').collect();
        fields
            .chunks(3)
            .map(|entry| {
                let [scope, origin, entry] = entry else { return Err(Refusal::Failed) };
                let (key, value) = entry.split_once('\n').map_or((*entry, None), |(k, v)| (k, Some(v.to_string())));
                let file = top.join(origin.strip_prefix("file:").ok_or(Refusal::Failed)?);
                Ok(Entry { conditional: false, local: matches!(*scope, "local" | "worktree"), file, key: key.to_string(), value })
            })
            .collect()
    }

    /// `entries` with those of the files they include in their place, read by the same command.
    /// The user's may be anywhere, the repository's only in `ours`: git itself follows them
    /// all in the next command, so no other file may be named, whatever the condition of an
    /// `includeIf` says.
    async fn included(&self, top: &Path, entries: Vec<Entry>, ours: &[PathBuf]) -> Answer<Vec<Entry>> {
        let (mut left, mut found, mut files) = (entries, vec![], 0);
        left.reverse();
        while let Some(e) = left.pop() {
            let always = e.key == "include.path";
            if !always && !e.key.starts_with("includeif.") {
                found.push(e);
                continue;
            }
            files += 1;
            if files > INCLUDES {
                return Err(Refusal::Failed);
            }
            let path = e.path(&self.home).ok_or(Refusal::Failed)?;
            // git passes over one that is not there.
            if path.symlink_metadata().is_err_and(|e| matches!(e.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::NotADirectory)) {
                continue;
            }
            if e.local && !within(&path, ours) {
                return Err(Refusal::Outside);
            }
            if small(&path, RULES)?.is_none() {
                continue;
            }
            let inner = self.entries(top, Some(&path)).await?;
            left.extend(inner.into_iter().rev().map(|i| Entry { local: e.local, conditional: e.conditional || !always, ..i }));
        }
        Ok(found)
    }
}

/// The branch of a repository without a commit, as its HEAD names it. A branch that has a file
/// is one git could not read, not one without commits.
fn unborn(head: &Path, common: &Path) -> Answer<String> {
    let text = small(head, 4096)?.and_then(|t| String::from_utf8(t).ok()).ok_or(Refusal::Failed)?;
    let name = text.strip_prefix("ref: ").map(|n| n.trim_end()).filter(|n| n.starts_with("refs/heads/") && !n.ends_with("/.invalid"));
    name.filter(|n| std::fs::symlink_metadata(common.join(n)).is_err()).map(String::from).ok_or(Refusal::Failed)
}

// MARK: The private git folder

/// A git folder of Beacon's own that stands in for the real one during a request. Dropping it
/// removes it.
struct Private {
    dir: PathBuf,
    top: PathBuf,
    /// Every ignore rule was read. Without that, files the user hides could show as new.
    rules: bool,
}

impl Drop for Private {
    fn drop(&mut self) {
        // A git that was just stopped may still finish making a file.
        for _ in 0..20 {
            match std::fs::remove_dir_all(&self.dir) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => std::thread::sleep(Duration::from_millis(5)),
                _ => return,
            }
        }
    }
}

impl Private {
    fn make(parent: &Path, repo: &Repo) -> Answer<Private> {
        let failed = |_: std::io::Error| Refusal::Failed;
        if !parent.is_dir() {
            crate::platform::create_private_dir(parent).map_err(failed)?;
        }
        let mut name = [0u8; 16];
        ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut name).map_err(|_| Refusal::Failed)?;
        let dir = parent.join(hex(&name));
        crate::platform::create_private_dir(&dir).map_err(failed)?;
        let mut copy = Private { dir, top: repo.top.clone(), rules: true };
        let write = |name: &str, data: &[u8]| std::fs::write(copy.dir.join(name), data).map_err(failed);
        for folder in ["objects/info", "refs", "info", "home/.config/git"] {
            std::fs::create_dir_all(copy.dir.join(folder)).map_err(failed)?;
        }
        write("HEAD", format!("{}\n", repo.head.as_deref().unwrap_or("ref: refs/heads/none")).as_bytes())?;
        write("config", config(repo).as_bytes())?;
        // Absolute, and without a line break: `rev-parse` gave it on one line.
        write("objects/info/alternates", format!("{}\n", repo.objects.to_str().ok_or(Refusal::Failed)?).as_bytes())?;
        for (from, to) in [(&repo.shallow, "shallow"), (&repo.attributes, "info/attributes"), (&repo.settings.attributes, "home/.config/git/attributes")] {
            if let Some(data) = small(from, RULES)? {
                write(to, &data)?;
            }
        }
        let mut rules = true;
        for (from, to) in [(Some(&repo.exclude), "info/exclude"), (repo.settings.ignore.as_ref(), "home/.config/git/ignore")] {
            match from.map(|f| small(f, RULES)) {
                Some(Ok(Some(data))) => write(to, &data)?,
                Some(Ok(None)) => {}
                _ => rules = false,
            }
        }
        copy_index(&repo.index, &copy.dir)?;
        copy.rules = rules;
        Ok(copy)
    }
}

/// The private config.
fn config(repo: &Repo) -> String {
    let mut text = format!("[core]\n\trepositoryformatversion = {}\n\tbare = false\n\tuntrackedcache = false\n\tbigfilethreshold = {LARGE}\n", u8::from(repo.sha256));
    for (name, value) in &repo.settings.core {
        text += &format!("\t{name} = {value}\n");
    }
    if repo.sha256 {
        text += "[extensions]\n\tobjectformat = sha256\n";
    }
    text
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Copies the index, and the shared one a split index is based on. Each copy keeps its file's
/// time: git takes a file on disk as unchanged by its time only when that is older than the
/// index, so a newer time would hide a change.
fn copy_index(from: &Path, to: &Path) -> Answer<()> {
    let mut left = INDEX;
    let mut copy = |from: &Path, to: PathBuf| -> Answer<Option<Vec<u8>>> {
        let time: SystemTime = match std::fs::metadata(from) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Ok(m) if m.is_file() => m.modified().map_err(|_| Refusal::Failed)?,
            _ => return Err(Refusal::Failed),
        };
        let mut file = std::fs::File::open(from).map_err(|_| Refusal::Failed)?;
        // git puts a new index in place whole. One that was replaced since then would be read
        // with the time of the one before.
        if file.metadata().and_then(|m| m.modified()).ok() != Some(time) {
            return Err(Refusal::Failed);
        }
        let mut data = vec![];
        file.by_ref().take(left + 1).read_to_end(&mut data).map_err(|_| Refusal::Failed)?;
        left = left.checked_sub(data.len() as u64).ok_or(Refusal::TooLarge)?;
        if !data.starts_with(b"DIRC\0\0\0") || !matches!(data.get(7), Some(2..=4)) {
            return Err(Refusal::Failed);
        }
        std::fs::write(&to, &data).and_then(|()| std::fs::File::options().write(true).open(&to)?.set_modified(time)).map_err(|_| Refusal::Failed)?;
        Ok(Some(data))
    };
    let Some(index) = copy(from, to.join("index"))? else { return Ok(()) };
    for entry in std::fs::read_dir(from.parent().ok_or(Refusal::Failed)?).map_err(|_| Refusal::Failed)?.flatten() {
        let name = entry.file_name();
        let Some(oid) = name.to_str().and_then(|n| n.strip_prefix("sharedindex.")) else { continue };
        // Older shared indexes stay about for weeks. The one in use is named, as bytes, in the
        // index's `link` part.
        let bytes: Vec<u8> = (0..oid.len() / 2).filter_map(|i| u8::from_str_radix(oid.get(i * 2..i * 2 + 2)?, 16).ok()).collect();
        if bytes.len() >= 20 && index.windows(8 + bytes.len()).any(|w| w.starts_with(b"link") && w[8..] == bytes[..]) {
            copy(&entry.path(), to.join(&name))?;
        }
    }
    Ok(())
}

// MARK: What git prints

/// One changed file, as `diff --raw --numstat -z` lists it.
#[derive(Clone, Debug, Default, PartialEq)]
struct Change {
    /// As in the raw list: `000000` where there is no file.
    old_mode: String,
    new_mode: String,
    status: u8,
    path: Vec<u8>,
    old_path: Option<Vec<u8>>,
    added: Option<u64>,
    removed: Option<u64>,
    /// git has no line counts for it.
    binary: bool,
}

/// Takes the next piece that ends in NUL.
fn field<'a>(rest: &mut &'a [u8]) -> Answer<&'a [u8]> {
    let end = rest.iter().position(|b| *b == 0).ok_or(Refusal::Failed)?;
    let (piece, after) = rest.split_at(end);
    *rest = &after[1..];
    Ok(piece)
}

/// Reads the raw list, the counts, and gives the patch behind them, if there is one.
fn changes(out: &[u8]) -> Answer<(Vec<Change>, &[u8])> {
    let (mut rest, mut found, mut at) = (out, Vec::<Change>::new(), std::collections::HashMap::new());
    while rest.first() == Some(&b':') {
        let head = std::str::from_utf8(field(&mut rest)?).map_err(|_| Refusal::Failed)?;
        let [old_mode, new_mode, _, _, status] = head[1..].split(' ').collect::<Vec<_>>()[..] else { return Err(Refusal::Failed) };
        let status = *status.as_bytes().first().ok_or(Refusal::Failed)?;
        let mut c = Change { old_mode: old_mode.into(), new_mode: new_mode.into(), status, path: field(&mut rest)?.to_vec(), ..Change::default() };
        if matches!(status, b'R' | b'C') {
            c.old_path = Some(std::mem::replace(&mut c.path, field(&mut rest)?.to_vec()));
        }
        // An unmerged file has a line of its own beside the one with what changed.
        if status != b'U' {
            at.insert(c.path.clone(), found.len());
        }
        found.push(c);
    }
    while rest.first().is_some_and(|b| *b != 0) {
        let line = field(&mut rest)?;
        let mut parts = line.splitn(3, |b| *b == b'\t');
        let (Some(added), Some(removed), Some(mut path)) = (parts.next(), parts.next(), parts.next()) else { return Err(Refusal::Failed) };
        if path.is_empty() {
            field(&mut rest)?;
            path = field(&mut rest)?;
        }
        let Some(c) = at.get(path).map(|i| &mut found[*i]) else { continue };
        let number = |b: &[u8]| std::str::from_utf8(b).ok().and_then(|t| t.parse().ok());
        c.binary = added == b"-";
        (c.added, c.removed) = (number(added), number(removed));
    }
    Ok((found, rest.strip_prefix(b"\0").unwrap_or(rest)))
}

impl Change {
    fn kind(&self) -> &'static str {
        const LINK: &str = "120000";
        const SUBMODULE: &str = "160000";
        let either = |mode: &str| self.old_mode == mode || self.new_mode == mode;
        match self.status {
            _ if either(SUBMODULE) => "submodule",
            b'T' => "type",
            b'R' => "renamed",
            _ if either(LINK) => "link",
            b'A' => "new",
            b'D' => "deleted",
            _ => "modified",
        }
    }

    /// The modes, None on the side without a file.
    fn modes(&self) -> [Option<&str>; 2] {
        [&self.old_mode, &self.new_mode].map(|m| Some(m.as_str()).filter(|m| !m.is_empty() && *m != "000000"))
    }
}

/// The hunks of a patch, whole lines up to `most` bytes of JSON and `LINES` lines.
#[derive(Debug, Default, PartialEq)]
struct Hunks {
    text: String,
    truncated: bool,
    inexact: bool,
}

/// The old and new line counts of an `@@ -1,3 +1,4 @@` line.
fn counts(line: &[u8]) -> Option<(usize, usize)> {
    let text = String::from_utf8_lossy(line);
    let mut words = text.strip_prefix("@@ ")?.split(' ');
    let mut side = |sign: char| {
        let range = words.next()?.strip_prefix(sign)?;
        range.split_once(',').map_or(Some(1), |(_, n)| n.parse().ok())
    };
    Some((side('-')?, side('+')?))
}

/// Takes the hunks out of `patch`. Each hunk ends where the counts of its first line say, so
/// no line of a file is taken for a header, and the headers around the hunks are left out (a
/// file that became a link has two).
fn hunks(patch: &[u8], most: usize) -> Answer<Hunks> {
    let (mut h, mut old, mut new, mut lines, mut size, mut inside) = (Hunks::default(), 0, 0, 0, 0, false);
    for line in patch.split_inclusive(|b| *b == b'\n') {
        if old == 0 && new == 0 && !(inside && line.starts_with(b"\\")) {
            inside = line.starts_with(b"@@ ");
            if !inside {
                continue;
            }
            (old, new) = counts(line).ok_or(Refusal::Failed)?;
        } else {
            let (o, n) = match line.first() {
                Some(b' ') => (1, 1),
                Some(b'-') => (1, 0),
                Some(b'+') => (0, 1),
                Some(b'\\') => (0, 0),
                _ => return Err(Refusal::Failed),
            };
            (old, new) = (old.checked_sub(o).ok_or(Refusal::Failed)?, new.checked_sub(n).ok_or(Refusal::Failed)?);
        }
        if h.truncated {
            continue;
        }
        let text = String::from_utf8_lossy(line);
        let bytes = serde_json::to_string(&text).map_or(usize::MAX, |t| t.len());
        if lines == LINES || size + bytes > most {
            h.truncated = true;
            continue;
        }
        h.inexact |= matches!(text, std::borrow::Cow::Owned(_));
        h.text += &text;
        (lines, size) = (lines + 1, size + bytes);
    }
    if old == 0 && new == 0 { Ok(h) } else { Err(Refusal::Failed) }
}

// MARK: The answers

/// The commit that a branch is compared with.
struct Base {
    commit: String,
    name: String,
}

/// The tree without files, which a repository without a commit is compared with.
fn empty_tree(sha256: bool) -> &'static str {
    if sha256 { "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321" } else { "4b825dc642cb6eb9a060e54bf8d69288fbee4904" }
}

/// What every diff is made with. The submodules' own files are not looked at: git would run
/// `status` in each, under its own config.
const DIFF: [&str; 7] = ["--raw", "--numstat", "-z", "--abbrev=64", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty"];

/// The first 32 hex digits of a SHA-256.
fn stamp(data: &[u8]) -> String {
    sha256_hex(data)[..32].to_string()
}

impl Changes {
    /// What a list was made of, for the one who asked: a tag of them and the folder, which is
    /// checked before the folder is touched, and one of what is compared there.
    fn comparison(&self, repo: &Repo, base: Option<&Base>, scope: Scope) -> String {
        let base = base.filter(|_| scope == Scope::Branch).map_or("", |b| &b.commit);
        let of = json!(["comparison", repo.git_dir.to_str(), repo.top.to_str(), repo.head, base, scope.name()]).to_string();
        self.pass(&repo.top) + &hex(ring::hmac::sign(&self.key, of.as_bytes()).as_ref())
    }

    /// The first half of a `comparison`, as long as the second.
    fn pass(&self, top: &Path) -> String {
        hex(ring::hmac::sign(&self.key, json!(["pass", self.who, top.to_str()]).to_string().as_bytes()).as_ref())
    }
}

impl Changes {
    /// The repository around `folder` and its private copy.
    async fn open(&self, folder: &Path) -> Answer<(Repo, Private)> {
        let repo = self.repo(folder).await?;
        let (parent, of) = (self.dir.clone(), repo.clone());
        // On a thread of its own, since an index can be large. When this request is dropped the
        // thread still ends, and drops the folder it made.
        let copy = tokio::task::spawn_blocking(move || Private::make(&parent, &of)).await.map_err(|_| Refusal::Failed)??;
        Ok((repo, copy))
    }

    /// Where this branch left the branch it came from: of the usual names, the one with the
    /// fewest commits since. None when there is none, and when nothing was committed since.
    async fn base(&self, repo: &Repo, copy: &Private) -> Answer<Option<Base>> {
        let Some(head) = &repo.head else { return Ok(None) };
        let own = repo.branch.as_deref().unwrap_or("");
        let names = ["main", "master", "dev", "develop"];
        let mut refs: Vec<(String, String)> = names.iter().map(|n| (format!("refs/remotes/origin/{n}"), n.to_string())).collect();
        // It can lead to any name the repository likes. Only a branch of `origin` is meant.
        let target = self.rev(&repo.top, true, "refs/remotes/origin/HEAD").await?;
        if let Some(name) = target.as_deref().and_then(|t| t.strip_prefix("refs/remotes/origin/")) {
            refs.insert(0, (format!("refs/remotes/origin/{name}"), name.to_string()));
        }
        refs.extend(names.iter().filter(|n| **n != own).map(|n| (format!("refs/heads/{n}"), n.to_string())));
        let (mut seen, mut found) = (HashSet::new(), vec![]);
        for (full, name) in refs {
            let Some(commit) = self.rev(&repo.top, false, &full).await?.filter(|c| is_oid(c)) else { continue };
            if !seen.insert(commit.clone()) {
                continue;
            }
            let (ran, out) = self.git(&Place::Copy(copy), &["rev-list", "--count", &format!("{commit}..{head}"), "--"], None).await?;
            if let Some(since) = String::from_utf8(out).ok().filter(|_| ran.ok).and_then(|t| t.trim().parse::<u64>().ok()) {
                found.push((since, commit, name));
            }
        }
        // The first of the fewest: `sort_by_key` keeps the order of equals.
        found.sort_by_key(|(since, ..)| *since);
        for (since, commit, name) in found {
            if since == 0 {
                break;
            }
            let (ran, out) = self.git(&Place::Copy(copy), &["merge-base", &commit, head], None).await?;
            let from = String::from_utf8(out).ok().map(|t| t.trim().to_string()).filter(|c| ran.ok && is_oid(c));
            if let Some(commit) = from {
                return Ok(Some(Base { commit, name }));
            }
        }
        Ok(None)
    }

    /// The new files among `paths` (all without any), as the ignore rules leave them. None when
    /// not every rule could be read.
    async fn new_files(&self, copy: &Private, paths: &[&str]) -> Answer<Option<Vec<Vec<u8>>>> {
        if !copy.rules {
            return Ok(None);
        }
        let (ran, out) = self.git(&Place::Copy(copy), &[&["ls-files", "--others", "--exclude-standard", "-z", "--"], paths].concat(), None).await?;
        if !ran.ok {
            return Err(Refusal::Failed);
        }
        // What git says of a `.gitignore` it couldn't read.
        if ran.errors.contains("unable to access") {
            return Ok(None);
        }
        Ok(Some(out.split(|b| *b == 0).filter(|p| !p.is_empty()).map(<[u8]>::to_vec).collect()))
    }

    /// Marks new files in the copied index, so that they are compared like any other. False
    /// when that failed, as when one of them is gone again; none is marked then.
    async fn mark(&self, copy: &Private, paths: &[&[u8]]) -> Answer<bool> {
        if paths.is_empty() {
            return Ok(true);
        }
        let args = ["add", "--intent-to-add", "--pathspec-from-file=-", "--pathspec-file-nul"];
        Ok(self.git(&Place::Copy(copy), &args, Some(&paths.join(&0))).await?.0.ok)
    }

    /// The filter of each path that has one. `.gitattributes` names it; it is not run.
    async fn filters(&self, copy: &Private, paths: &[&[u8]]) -> Answer<BTreeMap<Vec<u8>, String>> {
        let mut input = paths.join(&0);
        input.push(0);
        let out = self.sure(copy, &["check-attr", "-z", "--stdin", "filter"], Some(&input)).await?;
        let mut rest = &out[..];
        let mut found = BTreeMap::new();
        while !rest.is_empty() && !paths.is_empty() {
            let (path, _, value) = (field(&mut rest)?, field(&mut rest)?, field(&mut rest)?);
            if !matches!(value, b"unspecified" | b"unset" | b"set") {
                found.insert(path.to_vec(), String::from_utf8_lossy(value).chars().take(64).collect());
            }
        }
        Ok(found)
    }

    /// `git_changes`.
    async fn list(&self, folder: &Path, scope: Scope, page: &Page, room: usize) -> Answer<Value> {
        let (repo, copy) = self.open(folder).await?;
        let base = match scope {
            Scope::Branch => Some(self.base(&repo, &copy).await?.ok_or(Refusal::NoBase)?),
            // Only its name is told here, so a slow search costs the name and not the list.
            Scope::Uncommitted => tokio::time::timeout(BASE_WAIT, self.base(&repo, &copy)).await.ok().and_then(Result::ok).flatten(),
        };
        let last = repo.head.as_deref().unwrap_or(empty_tree(repo.sha256));
        let against = base.as_ref().filter(|_| scope == Scope::Branch).map_or(last, |b| &b.commit);

        let (mut conflicts, mut submodules) = (HashSet::new(), vec![]);
        let (mut tail, mut whole) = (vec![], true);
        let ran = self
            .stream(&Place::Copy(&copy), &["ls-files", "--stage", "-z"], None, &mut |piece| {
                tail.extend_from_slice(piece);
                let mut from = 0;
                while let Some(end) = tail[from..].iter().position(|b| *b == 0).map(|n| from + n) {
                    match Staged::read(&tail[from..end]) {
                        Some(s) => {
                            if s.conflict {
                                conflicts.insert(s.path.to_vec());
                            }
                            if s.submodule && submodules.len() < SUBMODULES {
                                submodules.push(String::from_utf8_lossy(s.path).into_owned());
                            }
                        }
                        None => whole = false,
                    }
                    from = end + 1;
                }
                tail.drain(..from);
                true
            })
            .await?;
        if !ran.ok || !whole || !tail.is_empty() {
            return Err(Refusal::Failed);
        }

        let new = self.new_files(&copy, &[]).await?;
        let untracked = new.is_some();
        // A folder is another repository that git does not track.
        let (inner, new): (Vec<_>, Vec<_>) = new.unwrap_or_default().into_iter().partition(|p| p.ends_with(b"/"));
        // Before the new files are marked, since a mark hides that a file was staged as deleted.
        let staged = match scope {
            Scope::Uncommitted => changes(&self.sure(&copy, &[&["diff", "--cached", "--no-renames"], &DIFF[..], &[last, "--"]].concat(), None).await?)?.0,
            Scope::Branch => vec![],
        };
        let marked = new.len() <= NEW_FILES && self.mark(&copy, &new.iter().map(Vec::as_slice).collect::<Vec<_>>()).await?;
        let out = self.sure(&copy, &[&["diff", "-M"], &DIFF[..], &[against, "--"]].concat(), None).await?;

        let mut rows: BTreeMap<Vec<u8>, (&str, Change)> = BTreeMap::new();
        let mut before = HashSet::new();
        for c in changes(&out)?.0 {
            if c.status != b'U' {
                before.extend(c.old_path.clone());
                rows.insert(c.path.clone(), (c.kind(), c));
            }
        }
        for path in conflicts {
            let row = rows.entry(path.clone()).or_insert_with(|| ("", Change { path, ..Change::default() }));
            row.0 = "conflict";
        }
        for c in staged {
            if c.status != b'U' && !before.contains(&c.path) {
                rows.entry(c.path.clone()).or_insert(("staged_only", c));
            }
        }
        for path in new.into_iter().filter(|_| !marked) {
            // Still in the last commit, and so listed as deleted: taken out of the index only.
            let kind = if rows.contains_key(&path) { "modified" } else { "new" };
            rows.insert(path.clone(), (kind, Change { path, ..Change::default() }));
        }
        for mut path in inner {
            path.pop();
            rows.insert(path.clone(), ("repository", Change { path, ..Change::default() }));
        }

        let filters = self.filters(&copy, &rows.keys().map(Vec::as_slice).collect::<Vec<_>>()).await?;
        let (mut added, mut removed, mut files) = (0, 0, vec![]);
        for (path, (kind, c)) in &rows {
            let filter = filters.get(path);
            if filter.is_none() && *kind != "submodule" {
                added += c.added.unwrap_or(0);
                removed += c.removed.unwrap_or(0);
            }
            files.push(row(kind, c, filter, &repo.top));
        }
        let mut reply = json!({
            "root": repo.top.to_str(),
            "branch": repo.branch,
            "base": base.as_ref().map(|b| json!({"name": b.name})),
            "scope": scope.name(),
            "comparison": self.comparison(&repo, base.as_ref(), scope),
            "list": stamp(json!(files).to_string().as_bytes()),
            "files": [],
            "total": files.len(),
            "added": added,
            "removed": removed,
            "next": null,
            "truncated": files.len() > FILES,
            "untracked": untracked,
            "submodules": submodules,
        });
        if page.list.as_deref().is_some_and(|l| Some(l) != reply.str("list")) {
            return Err(Refusal::Stale);
        }
        files.truncate(FILES);
        let mut size = reply.to_string().len();
        let mut taken: Vec<Value> = vec![];
        for (i, file) in files.into_iter().enumerate().skip(page.offset) {
            size += file.to_string().len() + 1;
            if size > room {
                // A file that fits no page at all is not a list anyone can read.
                if taken.is_empty() {
                    return Err(Refusal::TooLarge);
                }
                reply["next"] = json!(i);
                break;
            }
            taken.push(file);
        }
        reply["files"] = json!(taken);
        Ok(reply)
    }

    /// `git_diff`.
    async fn diff(&self, file: &File, scope: Scope, room: usize) -> Answer<Value> {
        // Another's list, or none of ours: nothing in that folder is looked at.
        if file.comparison.get(..64) != Some(self.pass(&file.root).as_str()) {
            return Err(Refusal::Stale);
        }
        let (repo, copy) = self.open(&file.root).await?;
        let base = if scope == Scope::Branch { self.base(&repo, &copy).await? } else { None };
        if repo.top != file.root || self.comparison(&repo, base.as_ref(), scope) != file.comparison {
            return Err(Refusal::Stale);
        }
        let last = repo.head.as_deref().unwrap_or(empty_tree(repo.sha256));
        let against = base.as_ref().map_or(last, |b| &b.commit);
        let path = file.path.as_str();
        let paths: Vec<&str> = std::iter::once(path).chain(file.old_path.as_deref()).collect();

        let entries = self.sure(&copy, &["ls-files", "--stage", "-z", "--", path], None).await?;
        let conflict = entries.split(|b| *b == 0).filter_map(Staged::read).any(|s| s.conflict && s.path == path.as_bytes());
        let shown = |out: &[u8]| -> Answer<Option<(Change, Vec<u8>)>> {
            let (found, patch) = changes(out)?;
            let mut found = found.into_iter().filter(|c| c.status != b'U');
            let (Some(c), None) = (found.next(), found.next()) else { return Ok(None) };
            let asked = c.path == path.as_bytes() && c.old_path.as_deref() == file.old_path.as_deref().map(str::as_bytes);
            Ok(asked.then(|| (c, patch.to_vec())))
        };
        // Before the file is marked, as in the list.
        let cached = [&["diff", "--cached", "--no-renames", "-p", "-U3", "--no-color"], &DIFF[..], &[last, "--", path]].concat();
        let staged = if scope == Scope::Uncommitted && !conflict { shown(&self.sure(&copy, &cached, None).await?)? } else { None };
        let new = self.new_files(&copy, &[path]).await?.unwrap_or_default();
        if new.iter().any(|p| p == path.as_bytes()) && !self.mark(&copy, &[path.as_bytes()]).await? {
            return Err(Refusal::Gone);
        }
        let args = [&["diff", "-M", "-p", "-U3", "--no-color"], &DIFF[..], &[against, "--"], &paths[..]].concat();
        let out = self.sure(&copy, &args, None).await?;
        let nothing = changes(&out)?.0.iter().all(|c| c.status == b'U');
        let (kind, (c, patch)) = match shown(&out)? {
            Some(found) => (if conflict { "conflict" } else { found.0.kind() }, found),
            None if conflict && nothing => ("conflict", Default::default()),
            None => ("staged_only", staged.filter(|_| nothing).ok_or(Refusal::Gone)?),
        };

        let filter = self.filters(&copy, &[path.as_bytes()]).await?.remove(path.as_bytes());
        let large = c.binary && is_large(&repo.top, path);
        let [old_mode, new_mode] = c.modes();
        let counted = |n: Option<u64>| n.filter(|_| filter.is_none());
        let mut reply = json!({
            "path": path,
            "old_path": file.old_path,
            "kind": kind,
            "old_mode": old_mode,
            "new_mode": new_mode,
            "added": counted(c.added),
            "removed": counted(c.removed),
            "binary": c.binary && !large && filter.is_none(),
            "large": large && filter.is_none(),
            "filter": filter,
            "patch": "",
            "truncated": false,
            "inexact": false,
            "stamp": stamp(&[json!([kind, old_mode, new_mode, path, file.old_path]).to_string().as_bytes(), &patch].concat()),
        });
        if filter.is_none() {
            let h = hunks(&patch, PATCH.min(room.saturating_sub(reply.to_string().len())))?;
            (reply["patch"], reply["truncated"], reply["inexact"]) = (json!(h.text), json!(h.truncated), json!(h.inexact));
        }
        Ok(reply)
    }
}

/// One line of `ls-files --stage`.
struct Staged<'a> {
    submodule: bool,
    conflict: bool,
    path: &'a [u8],
}

impl Staged<'_> {
    fn read(line: &[u8]) -> Option<Staged<'_>> {
        let tab = line.iter().position(|b| *b == b'\t')?;
        let mut words = std::str::from_utf8(&line[..tab]).ok()?.split(' ');
        let (mode, _, stage) = (words.next()?, words.next()?, words.next()?);
        Some(Staged { submodule: mode == "160000", conflict: stage != "0", path: &line[tab + 1..] })
    }
}

fn is_large(top: &Path, path: &str) -> bool {
    std::fs::symlink_metadata(top.join(path)).is_ok_and(|m| m.len() > LARGE)
}

/// A file of the list.
fn row(kind: &str, c: &Change, filter: Option<&String>, top: &Path) -> Value {
    let text = |bytes: &[u8]| String::from_utf8_lossy(bytes).into_owned();
    let exact = |bytes: &[u8]| std::str::from_utf8(bytes).is_ok_and(is_plain);
    let mut row = Map::new();
    let mut put = |key: &str, value: Value| row.insert(key.into(), value);
    put("path", json!(text(&c.path)));
    if let Some(old) = &c.old_path {
        put("old_path", json!(text(old)));
    }
    if !std::iter::once(&c.path).chain(&c.old_path).all(|p| exact(p)) {
        put("path_exact", json!(false));
    }
    put("kind", json!(kind));
    // A submodule's one line is the name of its commit, which is no line of a file.
    let counted = |n: Option<u64>| json!(n.filter(|_| filter.is_none() && kind != "submodule"));
    put("added", counted(c.added));
    put("removed", counted(c.removed));
    if let Some(filter) = filter {
        put("filter", json!(filter));
    } else if c.binary {
        let large = std::str::from_utf8(&c.path).is_ok_and(|p| is_large(top, p));
        put(if large { "large" } else { "binary" }, json!(true));
    }
    if let [Some(old), Some(new)] = c.modes() {
        if old != new {
            put("old_mode", json!(old));
            put("new_mode", json!(new));
        }
    }
    Value::Object(row)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hunks_end_where_their_counts_say() {
        let patch = b"diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,3 +1,3 @@ fn main() {\n a\n--- b/f\n+@@ -1 +1 @@\n c\r\n@@ -9 +9,0 @@\n-x\n\\ No newline at end of file\ndiff --git a/f b/f\nnew file mode 120000\n@@ -0,0 +1 @@\n+t\xff\n\\ No newline at end of file\n";
        let h = hunks(patch, 10_000).unwrap();
        assert_eq!(h.text, "@@ -1,3 +1,3 @@ fn main() {\n a\n--- b/f\n+@@ -1 +1 @@\n c\r\n@@ -9 +9,0 @@\n-x\n\\ No newline at end of file\n@@ -0,0 +1 @@\n+t\u{fffd}\n\\ No newline at end of file\n");
        assert!(h.inexact && !h.truncated);
        // Cut after a whole line, and what comes later is not taken again.
        let h = hunks(patch, 60).unwrap();
        assert_eq!((h.text.as_str(), h.truncated, h.inexact), ("@@ -1,3 +1,3 @@ fn main() {\n a\n--- b/f\n", true, false));
        let long = format!("@@ -0,0 +1,{} @@\n{}", LINES + 5, "+\n".repeat(LINES + 5));
        let h = hunks(long.as_bytes(), usize::MAX).unwrap();
        assert_eq!((h.text.lines().count(), h.truncated), (LINES, true));
        assert_eq!(hunks(b"diff --git a/f b/f\nold mode 100644\nnew mode 100755\n", 100).unwrap(), Hunks::default());
        for odd in [&b"@@ -1,2 +1 @@\n a\n"[..], b"@@ -1 +1 @@\nx\n", b"@@@ -1 -1 +1 @@@\n", b"@@ what\n"] {
            assert!(hunks(odd, 1000).is_err() || hunks(odd, 1000).unwrap().text.is_empty());
        }
    }

    #[test]
    fn a_path_from_a_phone_stays_inside_the_tree() {
        assert!(["a", "src/b.ts", "sp ü.txt", "-x", ":(top)a", "a\\b"].into_iter().all(is_plain));
        assert!(!["", "/etc/passwd", "../a", "a/../../b", "a//b", "a/", "./a", "a\nb", "a\0b"].into_iter().any(is_plain));
    }
}

/// These run git on repositories made for them. Windows has none to run yet (`platform::GIT`).
#[cfg(all(test, unix))]
mod with_git {
    use super::*;
    use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};

    const ROOM: usize = 1 << 20;

    /// A home folder, a repository in it, and what answers for it.
    struct Lab {
        dir: PathBuf,
        top: PathBuf,
        changes: Changes,
    }

    impl Drop for Lab {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    impl Lab {
        fn bare(tag: &str) -> Lab {
            let dir = std::env::temp_dir().canonicalize().unwrap().join(format!("changes-{tag}-{}-{}", std::process::id(), crate::util::now()));
            let top = dir.join("home/app");
            std::fs::create_dir_all(&top).unwrap();
            let mut changes = Changes::new(&dir);
            changes.home = dir.join("home");
            // A busy machine is not what these are about.
            changes.wait = Duration::from_secs(120);
            Lab { dir, top, changes }
        }

        fn new(tag: &str) -> Lab {
            let lab = Lab::bare(tag);
            lab.git(&["init", "-q", "-b", "main"]);
            lab
        }

        /// The user's own git, whatever their config makes it run. Whether it ended well.
        fn try_git(&self, at: &Path, args: &[&str]) -> (bool, String) {
            let mut git = tools::command(self.changes.program().expect("a git to test with")).unwrap();
            git.args(args).current_dir(at).env_clear().env("HOME", self.dir.join("home")).env("PATH", "/usr/bin:/bin");
            for who in ["AUTHOR", "COMMITTER"] {
                git.env(format!("GIT_{who}_NAME"), "a").env(format!("GIT_{who}_EMAIL"), "a@example.com");
            }
            let out = git.output().unwrap();
            (out.status.success(), format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr)))
        }

        fn git_in(&self, at: &Path, args: &[&str]) -> String {
            let (ok, out) = self.try_git(at, args);
            assert!(ok, "git {args:?}: {out}");
            out
        }

        fn git(&self, args: &[&str]) -> String {
            self.git_in(&self.top, args)
        }

        fn write(&self, path: &str, data: impl AsRef<[u8]>) {
            let path = self.top.join(path);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, data).unwrap();
        }

        fn commit(&self) {
            self.git(&["add", "-A"]);
            self.git(&["commit", "-q", "--allow-empty", "-m", "x"]);
        }

        async fn list(&self, scope: Scope) -> Answer<Value> {
            self.changes.list(&self.top, scope, &Page::default(), ROOM).await
        }

        /// `git_diff` for a row of `list`.
        async fn open(&self, list: &Value, row: &Value) -> Answer<Value> {
            let mut args = list.clone();
            args["path"] = row["path"].clone();
            args["old_path"] = row["old_path"].clone();
            self.changes.diff(&File::parse(&args)?, Scope::parse(list)?, ROOM).await
        }

        async fn patch(&self, path: &str) -> String {
            let list = self.list(Scope::Uncommitted).await.unwrap();
            self.open(&list, &find(&list, path)).await.unwrap()["patch"].as_str().unwrap().to_string()
        }

        /// Nothing of a request is left in the state folder.
        fn is_clean(&self) -> bool {
            std::fs::read_dir(self.dir.join("changes")).map_or(true, |mut d| d.next().is_none())
        }
    }

    fn find(list: &Value, path: &str) -> Value {
        list["files"].as_array().unwrap().iter().find(|f| f["path"] == path).unwrap_or_else(|| panic!("{path} in {list}")).clone()
    }

    /// `path kind added removed` of every file.
    fn rows(list: &Value) -> Vec<String> {
        list["files"].as_array().unwrap().iter().map(|f| format!("{} {} {} {}", f["path"].as_str().unwrap(), f["kind"].as_str().unwrap(), f["added"], f["removed"])).collect()
    }

    /// Every file and folder below `at`: its bytes or its target, its mode and its times.
    fn snapshot(at: &Path) -> BTreeMap<PathBuf, (u32, i64, i64, i64, i64, Vec<u8>)> {
        let mut all = BTreeMap::new();
        let mut left = vec![at.to_path_buf()];
        while let Some(path) = left.pop() {
            let m = std::fs::symlink_metadata(&path).unwrap();
            let data = if m.is_dir() {
                left.extend(std::fs::read_dir(&path).unwrap().map(|e| e.unwrap().path()));
                vec![]
            } else if m.is_symlink() {
                std::fs::read_link(&path).unwrap().into_os_string().into_encoded_bytes()
            } else {
                std::fs::read(&path).unwrap()
            };
            all.insert(path, (m.mode(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec(), data));
        }
        all
    }

    // MARK: The gate

    /// A repository in which everything that can name a program names one: its config, a file
    /// its config includes, its hooks, its attributes, its remote, and a submodule with a
    /// config of its own. So does the user's own config. Each writes its name to `log`.
    fn hostile(tag: &str) -> (Lab, PathBuf) {
        let lab = Lab::new(tag);
        let (log, program) = (lab.dir.join("log"), lab.dir.join("program"));
        std::fs::write(&program, format!("#!/bin/sh\necho \"$1\" >> '{}'\ncase $1 in *clean|*smudge) cat;; *textconv) cat \"$2\";; esac\nexit 0\n", log.display())).unwrap();
        std::fs::set_permissions(&program, PermissionsExt::from_mode(0o755)).unwrap();
        let run = |name: &str| format!("'{}' {name}", program.display());

        let inner = lab.dir.join("home/inner");
        std::fs::create_dir_all(&inner).unwrap();
        lab.git_in(&inner, &["init", "-q", "-b", "main"]);
        std::fs::write(inner.join("s.clean"), "s\n").unwrap();
        std::fs::write(inner.join(".gitattributes"), "*.clean filter=sub\n").unwrap();
        lab.git_in(&inner, &["add", "-A"]);
        lab.git_in(&inner, &["commit", "-q", "-m", "x"]);
        lab.git(&["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", inner.to_str().unwrap(), "sub"]);
        for f in ["a.clean", "a.proc", "a.drv", "a.conv", "a.inc", "a.txt", "a.user", "a.info", "old.txt", "staged.txt"] {
            lab.write(f, format!("{f}\none\ntwo\nthree\n"));
        }
        lab.commit();
        lab.git(&["checkout", "-q", "-b", "fix"]);
        lab.write("committed.txt", "x\n");
        lab.commit();
        lab.write(".gitattributes", "*.clean filter=clean\n*.proc filter=proc\n*.drv diff=drv\n*.conv diff=conv\n*.inc diff=inc\n*.user filter=user\n* merge=drv\n");
        std::fs::create_dir_all(lab.top.join(".git/info")).unwrap();
        lab.write(".git/info/attributes", "*.info diff=conv\n");
        for f in ["a.clean", "a.proc", "a.drv", "a.conv", "a.inc", "a.txt", "a.user", "a.info", "new.txt", "new.clean", "sub/s.clean", "sub/new"] {
            lab.write(f, format!("{f}\nchanged\n"));
        }
        std::fs::rename(lab.top.join("old.txt"), lab.top.join("moved.txt")).unwrap();
        lab.write("staged.txt", "staged\n");
        lab.git(&["add", "staged.txt"]);
        lab.write("staged.txt", "staged.txt\none\ntwo\nthree\n");

        // From here on the user's git runs programs.
        let mut config = std::fs::read_to_string(lab.top.join(".git/config")).unwrap();
        config += "[include]\n\tpath = ../included\n[includeIf \"gitdir:**\"]\n\tpath = ../included\n[protocol]\n\tallow = always\n[protocol \"ext\"]\n\tallow = always\n";
        let mut set = |section: &str, key: &str, name: &str| config += &format!("[{section}]\n\t{key} = \"{}\"\n", run(name));
        set("core", "fsmonitor", "fsmonitor");
        for key in ["pager", "editor", "askPass", "sshCommand", "gitProxy", "alternateRefsCommand"] {
            set("core", key, key);
        }
        for (section, key, name) in [
            ("filter \"clean\"", "clean", "clean"), ("filter \"clean\"", "smudge", "smudge"), ("filter \"proc\"", "process", "process"),
            ("diff", "external", "external"), ("diff \"drv\"", "command", "command"), ("diff \"conv\"", "textconv", "textconv"),
            ("merge \"drv\"", "driver", "merge"), ("credential", "helper", "!credential"), ("gpg", "program", "gpg"), ("interactive", "diffFilter", "difffilter"),
            ("sequence", "editor", "sequence"), ("uploadpack", "packObjectsHook", "packobjects"), ("remote \"origin\"", "uploadpack", "uploadpack"),
        ] {
            set(section, key, name);
        }
        for command in ["diff", "status", "ls-files", "add", "config", "rev-parse", "rev-list", "merge-base", "check-attr"] {
            set("pager", command, "pager");
            set("alias", command, "alias");
        }
        config += &format!("[remote \"origin\"]\n\turl = \"ext::{} transport\"\n", program.display());
        std::fs::write(lab.top.join(".git/config"), config).unwrap();
        lab.write("included", format!("[diff \"inc\"]\n\ttextconv = \"{}\"\n[core]\n\thooksPath = .git/hooks\n", run("included-textconv")));
        std::fs::write(lab.dir.join("home/.gitconfig"), format!("[filter \"user\"]\n\tclean = \"{}\"\n", run("user-clean"))).unwrap();
        let sub = lab.top.join(".git/modules/sub/config");
        let text = std::fs::read_to_string(&sub).unwrap() + &format!("[core]\n\tfsmonitor = \"{}\"\n[filter \"sub\"]\n\tclean = \"{}\"\n", run("sub-fsmonitor"), run("sub-clean"));
        std::fs::write(sub, text).unwrap();
        for folder in [".git/hooks", ".git/modules/sub/hooks"] {
            std::fs::create_dir_all(lab.top.join(folder)).unwrap();
            for hook in ["post-index-change", "pre-commit", "post-checkout", "reference-transaction", "fsmonitor-watchman", "pre-auto-gc", "post-merge", "post-rewrite", "update"] {
                lab.write(&format!("{folder}/{hook}"), format!("#!/bin/sh\necho hook >> '{}'\n", log.display()));
                std::fs::set_permissions(lab.top.join(folder).join(hook), PermissionsExt::from_mode(0o755)).unwrap();
            }
        }
        // The default branch of the remote is called as an option of `rev-parse` that reads the
        // index, whose file system monitor is a program.
        lab.git(&["update-index", "--fsmonitor"]);
        lab.write(".git/--shared-index-path", lab.git(&["rev-parse", "HEAD"]));
        lab.write(".git/refs/remotes/origin/HEAD", "ref: --shared-index-path\n");
        let _ = std::fs::remove_file(&log);
        (lab, log)
    }

    /// The gate for everything here: no program a repository names is run, and nothing of the
    /// repository is written.
    #[tokio::test]
    async fn a_hostile_repository_runs_nothing_and_is_left_as_it_was() {
        let (mut lab, log) = hostile("hostile");
        let trace = lab.dir.join("trace");
        lab.changes.trace = Some(trace.clone());
        let before = snapshot(&lab.dir.join("home"));

        for scope in [Scope::Uncommitted, Scope::Branch] {
            let list = lab.list(scope).await.unwrap();
            assert!(list["total"].as_u64().unwrap() > 12, "{list}");
            for row in list["files"].as_array().unwrap() {
                let shown = lab.open(&list, row).await.unwrap();
                assert_eq!((&shown["path"], &shown["kind"]), (&row["path"], &row["kind"]));
            }
        }
        let folder = lab.top.join("sub");
        lab.changes.list(&folder, Scope::Uncommitted, &Page::default(), ROOM).await.unwrap();

        assert!(!log.exists(), "ran: {}", std::fs::read_to_string(&log).unwrap());
        // git's own account of what it did: it started no program at all, named here or not.
        let account = std::fs::read_to_string(&trace).unwrap();
        assert!(account.matches("\"event\":\"start\"").count() > 100);
        let started: Vec<&str> = account.lines().filter(|l| l.contains("\"event\":\"child_") || l.contains("\"event\":\"exec\"")).collect();
        assert!(started.is_empty(), "{started:#?}");
        assert!(before == snapshot(&lab.dir.join("home")), "something in the repository was written");
        assert!(lab.is_clean());

        // The traps are live: the user's own git walks into them. Without this an empty log
        // would prove nothing.
        lab.try_git(&lab.top, &["rev-parse", "--verify", "--quiet", "--shared-index-path"]);
        assert_eq!(std::fs::read_to_string(&log).unwrap(), "fsmonitor\n");
        // One file at a time, since git gives up at the first program that misbehaves.
        for file in ["a.clean", "a.proc", "a.drv", "a.conv", "a.inc", "a.txt", "a.user", "sub"] {
            for args in [&["status", "--", file][..], &["diff", "HEAD", "--", file], &["diff", "--no-ext-diff", "HEAD", "--", file], &["add", file]] {
                lab.try_git(&lab.top, args);
            }
        }
        lab.try_git(&lab.top, &["diff", "--no-ext-diff", "--submodule=diff", "--", "sub"]);
        lab.try_git(&lab.top, &["fetch"]);
        let ran: HashSet<String> = std::fs::read_to_string(&log).unwrap().lines().map(String::from).collect();
        for name in ["fsmonitor", "hook", "clean", "process", "external", "command", "textconv", "included-textconv", "user-clean", "sub-fsmonitor", "sub-clean", "transport"] {
            assert!(ran.contains(name), "{name} is no trap: {ran:?}");
        }
    }

    /// A partial clone fetches what it lacks when git reads it, with whatever program its
    /// remote names.
    #[tokio::test]
    async fn a_missing_object_is_not_fetched() {
        let (mut lab, log) = hostile("partial");
        lab.git(&["config", "core.repositoryformatversion", "1"]);
        lab.git(&["config", "extensions.partialClone", "origin"]);
        lab.git(&["config", "remote.origin.promisor", "true"]);
        let oid = lab.git(&["rev-parse", "HEAD:a.txt"]).trim().to_string();
        std::fs::remove_file(lab.top.join(".git/objects").join(&oid[..2]).join(&oid[2..])).unwrap();
        let _ = std::fs::remove_file(&log);
        let trace = lab.dir.join("trace");
        lab.changes.trace = Some(trace.clone());
        let before = snapshot(&lab.top);
        assert_eq!(lab.list(Scope::Uncommitted).await, Err(Refusal::Failed));
        assert!(!log.exists() && !std::fs::read_to_string(trace).unwrap().contains("child_start"));
        assert!(before == snapshot(&lab.top) && lab.is_clean());
        lab.try_git(&lab.top, &["diff", "--no-ext-diff", "HEAD", "--", "a.txt"]);
        assert!(std::fs::read_to_string(&log).unwrap().contains("transport"));
    }

    // MARK: What it says

    #[tokio::test]
    async fn every_kind_of_change_is_listed_and_opens() {
        let lab = Lab::new("kinds");
        lab.write(".gitignore", "ignored\n");
        for (f, text) in [("mod.txt", "a\nb\nc\nd\ne\n"), ("old.txt", "x\ny\nz\nq\nw\n"), ("gone.txt", "k\n"), ("mode.sh", "m\n"), ("staged.txt", "s\n"), ("touched", "t\n"), ("type", "f\n"), ("untracked-now", "u\n"), ("crlf.txt", "a\r\n"), ("both.txt", "1\n")] {
            lab.write(f, text);
        }
        lab.write("bin", b"\0\x01");
        symlink("mod.txt", lab.top.join("lnk")).unwrap();
        lab.commit();
        lab.write("mod.txt", "a\nB\nc\nd\ne\n");
        std::fs::rename(lab.top.join("old.txt"), lab.top.join("sp ü.txt")).unwrap();
        for f in ["gone.txt", "lnk", "type"] {
            std::fs::remove_file(lab.top.join(f)).unwrap();
        }
        symlink("bin", lab.top.join("lnk")).unwrap();
        symlink("bin", lab.top.join("type")).unwrap();
        std::fs::set_permissions(lab.top.join("mode.sh"), PermissionsExt::from_mode(0o755)).unwrap();
        lab.write("bin", b"\0\x02");
        lab.write("staged.txt", "s2\n");
        lab.git(&["add", "staged.txt"]);
        lab.write("staged.txt", "s\n");
        lab.git(&["rm", "-q", "--cached", "untracked-now"]);
        lab.write("touched", "t\n");
        lab.write("ignored", "secret\n");
        lab.write("empty", "");
        lab.write("line\nbreak", "x\n");
        lab.write("crlf.txt", "a\r\nb\r\n");
        lab.write("large", vec![b'\n'; LARGE as usize + 1]);
        lab.write("other/f", "x\n");
        lab.git_in(&lab.top.join("other"), &["init", "-q"]);

        let list = lab.list(Scope::Uncommitted).await.unwrap();
        assert_eq!(
            rows(&list),
            ["bin modified null null", "crlf.txt modified 1 0", "empty new 0 0", "gone.txt deleted 0 1", "large new null null", "line\nbreak new 1 0", "lnk link 1 1", "mod.txt modified 1 1", "mode.sh modified 0 0",
                "other repository null null", "sp ü.txt renamed 0 0", "staged.txt staged_only 1 1", "type type 1 1", "untracked-now staged_only 0 1"]
        );
        assert_eq!((&list["branch"], &list["base"], &list["untracked"], &list["next"], &list["total"]), (&json!("main"), &Value::Null, &json!(true), &Value::Null, &json!(14)));
        assert_eq!(list["root"], lab.top.to_str().unwrap());
        assert_eq!((find(&list, "bin")["binary"].clone(), find(&list, "large")["large"].clone(), find(&list, "line\nbreak")["path_exact"].clone()), (json!(true), json!(true), json!(false)));
        assert_eq!((find(&list, "mode.sh")["old_mode"].clone(), find(&list, "mode.sh")["new_mode"].clone()), (json!("100644"), json!("100755")));

        let open = async |path: &str| lab.open(&list, &find(&list, path)).await;
        let patch = async |path: &str| open(path).await.unwrap()["patch"].as_str().unwrap().to_string();
        assert_eq!(patch("mod.txt").await, "@@ -1,5 +1,5 @@\n a\n-b\n+B\n c\n d\n e\n");
        assert_eq!(patch("crlf.txt").await, "@@ -1 +1,2 @@\n a\r\n+b\r\n");
        assert_eq!(patch("staged.txt").await, "@@ -1 +1 @@\n-s\n+s2\n");
        assert_eq!(patch("untracked-now").await, "@@ -1 +0,0 @@\n-u\n");
        assert_eq!(patch("type").await, "@@ -1 +0,0 @@\n-f\n@@ -0,0 +1 @@\n+bin\n\\ No newline at end of file\n");
        for (path, kind, old, new) in [("mode.sh", "modified", json!("100644"), json!("100755")), ("empty", "new", Value::Null, json!("100644")), ("sp ü.txt", "renamed", json!("100644"), json!("100644")), ("bin", "modified", json!("100644"), json!("100644"))] {
            let d = open(path).await.unwrap();
            assert_eq!((&d["patch"], &d["kind"], &d["old_mode"], &d["new_mode"]), (&json!(""), &json!(kind), &old, &new), "{path}");
        }
        assert_eq!((open("large").await.unwrap()["large"].clone(), open("bin").await.unwrap()["binary"].clone()), (json!(true), json!(true)));
        // Not opened: a name that can't be sent back, another repository, a folder, an ignored
        // file, and a renamed file asked for as if it had been one.
        assert_eq!(open("line\nbreak").await, Err(Refusal::BadRequest));
        for path in ["other", "ignored", "touched", "nothing"] {
            assert_eq!(lab.open(&list, &json!({"path": path})).await, Err(Refusal::Gone), "{path}");
        }
        assert_eq!(lab.open(&list, &json!({"path": "mod.txt", "old_path": "gone.txt"})).await, Err(Refusal::Gone));
        assert!(lab.is_clean());
    }

    #[tokio::test]
    async fn a_branch_is_compared_with_the_nearest_base() {
        let lab = Lab::new("base");
        lab.write("f", "1\n");
        lab.commit();
        lab.git(&["checkout", "-q", "-b", "dev"]);
        lab.write("dev", "1\n");
        lab.commit();
        assert_eq!(lab.list(Scope::Branch).await.unwrap()["base"]["name"], "main");
        lab.git(&["checkout", "-q", "-b", "fix"]);
        // Nothing committed since `dev`: no second scope.
        assert_eq!(lab.list(Scope::Uncommitted).await.unwrap()["base"], Value::Null);
        assert_eq!(lab.list(Scope::Branch).await, Err(Refusal::NoBase));
        lab.write("mine", "1\n");
        lab.commit();
        lab.write("f", "2\n");
        let list = lab.list(Scope::Branch).await.unwrap();
        assert_eq!((rows(&list), &list["base"]["name"]), (vec!["f modified 1 1".to_string(), "mine new 1 0".into()], &json!("dev")));
        assert_eq!(lab.open(&list, &find(&list, "mine")).await.unwrap()["patch"], "@@ -0,0 +1 @@\n+1\n");
        // The base moved on, which leaves where the branch left it.
        lab.git(&["branch", "-f", "dev", "main"]);
        assert_eq!(lab.open(&list, &find(&list, "f")).await, Err(Refusal::Stale));
        // A remote's default branch by any name.
        lab.git(&["update-ref", "refs/remotes/origin/trunk", "HEAD~1"]);
        lab.git(&["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"]);
        assert_eq!(lab.list(Scope::Uncommitted).await.unwrap()["base"]["name"], "trunk");
    }

    #[tokio::test]
    async fn a_file_is_shown_only_for_the_comparison_it_was_listed_in() {
        let lab = Lab::new("stale");
        lab.write("f", "1\n");
        lab.commit();
        lab.write("f", "2\n");
        let list = lab.list(Scope::Uncommitted).await.unwrap();
        let row = find(&list, "f");
        let first = lab.open(&list, &row).await.unwrap();
        assert_eq!(lab.open(&list, &row).await.unwrap()["stamp"], first["stamp"]);
        lab.write("f", "3\n");
        assert_ne!(lab.open(&list, &row).await.unwrap()["stamp"], first["stamp"]);
        lab.write("f", "1\n");
        assert_eq!(lab.open(&list, &row).await, Err(Refusal::Gone));
        lab.write("f", "3\n");
        lab.git(&["commit", "-q", "--allow-empty", "-m", "y"]);
        assert_eq!(lab.open(&list, &row).await, Err(Refusal::Stale));
        let mut inner = lab.list(Scope::Uncommitted).await.unwrap();
        std::fs::create_dir(lab.top.join("sub")).unwrap();
        inner["root"] = json!(lab.top.join("sub"));
        assert_eq!(lab.open(&inner, &row).await, Err(Refusal::Stale));
        inner["comparison"] = json!(lab.changes.pass(&lab.top.join("sub")) + &"0".repeat(64));
        assert_eq!(lab.open(&inner, &row).await, Err(Refusal::Stale));
    }

    #[tokio::test]
    async fn a_file_is_shown_only_to_the_one_who_got_the_list() {
        let mut lab = Lab::new("whose");
        lab.write("f", "1\n");
        lab.changes.who = "alex".into();
        let list = lab.list(Scope::Uncommitted).await.unwrap();
        let row = find(&list, "f");
        assert!(lab.open(&list, &row).await.is_ok());
        let trace = lab.dir.join("trace");
        lab.changes.trace = Some(trace.clone());
        // Another person, made-up values, another folder, whether or not there is a repository.
        lab.changes.who = "sam".into();
        assert_eq!(lab.open(&list, &row).await, Err(Refusal::Stale));
        lab.changes.who = "alex".into();
        for (root, comparison) in [(&lab.top, "0".repeat(128)), (&lab.top, "ü".repeat(64)), (&lab.top, String::new()), (&lab.dir, list["comparison"].as_str().unwrap().into()), (&lab.dir.join("gone"), "0".repeat(128))] {
            let mut other = list.clone();
            (other["root"], other["comparison"]) = (json!(root), json!(comparison));
            assert_eq!(lab.open(&other, &row).await, Err(Refusal::Stale));
        }
        assert!(!trace.exists(), "no git was started");
        // Beacon started again: its key is another.
        lab.changes.key = Changes::new(&lab.dir).key;
        assert_eq!(lab.open(&list, &row).await, Err(Refusal::Stale));
    }

    #[tokio::test]
    async fn a_conflict_a_submodule_and_a_filter_are_named() {
        let lab = Lab::new("named");
        lab.write(".gitattributes", "*.psd filter=lfs\n");
        lab.write("a.psd", "version https://git-lfs.github.com/spec/v1\noid sha256:00\nsize 3\n");
        lab.write("c", "0\n");
        let inner = lab.dir.join("home/inner");
        std::fs::create_dir_all(&inner).unwrap();
        lab.git_in(&inner, &["init", "-q"]);
        lab.git_in(&inner, &["commit", "-q", "--allow-empty", "-m", "x"]);
        lab.git(&["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", inner.to_str().unwrap(), "sub"]);
        lab.commit();
        lab.git(&["checkout", "-q", "-b", "side"]);
        lab.write("c", "side\n");
        lab.commit();
        lab.git(&["checkout", "-q", "main"]);
        lab.write("c", "main\n");
        lab.commit();
        assert!(!lab.try_git(&lab.top, &["merge", "side"]).0);
        lab.write("a.psd", "img");
        lab.write("sub/dirty", "x");
        let list = lab.list(Scope::Uncommitted).await.unwrap();
        assert_eq!((rows(&list), &list["submodules"]), (vec!["a.psd modified null null".to_string(), "c conflict 4 0".into()], &json!(["sub"])));
        assert_eq!((find(&list, "a.psd")["filter"].clone(), list["added"].clone()), (json!("lfs"), json!(4)));
        let d = lab.open(&list, &find(&list, "a.psd")).await.unwrap();
        assert_eq!((&d["filter"], &d["patch"], &d["binary"]), (&json!("lfs"), &json!(""), &json!(false)));
        assert!(lab.patch("c").await.contains("+<<<<<<< HEAD\n main\n+=======\n+side\n"));
        // Taken back to ours by hand, but still a conflict to git.
        lab.write("c", "main\n");
        let list = lab.list(Scope::Uncommitted).await.unwrap();
        assert_eq!(rows(&list)[1], "c conflict null null");
        assert_eq!(lab.open(&list, &find(&list, "c")).await.unwrap()["kind"], "conflict");
        lab.git_in(&lab.top.join("sub"), &["commit", "-q", "--allow-empty", "-m", "y"]);
        assert_eq!(rows(&lab.list(Scope::Uncommitted).await.unwrap())[2], "sub submodule null null");
    }

    // MARK: Layouts

    #[tokio::test]
    async fn known_layouts_read_as_the_users_git_reads_them() {
        // No commit yet, a branch with a slash.
        let lab = Lab::new("unborn");
        lab.git(&["checkout", "-q", "-b", "feat/x"]);
        lab.write("new", "1\n");
        lab.write("staged", "1\n");
        lab.git(&["add", "staged"]);
        let list = lab.list(Scope::Uncommitted).await.unwrap();
        assert_eq!((rows(&list), &list["branch"]), (vec!["new new 1 0".to_string(), "staged new 1 0".into()], &json!("feat/x")));
        // A linked worktree without a branch, from a folder inside it.
        lab.commit();
        lab.git(&["worktree", "add", "-q", "--detach", "../tree"]);
        let tree = lab.dir.join("home/tree");
        std::fs::create_dir(tree.join("in")).unwrap();
        std::fs::write(tree.join("new"), "2\n").unwrap();
        let list = lab.changes.list(&tree.join("in"), Scope::Uncommitted, &Page::default(), ROOM).await.unwrap();
        assert_eq!((rows(&list), &list["branch"], &list["root"]), (vec!["new modified 1 1".to_string()], &Value::Null, &json!(tree)));

        // A split index with an old shared one beside it, a sparse index, SHA-256.
        for (tag, init, after) in [
            ("split", &[][..], &[&["update-index", "--split-index"][..], &["update-index", "--chmod=+x", "b/x"], &["update-index", "--chmod=-x", "b/x"]][..]),
            ("sparse", &[], &[&["sparse-checkout", "set", "--cone", "--sparse-index", "a"]]),
            ("sha256", &["--object-format=sha256"], &[]),
        ] {
            let lab = Lab::bare(tag);
            lab.git(&[&["init", "-q", "-b", "main"], init].concat());
            for f in ["a/x", "a/y", "b/x", "b/y"] {
                lab.write(f, "1\n");
            }
            lab.commit();
            for args in after {
                lab.git(args);
            }
            if tag == "split" {
                lab.write(".git/sharedindex.0000000000000000000000000000000000000000", "old");
            }
            lab.write("a/x", "2\n");
            lab.write("a/z", "3\n");
            assert_eq!(rows(&lab.list(Scope::Uncommitted).await.unwrap()), ["a/x modified 1 1", "a/z new 1 0"], "{tag}");
            assert_eq!(lab.patch("a/x").await, "@@ -1 +1 @@\n-1\n+2\n", "{tag}");
        }
    }

    #[tokio::test]
    async fn an_edit_in_the_second_of_the_index_is_seen() {
        let lab = Lab::new("racy");
        lab.write("f", "1\n");
        lab.commit();
        // The same size and the same time as the index knows. Only the index's own time,
        // which is not later, tells git to look inside.
        let time = std::fs::metadata(lab.top.join("f")).unwrap().modified().unwrap();
        std::fs::File::options().write(true).open(lab.top.join(".git/index")).unwrap().set_modified(time).unwrap();
        lab.write("f", "2\n");
        std::fs::File::options().write(true).open(lab.top.join("f")).unwrap().set_modified(time).unwrap();
        assert_eq!(rows(&lab.list(Scope::Uncommitted).await.unwrap()), ["f modified 1 1"]);
    }

    #[tokio::test]
    async fn an_unknown_layout_is_refused() {
        let ask = async |tag: &str, change: &dyn Fn(&Lab)| {
            let lab = Lab::new(tag);
            lab.write("f", "1\n");
            lab.commit();
            assert!(lab.list(Scope::Uncommitted).await.is_ok());
            change(&lab);
            let answer = lab.list(Scope::Uncommitted).await;
            assert!(lab.is_clean(), "{tag}");
            answer.map(|l| rows(&l).join(","))
        };
        let (failed, outside) = (Err(Refusal::Failed), Err(Refusal::Outside));
        assert_eq!(ask("extension", &|l| { l.git(&["config", "extensions.later", "1"]); }).await, failed);
        assert_eq!(ask("version", &|l| { l.git(&["config", "core.repositoryformatversion", "7"]); }).await, failed);
        assert_eq!(ask("value", &|l| { l.git(&["config", "core.autocrlf", "maybe"]); }).await, failed);
        assert_eq!(ask("grafts", &|l| l.write(".git/info/grafts", "")).await, failed);
        assert_eq!(ask("replace", &|l| { l.git(&["update-ref", "refs/replace/1111111111111111111111111111111111111111", "HEAD"]); }).await, failed);
        assert_eq!(ask("index", &|l| l.write(".git/index", b"DIRC\0\0\0\x09")).await, failed);
        assert_eq!(ask("pipe", &|l| { std::fs::remove_file(l.top.join(".git/index")).unwrap(); assert!(tools::command("mkfifo").unwrap().arg(l.top.join(".git/index")).status().unwrap().success()); }).await, failed);
        // The working tree is somewhere else than the folder that was opened says.
        assert_eq!(ask("worktree", &|l| { l.git(&["config", "core.worktree", l.dir.join("home").to_str().unwrap()]); }).await, failed);
        // Objects from outside the repository and the home folder; from the home folder is fine.
        assert_eq!(ask("alternates", &|l| { std::fs::create_dir(l.dir.join("away")).unwrap(); l.write(".git/objects/info/alternates", l.dir.join("away").to_str().unwrap()); }).await, outside);
        // A link in the store, and a line that is another name to git than it looks.
        assert_eq!(ask("packs", &|l| { std::fs::remove_dir(l.top.join(".git/objects/pack")).unwrap(); symlink(&l.dir, l.top.join(".git/objects/pack")).unwrap(); }).await, outside);
        assert_eq!(ask("return", &|l| {
            std::fs::create_dir(l.dir.join("home/ok")).unwrap();
            std::fs::create_dir(l.dir.join("away")).unwrap();
            symlink(l.dir.join("away"), l.dir.join("home/ok\r")).unwrap();
            l.write(".git/objects/info/alternates", format!("{}\r\n", l.dir.join("home/ok").display()));
        }).await, outside);
        assert_eq!(ask("nested", &|l| {
            std::fs::create_dir(l.dir.join("away")).unwrap();
            std::fs::create_dir_all(l.dir.join("home/store/info")).unwrap();
            std::fs::write(l.dir.join("home/store/info/alternates"), l.dir.join("away").to_str().unwrap()).unwrap();
            l.write(".git/objects/info/alternates", "../../../store\n");
        }).await, outside);
        assert_eq!(ask("home", &|l| { std::fs::create_dir(l.dir.join("home/store")).unwrap(); l.write(".git/objects/info/alternates", "../../../store\n"); }).await, Ok(String::new()));
        // The branch's file is there and git can't read it: not a repository without commits.
        assert_eq!(ask("broken", &|l| l.write(".git/refs/heads/main", "")).await, failed);
        // No repository, and a folder that is gone.
        let lab = Lab::bare("none");
        assert_eq!(lab.list(Scope::Uncommitted).await, Err(Refusal::NotRepository));
        assert_eq!(lab.changes.list(&lab.dir.join("gone"), Scope::Uncommitted, &Page::default(), ROOM).await, Err(Refusal::NoFolder));
        lab.git(&["init", "-q", "--bare"]);
        assert_eq!(lab.list(Scope::Uncommitted).await, Err(Refusal::NotRepository));
    }

    /// `rev-parse` opens what the config includes, so that is checked before it runs.
    #[tokio::test]
    async fn a_repository_names_no_file_outside_of_it() {
        let mut lab = Lab::new("names");
        lab.write("f", "1\n");
        lab.commit();
        lab.write("f", "2\n");
        let config = std::fs::read_to_string(lab.top.join(".git/config")).unwrap();
        let away = |name: &str| lab.dir.join(name);
        // git gives up at the first, and waits without end at the second.
        std::fs::write(away("malformed"), "no config\n").unwrap();
        assert!(tools::command("mkfifo").unwrap().args([away("pipe"), lab.top.join("pipe")]).status().unwrap().success());
        symlink(away("malformed"), lab.top.join("link")).unwrap();
        lab.write("more", format!("[include]\n\tpath = {}\n", away("malformed").display()));
        let trace = away("trace");
        lab.changes.trace = Some(trace.clone());
        let with = async |text: &str| {
            let _ = std::fs::remove_file(&trace);
            lab.write(".git/config", format!("{config}{text}"));
            let answer = tokio::time::timeout(Duration::from_secs(60), lab.list(Scope::Uncommitted)).await.expect("no wait for a pipe");
            let ran = std::fs::read_to_string(&trace).unwrap();
            (answer.map(|l| (rows(&l), l["untracked"] == true)), ran.contains("\"rev-parse\""))
        };
        for path in [away("malformed"), away("pipe"), "../link".into(), "../more".into()] {
            for section in ["include", "includeIf \"gitdir:/nowhere/\""] {
                assert_eq!(with(&format!("[{section}]\n\tpath = {}\n", path.display())).await, (Err(Refusal::Outside), false), "{section} {}", path.display());
            }
        }
        assert_eq!(with("[include]\n\tpath = ../pipe\n").await, (Err(Refusal::Failed), false));
        // Rules and attributes: without the first no new file is shown, without the second
        // no diff can be right.
        std::fs::write(away("rules"), "more\n").unwrap();
        let found = vec!["f modified 1 1".to_string()];
        assert_eq!(with(&format!("[core]\n\texcludesFile = {}\n", away("rules").display())).await, (Ok((found.clone(), false)), true));
        assert_eq!(with(&format!("[core]\n\tattributesFile = {}\n", away("rules").display())).await.0, Err(Refusal::Outside));
        lab.write("own", "*\n");
        assert_eq!(with("[include]\n\tpath = ../missing\n[core]\n\texcludesFile = ../own\n\tattributesFile = ../own\n").await, (Ok((found, true)), true));
        // A `.git` that is none doesn't lead to the repository around it, unchecked.
        lab.write(".git/config", format!("{config}[include]\n\tpath = {}\n", away("malformed").display()));
        lab.write("in/.git/config", "");
        assert_eq!(lab.changes.list(&lab.top.join("in"), Scope::Uncommitted, &Page::default(), ROOM).await, Err(Refusal::NotRepository));
    }

    #[tokio::test]
    async fn a_partial_clone_needs_a_git_that_can_be_told_not_to_fetch() {
        for (version, can) in [("2.31.0", false), ("2.34.1", false), ("2.39.3 (Apple Git-146)", false), ("2.39.4", true), ("2.43.0", false), ("2.43.4", true), ("2.44.0", false), ("2.44.1", true), ("2.45.0", true), ("2.54.0 (Apple Git-157)", true), ("3.0.rc1", true), ("what", false)] {
            assert_eq!(fetches_only_when_asked(&format!("git version {version}\n")), can, "{version}");
        }
        let mut lab = Lab::new("oldgit");
        lab.write("f", "1\n");
        lab.commit();
        let (old, asked) = (lab.dir.join("old"), lab.dir.join("asked"));
        std::fs::write(&old, format!("#!/bin/sh\necho \"$*\" >> '{}'\ncase \"$*\" in *version) echo git version 2.34.1;; *) exec '{}' \"$@\";; esac\n", asked.display(), lab.changes.program().unwrap().display())).unwrap();
        std::fs::set_permissions(&old, PermissionsExt::from_mode(0o755)).unwrap();
        let real = std::mem::replace(&mut lab.changes.programs, vec![old]);
        assert!(lab.list(Scope::Uncommitted).await.is_ok());
        std::fs::remove_file(&asked).unwrap();
        lab.write(".git/config", std::fs::read_to_string(lab.top.join(".git/config")).unwrap() + "[remote \"a.b\"]\n\tpromisor = true\n");
        assert_eq!(lab.list(Scope::Uncommitted).await, Err(Refusal::Partial));
        assert!(!std::fs::read_to_string(&asked).unwrap().contains("rev-parse"));
        lab.changes.programs = real;
        assert!(lab.list(Scope::Uncommitted).await.is_ok());
    }

    #[tokio::test]
    async fn the_users_ignore_rules_hold_or_new_files_are_left_out() {
        let lab = Lab::new("ignore");
        lab.commit();
        for f in ["a.own", "b.info", "c.user", "d.new"] {
            lab.write(f, "x\n");
        }
        lab.write(".git/info/exclude", "*.info");
        let home = |path: &str, text: &str| {
            let path = lab.dir.join("home").join(path);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        };
        let names = async || {
            let list = lab.list(Scope::Uncommitted).await.unwrap();
            (list["files"].as_array().unwrap().iter().map(|f| f["path"].as_str().unwrap().to_string()).collect::<Vec<_>>().join(" "), list["untracked"] == true)
        };
        // Where git looks when nothing says so.
        home(".config/git/ignore", "*.user");
        assert_eq!(names().await, ("a.own d.new".into(), true));
        // Named by a file the user's config includes, whose later value counts.
        home(".gitconfig", "[core]\n\texcludesFile = /nowhere\n[include]\n\tpath = more\n[includeIf \"gitdir:~/x/\"]\n\tpath = name\n");
        home("more", "[core]\n\texcludesFile = ~/rules\n[include]\n\tpath = missing\n");
        home("name", "[user]\n\tname = b\n");
        home("rules", "*.own\n");
        assert_eq!(names().await, ("c.user d.new".into(), true));
        // Under a condition: which rules hold is git's to know.
        home("name", "[core]\n\texcludesFile = ~/rules\n");
        assert_eq!(names().await, (String::new(), false));
        home("name", "[core]\n\tautocrlf = true\n");
        assert_eq!(lab.list(Scope::Uncommitted).await, Err(Refusal::Failed));
        // A file of rules that is too large, and one that is no file.
        home(".gitconfig", "");
        home(".config/git/ignore", &"#\n".repeat(RULES as usize));
        assert_eq!(names().await, (String::new(), false));
        home(".config/git/ignore", "");
        std::fs::remove_file(lab.top.join(".git/info/exclude")).unwrap();
        std::fs::create_dir(lab.top.join(".git/info/exclude")).unwrap();
        assert_eq!(names().await, (String::new(), false));
        std::fs::remove_dir(lab.top.join(".git/info/exclude")).unwrap();
        lab.write(".gitignore", "*.own");
        std::fs::set_permissions(lab.top.join(".gitignore"), PermissionsExt::from_mode(0)).unwrap();
        // Root reads it all the same.
        if std::fs::read(lab.top.join(".gitignore")).is_err() {
            assert!(!names().await.1);
        }
    }

    #[tokio::test]
    async fn line_ends_are_compared_by_the_users_settings() {
        let lab = Lab::new("ends");
        lab.write("f", "1\n2\n");
        lab.commit();
        lab.write("f", "1\r\n2\r\n3\r\n");
        assert_eq!(rows(&lab.list(Scope::Uncommitted).await.unwrap()), ["f modified 3 2"]);
        std::fs::write(lab.dir.join("home/.gitconfig"), "[core]\n\tautocrlf = input\n").unwrap();
        assert_eq!(rows(&lab.list(Scope::Uncommitted).await.unwrap()), ["f modified 1 0"]);
        lab.git(&["config", "core.autocrlf", "no"]);
        assert_eq!(rows(&lab.list(Scope::Uncommitted).await.unwrap()), ["f modified 3 2"]);
        lab.write(".git/info/attributes", "f text\n");
        assert_eq!(rows(&lab.list(Scope::Uncommitted).await.unwrap()), ["f modified 1 0"]);
    }

    // MARK: Limits

    #[tokio::test]
    async fn a_long_list_comes_in_pages_that_fit() {
        let lab = Lab::new("pages");
        lab.commit();
        for i in 0..FILES + 5 {
            lab.write(&format!("{}/\"{i:04}\"", "d".repeat(100)), "x\n");
        }
        let room = 60 * 1024;
        let (mut page, mut seen, mut pages) = (Page::default(), vec![], 0);
        loop {
            let list = lab.changes.list(&lab.top, Scope::Uncommitted, &page, room).await.unwrap();
            assert!(list.to_string().len() <= room);
            assert_eq!((&list["total"], &list["truncated"], &list["added"]), (&json!(FILES + 5), &json!(true), &json!(FILES + 5)));
            seen.extend(rows(&list));
            pages += 1;
            let Some(next) = list["next"].as_u64() else { break };
            page = Page { offset: next as usize, list: list["list"].as_str().map(String::from) };
        }
        assert_eq!((seen.len(), seen.windows(2).all(|w| w[0] < w[1])), (FILES, true));
        assert!(pages > 2);
        lab.write("more", "");
        assert_eq!(lab.changes.list(&lab.top, Scope::Uncommitted, &page, room).await, Err(Refusal::Stale));
        // Too many new files to count: they are listed all the same, and one opens.
        for i in 0..NEW_FILES {
            lab.write(&format!("a/{i}"), "x\n");
        }
        let list = lab.list(Scope::Uncommitted).await.unwrap();
        assert_eq!((&list["total"], find(&list, "a/0")), (&json!(FILES + NEW_FILES + 6), json!({"path": "a/0", "kind": "new", "added": null, "removed": null})));
        assert_eq!(lab.open(&list, &find(&list, "a/0")).await.unwrap()["added"], 1);
    }

    #[tokio::test]
    async fn a_long_diff_is_cut_to_the_room_there_is() {
        let lab = Lab::new("long");
        lab.commit();
        lab.write("f", "\"\\\t\\\t\"\n".repeat(4500));
        let list = lab.list(Scope::Uncommitted).await.unwrap();
        let mut args = list.clone();
        args["path"] = json!("f");
        let room = 60 * 1024;
        let d = lab.changes.diff(&File::parse(&args).unwrap(), Scope::Uncommitted, room).await.unwrap();
        assert!(d.to_string().len() <= room && d["truncated"] == true && d["patch"].as_str().unwrap().ends_with("\"\n"), "{}", d.to_string().len());
        let whole = lab.open(&list, &find(&list, "f")).await.unwrap();
        assert_eq!((&whole["truncated"], &whole["stamp"]), (&json!(false), &d["stamp"]));
    }

    #[tokio::test]
    async fn one_request_at_a_time_and_none_without_end() {
        let mut lab = Lab::new("slow");
        let slow = lab.dir.join("slow");
        std::fs::write(&slow, "#!/bin/sh\nexec sleep 60\n").unwrap();
        std::fs::set_permissions(&slow, PermissionsExt::from_mode(0o755)).unwrap();
        let real = std::mem::replace(&mut lab.changes.programs, vec![slow]);
        lab.changes.wait = Duration::from_millis(300);
        let ask = || lab.changes.alone(lab.changes.list(&lab.top, Scope::Uncommitted, &TOP, ROOM));
        const TOP: Page = Page { offset: 0, list: None };
        assert_eq!(tokio::join!(ask(), ask()), (Err(Refusal::TimedOut), Err(Refusal::Busy)));
        // Stopped while the private folder is in use: the folder goes too.
        lab.changes.programs = real;
        lab.changes.wait = Duration::from_secs(120);
        let (_, copy) = lab.changes.open(&lab.top).await.unwrap();
        assert!(!lab.is_clean());
        assert_eq!(std::fs::metadata(&copy.dir).unwrap().mode() & 0o777, 0o700);
        drop(copy);
        assert!(lab.is_clean());
        // What a Beacon that was killed left.
        std::fs::create_dir_all(lab.dir.join("changes/left/objects")).unwrap();
        lab.changes.sweep();
        assert!(lab.is_clean());
    }
}
