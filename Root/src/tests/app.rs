//! What only the app does with the messages, and the program never: reading what the computer
//! says, and writing what the phone says. For the tests here and for the stand-in
//! (`examples/stand_in`), which is why it uses only what the library shows to others.

use pteron_root::format::{Account, Asked, Bad, Request, Word, MAX_NAME};
use pteron_root::pairing::{Offer, PublicKey};
use pteron_root::phone::FromPhone;

/// The oldest program that the app takes a request from (`RootVersion.oldest`).
pub const OLDEST: [u16; 3] = [1, 0, 0];

pub trait Read: Sized {
    /// The message, if this is the one way to write it.
    fn decode(bytes: &[u8]) -> Result<Self, Bad>;
}

pub trait Write {
    fn encode(&self) -> Vec<u8>;
}

/// Takes values off the front of a message.
struct Parts<'a>(&'a [u8]);

impl<'a> Parts<'a> {
    fn take(&mut self, count: usize) -> Result<&'a [u8], Bad> {
        let (front, rest) = self.0.split_at_checked(count).ok_or(Bad::Length)?;
        self.0 = rest;
        Ok(front)
    }

    fn array<const N: usize>(&mut self) -> Result<[u8; N], Bad> {
        Ok(self.take(N)?.try_into().unwrap())
    }

    fn u16(&mut self) -> Result<u16, Bad> {
        Ok(u16::from_be_bytes(self.array()?))
    }

    fn u32(&mut self) -> Result<u32, Bad> {
        Ok(u32::from_be_bytes(self.array()?))
    }

    fn text(&mut self) -> Result<String, Bad> {
        let count = self.u32()? as usize;
        String::from_utf8(self.take(count)?.to_vec()).map_err(|_| Bad::Text)
    }

    /// The message that was read, if nothing follows and `again`, which is how it is written,
    /// gives the same bytes. That covers the version and every rule that the writer has.
    fn whole<T>(&self, message: T, again: Result<Vec<u8>, Bad>, bytes: &[u8]) -> Result<T, Bad> {
        match again? {
            _ if !self.0.is_empty() => Err(Bad::Length),
            again if again == bytes => Ok(message),
            _ => Err(Bad::Unknown),
        }
    }
}

impl Read for Request {
    fn decode(bytes: &[u8]) -> Result<Request, Bad> {
        let mut r = Parts(bytes);
        r.take(1)?;
        let request = Request {
            program_version: [r.u16()?, r.u16()?, r.u16()?],
            surroundings: r.u16()?,
            computer: r.array()?,
            account: Account { uid: r.u32()?, name: r.text()? },
            id: r.array()?,
            file: r.text()?,
            arguments: (0..r.u16()?).map(|_| r.text()).collect::<Result<_, _>>()?,
        };
        let again = request.encode();
        r.whole(request, again, bytes)
    }
}

impl Read for Asked {
    fn decode(bytes: &[u8]) -> Result<Asked, Bad> {
        let mut r = Parts(bytes);
        let asked = Asked { seconds: r.u16()?, request: Request::decode(r.0)? };
        // Refuses a time that is too long.
        asked.encode()?;
        Ok(asked)
    }
}

impl Read for Word {
    fn decode(bytes: &[u8]) -> Result<Word, Bad> {
        if bytes.len() != 2 {
            return Err(Bad::Length);
        }
        [Word::Started, Word::NotRun, Word::Paired].into_iter().find(|word| word.encode() == bytes).ok_or(Bad::Unknown)
    }
}

impl Read for Offer {
    fn decode(bytes: &[u8]) -> Result<Offer, Bad> {
        let mut r = Parts(bytes);
        r.take(1)?;
        let offer = Offer {
            computer: r.array()?,
            computer_name: r.text()?,
            account: Account { uid: r.u32()?, name: r.text()? },
            key: PublicKey(r.array()?),
            random: r.array()?,
        };
        if [&offer.computer_name, &offer.account.name].iter().any(|n| n.is_empty() || n.len() > MAX_NAME || !n.bytes().all(|b| b.is_ascii_graphic())) {
            return Err(Bad::Text);
        }
        if offer.key.0[0] != 4 {
            return Err(Bad::Unknown);
        }
        let again = Ok(offer.encode());
        r.whole(offer, again, bytes)
    }
}

impl Write for FromPhone {
    fn encode(&self) -> Vec<u8> {
        let (kind, body) = match self {
            FromPhone::Ask(question) => (1, question.to_vec()),
            FromPhone::Approve { about, signature } => (2, [about.0.as_slice(), signature].concat()),
            FromPhone::Deny(about) => (3, about.0.to_vec()),
            FromPhone::Pair => (4, vec![]),
            FromPhone::Reply(reply) => (5, reply.encode()),
            FromPhone::Confirm(signature) => (6, signature.to_vec()),
            FromPhone::IsPaired => (7, vec![]),
        };
        [&[1, kind], body.as_slice()].concat()
    }
}
