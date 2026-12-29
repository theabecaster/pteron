//! The commands Beacon has a line for. A rule names a program, what follows it, and every flag it
//! knows: one that isn't there, or a shape that doesn't fit, and the rule doesn't apply. So a line is
//! never about a command that does more than it says.
//!
//! `Look` is the other half: it goes over the programs of any command, known or not, for what a
//! person should see before they allow it.

use super::{host_of, name, names, resolved, After, Found, Part, Way, Word};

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

    /// What the one of these flags takes. Of two a line would tell only one.
    fn given(&self, any: &str) -> Option<&str> {
        let mut all = self.flags.iter().filter(|(f, _)| any.split(' ').any(|a| a == *f));
        all.next().filter(|_| all.next().is_none()).map(|(_, v)| *v)
    }

    /// Whether what this flag takes, if it is there, is in this folder.
    fn is_here(&self, flag: &str) -> bool {
        self.flags.iter().filter(|(f, _)| *f == flag).all(|(_, v)| !v.starts_with(['/', '~']) && !v.contains(".."))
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
    let all = c.has("-A --all");
    if c.has("-u --update") {
        return c.none().filter(|()| !all).and_then(|()| says("Stage the changes of files that git knows"));
    }
    if all || c.args == ["."] {
        return says("Stage all changes").filter(|_| c.args.is_empty() || c.args == ["."]);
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
    Some(format!("Change who may use {all}{}", match (c.has("-R"), files.len()) {
        (false, _) => "",
        (true, 1) => " and everything in it",
        (true, _) => " and everything in them",
    }))
}

fn download(c: &Call, into: &str) -> Option<String> {
    let [url] = c.args[..] else { return None };
    let host = host_of(url)?;
    let to = if c.has(into) { Some(c.given(into)?).filter(|to| *to != "-") } else { None };
    Some(match to {
        // Only what is said about it is written there.
        Some(_) if c.has("-I --head") => return None,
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
const CARGO: &str = "--release -r --all --workspace --all-targets --all-features --no-default-features --locked --offline --frozen -q --quiet -v --verbose --lib --bins --tests --examples --keep-going -p: --package: --features: -F: --test: --bin: --example: -j: --jobs: --target:";
const CARGO_TEST: &str = "--no-run --release -r --all --workspace --all-targets --all-features --no-default-features --locked --offline --frozen -q --quiet -v --verbose --lib --bins --tests --examples -p: --package: --features: -F: --test: --bin: --example: -j: --jobs: --target:";
const SWIFT: &str = "-c: --configuration: --package-path: --filter: --skip: -v --verbose -q --quiet --parallel --product: --target:";
const GO: &str = "-v -race -short -cover -run: -count: -timeout: -tags:";
const GREP: &str = "-r -R -n -i -l -L -c -v -w -x -E -F -P -H -h -o -s -q -a -I --color: --color -A: -B: -C: -m: -e: --include: --exclude: --exclude-dir:";
const RG: &str = "-n -i -S -s -l -c -v -w -x -F -o -N -u -uu -U -H --hidden --no-ignore --no-heading --line-number --ignore-case --smart-case --count --files-with-matches -g: --glob: -t: --type: -T: --type-not: -A: -B: -C: --context: -m: --max-count: -e: --color: --sort:";
const FIND: &str = "-name: -iname: -type: -maxdepth: -mindepth: -path: -ipath: -not -size: -mtime: -mmin: -newer: -empty -print -print0 -o -a -prune";
const LOG: &str = "--oneline -n: -# --max-count: --graph --all --stat -p --patch --decorate --since: --until: --author: --grep: --format: --pretty: --name-only --name-status --no-merges --reverse --follow --abbrev-commit";
const SHOW: &str = "--oneline --stat -p --patch --decorate --format: --pretty: --name-only --name-status --abbrev-commit";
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
    rule("git", &["show"], SHOW, |c| if c.args.is_empty() { says("Show the last commit") } else { Some(format!("Show {} from the project's history", c.one()?)) }),
    rule("git", &["add"], "-A --all -u --update -v", stage),
    rule("git", &["commit"], "-m: -am: -a --all -q --quiet -v --amend --no-edit -s --signoff", commit),
    rule("git", &["push"], "-u --set-upstream -q --quiet -v --progress", push),
    rule("git", &["pull"], "--rebase --no-rebase --ff-only --no-edit -q --quiet -v", |c| pull(c, "Pull")),
    rule("git", &["fetch"], "--all --tags -t -q --quiet -v", |c| pull(c, "Fetch")),
    rule("git", &["switch"], "-q --quiet", |c| c.args.iter().all(|a| is_ref(a)).then(|| c.one())?.map(|b| format!("Switch to {b}"))),
    rule("git", &["switch"], "-c: --create: -q --quiet", |c| c.none().and_then(|()| branch(c, "-c --create"))),
    rule("git", &["checkout"], "-b: -q --quiet", |c| c.none().and_then(|()| branch(c, "-b"))),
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
    rule("git", &["clean"], "-f --force -d -x -q --quiet", |c| {
        (c.none().is_some() && c.has("-f --force")).then(|| if c.has("-x") { "Delete the files that git does not know or that it ignores" } else { "Delete the files that git does not know" }.into())
    }),
    rule("git", &["branch"], "-a -r -v -vv --all --list", |c| c.none().and_then(|()| says("List the branches"))),
    rule("git", &["branch", "--show-current"], "", |c| c.none().and_then(|()| says("Show which branch this is"))),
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
        Some(format!("Install the packages that {} lists with pip", name(c.given("-r --requirement")?)?))
    }),
    rule("uv", &["add"], "--dev -q --quiet", |c| packages(c, "uv", is_package)),
    rule("uv", &["pip", "install"], "-U --upgrade -q --quiet", |c| packages(c, "uv", is_package)),
    rule("uv", &["sync"], "--frozen --locked --dev --all-extras -q --quiet", |c| c.none().and_then(|()| project_or(c, "uv", is_package))),
    rule("cargo", &["add"], "--dev --build -F: --features: --no-default-features -p: --package: -q --quiet", |c| packages(c, "Cargo", is_package)),
    rule("cargo", &["install"], "--locked --force -f -F: --features: -q --quiet", |c| packages(c, "Cargo", is_package)),
    rule("brew", &["install"], "--cask --formula -q --quiet", |c| packages(c, "Homebrew", is_long_package)),
    rule("go", &["install|get"], "-u -v", |c| {
        // Which takes it out of the project.
        (!c.args.iter().any(|p| p.ends_with("@none"))).then(|| packages(c, "Go", is_long_package))?
    }),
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
    rule("cargo", &["test|t"], CARGO_TEST, |c| (c.args.len() < 2).then(|| if c.has("--no-run") { "Build the project's tests with Cargo" } else { "Run the project's tests with Cargo" }.into())),
    rule("cargo", &["run|r"], CARGO, |c| c.none().and_then(|()| says("Build and run the project with Cargo"))),
    rule("cargo", &["fmt"], "--all --check", |c| c.none().and_then(|()| says(if c.has("--check") { "Check the form of the project's code with Cargo" } else { "Put the project's code in form with Cargo" }))),
    rule("swift", &["build"], SWIFT, |c| c.none().filter(|()| c.is_here("--package-path")).and_then(|()| says("Build the project with Swift"))),
    rule("swift", &["test"], SWIFT, |c| c.none().filter(|()| c.is_here("--package-path")).and_then(|()| says("Run the project's tests with Swift"))),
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
    }
    .filter(|_| c.is_here("-project") && c.is_here("-workspace"))),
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
        if c.has("-O") { download(c, "").filter(|_| !c.has("-I --head")).map(|d| format!("{d} into this folder")) } else { download(c, "-o --output") }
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

