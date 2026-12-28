//! The commands that can be asked for. Every argument must match its tool's row here; anything
//! that an option parser, a pattern or a shell could read differently is refused, and nothing
//! refused is ever shown on a phone.
//!
//! The list keeps out what can't be shown and what goes wrong by accident. It is not a wall:
//! an approved package or service can do anything.

use crate::format::Bad;

/// A tool with a row in the list. A computer has the rows whose program it has.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tool {
    AptGet,
    /// Version 5. Older ones read other names and options.
    Dnf,
    Pacman,
    Systemctl,
}

impl Tool {
    pub const ALL: [Tool; 4] = [Tool::AptGet, Tool::Dnf, Tool::Pacman, Tool::Systemctl];

    /// The name it is asked for and started under.
    pub fn name(self) -> &'static str {
        match self {
            Tool::AptGet => "apt-get",
            Tool::Dnf => "dnf",
            Tool::Pacman => "pacman",
            Tool::Systemctl => "systemctl",
        }
    }

    /// Where it is. It is never searched for.
    pub fn path(self) -> &'static str {
        match self {
            Tool::AptGet => "/usr/bin/apt-get",
            Tool::Dnf => "/usr/bin/dnf",
            Tool::Pacman => "/usr/bin/pacman",
            Tool::Systemctl => "/usr/bin/systemctl",
        }
    }
}

/// A command that may be shown and asked for. Only `check` makes one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Listed {
    tool: Tool,
    arguments: Vec<String>,
}

impl Listed {
    pub fn tool(&self) -> Tool {
        self.tool
    }

    /// The whole argument list, with the tool's name first and units by their full names.
    pub fn arguments(&self) -> &[String] {
        &self.arguments
    }

    /// The packages that an `apt-get` line names, without architecture and version. APT has to
    /// know each of them, or the phone would ring for a mistyped name. APT can also read a name it
    /// doesn't know as a pattern; `program::SETTINGS` forbids that, for every architecture.
    pub fn packages(&self) -> Vec<&str> {
        if self.tool != Tool::AptGet {
            return Vec::new();
        }
        // The tool's name and the verb come before the names.
        let names = self.arguments.iter().filter(|a| !a.starts_with('-')).skip(2);
        names.map(|a| a.split([':', '=']).next().unwrap_or(a)).collect()
    }
}

/// Looks for packages in what `apt-cache dumpavail` says: one record for each package of the
/// sources, with an empty line at its end. One that is installed and in no source isn't there. It is over 100 MB, so only the line that is
/// being read is kept. Not `apt-cache pkgnames`: that leaves out a package that a source has under
/// another architecture first, and with `--all-names` it has names that are no package.
pub struct Search<'a> {
    missing: Vec<&'a str>,
    line: Vec<u8>,
    /// The last line was the end of a record.
    whole: bool,
}

impl<'a> Search<'a> {
    /// The longest line that is read. The longest real ones have about 70,000 bytes.
    pub const MOST: usize = 1 << 20;

    pub fn new(names: Vec<&'a str>) -> Search<'a> {
        Search { missing: names, line: Vec::new(), whole: false }
    }

    pub fn read(&mut self, bytes: &[u8]) -> Result<(), Bad> {
        for part in bytes.split_inclusive(|b| *b == b'\n') {
            if self.line.len() + part.len() > Self::MOST {
                return Err(Bad::TooLarge);
            }
            self.line.extend(part);
            let Some(line) = self.line.strip_suffix(b"\n") else { break };
            if let Some(name) = line.strip_prefix(b"Package: ") {
                self.missing.retain(|missing| missing.as_bytes() != name);
            }
            self.whole = line.is_empty();
            self.line.clear();
        }
        Ok(())
    }

    /// The first package that wasn't there. An error if the output stopped inside a record.
    pub fn end(self) -> Result<Option<&'a str>, Bad> {
        if self.whole && self.line.is_empty() { Ok(self.missing.first().copied()) } else { Err(Bad::Length) }
    }
}

/// Longer than any real package or unit name.
const MAX_WORD: usize = 255;
const NOTHING: &str = "Nothing was asked or run.";

