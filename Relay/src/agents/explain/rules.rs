//! The commands Beacon has a line for. A rule names a program, what follows it, and every flag it
//! knows: one that isn't there, or a shape that doesn't fit, and the rule doesn't apply. So a line is
//! never about a command that does more than it says.
//!
//! `Look` is the other half: it goes over the programs of any command, known or not, for what a
//! person should see before they allow it.

use super::{host_of, name, names, After, Found, Part, Way, Word};

/// One command as its rule read it.
struct Call<'a> {
    args: Vec<&'a str>,
    flags: Vec<(&'static str, &'a str)>,
}

struct Rule {
    program: &'static str,
    /// The words that have to follow it, each one of several.
    then: &'static [&'static str],
    /// `-x:` takes a value, and `-x#` has a number right after it.
    flags: &'static str,
    says: fn(&Call) -> Option<String>,
}

impl Call<'_> {
    /// Whether one of these flags is there.
    fn has(&self, any: &str) -> bool {
        any.split(' ').any(|f| self.value(f).is_some())
    }

    fn value(&self, flag: &str) -> Option<&str> {
        self.flags.iter().find(|(f, _)| *f == flag).map(|(_, v)| *v)
    }

    /// The one argument.
    fn one(&self) -> Option<String> {
        let [one] = self.args[..] else { return None };
        name(one)
    }

    fn none(&self) -> Option<()> {
        self.args.is_empty().then_some(())
    }

    /// All arguments, as files.
    fn files(&self) -> Option<String> {
        names(&self.args, "item", "items")
    }
}

fn says(text: &str) -> Option<String> {
    Some(text.into())
}

// MARK: Shapes

/// A branch, a tag, a commit or a remote by its name.
fn is_ref(text: &str) -> bool {
    !text.starts_with(['-', '.', '/']) && !text.is_empty() && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-./~^@".contains(&b)) && !text.contains("..")
}

/// A package by its name, with a version if there is one: no address, no file.
fn is_package(text: &str) -> bool {
    let (scope, rest) = match text.strip_prefix('@') {
        Some(rest) => rest.split_once('/').unwrap_or(("", "")),
        None => ("x", text),
    };
    let word = |t: &str| t.starts_with(|c: char| c.is_ascii_alphanumeric()) && t.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-.".contains(&b));
    let end = rest.find(['@', '=', '<', '>', '~', '!', '^']).unwrap_or(rest.len());
    word(scope) && word(&rest[..end]) && rest[end..].bytes().all(|b| b.is_ascii_alphanumeric() || b"_-.@=<>~!^,".contains(&b))
}

/// As Homebrew and Go name one: with what it is from.
fn is_long_package(text: &str) -> bool {
    text.starts_with(|c: char| c.is_ascii_alphanumeric()) && !text.contains("..") && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-./@+".contains(&b))
}

fn packages(c: &Call, with: &str, fits: fn(&str) -> bool) -> Option<String> {
    let all = c.args.iter().all(|p| fits(p)).then(|| names(&c.args, "package", "packages"))??;
    let what = match c.args.len() {
        _ if c.args.iter().any(|p| name(p).is_none()) || c.args.len() > 3 => all,
        1 => format!("the package {all}"),
        _ => format!("the packages {all}"),
    };
    Some(format!("Install {what} with {with}"))
}

/// The script of a project by its name.
fn script(c: &Call, with: &str) -> Option<String> {
    let [script] = c.args[..] else { return None };
    let fine = script.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-.:".contains(&b));
    fine.then(|| name(script))?.map(|s| format!("Run the project's script \"{s}\" with {with}"))
}

fn file_with(c: &Call, with: &str) -> Option<String> {
    (!c.args.first()?.starts_with('-')).then_some(())?;
    Some(format!("Run the file {} with {with}", c.one()?))
}

fn push(c: &Call) -> Option<String> {
    let known = c.args.iter().all(|a| is_ref(a) && *a != "@");
    match (&c.args[..], known) {
        ([], _) => says("Push to the server"),
        ([to], true) => Some(format!("Push to {}", name(to)?)),
        ([to, what], true) => Some(format!("Push {} to {}", name(what)?, name(to)?)),
        _ => None,
    }
}

fn pull(c: &Call, what: &str) -> Option<String> {
    let known = c.args.iter().all(|a| is_ref(a));
    match (&c.args[..], known) {
        ([], _) => Some(format!("{what} from the server")),
        ([from], true) => Some(format!("{what} from {}", name(from)?)),
        ([from, branch], true) => Some(format!("{what} {} from {}", name(branch)?, name(from)?)),
        _ => None,
    }
}

fn stage(c: &Call) -> Option<String> {
    if c.has("-A --all") || c.args == ["."] {
        return says("Stage all changes").filter(|_| c.args.is_empty() || c.args == ["."]);
    }
    if c.has("-u --update") {
        return c.none().and_then(|()| says("Stage the changes of files that git knows"));
    }
    Some(format!("Stage {}", c.files()?))
}

fn commit(c: &Call) -> Option<String> {
    c.none()?;
    says(match (c.has("-a --all -am"), c.has("--amend")) {
        (false, false) => "Commit the staged changes",
        (true, false) => "Commit the changes of all files that git knows",
        (false, true) => "Change the last commit",
        (true, true) => return None,
    })
}