fn branch(c: &Call, flags: &str) -> Option<String> {
    let new = c.given(flags).filter(|b| is_ref(b))?;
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

/// A program that runs what follows it, with the flags it may have before that.
struct Runs {
    name: &'static str,
    /// The flags that take the next word, and those that take none.
    takes: &'static str,
    alone: &'static str,
}

const fn runs(name: &'static str, takes: &'static str, alone: &'static str) -> Runs {
    Runs { name, takes, alone }
}

const BEFORE: [Runs; 17] = [
    runs("env", "-u -C -S -P --unset --chdir --split-string", "-i -0 -v --ignore-environment --null --debug"),
    runs("command", "", "-p -v -V"),
    runs("builtin", "", ""),
    runs("exec", "-a", "-c -l"),
    runs("nohup", "", ""),
    runs("time", "-o -f --output --format", "-p -l -v -a -h -q --portability --verbose --append --quiet"),
    runs("nice", "-n --adjustment", "-0 -1 -2 -3 -4 -5 -6 -7 -8 -9"),
    runs("timeout", "-s -k --signal --kill-after", "-v -f -p --verbose --foreground --preserve-status"),
    runs("stdbuf", "-i -o -e --input --output --error", ""),
    runs("setsid", "", "-c -f -w --ctty --fork --wait"),
    runs("xargs", "-I -J -n -P -L -d -s -E -a -R -S --arg-file --delimiter --max-args --max-procs --max-chars", "-0 -r -t -p -x -o --null --no-run-if-empty --verbose --interactive --exit --open-tty"),
    runs(
        "sudo",
        "-u -g -p -C -h -r -t -T -U -D -R -c -a --user --group --prompt --close-from --host --role --type --command-timeout --other-user --chdir --chroot --login-class --auth-type",
        "-A -b -B -E -e -H -i -K -k -l -n -N -P -S -s -v -V --askpass --background --bell --preserve-env --edit --set-home --login --remove-timestamp --reset-timestamp --list --non-interactive --no-update --preserve-groups --stdin --shell --validate",
    ),
    runs("sudoedit", "-u -g -p --user --group --prompt", "-n -S -k --non-interactive --stdin"),
    runs("doas", "-u -C -a", "-n -s -L"),
    runs("su", "", ""),
    runs("runas", "", ""),
    runs("pkexec", "-u --user", "--disable-internal-agent --keep-cwd"),
];
const ADMINS: [&str; 6] = ["sudo", "sudoedit", "doas", "su", "runas", "pkexec"];

/// The programs with a word that says what they do, and the flags they may have before it. What an
/// unknown flag takes isn't known, so any word after one may be that word.
const COMMANDS: [Runs; 13] = [
    runs(
        "git",
        "-C -c --git-dir --work-tree --namespace --config-env --super-prefix --attr-source",
        "-p -P -v -h --paginate --no-pager --bare --no-replace-objects --no-lazy-fetch --no-optional-locks --no-advice --literal-pathspecs --glob-pathspecs --noglob-pathspecs --icase-pathspecs --exec-path --version --help",
    ),
    runs("docker", "-c -H -l --config --context --host --log-level --tlscacert --tlscert --tlskey", "-D -v --debug --tls --tlsverify --version"),
    runs("docker-compose", "-f -p --file --project-name --profile --env-file --project-directory --ansi --parallel --progress", "--compatibility --dry-run --all-resources"),
    runs("npm", "-C -w --prefix --workspace --registry --userconfig --globalconfig --cache --loglevel --tag --otp --access", "-s -g -q -d -y -f --silent --global --workspaces --quiet --yes --force --no-audit --no-fund --offline --ignore-scripts"),
    runs("pnpm", "-C -F --dir --filter --filter-prod --loglevel --reporter --registry", "-r -w -s --recursive --workspace-root --silent --stream --parallel --color --no-color --offline"),
    runs("yarn", "--cwd --registry --cache-folder --modules-folder --mutex --use-yarnrc", "-s --silent --verbose --offline --json --frozen-lockfile"),
    runs("bun", "-c --config --cwd --filter", "-b --bun --silent"),
    runs(
        "pip|pip3",
        "--python --proxy --timeout --retries --log --cache-dir --cert --client-cert --exists-action --trusted-host --use-feature --use-deprecated --keyring-provider",
        "-q -v --quiet --verbose --isolated --debug --require-virtualenv --no-input --no-cache-dir --no-color --disable-pip-version-check",
    ),
    runs("uv", "-p --directory --project --config-file --cache-dir --color --python --allow-insecure-host", "-q -v -n --quiet --verbose --no-cache --offline --no-config --no-progress --native-tls"),
    runs("cargo", "-Z -C --config --color", "-v -q --verbose --quiet --locked --offline --frozen --list"),
    runs("go", "-C", ""),
    runs("brew", "", "-v -q -d --verbose --quiet --debug"),
    runs("gem|apt|apt-get|dnf|yum|snap|apk|port", "-o -c -t --config-file --option --target-release --repo --enablerepo --disablerepo --setopt", "-y -q -v --yes --quiet --assumeyes --assume-yes"),
];
/// What git itself knows. Any other word is a name that somebody gave to who knows what.
const GIT: &str = "add am apply archive bisect blame branch bundle cat-file check-ignore checkout cherry cherry-pick clean clone commit config count-objects describe diff diff-tree difftool fetch for-each-ref format-patch fsck gc grep help init log ls-files ls-remote ls-tree merge merge-base merge-tree mergetool mv notes prune pull push range-diff rebase reflog remote repack replace rerere reset restore rev-list rev-parse revert rm send-pack shortlog show show-ref sparse-checkout stash status submodule switch symbolic-ref tag update-index update-ref var version whatchanged worktree write-tree";

/// Words of the shell's own language, after which a program may stand.
const WORDS: [&str; 18] = ["if", "then", "elif", "else", "fi", "for", "while", "until", "do", "done", "case", "esac", "select", "function", "in", "!", "[[", "coproc"];
const SHELLS: [&str; 7] = ["sh", "bash", "zsh", "dash", "ksh", "fish", "ash"];
const DELETES: [&str; 6] = ["rm", "rmdir", "unlink", "shred", "srm", "trash"];
const LOADS: [&str; 2] = ["curl", "wget"];
/// These make files of what they are given, under names that only that knows.
const UNPACKS: [&str; 12] = ["tar", "bsdtar", "gtar", "unzip", "7z", "7za", "cpio", "ditto", "gunzip", "gzip", "unxz", "xz"];
/// These only tell of what follows them, or print it.
const TELLS: [&str; 6] = ["echo", "printf", "which", "type", "man", "whatis"];
/// The flags of `curl` and `wget` with one letter that take something.
const CURL: &str = "AbcCDdeEFhHKmoPQrtTuUwxXyYz";
const WGET: &str = "aABDeGiIlnoOPQRtTUwX";
/// The most files that are kept in mind.
const FILES: usize = 64;

/// The commands of one text, as they are gone over.
pub(super) struct Look<'a, 'b> {
    pub found: &'a mut Found<'b>,
    /// Where the next command runs, if that is known.
    pub folder: Option<String>,
    pub clear: bool,
    /// What is told only where no line says it.
    pub notes: Vec<(&'static str, &'static str)>,
    /// The files that something was downloaded into, by the folders on the way to them.
    loaded: Vec<Vec<String>>,
    /// More was downloaded, and the names of that aren't known.
    unpacked: bool,
    /// What a command is given to read is from the internet.
    piped: bool,
}

/// Whether what it is given or named runs as a program.
fn runs_code(program: &str) -> bool {
    SHELLS.contains(&program) || ["eval", "source", ".", "node", "ruby", "perl", "php", "deno", "bun", "osascript"].contains(&program) || program.starts_with("python")
}

fn base(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or("")
}

/// The parts of a text that can be a program's name or a flag, wherever they stand in it.
fn pieces(text: &str) -> impl Iterator<Item = &str> {
    text.split(|c: char| !c.is_ascii_alphanumeric() && !"-_.+:".contains(c)).filter(|p| !p.is_empty())
}

/// Whether this word of a push has it replace or delete what is on the server. git takes a long flag
/// by its beginning too.
fn forces(word: &str) -> bool {
    let name = word.split('=').next().unwrap_or("");
    let long = name.len() > 3 && ["--force", "--mirror", "--delete", "--prune"].iter().any(|f| f.starts_with(name));
    long || name.starts_with("--force-") || (word.starts_with(['+', ':']) && word.len() > 1) || is_cluster(word, "fd")
}

/// Whether `word` is flags of one letter with one of `letters` among them.
fn is_cluster(word: &str, letters: &str) -> bool {
    word.starts_with('-') && !word.starts_with("--") && word.contains(|c| letters.contains(c))
}

/// How many of `words` are flags that come first, with what they take, and whether each is known.
fn flags_of(runs: &Runs, words: &[Word]) -> (usize, bool) {
    let has = |any: &str, flag: &str| any.split(' ').any(|f| f == flag);
    let (mut n, mut known) = (0, true);
    while let Some(text) = words.get(n).map(|w| w.text.as_str()).filter(|t| t.starts_with('-')) {
        n += 1;
        if text == "--" {
            break;
        }
        if text.starts_with("--") {
            let (name, value) = text.split_once('=').map_or((text, None), |(name, value)| (name, Some(value)));
            let takes = has(runs.takes, name);
            n += usize::from(takes && value.is_none());
            known &= takes || has(runs.alone, name);
            continue;
        }
        for (at, letter) in text.char_indices().skip(1) {
            let flag = format!("-{letter}");
            if has(runs.takes, &flag) {
                n += usize::from(at + letter.len_utf8() == text.len());
                break;
            }
            known &= has(runs.alone, &flag);
        }
    }
    (n.min(words.len()), known)
}

/// The words after the program that are no flags.
fn args(words: &[Word]) -> impl Iterator<Item = &Word> {
    let after = words.iter().position(|w| w.text == "--").unwrap_or(words.len());
    words.iter().enumerate().filter(move |(n, w)| *n > after || (*n < after && !w.text.starts_with('-'))).map(|(_, w)| w)
}

/// A command that is still to be looked at, and where `find` looks if that runs it.
type Todo<'w> = (&'w [Word], Option<Vec<&'w Word>>);

impl<'a, 'b> Look<'a, 'b> {
    pub fn new(found: &'a mut Found<'b>, folder: Option<String>) -> Look<'a, 'b> {
        Look { found, folder, clear: true, notes: vec![], loaded: vec![], unpacked: false, piped: false }
    }

    /// `within`: the programs of commands that stand within a word.
    pub fn over(&mut self, parts: &[Part], within: &[String]) {
        let is_within = |any: &[&str]| within.iter().any(|w| any.contains(&base(w)));
        let inner = is_within(&LOADS);
        if is_within(&ADMINS) {
            self.admin();
        }
        if is_within(&DELETES) {
            self.deletes_somewhere();
        }
        self.piped = inner;
        for part in parts {
            let reads = part.words.iter().skip(1).chain(part.files.iter().map(|(_, f)| f)).any(|w| self.has(&w.text));
            let program = self.part(part);
            if runs_code(&program) && self.piped {
                self.internet();
            }
            self.piped |= reads || LOADS.contains(&program.as_str());
            if self.piped {
                self.unpacked |= UNPACKS.contains(&program.as_str());
                let tee = if program == "tee" { &part.words[1..] } else { &[] };
                args(tee).chain(part.files.iter().filter(|(way, _)| *way != Way::From).map(|(_, f)| f)).for_each(|f| self.load(f));
            }
            if part.after != After::Pipe {
                self.piped = inner;
            }
            // After `||` it did not work, and with `&` the rest runs beside it.
            if [After::End, After::And].contains(&part.after) {
                self.goes(&program, part);
            }
        }
    }

    /// Follows a command that changes the folder.
    fn goes(&mut self, program: &str, part: &Part) {
        if ["cd", "pushd", "popd"].contains(&program) {
            let to = part.words.last().filter(|w| base(&w.text) != program || part.words.len() > 1);
            self.folder = match to {
                _ if program == "popd" => None,
                None => Some(self.found.at.home.into()),
                Some(to) if to.varies || to.text.starts_with('-') => None,
                Some(to) => self.at(&to.text),
            };
        }
    }

    /// The folder `path`, from the one there is.
    fn at(&self, path: &str) -> Option<String> {
        resolved(path, self.folder.as_deref(), self.found.at.home).map(|p| format!("/{}", p.join("/")))
    }

    fn admin(&mut self) {
        self.found.note("admin", "Runs as administrator".into(), true);
    }

    fn internet(&mut self) {
        self.found.note("internet_code", "Runs something from the internet".into(), true);
    }

    fn rewrites(&mut self) {
        self.found.note("rewrites", "Replaces history on the server".into(), true);
    }

    fn deletes_somewhere(&mut self) {
        self.found.note("deletes_outside", "Deletes files, and it isn't known where".into(), true);
    }

    // MARK: What was downloaded

    /// Where a file is, by its folders, as systems that take `A` for `a` tell them apart.
    fn place(&self, path: &str) -> Vec<String> {
        let there = resolved(path, self.folder.as_deref(), self.found.at.home);
        there.unwrap_or_else(|| vec![path.trim_start_matches("./").into()]).iter().map(|p| p.to_lowercase()).collect()
    }

    /// Notes that `file` has something from the internet, or that what is in it has.
    fn load(&mut self, file: &Word) {
        if file.text.starts_with("/dev/") || ["-", "."].contains(&file.text.as_str()) {
            return;
        }
        let there = self.place(&file.text);
        let holds_all = self.folder.is_some() && self.place(".").starts_with(&there);
        if file.varies || holds_all || self.loaded.len() >= FILES {
            self.unpacked = true;
        } else {
            self.loaded.push(there);
        }
    }

    /// Whether `path` is such a file, or in such a folder. Where the folder isn't known the name counts.
    fn has(&self, path: &str) -> bool {
        if self.loaded.is_empty() {
            return false;
        }
        let there = self.place(path);
        let by_name = self.folder.is_none() || !path.contains('/');
        self.loaded.iter().any(|l| there.starts_with(l) || (by_name && there.last() == l.last()))
    }

    // MARK: One command

    /// The name of the program that a command runs in the end.
    fn part(&mut self, part: &Part) -> String {
        for (way, file) in &part.files {
            if *way != Way::From && !file.varies {
                self.found.changes(&file.text, self.folder.as_deref());
            }
        }
        let message = part.words.first().is_some_and(|w| w.text == "git") && part.words.get(1).is_some_and(|w| w.text == "commit");
        self.clear &= message || !part.words.iter().any(|w| w.lines);
        let from: Vec<&Word> = part.files.iter().filter(|(way, _)| *way == Way::From).map(|(_, f)| f).collect();
        let folder = self.folder.clone();
        let mut todo: Vec<Todo> = vec![(&part.words, None)];
        let mut name = None;
        while let Some((words, places)) = todo.pop() {
            let program = self.command(words, places.as_deref(), &from, &mut todo);
            name.get_or_insert(program);
            self.folder.clone_from(&folder);
        }
        name.unwrap_or_default()
    }

    /// Goes past what only runs another program, to that.
    fn command<'w>(&mut self, all: &'w [Word], places: Option<&[&'w Word]>, from: &[&Word], todo: &mut Vec<Todo<'w>>) -> String {
        let (mut words, mut known, mut sets) = (all, true, false);
        let name = loop {
            let Some((word, rest)) = words.split_first() else { break String::new() };
            let program = base(&word.text);
            // Nobody can say what a variable runs, nor whose letters these are.
            self.clear &= !word.varies && word.text.is_ascii();
            words = rest;
            if word.assigns || (sets && word.text.contains('=')) {
                continue;
            }
            if WORDS.contains(&program) {
                self.clear = false;
                continue;
            }
            let Some(runs) = BEFORE.iter().find(|r| r.name == program) else {
                known &= !word.varies;
                self.program(word, rest, known, places, from, todo);
                break program.into();
            };
            let (n, fine) = flags_of(runs, rest);
            let has = |letters: &str, long: &str| rest[..n].iter().any(|w| is_cluster(&w.text, letters) || (w.text.len() > 2 && w.text.starts_with(long)));
            known &= fine;
            match program {
                "command" if has("vV", "--v") => break String::new(),
                "xargs" => self.clear = false,
                // A command in one word, which nobody read.
                "env" if has("S", "--split") => (self.clear, known) = (false, false),
                // Whose name comes first, and then who knows what.
                "su" | "runas" => known = false,
                _ => {}
            }
            if ADMINS.contains(&program) {
                self.admin();
            }
            if (program == "env" && has("C", "--ch")) || (program == "sudo" && has("DR", "--ch")) {
                self.folder = None;
            }
            sets = ["env", "sudo", "doas"].contains(&program);
            words = &rest[n..];
            if program == "timeout" {
                words = words.get(1..).unwrap_or_default();
            }
        };
        if !known {
            self.searches(all, args(all));
        }
        name
    }

    /// Looks for the words that matter in a command that can't be followed. `then`: those of its words
    /// that may name a program to run.
    fn searches<'w>(&mut self, words: &[Word], mut then: impl Iterator<Item = &'w Word>) {
        let text = words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ");
        self.search(&text);
        let has_code = pieces(&text).any(|p| p != "." && runs_code(p));
        if has_code && (self.piped || self.unpacked || text.split_whitespace().any(|w| self.has(w))) {
            self.internet();
        }
        let is_command = |w: &Word| w.text.contains(' ') && pieces(&w.text).any(|p| DELETES.contains(&p));
        if words.iter().any(is_command) || then.any(|w| DELETES.contains(&base(&w.text))) {
            self.deletes_somewhere();
        }
    }

    /// The same in any text, also one that isn't read as commands at all.
    pub fn search(&mut self, text: &str) {
        let has = |any: &[&str]| pieces(text).any(|p| any.contains(&p));
        if has(&ADMINS) {
            self.admin();
        }
        if has(&["git"]) && pieces(text).skip_while(|p| !["push", "send-pack"].contains(p)).any(forces) {
            self.rewrites();
        }
        // `apt install curl zsh` runs neither.
        if text.contains(['|', '$', '`', '<', ';', '&']) && has(&LOADS) && (has(&SHELLS) || has(&["eval", "source"])) {
            self.internet();
        }
    }

    /// `known`: how it is run is known.
    fn program<'w>(&mut self, word: &Word, rest: &'w [Word], known: bool, places: Option<&[&'w Word]>, from: &[&Word], todo: &mut Vec<Todo<'w>>) {
        let program = base(&word.text);
        let runs = COMMANDS.iter().find(|r| one_of(r.name, program));
        // `cargo +nightly …`
        let from_word = usize::from(program == "cargo" && rest.first().is_some_and(|w| w.text.starts_with('+')));
        let (n, fine) = runs.map_or((0, true), |r| flags_of(r, &rest[from_word..]));
        let (before, then) = rest.split_at(from_word + n);
        let fine = fine && !then.first().is_some_and(|w| w.varies);
        // Whether one of these is what it is to do, or may be.
        let does = |any: &[&str]| then.iter().take(if fine { 1 } else { then.len() }).any(|w| any.contains(&w.text.as_str()));
        let is = |any: &[&str]| rest.iter().any(|w| any.contains(&w.text.as_str()));
        let is_a_rules = known && (!word.text.contains('/') || word.text.starts_with('/')) && (TELLS.contains(&program) || has_rule(program, then));
        if !is_a_rules && program != "find" {
            // The first two may say what the program does, as in `docker volume rm`.
            let own = if runs.is_none() || !fine { 0 } else if does(&["run", "exec", "x", "dlx"]) { 1 } else { 2 };
            self.searches(rest, args(if fine { then } else { rest }).skip(own));
        }

        // Its own command in a word, which nobody read.
        if program == "eval" || (SHELLS.contains(&program) && rest.iter().take_while(|w| w.text != "--").any(|w| is_cluster(&w.text, "c"))) {
            self.clear = false;
        }
        let is_file = word.text.contains('/') && !["/bin/", "/sbin/", "/usr/", "/opt/", "/nix/"].iter().any(|own| word.text.starts_with(own));
        let named = || args(rest).chain(from.iter().copied());
        let runs_it = runs_code(program) && named().any(|w| self.unpacked || w.text.split_whitespace().any(|w| self.has(w)));
        if runs_it || self.has(&word.text) || (self.unpacked && is_file) {
            self.internet();
        }
        // What it makes of such a file may be anywhere it names.
        if !runs_code(program) && (!is_a_rules || ["mv", "cp"].contains(&program)) && rest.iter().any(|w| self.has(&w.text)) {
            self.unpacked |= UNPACKS.contains(&program);
            args(rest).for_each(|w| self.load(w));
        }
        if LOADS.contains(&program) {
            self.loads(program, rest);
        }

        // Deletes.
        if DELETES.contains(&program) {
            // `{}` is each thing that `find` found.
            let own = args(rest).filter(|w| places.is_none() || !w.text.contains("{}"));
            let all: Vec<&Word> = own.chain(places.unwrap_or_default().iter().copied()).collect();
            self.deletes(all.into_iter());
        } else if program == "find" {
            let given = rest.iter().skip_while(|w| ["-H", "-L", "-P", "-E", "-X", "-x", "-s"].contains(&w.text.as_str()));
            let places: Vec<&Word> = given.take_while(|w| !w.text.starts_with('-')).filter(|w| w.varies || w.text.trim_end_matches('/') != ".").collect();
            if is(&["-delete"]) {
                self.deletes(places.iter().copied());
            }
            let mut left = rest;
            while let Some(at) = left.iter().position(|w| ["-exec", "-execdir", "-ok", "-okdir"].contains(&w.text.as_str())) {
                left = &left[at + 1..];
                let end = left.iter().position(|w| [";", "+"].contains(&w.text.as_str())).unwrap_or(left.len());
                todo.push((&left[..end], Some(places.clone())));
                left = &left[end..];
            }
        } else if program == "git" {
            self.git(before, then, fine);
        }

        // The rest is for the person to know.
        match program {
            "npm" | "pnpm" | "yarn" | "bun" | "cargo" if does(&["publish"]) => self.notes.push(("sends", "Sends data out")),
            "scp" | "sftp" => self.notes.push(("sends", "Sends data out")),
            "rsync" if args(rest).any(|a| a.text.contains(':')) => self.notes.push(("sends", "Sends data out")),
            "npm" | "pnpm" | "yarn" | "bun" | "pip" | "pip3" | "uv" | "cargo" | "brew" | "go" | "gem" | "apt" | "apt-get" | "dnf" | "yum" | "snap" | "apk" | "port" => {
                if does(&["install", "i", "add", "ci", "get", "sync"]) || is(&["install"]) {
                    self.notes.push(("installs", "Installs software"));
                }
            }
            "pacman" if rest.iter().any(|w| is_cluster(&w.text, "S")) => self.notes.push(("installs", "Installs software")),
            "cp" | "install" | "ln" => {
                if let Some(to) = args(rest).last().filter(|w| !w.varies) {
                    self.changes(to);
                }
            }
            "mv" | "mkdir" | "touch" | "tee" => args(rest).filter(|w| !w.varies).for_each(|w| self.changes(w)),
            "chmod" | "chown" => args(rest).skip(1).filter(|w| !w.varies).for_each(|w| self.changes(w)),
            _ => {}
        }
    }

    /// `before`: git's own flags. `fine`: they are known, and so is the word after them.
    fn git(&mut self, before: &[Word], then: &[Word], fine: bool) {
        let after = |flags: &'static [&str]| before.windows(2).filter(|w| flags.contains(&w[0].text.as_str())).map(|w| &w[1]);
        // One that sets a name for a command, or what is pushed.
        let sets = |what: &str| after(&["-c", "--config-env"]).map(|w| w.text.as_str()).chain(before.iter().filter_map(|w| w.text.strip_prefix("--config-env="))).any(|s| s.to_lowercase().starts_with(what));
        let does = then.first().map_or("", |w| w.text.as_str());
        let fine = fine && !sets("alias.") && (does.is_empty() || GIT.split(' ').any(|g| g == does));
        let may = |any: &[&str]| if fine { any.contains(&does) } else { then.iter().any(|w| any.contains(&w.text.as_str())) };
        for w in after(&["-C", "--work-tree"]) {
            self.folder = if w.varies { None } else { self.at(&w.text) };
        }
        if may(&["push"]) {
            self.notes.push(("sends", "Sends data out"));
        }
        let forced = || before.iter().filter(|_| !fine).chain(then).any(|w| forces(&w.text) || (!fine && w.text.contains(' ') && pieces(&w.text).any(forces)));
        if (!fine || ["push", "send-pack"].contains(&does)) && (forced() || sets("remote.")) {
            self.rewrites();
        }
        // Without one of these letters, and nothing else that could be one, it does delete.
        let only_tells = |w: &Word| w.text == "--dry-run" || (is_cluster(&w.text, "n") && w.text[1..].bytes().all(|b| b"dfinqxX".contains(&b)));
        if may(&["clean"]) && !(fine && then.iter().any(only_tells)) {
            self.notes.push(("deletes", "Deletes files"));
            self.found.deletes("untracked", self.folder.as_deref());
        }
        if may(&["clone"]) {
            self.unpacked = true;
            let to = args(then).skip(2).last();
            if let Some(to) = to.filter(|w| !w.varies && !w.text.contains(':')) {
                self.changes(to);
            }
        }
    }

    fn changes(&mut self, file: &Word) {
        self.found.changes(&file.text, self.folder.as_deref());
    }

    fn deletes<'w>(&mut self, targets: impl Iterator<Item = &'w Word>) {
        self.notes.push(("deletes", "Deletes files"));
        for target in targets {
            if target.varies {
                self.clear = false;
            } else {
                self.found.deletes(&target.text, self.folder.as_deref());
            }
        }
    }

    /// What `curl` or `wget` sends, and where it puts what comes.
    fn loads(&mut self, program: &str, rest: &[Word]) {
        let curl = program == "curl";
        let (mut own_name, mut sends) = (!curl, false);
        let mut urls = vec![];
        let mut left = rest.iter();
        while let Some(word) = left.next() {
            let (flag, given) = if word.text.starts_with("--") {
                let (name, value) = word.text.split_once('=').map_or((word.text.as_str(), None), |(name, value)| (name, Some(value)));
                (name.to_string(), value)
            } else if word.text.starts_with('-') && word.text.len() > 1 {
                // Of several letters the first that takes something takes the rest, or the next word.
                let letters = &word.text[1..];
                own_name |= curl && letters.split(|c| CURL.contains(c)).next().is_some_and(|l| l.contains('O'));
                self.unpacked |= curl && letters.split(|c| CURL.contains(c)).next().is_some_and(|l| l.contains('J'));
                self.unpacked |= !curl && letters.split(|c| WGET.contains(c)).next().is_some_and(|l| l.contains(['r', 'm']));
                let Some(at) = letters.find(|c| if curl { CURL } else { WGET }.contains(c)) else { continue };
                (format!("-{}", &letters[at..=at]), Some(&letters[at + 1..]).filter(|v| !v.is_empty()))
            } else {
                urls.push(word);
                continue;
            };
            let is_out = if curl { flag == "-o" || (flag.len() > 4 && "--output".starts_with(&flag)) } else { flag == "-O" || (flag.len() > 8 && "--output-document".starts_with(&flag)) };
            // What takes something, as far as it matters here.
            let value = given.or_else(|| if is_out || !flag.starts_with("--") { left.next().map(|w| w.text.as_str()) } else { left.clone().next().map(|w| w.text.as_str()) }).unwrap_or("");
            if is_out {
                own_name &= curl;
                let file = Word { text: value.into(), varies: word.varies || rest.iter().any(|w| w.varies && w.text == value), ..Word::default() };
                if !file.varies && value != "-" && !value.starts_with("/dev/") {
                    self.changes(&file);
                }
                self.load(&file);
            }
            match flag.as_str() {
                "-d" | "-F" | "-T" if curl => sends = true,
                "-X" if curl => sends |= !["GET", "HEAD"].contains(&value),
                "--request" => sends |= !["GET", "HEAD"].contains(&value),
                "--method" if !curl => sends |= !["GET", "HEAD"].contains(&value),
                "--form" | "--form-string" | "--json" | "--upload-file" => sends = true,
                "--remote-name" | "--remote-name-all" => own_name = true,
                // Names and places that aren't in the command, or in another flag of it.
                "-K" if curl => self.unpacked = true,
                "-P" | "-i" if !curl => self.unpacked = true,
                "--config" | "--output-dir" | "--remote-header-name" | "--directory-prefix" | "--input-file" | "--recursive" | "--mirror" | "--content-disposition" => self.unpacked = true,
                long => sends |= if curl { long.starts_with("--data") } else { long.starts_with("--post") || long.starts_with("--body") },
            }
        }
        if sends {
            self.notes.push(("sends", "Sends data out"));
        }
        if own_name {
            for url in urls {
                let path = url.text.split(['?', '#']).next().unwrap_or("").split_once("://").map_or(url.text.as_str(), |(_, path)| path.split(['?', '#']).next().unwrap_or(""));
                let name = path.split_once('/').map(|(_, path)| base(path)).filter(|n| !n.is_empty()).unwrap_or("index.html");
                self.load(&Word { text: name.into(), varies: url.varies, ..Word::default() });
            }
        }
    }
}

/// Whether a rule fits, so that each word is known for what it is.
fn has_rule(program: &str, then: &[Word]) -> bool {
    let words = std::iter::once(Word { text: program.into(), ..Word::default() }).chain(then.iter().cloned()).collect();
    let part = Part { words, files: vec![], after: After::End };
    call(&part).is_some() || filters(&part)
}
