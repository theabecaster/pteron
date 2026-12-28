//! The command that runs. The last word says what it does.

use std::io::Write;
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::Duration;

/// What SIGPIPE did when this program started. Rust's own start changes it before `main`.
static PIPE: AtomicUsize = AtomicUsize::new(usize::MAX);

extern "C" fn look() {
    // SAFETY: only asks, and `old` is valid for writing. All zeros are a valid `sigaction`.
    unsafe {
        let mut old: libc::sigaction = std::mem::zeroed();
        if libc::sigaction(libc::SIGPIPE, std::ptr::null(), &mut old) == 0 {
            PIPE.store(old.sa_sigaction, Relaxed);
        }
    }
}

// SAFETY: functions in this section run before `main`, and `look` needs nothing of Rust's.
#[used]
#[unsafe(link_section = ".init_array")]
static LOOK: extern "C" fn() = look;

pub const COUNT: &str = "/run/probe-count";

pub fn main(words: &[String]) {
    // Each start leaves a line, so that one too many is seen.
    let mut count = std::fs::OpenOptions::new().append(true).create(true).open(COUNT).unwrap();
    writeln!(count, "{}", words.join(" ")).unwrap();
    drop(count);
    let what = words.last().unwrap().strip_prefix("probe-").unwrap_or("");
    let (what, number) = what.split_once('-').map_or((what, 0), |(what, n)| (what, n.parse::<u64>().unwrap()));
    match what {
        "show" => show(words),
        "exit" => std::process::exit(number as i32),
        "signal" => {
            // SAFETY: a signal to this process.
            unsafe { libc::raise(number as i32) };
        }
        "slow" | "stuck" => {
            if what == "stuck" {
                // SAFETY: the signal is only ignored.
                unsafe { libc::signal(libc::SIGTERM, libc::SIG_IGN) };
            }
            println!("begins");
            std::thread::sleep(Duration::from_secs(number));
            println!("ends");
            std::fs::write("/run/probe-ended", "").unwrap();
        }
        "flood" => {
            let mut out = std::io::stdout().lock();
            for i in 0..number * 1024 {
                out.write_all(format!("{i:0>1023}\n").as_bytes()).unwrap();
            }
            std::fs::write("/run/probe-ended", "").unwrap();
        }
        "left" => {
            Command::new("/usr/bin/setsid").args(["/usr/bin/sleep", &number.to_string()]).spawn().unwrap();
            println!("left one");
        }
        _ => println!("ran"),
    }
}

/// Everything a program is started with, one thing a line.
fn show(words: &[String]) {
    println!("file {}", std::fs::read_link("/proc/self/exe").unwrap().display());
    println!("words {words:?}");
    println!("SIGPIPE {}", if PIPE.load(Relaxed) == libc::SIG_DFL { "default" } else { "changed" });
    println!("folder {}", std::env::current_dir().unwrap().display());
    let mut env: Vec<_> = std::env::vars().map(|(k, v)| format!("{k}={v}")).collect();
    env.sort();
    println!("env {env:?}");
    for line in std::fs::read_to_string("/proc/self/status").unwrap().lines() {
        if ["Uid", "Gid", "Groups", "Umask", "SigBlk", "SigIgn", "NoNewPrivs", "Seccomp", "CapEff", "CapBnd"].contains(&line.split(':').next().unwrap()) {
            println!("{}", line.split_whitespace().collect::<Vec<_>>().join(" "));
        }
    }
    // The list is itself an open file while it is read.
    let files = std::fs::read_dir("/proc/self/fd").unwrap().flatten();
    let mut files: Vec<_> = files.filter_map(|f| Some((f.file_name(), std::fs::read_link(f.path()).ok()?))).collect();
    files.retain(|(_, to)| !to.starts_with("/proc"));
    files.sort();
    let kind = |to: &std::path::Path| to.display().to_string().split(':').next().unwrap().to_string();
    println!("files {:?}", files.iter().map(|(n, to)| format!("{}={}", n.display(), kind(to))).collect::<Vec<_>>());
    println!("same output {}", files.len() == 3 && files[1].1 == files[2].1);
    // SAFETY: plain questions about this process.
    println!("own session {}", unsafe { libc::getsid(0) == libc::getpid() });
    println!("terminal {}", std::fs::File::open("/dev/tty").is_ok());
}
