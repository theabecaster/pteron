//! What a message sealed for the phone is bound to, and how its size is hidden.
//!
//! This module does not encrypt. It makes the three inputs that HPKE (RFC 9180) takes: `info`,
//! the associated data and the padded plaintext. HPKE has no replay protection between
//! messages of its own, so these say which kind of message it is, whose, and about what.

use crate::format::{put, Account, Bad, Identity, Reader};
use crate::PROTOCOL;

/// Sealed messages come in whole blocks of this size, so a short command, a word and an
/// answer look alike. Whoever carries them still learns the number of blocks and the time.
pub const BLOCK: usize = 1024;

/// The kinds of message that are sealed. All go from the computer to the phone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Request,
    /// Any `Word` about a request.
    Word,
}

/// HPKE's `info`: version, kind, direction, computer and account. The phone takes the computer
/// and the account from the pairing whose key it opens the message with, never from the
/// message or from whoever delivered it.
pub fn info(kind: Kind, computer: &[u8; 16], account: &Account) -> Vec<u8> {
    let mut w = b"pteron-root-seal-v1\n".to_vec();
    w.push(PROTOCOL);
    w.push(match kind {
        Kind::Request => 1,
        Kind::Word => 2,
    });
    w.push(1); // from the computer to the phone
    w.extend(computer);
    w.extend(account.uid.to_be_bytes());
    put(&mut w, account.name.as_bytes());
    w
}

/// HPKE's associated data: nothing for a request, whose identity the phone can't know yet, and
/// the request's identity for every word about it.
pub fn associated_data(about: Option<Identity>) -> Vec<u8> {
    about.map_or(Vec::new(), |identity| identity.0.to_vec())
}

/// The message with its length in front and zeros up to the next whole block.
pub fn pad(message: &[u8]) -> Vec<u8> {
    let mut w = Vec::new();
    put(&mut w, message);
    w.resize(w.len().next_multiple_of(BLOCK), 0);
    w
}

/// The message without its padding. Anything `pad` would not have written is refused.
pub fn unpad(padded: &[u8]) -> Result<&[u8], Bad> {
    let mut r = Reader(padded);
    let message = r.bytes()?;
    let whole = (message.len() + 4).next_multiple_of(BLOCK);
    if padded.len() != whole || r.0.iter().any(|&b| b != 0) {
        return Err(Bad::Length);
    }
    Ok(message)
}
