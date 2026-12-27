//! What a computer and its paired phone say to each other so that a person can approve one
//! root command: the bytes of each message (`format`), what a sealed message is bound to
//! (`seal`), the phone's signature (`approve`) and the pairing's code (`pairing`).
//!
//! Nothing here runs a command, opens a file or a socket, or needs any privilege.
//!
//! `fixtures/root.json` holds the same messages as bytes. `fixtures/fixtures.swift` writes and
//! checks them with CryptoKit and a reader of its own, and the tests here read them, so the
//! two languages can't drift apart.

pub mod approve;
pub mod format;
pub mod pairing;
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