/// Checks the words after `pteron-sudo`. `here` are the tools that this computer has. A refusal
/// is the text the caller reads.
pub fn check(words: &[String], here: &[Tool]) -> Result<Listed, String> {
    let Some(first) = words.first() else {
        return Err(format!("Say which command to ask for. {NOTHING} {}", what(here)));
    };
    let first = match first.as_str() {
        // The same tool under a name that is not on the list, with the line that is.
        "apt" => "apt-get",
        "dnf5" | "yum" => "dnf",
        other => other,
    };
    let Some(tool) = here.iter().copied().find(|t| t.name() == first) else {
        return Err(format!("pteron-sudo can't ask for {}. {NOTHING} {}", shown(first), what(here)));
    };
    let mut line = vec![tool.name().to_string()];
    line.extend_from_slice(&words[1..]);
    let yes = match tool {
        Tool::AptGet | Tool::Dnf => "-y",
        Tool::Pacman => "--noconfirm",
        Tool::Systemctl => "",
    };
    match row(tool, &line[1..]) {
        Ok(rest) if words[0] == tool.name() => Ok(Listed { tool, arguments: [&line[..1], &rest].concat() }),
        Ok(_) => Err(format!("Use {}. {NOTHING} Use: pteron-sudo {}", tool.name(), line.join(" "))),
        Err(Why::Yes) => {
            line.insert(2, yes.to_string());
            Err(format!("Add {yes}: nobody can answer questions here. {NOTHING} Use: pteron-sudo {}", line.join(" ")))
        }
        Err(Why::Word(word, why)) => Err(format!("pteron-sudo can't ask for {} {}: {why}. {NOTHING}", tool.name(), shown(&word))),
        Err(Why::Line(why)) => Err(format!("{why} {NOTHING}")),
    }
}

