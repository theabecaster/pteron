//! How the root program and `pteron-sudo` talk over their connection, and how `pteron-sudo`
//! talks to Beacon: frames of a length, a type and a body (`08-wire.md`, Part B).
//!
//! The root program believes nothing that comes this way. The other end is any program of the
//! account.

use crate::format::{put, Bad, Reader};
use crate::PROTOCOL;
use std::collections::VecDeque;

/// The longest frame after its length: the type and the longest sealed message.
pub const MAX_FRAME: usize = 1 + crate::seal::MAX_SEALED;
/// The longest thing the phone says, with room.
pub const MAX_FROM_PHONE: usize = 200;

/// A frame: the length of what follows, the type, the body.
pub fn frame(kind: u8, body: &[u8]) -> Vec<u8> {
    let mut w = Vec::with_capacity(5 + body.len());
    w.extend((1 + body.len() as u32).to_be_bytes());
    w.push(kind);
    w.extend(body);
    w
}

/// Puts frames together from bytes as they come.
#[derive(Default)]
pub struct Frames(Vec<u8>);

impl Frames {
    pub fn add(&mut self, bytes: &[u8]) {
        self.0.extend(bytes);
    }

    /// Whether `take` has something to say.
    pub fn has_one(&self) -> bool {
        self.0.first_chunk().is_some_and(|front| {
            let count = u32::from_be_bytes(*front) as usize;
            count == 0 || count > MAX_FRAME || self.0.len() >= 4 + count
        })
    }

    /// The next whole frame. A length that is not allowed is an error at once, before its body
    /// is here, so the other end can't make this grow.
    pub fn take(&mut self) -> Result<Option<(u8, Vec<u8>)>, Bad> {
        let Some(front) = self.0.first_chunk::<4>() else { return Ok(None) };
        let count = u32::from_be_bytes(*front) as usize;
        if count == 0 || count > MAX_FRAME {
            return Err(Bad::Length);
        }
        if self.0.len() < 4 + count {
            return Ok(None);
        }
        let whole: Vec<u8> = self.0.drain(..4 + count).collect();
        Ok(Some((whole[4], whole[5..].to_vec())))
    }
}

/// From `pteron-sudo` to the root program.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ToRoot {
    /// The words after `pteron-sudo`.
    Ask(Vec<String>),
    /// The result of an earlier request.
    Result(u32),
    /// What the phone said, as it came.
    FromPhone(Vec<u8>),
}

impl ToRoot {
    pub fn encode(&self) -> Vec<u8> {
        match self {
            ToRoot::Ask(words) => {
                let mut w = vec![PROTOCOL];
                w.extend((words.len() as u32).to_be_bytes());
                for word in words {
                    put(&mut w, word.as_bytes());
                }
                frame(1, &w)
            }
            ToRoot::Result(number) => frame(2, &[&[PROTOCOL], number.to_be_bytes().as_slice()].concat()),
            ToRoot::FromPhone(message) => frame(3, message),
        }
    }

    pub fn decode(kind: u8, body: &[u8]) -> Result<ToRoot, Bad> {
        let mut r = Reader(body);
        if kind == 3 {
            return if body.len() <= MAX_FROM_PHONE { Ok(ToRoot::FromPhone(body.to_vec())) } else { Err(Bad::TooLarge) };
        }
        r.version()?;
        let message = match kind {
            // Ends at the first word that isn't there, so a large count costs nothing.
            1 => ToRoot::Ask((0..r.u32()?).map(|_| r.text()).collect::<Result<_, _>>()?),
            2 => ToRoot::Result(r.u32()?),
            _ => return Err(Bad::Unknown),
        };
        r.end()?;
        Ok(message)
    }
}

/// How a command ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ending {
    Code(i32),
    Signal(i32),
}

impl Ending {
    pub(crate) fn encode(self) -> [u8; 5] {
        let (kind, number) = match self {
            Ending::Code(code) => (1, code),
            Ending::Signal(signal) => (2, signal),
        };
        let n = number.to_be_bytes();
        [kind, n[0], n[1], n[2], n[3]]
    }

    pub(crate) fn read(r: &mut Reader) -> Result<Ending, Bad> {
        let (kind, number) = (r.u8()?, r.u32()? as i32);
        match kind {
            1 => Ok(Ending::Code(number)),
            2 => Ok(Ending::Signal(number)),
            _ => Err(Bad::Unknown),
        }
    }
}

