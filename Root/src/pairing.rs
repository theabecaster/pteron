//! Pairing: a computer and a phone learn each other's keys through carriers neither trusts,
//! and a person types eight digits.
//!
//! 1. The computer sends the commitment to its offer.
//! 2. The phone replies with its keys and a random number.
//! 3. The computer reveals the offer, and the phone checks it against the commitment.
//! 4. After Face ID the phone signs everything that was exchanged, and shows its code.
//! 5. The person types the code at the computer, which doesn't show it.
//! 6. The computer stores the pairing and says `Paired`, sealed.
//!
//! The computer is fixed before it sees the phone's number, and the phone gives its own before
//! it sees the computer's. So nobody in between can choose values that make two different
//! exchanges show the same digits: one try succeeds with a chance of 1 in 100 million.

use crate::format::{is_visible, put, Account, Bad, Reader, MAX_NAME};
use crate::{approve::verify, hash, PROTOCOL};
use ring::rand::{SecureRandom, SystemRandom};

/// A P-256 public key: 0x04, x and y. Whether it is a point on the curve is checked by what
/// uses it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PublicKey(pub [u8; 65]);

impl PublicKey {
    pub(crate) fn read(r: &mut Reader) -> Result<PublicKey, Bad> {
        let key = PublicKey(r.array()?);
        if key.0[0] == 4 { Ok(key) } else { Err(Bad::Unknown) }
    }
}

/// The computer's side.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Offer {
    pub computer: [u8; 16],
    /// The name the sheet shows. It comes from here, never from Rex or Beacon.
    pub computer_name: String,
    pub account: Account,
    pub key: PublicKey,
    pub random: [u8; 32],
}

/// The phone's side.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Reply {
    /// Signs approvals, after Face ID.
    pub approve_key: PublicKey,
    /// Opens sealed messages.
    pub read_key: PublicKey,
    pub random: [u8; 32],
}

impl Offer {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = vec![PROTOCOL];
        w.extend(self.computer);
        put(&mut w, self.computer_name.as_bytes());
        w.extend(self.account.uid.to_be_bytes());
        put(&mut w, self.account.name.as_bytes());
        w.extend(self.key.0);
        w.extend(self.random);
        w
    }

    pub fn decode(bytes: &[u8]) -> Result<Offer, Bad> {
        let mut r = Reader(bytes);
        r.version()?;
        let offer = Offer {
            computer: r.array()?,
            computer_name: r.text()?,
            account: Account { uid: r.u32()?, name: r.text()? },
            key: PublicKey::read(&mut r)?,
            random: r.array()?,
        };
        r.end()?;
        if is_visible(&offer.computer_name, MAX_NAME) && is_visible(&offer.account.name, MAX_NAME) {
            Ok(offer)
        } else {
            Err(Bad::Text)
        }
    }

    /// What the computer sends first. The offer's random number keeps it from being guessed.
    pub fn commitment(&self) -> [u8; 32] {
        hash("pteron-root-commit-v1\n", &[&self.encode()])
    }
}

impl Reply {
    pub fn encode(&self) -> Vec<u8> {
        [&[PROTOCOL], self.approve_key.0.as_slice(), &self.read_key.0, &self.random].concat()
    }

    pub fn decode(bytes: &[u8]) -> Result<Reply, Bad> {
        let mut r = Reader(bytes);
        r.version()?;
        let reply = Reply { approve_key: PublicKey::read(&mut r)?, read_key: PublicKey::read(&mut r)?, random: r.array()? };
        r.end()?;
        // One key for both would let opening a message stand in for Face ID.
        if reply.approve_key == reply.read_key {
            return Err(Bad::Unknown);
        }
        Ok(reply)
    }
}

/// Everything both sides exchanged, as one hash.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Exchange(pub(crate) [u8; 32]);

impl Exchange {
    pub fn new(offer: &Offer, reply: &Reply) -> Exchange {
        let mut w = Vec::new();
        put(&mut w, &offer.encode());
        put(&mut w, &reply.encode());
        Exchange(hash("pteron-root-pair-v1\n", &[&w]))
    }

    /// The digits the phone shows, such as `4821 7730`.
    pub fn code(&self) -> String {
        let front = u64::from_be_bytes(self.0[..8].try_into().expect("eight bytes"));
        let digits = front % 100_000_000;
        format!("{:04} {:04}", digits / 10_000, digits % 10_000)
    }

    /// What the phone signs after Face ID, before it shows the code.
    pub fn signed_bytes(&self) -> Vec<u8> {
        [b"pteron-root-paired-v1\n".as_slice(), &self.0].concat()
    }

    /// Whether the phone confirmed this exchange with the approve key it named in it.
    pub fn is_confirmed(&self, reply: &Reply, signature: &[u8]) -> bool {
        verify(&reply.approve_key, &self.signed_bytes(), signature).is_ok()
    }
}

/// New random bytes from the system, for a request's id, a computer's id and a pairing.
pub fn random<const N: usize>() -> Result<[u8; N], ring::error::Unspecified> {
    let mut bytes = [0; N];
    SystemRandom::new().fill(&mut bytes)?;
    Ok(bytes)
}