fn clone(c: &Call) -> Option<String> {
    let host = host_of(c.args.first()?)?;
    match c.args[..] {
        [_] => Some(format!("Clone a project from {host}")),
        [_, to] => Some(format!("Clone a project from {host} into {}", name(to)?)),
        _ => None,
    }
}

fn remove(c: &Call) -> Option<String> {
    let all = c.files()?;
    Some(if !c.has("-r -R --recursive") {
        format!("Delete {all}")
    } else if c.args.len() == 1 {
        format!("Delete {all} and everything in it")
    } else {
        format!("Delete {all} and everything in them")
    })
}

/// From some to one place.
fn between(c: &Call, what: &str) -> Option<String> {
    let [from @ .., to] = &c.args[..] else { return None };
    Some(format!("{what} {} to {}", names(from, "item", "items")?, name(to)?))
}

fn mode(c: &Call) -> Option<String> {
    let [mode, files @ ..] = &c.args[..] else { return None };
    let digits = mode.len() == 3 && mode.bytes().all(|b| (b'0'..=b'7').contains(&b));
    let letters = mode.find(['+', '-', '=']).is_some_and(|n| mode[..n].bytes().all(|b| b"ugoa".contains(&b)) && mode.len() > n + 1 && mode[n + 1..].bytes().all(|b| b"rwx".contains(&b)));
    (digits || letters).then_some(())?;
    let all = names(files, "item", "items")?;
    Some(format!("Change who may use {all}{}", if c.has("-R") { " and everything in it" } else { "" }))
}

fn download(c: &Call, into: &str) -> Option<String> {
    let [url] = c.args[..] else { return None };
    let host = host_of(url)?;
    let to = c.value(into).filter(|to| *to != "-");
    Some(match to {
        Some(to) => format!("Download from {host} into {}", name(to)?),
        None if c.has("-I --head") => format!("Ask {host} about a page"),
        None => format!("Download from {host}"),
    })
}

fn search(c: &Call, deep: bool) -> Option<String> {
    // The first is what is looked for, unless a flag has that.
    let files = if c.has("-e") { &c.args[..] } else { c.args.split_first()?.1 };
    match files {
        [] if deep || c.has("-r -R") => says("Search for text in this folder"),
        [] => None,
        files => Some(format!("Search for text in {}", names(files, "item", "items")?)),
    }
}

fn in_place(c: &Call, what: &str, none: &str) -> Option<String> {
    if c.args.is_empty() { says(none) } else { Some(format!("{what} {}", c.files()?)) }
}

fn container(c: &Call, what: &str) -> Option<String> {
    let [_, ..] = c.args[..] else { return None };
    let all = names(&c.args, "container", "containers")?;
    let more = c.args.len() > 3 || c.args.iter().any(|n| name(n).is_none());
    Some(if more { format!("{what} {all}") } else { format!("{what} the container{} {all}", if c.args.len() > 1 { "s" } else { "" }) })
}

// MARK: The rules

