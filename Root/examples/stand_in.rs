//! Plays Beacon and the phone, with keys in software, against the real root program on a
//! disposable machine. Never run it on a computer that somebody uses: it needs root, writes a
//! pairing of its own and changes files of the system.
//!
//!   stand_in install <pteron-root>   installs that program and pairs a phone, at a terminal
//!   stand_in setup <pteron-root>     every hazard of install, pair and remove
//!   stand_in test                    every hazard that doesn't need a real package tool
//!   stand_in sleep                   a request waits while the machine is put to sleep
//!   stand_in approve <words>         runs `pteron-sudo <words>` and approves it
//!   stand_in changed <file> <words>  the same, and <file> is written anew before the approval
//!   stand_in quiet <words>           the same, and fails if the phone is asked
//!
//! Under the name of a package tool that the machine doesn't have it is the command that runs,
//! and does what the package's name says.

#[cfg(target_os = "linux")]
#[path = "../src/tests/app.rs"]
mod app;
#[cfg(target_os = "linux")]
#[path = "stand_in/phone.rs"]
mod phone;
#[cfg(target_os = "linux")]
#[path = "stand_in/probe.rs"]
mod probe;
#[cfg(target_os = "linux")]
#[path = "stand_in/hazards.rs"]
mod hazards;

#[cfg(target_os = "linux")]
#[path = "stand_in/setup.rs"]
mod setup;

#[cfg(target_os = "linux")]
fn main() {
    let words: Vec<String> = std::env::args().collect();
    let name = words[0].rsplit('/').next().unwrap();
    if ["pacman", "dnf", "dnf5"].contains(&name) {
        return probe::main(&words);
    }
    let disposable = std::path::Path::new("/etc/pteron-disposable").exists();
    assert!(disposable, "only for a machine that is thrown away afterwards, prepared by machine/prepare.sh");
    let rest: Vec<&str> = words[1..].iter().map(String::as_str).collect();
    match rest[..] {
        ["install", program] => setup::install_and_pair(program),
        ["setup", program] => setup::main(program),
        ["test"] => hazards::main(),
        ["sleep"] => hazards::sleep(),
        ["approve", ref line @ ..] => {
            let phone = phone::Phone::pair("asker");
            let mut call = phone.call(line);
            let end = if call.rings() { call.approve() } else { call.end() };
            println!("{}{}== exit {}", end.out, end.err, end.code);
            std::process::exit(end.code);
        }
        ["changed", file, ref line @ ..] => {
            let phone = phone::Phone::pair("asker");
            let mut call = phone.call(line);
            assert!(call.rings(), "the phone wasn't asked");
            let request = call.read();
            std::fs::write(file, std::fs::read(file).unwrap()).unwrap();
            call.send(&phone.approval(&request));
            assert_eq!(call.word(&request), Some(pteron_root::format::Word::NotRun));
            let end = call.end();
            println!("{}== exit {}", end.err, end.code);
            assert!(end.code == 125 && end.err.contains("The list of packages changed meanwhile. Nothing was run."));
        }
        ["quiet", ref line @ ..] => {
            let phone = phone::Phone::pair("asker");
            let mut call = phone.call(line);
            assert!(!call.rings(), "the phone was asked");
            let end = call.end();
            println!("{}== exit {}", end.err, end.code);
            assert!(end.code == 125 && end.err.contains("Nothing was asked or run."));
        }
        _ => panic!("stand_in install | setup | test | approve <words> | changed <file> <words> | quiet <words>"),
    }
}

#[cfg(not(target_os = "linux"))]
fn main() {}
