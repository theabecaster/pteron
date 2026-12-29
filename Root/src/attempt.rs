//! One run of the pairing at the computer (`pairing`): what it answers the phone, and what the
//! person has to type. Whoever carries the messages can make them up, so it takes one reply and
//! one entry of digits. Somebody in between then gets through with a chance of 1 in 100 million.

use crate::format::{is_visible, Account, MAX_NAME};
use crate::pairing::{Exchange, Offer, Reply};
use crate::phone::FromPhone;
use crate::seal::{self, ComputerKey};
use crate::stored::{Administrator, Pairing};

pub struct Attempt {
    offer: Offer,
    key: ComputerKey,
    group: String,
    reply: Option<Reply>,
    /// The phone signed the exchange, so its digits can be asked for.
    confirmed: bool,
    typed: bool,
    stored: bool,
}

impl Attempt {
    /// A new key, a new id and a new random number: nothing of an earlier pairing is used again.
    pub fn new(host: &str, account: &Administrator) -> Result<Attempt, ring::error::Unspecified> {
        let key = ComputerKey::generate();
        let offer = Offer {
            computer: crate::pairing::random()?,
            computer_name: computer_name(host),
            account: Account { uid: account.uid, name: account.name.clone() },
            key: key.public(),
            random: crate::pairing::random()?,
        };
        Ok(Attempt { offer, key, group: account.group.into(), reply: None, confirmed: false, typed: false, stored: false })
    }

    /// The answer to something the phone said. Empty for whatever has no effect now.
    pub fn hear(&mut self, message: &[u8]) -> Vec<u8> {
        match (FromPhone::decode(message), &self.reply) {
            (Ok(FromPhone::Pair), None) => self.offer.commitment().to_vec(),
            // Sealing something shows whether the key it names is one.
            (Ok(FromPhone::Reply(reply)), None) if seal::paired(&self.key, &self.offer, &reply).is_ok() => {
                self.reply = Some(reply);
                self.offer.encode()
            }
            (Ok(FromPhone::Confirm(signature)), Some(reply)) => {
                self.confirmed |= Exchange::new(&self.offer, reply).is_confirmed(reply, &signature);
                Vec::new()
            }
            (Ok(FromPhone::IsPaired), Some(reply)) if self.stored => seal::paired(&self.key, &self.offer, reply).unwrap_or_default(),
            _ => Vec::new(),
        }
    }

    /// Whether the phone shows its digits now.
    pub fn is_confirmed(&self) -> bool {
        self.confirmed
    }

    /// The pairing to store, if these are the digits that the phone shows. Only the first entry
    /// counts, and none before the phone has signed.
    pub fn typed(&mut self, digits: &str) -> Option<Pairing> {
        let reply = self.reply.filter(|_| self.confirmed && !self.typed)?;
        self.typed = true;
        let plain = |text: &str| text.chars().filter(|c| !c.is_whitespace()).collect::<String>();
        if plain(digits) != plain(&Exchange::new(&self.offer, &reply).code()) {
            return None;
        }
        Some(Pairing {
            random: crate::pairing::random().ok()?,
            computer: self.offer.computer,
            key: ComputerKey::from_bytes(&self.key.to_bytes()).ok()?,
            account: self.offer.account.clone(),
            group: self.group.clone(),
            approve_key: reply.approve_key,
            read_key: reply.read_key,
        })
    }

    /// The pairing is on the disk, so the phone may hear of it.
    pub fn is_stored(&mut self) {
        self.stored = true;
    }
}

/// The name the phone shows. A host name that it couldn't show gives way to a plain one.
fn computer_name(host: &str) -> String {
    let host = host.trim();
    if is_visible(host, MAX_NAME) { host.into() } else { "Linux-computer".into() }
}
