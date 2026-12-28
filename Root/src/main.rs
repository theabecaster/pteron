//! One program with two names. As `pteron-root serve`, started by systemd for each connection,
//! it is the only part that has root's rights: it lets the paired phone read one command and
//! runs it once the phone has signed it. As `pteron-sudo` it is the caller's side: it runs as
//! the account, has no rights and only carries messages.
#![deny(unsafe_code)]

#[cfg(target_os = "linux")]
mod caller;
#[cfg(target_os = "linux")]
mod command;
#[cfg(target_os = "linux")]
mod serve;
#[cfg(target_os = "linux")]
mod system;

#[cfg(target_os = "linux")]
fn main() {
    let words: Vec<String> = std::env::args_os().map(|word| word.to_string_lossy().into_owned()).collect();
    let name = words.first().and_then(|name| name.rsplit('/').next());
    let code = match (name, words.get(1).map(String::as_str)) {
        (Some("pteron-sudo"), _) => caller::main(&words[1..]),
        (_, Some("serve")) if words.len() == 2 => serve::main(),
        (_, Some("--version")) => {
            println!("pteron-root {}", env!("CARGO_PKG_VERSION"));
            0
        }
        _ => {
            eprintln!("systemd starts this program. To ask for a command: pteron-sudo <command>");
            2
        }
    };
    std::process::exit(code);
}

#[cfg(not(target_os = "linux"))]
fn main() {
    eprintln!("pteron-root is for Linux.");
    std::process::exit(2);
}