/// Why a line doesn't match its row.
enum Why {
    /// Only the option that answers every question is missing.
    Yes,
    /// One word, and what is wrong with it.
    Word(String, &'static str),
    Line(&'static str),
}

fn word(word: &str, why: &'static str) -> Why {
    Why::Word(word.to_string(), why)
}

/// A word from the caller, for the caller's terminal.
fn shown(word: &str) -> &str {
    if crate::format::is_visible(word, MAX_WORD) { word } else { "…" }
}

fn what(here: &[Tool]) -> String {
    let names: Vec<_> = here.iter().map(|t| t.name()).collect();
    if names.is_empty() {
        return "It can ask for nothing on this computer.".into();
    }
    format!("It can ask for: {}. For anything else, the person uses sudo in a terminal.", names.join(", "))
}

const OPTION: &str = "that option is not on the list";
const VERB: &str = "that is not on the list";
const NAME: &str = "that is not a plain name";
const NO_NAMES: &str = "it takes no names here";

/// The arguments after the tool's name as they are to be started, if they match its row.
fn row(tool: Tool, words: &[String]) -> Result<Vec<String>, Why> {
    match tool {
        Tool::AptGet => apt_get(words),
        Tool::Dnf => dnf(words),
        Tool::Pacman => pacman(words),
        Tool::Systemctl => systemctl(words),
    }
}

/// The options, the verb and the names of a line. Options may stand anywhere, as the tools allow.
fn parts(words: &[String]) -> Result<(Vec<&str>, &str, Vec<&str>), Why> {
    let (options, rest): (Vec<&str>, Vec<&str>) = words.iter().map(String::as_str).partition(|w| w.starts_with('-'));
    match rest.split_first() {
        Some((verb, names)) => Ok((options, verb, names.to_vec())),
        None => Err(Why::Line("Say what it should do.")),
    }
}

fn only(options: &[&str], allowed: &[&str]) -> Result<(), Why> {
    options.iter().find(|o| !allowed.contains(o)).map_or(Ok(()), |o| Err(word(o, OPTION)))
}

/// Whether names are given exactly where they are needed.
fn count(names: &[&str], wanted: bool) -> Result<(), Why> {
    match (names.first(), wanted) {
        (None, true) => Err(Why::Line("Say which ones.")),
        (Some(name), false) => Err(word(name, NO_NAMES)),
        _ => Ok(()),
    }
}

/// Letters, digits and `others`, with a letter or digit first.
fn is_name(name: &str, others: &str) -> bool {
    name.len() <= MAX_WORD
        && name.starts_with(|c: char| c.is_ascii_alphanumeric())
        && name.chars().all(|c| c.is_ascii_alphanumeric() || others.contains(c))
}

fn apt_get(words: &[String]) -> Result<Vec<String>, Why> {
    let (options, verb, names) = parts(words)?;
    let (allowed, named): (&[&str], _) = match verb {
        "update" => (&["-q", "-qq"], false),
        "install" => (&["-y", "-q", "-qq", "--no-install-recommends"], true),
        "upgrade" => (&["-y", "-q", "-qq", "--no-install-recommends"], false),
        "remove" => (&["-y", "-q", "-qq"], true),
        "autoremove" => (&["-y", "-q", "-qq"], false),
        _ => return Err(word(verb, VERB)),
    };
    only(&options, allowed)?;
    count(&names, named)?;
    for name in names {
        apt_name(name, verb == "remove").map_err(|why| word(name, why))?;
    }
    // `-qq` answers yes as well, but nobody has to know that to read the line.
    if verb != "update" && !options.contains(&"-y") {
        return Err(Why::Yes);
    }
    Ok(words.to_vec())
}

/// `name`, `name:arch`, `name=version` or `name:arch=version`. What is refused has another
/// meaning to apt-get(8): a hyphen or plus at the end removes or installs, `/` picks a release,
/// `~` and `?` start a pattern, `^` ends a task, and a file's ending may mean a file.
fn apt_name(whole: &str, remove: bool) -> Result<(), &'static str> {
    const ARCHITECTURES: [&str; 7] = ["amd64", "arm64", "armhf", "i386", "ppc64el", "riscv64", "s390x"];
    let (front, version) = whole.split_once('=').map_or((whole, None), |(front, version)| (front, Some(version)));
    let (name, architecture) = front.split_once(':').map_or((front, None), |(name, a)| (name, Some(a)));
    // Debian policy 5.6.1.
    if !is_name(name, "+-.") || name.len() < 2 || name.contains(|c: char| c.is_ascii_uppercase()) {
        return Err(NAME);
    }
    if name.ends_with('-') || [".deb", ".dsc", ".changes"].iter().any(|end| whole.ends_with(end)) {
        return Err(NAME);
    }
    if architecture.is_some_and(|a| !ARCHITECTURES.contains(&a)) {
        return Err("that is not an architecture");
    }
    // The last character of the whole word decides between installing and removing.
    if let Some(version) = version {
        if remove || !is_name(version, "+-.~:") || version.ends_with(['-', '+']) {
            return Err("that is not a plain version");
        }
    }
    if remove && name.ends_with('+') {
        return Err("a plus at the end would install it");
    }
    if remove && (is_sudo(name) || name.starts_with("libpam")) {
        return Err(KEPT);
    }
    Ok(())
}

/// Removing these is an easy mistake with a bad end. It is no guarantee: another package can
/// still push them out.
const KEPT: &str = "without it nobody could use sudo or log in";

/// sudo by any name a package of it has, and by the names of its programs, which dnf takes too.
fn is_sudo(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    let base = name.split(['-', '.', '_']).next().unwrap_or(&name);
    matches!(base, "sudo" | "sudoedit" | "sudoreplay" | "visudo" | "cvtsudoers")
}

fn dnf(words: &[String]) -> Result<Vec<String>, Why> {
    let (options, verb, names) = parts(words)?;
    let named = match verb {
        "install" | "remove" => true,
        "upgrade" => !names.is_empty(),
        "autoremove" => false,
        _ => return Err(word(verb, VERB)),
    };
    only(&options, &["-y", "-q"])?;
    count(&names, named)?;
    for name in names {
        // No `@` (a group or a module), no `/` or `:` (a file or an address), no comparison.
        // A name may still carry a version and an architecture, as in `foo-1.2-3.fc45.x86_64`.
        if !is_name(name, "+-._~^") || name.to_ascii_lowercase().ends_with(".rpm") {
            return Err(word(name, NAME));
        }
        if verb == "remove" && (is_sudo(name) || is_pam(name)) {
            return Err(word(name, KEPT));
        }
    }
    if !options.contains(&"-y") {
        return Err(Why::Yes);
    }
    Ok(words.to_vec())
}

/// `pam`, `pam-libs`, `pambase`, with or without version and architecture, and the library.
fn is_pam(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    let base = name.split(['-', '.', '_']).next().unwrap_or(&name);
    matches!(base, "pam" | "pambase" | "libpam")
}

fn pacman(words: &[String]) -> Result<Vec<String>, Why> {
    let (options, names): (Vec<&str>, Vec<&str>) = words.iter().map(String::as_str).partition(|w| w.starts_with('-'));
    let mut operations = options.iter().filter(|o| ["-S", "-Syu", "-R", "-Rs"].contains(o));
    let Some(&operation) = operations.next() else {
        return Err(options.first().map_or(Why::Line("Say what it should do."), |o| word(o, OPTION)));
    };
    // Two operations, or one given twice, which pacman reads as another option.
    if let Some(second) = operations.next() {
        return Err(word(second, "only one of these at a time"));
    }
    let remove = operation.starts_with("-R");
    only(&options, if remove { &["-R", "-Rs", "--noconfirm"] } else { &["-S", "-Syu", "--noconfirm", "--needed"] })?;
    count(&names, operation != "-Syu" || !names.is_empty())?;
    for name in names {
        // No `/` (a repository), no `<`, `=` or `>` (a comparison).
        if !is_name(name, "+-._") {
            return Err(word(name, NAME));
        }
        if remove && (is_sudo(name) || is_pam(name)) {
            return Err(word(name, KEPT));
        }
    }
    if !options.contains(&"--noconfirm") {
        return Err(Why::Yes);
    }
    Ok(words.to_vec())
}

fn systemctl(words: &[String]) -> Result<Vec<String>, Why> {
    let (options, verb, names) = parts(words)?;
    let allowed: &[&str] = match verb {
        "enable" | "disable" => &["--now"],
        "start" | "stop" | "restart" | "reload" => &[],
        _ => return Err(word(verb, VERB)),
    };
    only(&options, allowed)?;
    count(&names, true)?;
    let mut full = vec![verb.to_string()];
    full.extend(options.iter().map(|o| o.to_string()));
    for name in names {
        full.push(unit(name).map_err(|why| word(name, why))?);
    }
    Ok(full)
}

/// A unit by its full name. `systemctl` adds `.service` to a name without a known ending, turns
/// a path into a mount or a device, and reads `*`, `?` and `[` as a pattern.
fn unit(name: &str) -> Result<String, &'static str> {
    const OTHERS: [&str; 8] = ["target", "mount", "automount", "device", "swap", "path", "slice", "scope"];
    if !is_name(name, ":-_.") {
        return Err(NAME);
    }
    let ending = name.rsplit_once('.').map_or("", |(_, ending)| ending);
    if OTHERS.contains(&ending) {
        return Err("only services, sockets and timers are on the list");
    }
    let full = if ["service", "socket", "timer"].contains(&ending) { name.to_string() } else { format!("{name}.service") };
    let base = full.rsplit_once('.').map_or("", |(base, _)| base);
    if base.is_empty() || full.len() > MAX_WORD {
        return Err(NAME);
    }
    if base.starts_with("pteron-root") {
        return Err("it is what asks");
    }
    // Second names of units, most of them systemd's own, which would get around the next check.
    if base.starts_with("dbus-org.") {
        return Err("it is a second name: use the unit's own");
    }
    // systemd's own units include some that turn the computer off, open it, install a system or
    // reset it, and each version adds more. So these few are named, and no other is taken.
    // Any ending counts: a socket or a timer starts the service of the same name.
    const OF_SYSTEMD: [&str; 14] = [
        "homed", "hostnamed", "journald", "localed", "logind", "machined", "modules-load", "networkd", "oomd", "resolved", "sysctl", "timedated",
        "timesyncd", "tmpfiles-clean",
    ];
    if base.strip_prefix("systemd-").is_some_and(|name| !OF_SYSTEMD.contains(&name)) {
        return Err("only a few of systemd's own units are on the list");
    }
    const REFUSED: [&str; 19] = [
        "poweroff", "reboot", "halt", "kexec", "shutdown", "suspend", "hibernate", "single", "rescue", "emergency", "debug-shell",
        "console-getty", "getty-static", "plymouth", "secureboot-db", "snapd.system-shutdown", "ua-reboot-cmds",
        "friendly-recovery", "kmscon",
    ];
    const REFUSED_FRONTS: [&str; 11] = [
        "breakpoint-", "dnf-system-upgrade", "dnf5-offline-", "dracut-", "factory-reset", "fwupd-offline-", "initrd-", "packagekit-offline-",
        "plymouth-", "selinux-autorelabel", "system-update",
    ];
    if REFUSED.contains(&base) || REFUSED_FRONTS.iter().any(|front| base.starts_with(front)) {
        return Err("it turns the computer off, restarts it or opens it to anybody");
    }
    Ok(full)
}
