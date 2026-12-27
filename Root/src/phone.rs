//! What the phone says to the computer. None of it is secret, and whoever carries it can make
//! any of it up: only a signature in it counts, and only for what it was made for.

use crate::format::{Bad, Identity, Reader};
use crate::pairing::Reply;
use crate::PROTOCOL;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FromPhone {
    /// "What waits?", with new random bytes that the answer is bound to.
    Ask([u8; 16]),
    /// The approve key's signature under the request with this identity.
    Approve { about: Identity, signature: [u8; 64] },
    /// The request it is about is named, so that a late one can't end a newer request.
    Deny(Identity),
    /// "Is a pairing waiting?" The answer is the commitment.
    Pair,
    /// The answer is the offer.
    Reply(Reply),
    /// The approve key's signature under the whole exchange.
    Confirm([u8; 64]),
    /// "Were the digits typed?" The answer is the sealed word `Paired`.
    IsPaired,
}

impl FromPhone {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = vec![PROTOCOL];
        match self {
            FromPhone::Ask(question) => {
                w.push(1);
                w.extend(question);
            }
            FromPhone::Approve { about, signature } => {
                w.push(2);
                w.extend(about.0);
                w.extend(signature);
            }
            FromPhone::Deny(about) => {
                w.push(3);
                w.extend(about.0);
            }
            FromPhone::Pair => w.push(4),
            FromPhone::Reply(reply) => {
                w.push(5);
                w.extend(reply.encode());
            }
            FromPhone::Confirm(signature) => {
                w.push(6);
                w.extend(signature);
            }
            FromPhone::IsPaired => w.push(7),
        }
        w
    }

    pub fn decode(bytes: &[u8]) -> Result<FromPhone, Bad> {
        let mut r = Reader(bytes);
        r.version()?;
        let message = match r.u8()? {
            1 => FromPhone::Ask(r.array()?),
            2 => FromPhone::Approve { about: Identity(r.array()?), signature: r.array()? },
            3 => FromPhone::Deny(Identity(r.array()?)),
            4 => FromPhone::Pair,
            5 => return Ok(FromPhone::Reply(Reply::decode(r.0)?)),
            6 => FromPhone::Confirm(r.array()?),
            7 => FromPhone::IsPaired,
            _ => return Err(Bad::Unknown),
        };
        r.end()?;
        Ok(message)
    }
}
