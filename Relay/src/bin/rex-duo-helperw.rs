//! `rex-duo-helperw.exe`: Beacon's background run on Windows, which the logon task starts.
//! It is `rex-duo-helper run` built as a windows-subsystem program, so Windows gives it no
//! console window, ever: it writes to its log in the state folder instead (src/lib.rs,
//! `background`). Every other command is the console program's, `rex-duo-helper.exe`.
//!
//! macOS and Linux have no use for it: there it is a stub that says so, and no script
//! packages it.

#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    beacon::background();
}

#[cfg(not(windows))]
fn main() {
    eprintln!("rex-duo-helperw is the background run on Windows. Here, use: rex-duo-helper run");
    std::process::exit(2);
}