const fn rule(program: &'static str, then: &'static [&'static str], flags: &'static str, says: fn(&Call) -> Option<String>) -> Rule {
    Rule { program, then, flags, says }
}

const NPM_ADD: &str = "-D --save-dev -S --save -E --save-exact -P --save-prod -O --save-optional --no-audit --no-fund --silent -s --legacy-peer-deps --prefer-offline --ignore-scripts";
const CARGO: &str = "--release -r --all --workspace --all-targets --all-features --no-default-features --locked --offline --frozen -q --quiet -v --verbose --lib --bins --tests --examples --no-run --keep-going -p: --package: --features: -F: --test: --bin: --example: -j: --jobs: --target:";
const SWIFT: &str = "-c: --configuration: --package-path: --filter: --skip: -v --verbose -q --quiet --parallel --product: --target:";
const GO: &str = "-v -race -short -cover -run: -count: -timeout: -tags: -bench:";
const GREP: &str = "-r -R -n -i -l -L -c -v -w -x -E -F -P -H -h -o -s -q -a -I --color: --color -A: -B: -C: -m: -e: --include: --exclude: --exclude-dir:";
const RG: &str = "-n -i -S -s -l -c -v -w -x -F -o -N -u -uu -U -H --hidden --no-ignore --no-heading --line-number --ignore-case --smart-case --count --files-with-matches -g: --glob: -t: --type: -T: --type-not: -A: -B: -C: --context: -m: --max-count: -e: --color: --sort:";
const FIND: &str = "-name: -iname: -type: -maxdepth: -mindepth: -path: -ipath: -not -size: -mtime: -mmin: -newer: -empty -print -print0 -o -a -prune";
const LOG: &str = "--oneline -n: -# --max-count: --graph --all --stat -p --patch --decorate --since: --until: --author: --grep: --format: --pretty: --name-only --name-status --no-merges --reverse --follow --abbrev-commit";
const DIFF: &str = "--stat --cached --staged --name-only --name-status --numstat --shortstat --color --no-color --word-diff -w -b --no-ext-diff --minimal -U:";

const RULES: &[Rule] = &[
    // Look.
    rule("ls", &[], "-l -a -A -h -t -r -R -1 -d -S -F -G -p --color --color:", |c| in_place(c, "List files in", "List files")),
    rule("cat", &[], "-n -b -s -A -e -t -v", |c| Some(format!("Show {}", c.files()?))),
    rule("head", &[], "-n: -c: -# -q -v", |c| Some(format!("Show the start of {}", c.files()?))),
    rule("tail", &[], "-n: -c: -# -q -v", |c| Some(format!("Show the end of {}", c.files()?))),
    rule("wc", &[], "-l -w -c -m", |c| Some(format!("Count what is in {}", c.files()?))),
    rule("pwd", &[], "-P -L", |c| c.none().and_then(|()| says("Show which folder this is"))),
    rule("echo", &[], "-n -e", |_| says("Print text")),
    rule("grep|egrep|fgrep", &[], GREP, |c| search(c, false)),
    rule("rg", &[], RG, |c| search(c, true)),
    rule("find", &[], FIND, |c| in_place(c, "Find files in", "Find files").filter(|_| !c.args.contains(&"!"))),
    // git.
    rule("git", &["status"], "-s --short -b --branch --porcelain -v", |c| c.none().and_then(|()| says("Show what changed"))),
    rule("git", &["diff"], DIFF, |_| says("Show what changed")),
    rule("git", &["log"], LOG, |_| says("Show the project's history")),
    rule("git", &["show"], LOG, |c| if c.args.is_empty() { says("Show the last commit") } else { Some(format!("Show {} from the project's history", c.one()?)) }),
    rule("git", &["add"], "-A --all -u --update -v", stage),
    rule("git", &["commit"], "-m: -am: -a --all -q --quiet -v --amend --no-edit --allow-empty -s --signoff", commit),
    rule("git", &["push"], "-u --set-upstream -q --quiet -v --progress", push),
    rule("git", &["pull"], "--rebase --no-rebase --ff-only --no-edit -q --quiet -v", |c| pull(c, "Pull")),
    rule("git", &["fetch"], "--all --tags -t -q --quiet -v", |c| pull(c, "Fetch")),
    rule("git", &["switch"], "-q --quiet", |c| c.args.iter().all(|a| is_ref(a)).then(|| c.one())?.map(|b| format!("Switch to {b}"))),
    rule("git", &["switch"], "-c: --create: -q --quiet", |c| c.none().and_then(|()| branch(c, "-c", "--create"))),
    rule("git", &["checkout"], "-b: -q --quiet", |c| c.none().and_then(|()| branch(c, "-b", "-b"))),
    rule("git", &["checkout", "--"], "", |c| Some(format!("Discard changes in {}", c.files()?))),
    rule("git", &["checkout", "."], "", |c| c.none().and_then(|()| says("Discard all changes in this folder"))),
    rule("git", &["restore"], "-W --worktree -q --quiet", |c| Some(format!("Discard changes in {}", c.files()?))),
    rule("git", &["restore"], "-S --staged -q --quiet", |c| Some(format!("Unstage {}", c.files()?))),
    rule("git", &["reset"], "-q --quiet", |c| c.none().and_then(|()| says("Unstage all changes"))),
    rule("git", &["reset", "--hard"], "-q --quiet", |c| reset(c, "and discard all changes")),
    rule("git", &["reset", "--soft"], "-q --quiet", |c| reset(c, "and keep all changes")),
    rule("git", &["stash"], "", |c| c.none().and_then(|()| says("Put the changes aside"))),
    rule("git", &["stash", "push"], "-u --include-untracked -m: -q --quiet", |c| c.none().and_then(|()| says("Put the changes aside"))),
    rule("git", &["stash", "pop"], "-q --quiet", |c| c.none().and_then(|()| says("Bring back the changes that were put aside"))),
    rule("git", &["stash", "list"], "", |c| c.none().and_then(|()| says("List the changes that were put aside"))),
    rule("git", &["merge"], "--no-ff --ff-only --no-edit -m: -q --quiet", |c| c.args.iter().all(|a| is_ref(a)).then(|| c.one())?.map(|b| format!("Merge {b}"))),
    rule("git", &["merge", "--abort"], "", |c| c.none().and_then(|()| says("Stop the merge"))),
    rule("git", &["rebase"], "-q --quiet", |c| c.args.iter().all(|a| is_ref(a)).then(|| c.one())?.map(|b| format!("Rebase onto {b}"))),
    rule("git", &["rebase", "--abort"], "", |c| c.none().and_then(|()| says("Stop the rebase"))),
    rule("git", &["clone"], "--depth: -b: --branch: --single-branch -q --quiet", clone),
    rule("git", &["clean"], "-f --force -d -x -q --quiet", |c| (c.none().is_some() && c.has("-f --force")).then(|| "Delete the files that git does not know".into())),
    rule("git", &["branch"], "-a -r -v -vv --all --list --show-current", |c| c.none().and_then(|()| says("List the branches"))),
    rule("git", &["branch"], "", |c| c.args.iter().all(|a| is_ref(a)).then(|| c.one())?.map(|b| format!("Create the branch {b}"))),
    rule("git", &["branch", "-d|-D|--delete"], "", |c| c.args.iter().all(|a| is_ref(a)).then(|| c.one())?.map(|b| format!("Delete the branch {b}"))),
    // Install.
    rule("npm", &["install|i|add"], NPM_ADD, |c| project_or(c, "npm", is_package)),
    rule("npm", &["ci"], "--no-audit --no-fund --silent -s --ignore-scripts --prefer-offline", |c| c.none().and_then(|()| project_or(c, "npm", is_package))),
    rule("npm", &["install|i|add"], "-g --global --no-audit --no-fund --silent -s", |c| everywhere(c, "npm")),
    rule("pnpm", &["install|i"], "--frozen-lockfile --silent -s --offline --prefer-offline", |c| c.none().and_then(|()| project_or(c, "pnpm", is_package))),
    rule("pnpm", &["add"], "-D --save-dev -E --save-exact -P --save-prod", |c| packages(c, "pnpm", is_package)),
    rule("yarn", &[], "--frozen-lockfile --immutable --silent", |c| c.none().and_then(|()| project_or(c, "Yarn", is_package))),
    rule("yarn", &["install"], "--frozen-lockfile --immutable --silent", |c| c.none().and_then(|()| project_or(c, "Yarn", is_package))),
    rule("yarn", &["add"], "-D --dev -E --exact", |c| packages(c, "Yarn", is_package)),
    rule("bun", &["install|i"], "--frozen-lockfile --silent", |c| c.none().and_then(|()| project_or(c, "Bun", is_package))),
    rule("bun", &["add"], "-d --dev -E --exact", |c| packages(c, "Bun", is_package)),
    rule("pip|pip3", &["install"], "-U --upgrade -q --quiet --user --no-cache-dir", |c| packages(c, "pip", is_package)),
    rule("pip|pip3", &["install"], "-r: --requirement: -q --quiet --no-cache-dir", |c| {
        c.none()?;
        Some(format!("Install the packages that {} lists with pip", name(c.value("-r").or_else(|| c.value("--requirement"))?)?))
    }),
    rule("uv", &["add"], "--dev -q --quiet", |c| packages(c, "uv", is_package)),
    rule("uv", &["pip", "install"], "-U --upgrade -q --quiet", |c| packages(c, "uv", is_package)),
    rule("uv", &["sync"], "--frozen --locked --dev --all-extras -q --quiet", |c| c.none().and_then(|()| project_or(c, "uv", is_package))),
    rule("cargo", &["add"], "--dev --build -F: --features: --no-default-features -p: --package: -q --quiet", |c| packages(c, "Cargo", is_package)),
    rule("cargo", &["install"], "--locked --force -f -F: --features: -q --quiet", |c| packages(c, "Cargo", is_package)),
    rule("brew", &["install"], "--cask --formula -q --quiet", |c| packages(c, "Homebrew", is_long_package)),
    rule("go", &["install|get"], "-u -v", |c| packages(c, "Go", is_long_package)),
    // The project's scripts.
    rule("npm", &["run|run-script"], "--silent -s", |c| script(c, "npm")),
    rule("npm", &["test|t"], "--silent -s", |c| c.none().and_then(|()| says("Run the project's script \"test\" with npm"))),
    rule("npm", &["start"], "--silent -s", |c| c.none().and_then(|()| says("Run the project's script \"start\" with npm"))),
    rule("pnpm", &["run"], "--silent -s", |c| script(c, "pnpm")),
    rule("pnpm", &["test|t"], "", |c| c.none().and_then(|()| says("Run the project's script \"test\" with pnpm"))),
    rule("yarn", &["run"], "--silent -s", |c| script(c, "Yarn")),
    rule("yarn", &["test"], "", |c| c.none().and_then(|()| says("Run the project's script \"test\" with Yarn"))),
    rule("bun", &["run"], "--silent", |c| script(c, "Bun")),
    rule("make", &[], "-j -j# -s -k -B", |c| if c.args.is_empty() { says("Run the project's first step with make") } else { step(c) }),
    // Build and test.
    rule("cargo", &["build|b"], CARGO, |c| c.none().and_then(|()| says("Build the project with Cargo"))),
    rule("cargo", &["check|c|clippy"], CARGO, |c| c.none().and_then(|()| says("Check the project with Cargo"))),
    rule("cargo", &["test|t"], CARGO, |c| (c.args.len() < 2).then(|| "Run the project's tests with Cargo".into())),
    rule("cargo", &["run|r"], CARGO, |c| c.none().and_then(|()| says("Build and run the project with Cargo"))),
    rule("cargo", &["fmt"], "--all --check", |c| c.none().and_then(|()| says(if c.has("--check") { "Check the form of the project's code with Cargo" } else { "Put the project's code in form with Cargo" }))),
    rule("swift", &["build"], SWIFT, |c| c.none().and_then(|()| says("Build the project with Swift"))),
    rule("swift", &["test"], SWIFT, |c| c.none().and_then(|()| says("Run the project's tests with Swift"))),
    rule("go", &["build"], GO, |c| local(c).and_then(|()| says("Build the project with Go"))),
    rule("go", &["test"], GO, |c| local(c).and_then(|()| says("Run the project's tests with Go"))),
    rule("go", &["vet"], GO, |c| local(c).and_then(|()| says("Check the project with Go"))),
    rule("bun", &["test"], "", |c| c.none().and_then(|()| says("Run the project's tests with Bun"))),
    rule("pytest", &[], "-v -vv -q -x -s -l -k: -m: --tb: --maxfail: --lf --ff --durations:", |c| {
        let here = c.args.iter().all(|a| !a.starts_with(['/', '~']) && !a.contains(".."));
        here.then(|| "Run the project's tests with pytest".into())
    }),
    rule("xcodebuild", &[], XCODE, |c| match c.args[..] {
        [] | ["build"] => says("Build the project with Xcode"),
        ["test"] => says("Run the project's tests with Xcode"),
        ["clean"] => says("Remove what Xcode built of the project"),
        ["clean", "build"] => says("Build the project anew with Xcode"),
        _ => None,
    }),
    // Run a file.
    rule("python|python3", &[], "-u -B", |c| file_with(c, "Python")),
    rule("node", &[], "", |c| file_with(c, "Node")),
    rule("ruby", &[], "", |c| file_with(c, "Ruby")),
    rule("bash", &[], "", |c| file_with(c, "bash")),
    rule("sh", &[], "", |c| file_with(c, "sh")),
    rule("zsh", &[], "", |c| file_with(c, "zsh")),
    // Files.
    rule("rm", &[], "-r -R -f -v -d -i --recursive --force --verbose", remove),
    rule("mv", &[], "-f -n -v -i", |c| between(c, "Move")),
    rule("cp", &[], "-r -R -a -p -f -n -v -i --recursive", |c| between(c, "Copy")),
    rule("mkdir", &[], "-p -v --parents", |c| Some(format!("Create the folder{} {}", if c.args.len() > 1 { "s" } else { "" }, c.files()?))),
    rule("touch", &[], "", |c| Some(format!("Create {}, or mark it as changed now", c.one()?))),
    rule("chmod", &[], "-R -v", mode),
    // Network.
    rule("curl", &[], "-s -S -f -L -I -o: -O --silent --show-error --fail --location --head --output: --compressed", |c| {
        (!c.has("-O") || !c.has("-o --output")).then_some(())?;
        if c.has("-O") { download(c, "").map(|d| format!("{d} into this folder")) } else { download(c, if c.has("-o") { "-o" } else { "--output" }) }
    }),
    rule("wget", &[], "-q -O: --quiet", |c| if c.has("-O") { download(c, "-O") } else { download(c, "").map(|d| format!("{d} into this folder")) }),
    // Containers.
    rule("docker", &["ps"], "-a -q --all --quiet", |c| c.none().and_then(|()| says("List the containers"))),
    rule("docker", &["images"], "-a -q --all --quiet", |c| c.none().and_then(|()| says("List the container images"))),
    rule("docker", &["logs"], "--tail: -n: --since: -t --timestamps", |c| (c.args.len() == 1).then(|| container(c, "Show what is logged by"))?),
    rule("docker", &["build"], "-t: --tag: -f: --file: --no-cache --pull -q --quiet", |c| Some(format!("Build a container image from {}", c.one()?))),
    rule("docker", &["stop"], "-t: --time:", |c| container(c, "Stop")),
    rule("docker", &["rm"], "-f --force", |c| container(c, "Delete")),
    rule("docker", &["compose", "up"], "-d --detach --build", |c| c.none().and_then(|()| says("Start the project's containers"))),
    rule("docker", &["compose", "down"], "", |c| c.none().and_then(|()| says("Stop and delete the project's containers"))),
    rule("docker-compose", &["up"], "-d --detach --build", |c| c.none().and_then(|()| says("Start the project's containers"))),
    rule("docker-compose", &["down"], "", |c| c.none().and_then(|()| says("Stop and delete the project's containers"))),
];

const XCODE: &str = "-project: -workspace: -scheme: -configuration: -destination: -derivedDataPath: -sdk: -quiet";

fn branch(c: &Call, short: &str, long: &str) -> Option<String> {
    let new = c.value(short).or_else(|| c.value(long)).filter(|b| is_ref(b))?;
    Some(format!("Create the branch {} and switch to it", name(new)?))
}

fn reset(c: &Call, how: &str) -> Option<String> {
    match c.args[..] {
        [] | ["HEAD"] if how.contains("discard") => says("Discard all changes"),
        [to] if is_ref(to) => Some(format!("Go back to {} {how}", name(to)?)),
        _ => None,
    }
}

fn step(c: &Call) -> Option<String> {
    let [step] = c.args[..] else { return None };
    // A number belongs to `-j`.
    let fine = step.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-./".contains(&b)) && !step.bytes().all(|b| b.is_ascii_digit());
    fine.then(|| name(step))?.map(|s| format!("Run the project's step \"{s}\" with make"))
}

/// The packages of the project itself.
fn local(c: &Call) -> Option<()> {
    c.args.iter().all(|a| a.starts_with('.')).then_some(())
}

fn project_or(c: &Call, with: &str, fits: fn(&str) -> bool) -> Option<String> {
    if c.args.is_empty() { Some(format!("Install the project's packages with {with}")) } else { packages(c, with, fits) }
}

fn everywhere(c: &Call, with: &str) -> Option<String> {
    (c.has("-g --global") && !c.args.is_empty()).then(|| packages(c, with, is_package))?.map(|p| format!("{p}, for every project"))
}

// MARK: From a command to its line

/// The line of commands that give each other what they print. `before`: what ran before them.
pub(super) fn pipe(parts: &[Part], before: Option<&Part>) -> Option<String> {
    let (first, more) = parts.split_first()?;
    let words = program(first)?;
    if let ([Part { words: shell, files, .. }], ["curl" | "wget"]) = (more, &words[..1]) {
        // The one thing whose danger is what comes, not what is said.
        let shell: Vec<&str> = shell.iter().map(|w| w.text.as_str()).collect();
        if let (["sh" | "bash" | "zsh"], true, true) = (&shell[..], files.is_empty(), first.files.is_empty()) {
            let from = call(first)?;
            return from.strip_prefix("Download from ").filter(|host| !host.contains(' ')).map(|host| format!("Download a script from {host} and run it"));
        }
    }
    let commits = |p: &Part| program(p).is_some_and(|w| w.starts_with(&["git", "commit"]));
    let stages = |p: &Part| program(p).is_some_and(|w| w.starts_with(&["git", "add"]));
    let mut text = call(first)?;
    if before.is_some_and(stages) && commits(first) && text == "Commit the staged changes" {
        text = "Commit them".into();
    }
    if !more.is_empty() {
        more.iter().all(filters).then_some(())?;
        text.push_str(", and filter the output");
    }
    // What the first ones wrote to a file did not go on to the next.
    let (last, others) = parts.split_last()?;
    others.iter().all(|p| p.files.iter().all(|(way, _)| *way == Way::From)).then_some(())?;
    for (way, file) in &last.files {
        let file = (!file.varies && !file.lines).then(|| name(&file.text))??;
        match way {
            Way::Over => text.push_str(&format!(", and write the output to {file}")),
            Way::Append => text.push_str(&format!(", and add the output to {file}")),
            Way::From => return None,
        }
    }
    (last.files.len() < 2 && (parts.len() == 1 || first.files.is_empty())).then_some(text)
}

/// Whether this only leaves out or orders what it is given.
fn filters(part: &Part) -> bool {
    const FILTERS: [(&str, &str, usize); 5] = [("head", "-n: -c: -#", 0), ("tail", "-n: -c: -#", 0), ("wc", "-l -w -c -m", 0), ("sort", "-r -n -u -h -k: -t: -f", 0), ("grep", "-n -i -c -v -w -x -E -F -P -o -A: -B: -C: -m: --color: --color", 1)];
    let Some(words) = program(part) else { return false };
    FILTERS.iter().find(|(program, ..)| *program == words[0]).is_some_and(|(_, flags, args)| flagged(&words[1..], flags).is_some_and(|c| c.args.len() == *args))
}

/// The words of a command from its program on, past the settings that change nothing. None: one of
/// them isn't what the program would get.
fn program(part: &Part) -> Option<Vec<&str>> {
    let set = |w: &Word| !w.quoted && w.text.split_once('=').is_some_and(|(name, _)| super::SETTINGS.contains(&name));
    let words: Vec<&Word> = part.words.iter().skip_while(|w| set(w)).collect();
    // A name with a path or from elsewhere has no rule, and neither has one that looks like another.
    let known = words.first().is_some_and(|w| !w.varies && w.text.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'));
    known.then(|| words.iter().map(|w| w.text.as_str()).collect())
}

/// What one command does, by the first rule that fits.
fn call(part: &Part) -> Option<String> {
    let all = program(part)?;
    let skipped = part.words.len() - all.len();
    let words = &part.words[skipped..];
    let git = all.starts_with(&["git", "commit"]);
    // Text of several lines is a message or nothing that is known.
    if !git && words.iter().any(|w| w.lines) {
        return None;
    }
    RULES.iter().filter(|r| one_of(r.program, all[0])).find_map(|rule| {
        let then = all.get(1..=rule.then.len())?;
        then.iter().zip(rule.then).all(|(word, any)| one_of(any, word)).then_some(())?;
        let from = 1 + rule.then.len();
        let call = flagged(&all[from..], rule.flags)?;
        // A variable may stand where nothing is said of it: in a message, or in text that is printed.
        (git || all[0] == "echo" || !words.iter().any(|w| w.varies)).then_some(())?;
        (rule.says)(&call)
    })
}

fn one_of(any: &str, word: &str) -> bool {
    any.split('|').any(|a| a == word)
}

/// The arguments and flags among `words`. None: a flag isn't in `known`.
fn flagged<'a>(words: &[&'a str], known: &'static str) -> Option<Call<'a>> {
    let mut call = Call { args: vec![], flags: vec![] };
    let find = |flag: &str| known.split(' ').find(|k| *k == flag);
    let takes = |flag: &str| known.split(' ').find(|k| k.strip_suffix(':') == Some(flag)).map(|k| &k[..k.len() - 1]);
    let mut left = words.iter();
    while let Some(word) = left.next() {
        if *word == "--" {
            call.args.extend(left);
            // What comes after it is an argument, also where it looks like a flag.
            break;
        }
        if !word.starts_with('-') || *word == "-" {
            // A program may take a flag after its first argument for something else.
            call.args.push(word);
        } else if let Some(flag) = find(word) {
            call.flags.push((flag, ""));
        } else if let Some(flag) = takes(word) {
            call.flags.push((flag, left.next()?));
        } else if let Some((flag, value)) = word.split_once('=').filter(|_| word.starts_with("--")) {
            call.flags.push((takes(flag)?, value));
        } else if known.split(' ').filter_map(|k| k.strip_suffix('#')).any(|k| word.strip_prefix(k).is_some_and(|n| n.bytes().all(|b| b.is_ascii_digit()))) {
            // How many: a line doesn't say.
        } else if word.starts_with("--") {
            return None;
        } else {
            // Several letters in one: the last may take a value, in the same word or the next.
            let letters = &word[1..];
            for (n, letter) in letters.char_indices() {
                let flag = format!("-{letter}");
                if let Some(flag) = find(&flag) {
                    call.flags.push((flag, ""));
                } else {
                    let (flag, rest) = (takes(&flag)?, &letters[n + letter.len_utf8()..]);
                    call.flags.push((flag, if rest.is_empty() { left.next()? } else { rest }));
                    break;
                }
            }
        }
    }
    (!call.args.contains(&"-") && !call.args.contains(&"")).then_some(call)
}

// MARK: What to see before it is allowed

/// These run what follows them.
const BEFORE: [&str; 11] = ["env", "command", "builtin", "exec", "nohup", "time", "nice", "timeout", "stdbuf", "setsid", "xargs"];
/// Words of the shell's own language, after which a program may stand.
const WORDS: [&str; 18] = ["if", "then", "elif", "else", "fi", "for", "while", "until", "do", "done", "case", "esac", "select", "function", "in", "!", "[[", "coproc"];
const ADMINS: [&str; 5] = ["sudo", "doas", "su", "runas", "pkexec"];
const SHELLS: [&str; 7] = ["sh", "bash", "zsh", "dash", "ksh", "fish", "ash"];
const DELETES: [&str; 6] = ["rm", "rmdir", "unlink", "shred", "srm", "trash"];
const LOADS: [&str; 2] = ["curl", "wget"];

pub(super) struct Look<'a, 'b> {
    pub found: &'a mut Found<'b>,
    /// Where the commands run, if that is known.
    pub folder: Option<&'a str>,
    pub clear: bool,
    /// The files that something was downloaded into.
    pub loaded: Vec<String>,
    /// What is told only where no line says it.
    pub notes: Vec<(&'static str, &'static str)>,
}

/// Whether what it is given or named runs as a program.
fn runs_code(program: &str) -> bool {
    SHELLS.contains(&program) || ["eval", "source", ".", "node", "ruby", "perl", "php", "deno", "bun", "osascript"].contains(&program) || program.starts_with("python")
}

impl Look<'_, '_> {
    /// `within`: the programs of commands that stand within a word.
    pub fn over(&mut self, parts: &[Part], within: &[String]) {
        let base = |w: &str| w.rsplit('/').next().unwrap_or("").to_string();
        let mut loads = within.iter().any(|w| LOADS.contains(&base(w).as_str()));
        if within.iter().any(|w| ADMINS.contains(&base(w).as_str())) {
            self.admin();
        }
        let inner = loads;
        for (n, part) in parts.iter().enumerate() {
            let program = self.part(part);
            loads |= LOADS.contains(&program.as_str());
            if runs_code(&program) && (inner || (loads && n > 0 && parts[n - 1].after == After::Pipe)) {
                self.internet();
            }
            if part.after != After::Pipe {
                loads = inner;
            }
        }
    }

    fn admin(&mut self) {
        self.found.note("admin", "Runs as administrator".into(), true);
    }

    fn internet(&mut self) {
        self.found.note("internet_code", "Runs something from the internet".into(), true);
    }

    /// The name of the program that a command runs in the end.
    fn part(&mut self, part: &Part) -> String {
        for (way, file) in &part.files {
            if *way != Way::From && !file.varies {
                self.found.changes(&file.text, self.folder);
            }
        }
        let message = part.words.first().is_some_and(|w| w.text == "git") && part.words.get(1).is_some_and(|w| w.text == "commit");
        self.clear &= message || !part.words.iter().any(|w| w.lines);
        let mut words = &part.words[..];
        while let Some((word, rest)) = words.split_first() {
            let program = word.text.rsplit('/').next().unwrap_or("");
            // Nobody can say what a variable runs, nor whose letters these are.
            self.clear &= !word.varies && word.text.is_ascii();
            let assigns = !word.quoted && word.text.split_once('=').is_some_and(|(n, _)| !n.is_empty() && n.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'));
            if ADMINS.contains(&program) {
                self.admin();
            } else if WORDS.contains(&program) {
                self.clear = false;
            } else if BEFORE.contains(&program) {
                self.clear &= program != "xargs";
            } else if !assigns {
                self.program(program, word, rest);
                return program.into();
            }
            words = rest;
            // Flags of those, and what `-u` and the like take.
            while let Some((flag, rest)) = words.split_first().filter(|_| !assigns) {
                if flag.text.starts_with('-') {
                    let takes = ["-u", "-g", "-n", "-s", "-k", "-I", "-L", "-P"].contains(&flag.text.as_str()) && !(program == "sudo" && flag.text != "-u" && flag.text != "-g");
                    words = if takes { rest.get(1..).unwrap_or(rest) } else { rest };
                } else if program == "timeout" && flag.text.starts_with(|c: char| c.is_ascii_digit()) {
                    words = rest;
                } else {
                    break;
                }
            }
        }
        String::new()
    }

    fn program(&mut self, program: &str, word: &Word, rest: &[Word]) {
        let words: Vec<&str> = rest.iter().map(|w| w.text.as_str()).collect();
        let after = words.iter().position(|w| *w == "--").unwrap_or(words.len());
        let args = || rest.iter().enumerate().filter(move |(n, w)| *n > after || (*n < after && !w.text.starts_with('-'))).map(|(_, w)| w);
        let first = words.iter().find(|w| !w.starts_with('-')).copied().unwrap_or("");
        let cluster = |letter: char| words[..after].iter().any(|w| w.starts_with('-') && !w.starts_with("--") && w.contains(letter));
        let is = |any: &[&str]| words.iter().any(|w| any.contains(w));

        // Its own command in a word, which nobody read.
        if program == "eval" || (SHELLS.contains(&program) && cluster('c')) {
            self.clear = false;
        }
        if (runs_code(program) && args().any(|a| self.loaded.contains(&a.text))) || self.loaded.iter().any(|l| word.text.strip_prefix("./").unwrap_or(&word.text) == l) {
            self.internet();
        }
        if LOADS.contains(&program) {
            self.loads(program, rest, &words);
        }

        // Deletes.
        if DELETES.contains(&program) {
            self.deletes(args());
        } else if program == "find" && is(&["-delete"]) {
            self.deletes(rest.iter().take_while(|w| !w.text.starts_with('-')).filter(|w| w.varies || w.text.trim_end_matches('/') != "."));
        } else if program == "git" && first == "clean" && !cluster('n') && !is(&["--dry-run"]) {
            self.deletes([].iter());
        }

        // The rest is for the person to know.
        match program {
            "git" if first == "push" => {
                self.notes.push(("sends", "Sends data out"));
                let forces = words.iter().any(|w| ["--force", "--force-with-lease", "--force-if-includes", "--mirror", "--delete", "--prune"].contains(&w.split('=').next().unwrap_or("")));
                if forces || cluster('f') || cluster('d') || args().any(|a| a.text.starts_with(['+', ':'])) {
                    self.found.note("rewrites", "Replaces history on the server".into(), true);
                }
            }
            "npm" | "pnpm" | "yarn" | "bun" | "cargo" if first == "publish" => self.notes.push(("sends", "Sends data out")),
            "scp" | "sftp" => self.notes.push(("sends", "Sends data out")),
            "rsync" if args().any(|a| a.text.contains(':')) => self.notes.push(("sends", "Sends data out")),
            "npm" | "pnpm" | "yarn" | "bun" | "pip" | "pip3" | "uv" | "cargo" | "brew" | "go" | "gem" | "apt" | "apt-get" | "dnf" | "yum" | "snap" | "apk" | "port" => {
                if ["install", "i", "add", "ci", "get", "sync"].contains(&first) || is(&["install"]) {
                    self.notes.push(("installs", "Installs software"));
                }
            }
            "pacman" if cluster('S') => self.notes.push(("installs", "Installs software")),
            "cp" | "install" | "ln" => {
                if let Some(to) = args().last().filter(|w| !w.varies) {
                    self.found.changes(&to.text, self.folder);
                }
            }
            "mv" | "mkdir" | "touch" | "tee" => args().filter(|w| !w.varies).for_each(|w| self.found.changes(&w.text, self.folder)),
            "chmod" | "chown" => args().skip(1).filter(|w| !w.varies).for_each(|w| self.found.changes(&w.text, self.folder)),
            "git" if first == "clone" => {
                if let Some(to) = args().nth(2).filter(|w| !w.varies) {
                    self.found.changes(&to.text, self.folder);
                }
            }
            _ => {}
        }
    }

    fn deletes<'w>(&mut self, targets: impl Iterator<Item = &'w Word>) {
        self.notes.push(("deletes", "Deletes files"));
        for target in targets {
            if target.varies {
                self.clear = false;
            } else {
                self.found.deletes(&target.text, self.folder);
            }
        }
    }

    fn loads(&mut self, program: &str, rest: &[Word], words: &[&str]) {
        let mut into: Option<&Word> = None;
        let mut own_name = program == "wget";
        let mut sends = false;
        for (n, w) in words.iter().enumerate() {
            let next = words.get(n + 1).copied().unwrap_or("");
            let long = w.split('=').next().unwrap_or("");
            if program == "curl" {
                let short = if w.starts_with("--") { None } else { w.strip_prefix('-') };
                sends |= long.starts_with("--data") || ["--form", "--form-string", "--json", "--upload-file"].contains(&long) || short.is_some_and(|s| s.starts_with(['d', 'F', 'T']));
                let method = match (short, long) {
                    (Some("X"), _) => next,
                    (Some(s), _) if s.starts_with('X') => &s[1..],
                    (_, "--request") => w.split_once('=').map_or(next, |(_, v)| v),
                    _ => "GET",
                };
                sends |= !["GET", "HEAD"].contains(&method);
                own_name |= *w == "--remote-name" || short.is_some_and(|s| s.contains('O'));
                if *w == "--output" || short.is_some_and(|s| s.ends_with('o')) {
                    into = rest.get(n + 1);
                }
            } else {
                sends |= long.starts_with("--post") || long.starts_with("--body");
                if *w == "--output-document" || (w.starts_with('-') && !w.starts_with("--") && w.ends_with('O')) {
                    (into, own_name) = (rest.get(n + 1), false);
                }
            }
        }
        if sends {
            self.notes.push(("sends", "Sends data out"));
        }
        if let Some(to) = into.filter(|to| !to.varies && to.text != "-") {
            self.found.changes(&to.text, self.folder);
            self.loaded.push(to.text.strip_prefix("./").unwrap_or(&to.text).into());
        }
        if own_name {
            let urls = words.iter().filter(|w| !w.starts_with('-') && w.contains('/'));
            self.loaded.extend(urls.filter_map(|u| u.split(['?', '#']).next()?.rsplit('/').next().filter(|n| !n.is_empty()).map(String::from)));
        }
    }
}
