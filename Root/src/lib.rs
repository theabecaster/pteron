//! What a computer and its paired phone say to each other so that a person can approve one
//! root command, and which commands can be asked for: the bytes of each message (`format`,
//! `phone`), how they are sealed for the phone (`seal`), the phone's signature (`approve`),
//! the pairing (`pairing`), the list (`list`) and the check of the program file (`program`).
//!
//! Nothing here runs a command, changes a file, opens a socket or needs any privilege.
//!
//! `fixtures/` holds the same messages as bytes. `fixtures/fixtures.swift` writes one half with
//! CryptoKit and a writer of its own, the tests here write the other, and each language checks
//! both, so the two can't drift apart.
#![forbid(unsafe_code)]

pub mod approve;
pub mod format;
pub mod list;
pub mod pairing;
pub mod phone;
pub mod program;
pub mod seal;
#[cfg(test)]
mod tests;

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
