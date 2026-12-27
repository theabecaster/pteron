//! The phone's signature under a request.

use crate::format::{Bad, Identity, Request};
use crate::pairing::PublicKey;

/// What the phone signs to approve a request.
pub fn signed_bytes(identity: Identity) -> Vec<u8> {
    [b"pteron-root-approve-v1\n".as_slice(), &identity.0].concat()
}

/// A request the paired phone approved. Only `approve` makes one, and it takes the request
/// with it, so one request gives at most one approval.
#[derive(Debug)]
pub struct Approved(Request);

impl Approved {
    pub fn request(&self) -> &Request {
        &self.0
    }
}

/// Checks the answer to `request`: 64 bytes, r and s, by the phone's approve key. A wrong
/// answer gives the request back, since anyone could have sent it and the right one may follow.
pub fn approve(request: Request, key: &PublicKey, signature: &[u8]) -> Result<Approved, Request> {
    match request.identity() {
        Ok(identity) if verify(key, &signed_bytes(identity), signature).is_ok() => Ok(Approved(request)),
        _ => Err(request),
    }
}

/// ECDSA with P-256 and SHA-256.
pub(crate) fn verify(key: &PublicKey, message: &[u8], signature: &[u8]) -> Result<(), Bad> {
    ring::signature::UnparsedPublicKey::new(&ring::signature::ECDSA_P256_SHA256_FIXED, key.0)
        .verify(message, signature)
        .map_err(|_| Bad::Unknown)
}