/// From the root program to `pteron-sudo`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FromRoot {
    /// Nothing ran and nothing will, and why.
    NotRun(String),
    /// The request has this number and waits for the phone.
    Waiting(u32),
    /// The answer to the last `FromPhone`.
    ToPhone(Vec<u8>),
    Started,
    Output(Vec<u8>),
    /// So many bytes of output are missing here.
    Gap(u64),
    /// The last word about a command.
    Ended(Ending),
    /// Nobody can say what became of the command, and why.
    NotKnown(String),
}

impl FromRoot {
    pub fn encode(&self) -> Vec<u8> {
        match self {
            FromRoot::NotRun(why) => frame(1, why.as_bytes()),
            FromRoot::Waiting(number) => frame(2, &number.to_be_bytes()),
            FromRoot::ToPhone(message) => frame(3, message),
            FromRoot::Started => frame(4, &[]),
            FromRoot::Output(bytes) => frame(5, bytes),
            FromRoot::Gap(count) => frame(6, &count.to_be_bytes()),
            FromRoot::Ended(ending) => frame(7, &ending.encode()),
            FromRoot::NotKnown(why) => frame(8, why.as_bytes()),
        }
    }

    pub fn decode(kind: u8, body: &[u8]) -> Result<FromRoot, Bad> {
        let mut r = Reader(body);
        let text = || String::from_utf8(body.to_vec()).map_err(|_| Bad::Text);
        let message = match kind {
            1 => return Ok(FromRoot::NotRun(text()?)),
            2 => FromRoot::Waiting(r.u32()?),
            3 => return Ok(FromRoot::ToPhone(body.to_vec())),
            4 => FromRoot::Started,
            5 => return Ok(FromRoot::Output(body.to_vec())),
            6 => FromRoot::Gap(u64::from_be_bytes(r.array()?)),
            7 => FromRoot::Ended(Ending::read(&mut r)?),
            8 => return Ok(FromRoot::NotKnown(text()?)),
            _ => return Err(Bad::Unknown),
        };
        r.end()?;
        Ok(message)
    }
}

/// What still has to go to a caller that may read slowly or not at all. A command never waits
/// for it: output that finds no room is counted and left out.
#[derive(Default)]
pub struct Outbox {
    waiting: VecDeque<u8>,
    lost: u64,
}

impl Outbox {
    /// Output beyond this is left out until half of it is gone.
    pub const MOST: usize = 256 * 1024;
    /// The most output in one frame.
    pub const PART: usize = 8 * 1024;

    pub fn is_empty(&self) -> bool {
        self.waiting.is_empty()
    }

    pub fn len(&self) -> usize {
        self.waiting.len()
    }

    /// A message that is never left out. There are only a few of them.
    pub fn say(&mut self, message: &FromRoot) {
        self.mark();
        self.waiting.extend(message.encode());
    }

    pub fn output(&mut self, bytes: &[u8]) {
        for part in bytes.chunks(Self::PART) {
            let most = if self.lost > 0 { Self::MOST / 2 } else { Self::MOST };
            if self.waiting.len() + part.len() > most {
                self.lost += part.len() as u64;
            } else {
                self.mark();
                self.waiting.extend(FromRoot::Output(part.to_vec()).encode());
            }
        }
    }

    fn mark(&mut self) {
        if self.lost > 0 {
            self.waiting.extend(FromRoot::Gap(self.lost).encode());
            self.lost = 0;
        }
    }

    /// The bytes to send next.
    pub fn front(&self) -> &[u8] {
        self.waiting.as_slices().0
    }

    /// Takes away what was sent.
    pub fn sent(&mut self, count: usize) {
        self.waiting.drain(..count);
    }
}

/// The end of a command's output, and how long all of it was.
#[derive(Default)]
pub struct Tail {
    kept: VecDeque<u8>,
    total: u64,
}

impl Tail {
    pub const MOST: usize = 64 * 1024;

    pub fn add(&mut self, bytes: &[u8]) {
        self.total += bytes.len() as u64;
        let bytes = &bytes[bytes.len().saturating_sub(Self::MOST)..];
        self.kept.drain(..(self.kept.len() + bytes.len()).saturating_sub(Self::MOST));
        self.kept.extend(bytes);
    }

    pub fn total(&self) -> u64 {
        self.total
    }

    pub fn bytes(&mut self) -> &[u8] {
        self.kept.make_contiguous()
    }
}
