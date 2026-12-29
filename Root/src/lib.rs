//! What a computer and its paired phone say to each other so that a person can approve one
//! root command, and which commands can be asked for: the bytes of each message (`format`,
//! `phone`), how they are sealed for the phone (`seal`), the phone's signature (`approve`),
//! the pairing (`pairing`, `attempt`, `stored`), the list (`list`) and the check of the files that count
//! (`program`, `sources`). Also what the root program needs around one request: how it talks to its caller
//! (`frame`), when nothing can be asked (`counts`) and what it keeps (`state`).
//!
//! Nothing here runs a command, opens a socket or needs any privilege. The program itself is
//! `main.rs`, for Linux.
//!
//! `fixtures/` holds the same messages as bytes. `fixtures/fixtures.swift` writes one half with
//! CryptoKit and a writer of its own, the tests here write the other, and each language checks
//! both, so the two can't drift apart.
#![forbid(unsafe_code)]

pub mod approve;
pub mod attempt;
pub mod counts;
pub mod format;
pub mod frame;
pub mod list;
pub mod pairing;
pub mod phone;
pub mod program;
pub mod seal;
pub mod sources;
pub mod state;
pub mod stored;
#[cfg(test)]
mod tests;
// `tests/app.rs` is also part of the stand-in, where this library has its name.
#[cfg(test)]
extern crate self as pteron_root;

/// The version of every message here. A reader refuses any other.
pub const PROTOCOL: u8 = 1;

/// SHA-256 of `domain` followed by `parts`. Each use has a domain of its own, so a hash made
/// for one is never valid for another.
fn hash(domain: &str, parts: &[&[u8]]) -> [u8; 32] {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    context.update(domain.as_bytes());
    for part in parts {
        context.update(part);
    }
    context.finish().as_ref().try_into().expect("SHA-256 has 32 bytes")
}
