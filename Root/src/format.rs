//! The request a person approves, and the computer's words about it, as bytes.
//!
//! Numbers are big-endian. A text has its length in front (four bytes), a list its count (two).
//! The order is fixed and nothing may follow, so one request has exactly one encoding, and its
//! hash is its identity.

use crate::{hash, PROTOCOL};

/// A whole request as bytes. With what `Asked` and the padding add it is eight blocks.
pub const MAX_REQUEST: usize = 8000;
/// The longest name of a computer or an account.
pub const MAX_NAME: usize = 64;
/// How long a request can be approved.
pub const SECONDS: u16 = 90;

/// Why bytes or values are no valid message.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Bad {
    /// It ended early, or something followed the end.
    Length,
    /// Another protocol version, or a value this version doesn't know.
    Unknown,
    /// A text with anything but visible ASCII, an empty one, or no clean path.
    Text,
    /// Over one of the limits above.
    TooLarge,
    /// Not sealed by that computer, for that phone, about that.
    Seal,
}

/// The account a command is asked for by.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Account {
    pub uid: u32,
    pub name: String,
}

/// One command, whole: what the sheet shows, what the phone signs and what is started.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    /// The root program's version, so the app can refuse one known to be unsafe.
    pub program_version: [u16; 3],
    /// Which fixed set of folder, input, environment, groups, umask and limits the command
    /// starts with. The app shows folder and input from it and refuses a number it doesn't know.
    pub surroundings: u16,
    pub computer: [u8; 16],
    pub account: Account,
    /// New random bytes for each request, so no two have the same identity.
    pub id: [u8; 32],
    /// The file that is started, with every link resolved.
    pub file: String,
    /// The whole argument list. The first is the name the program is started under.
    pub arguments: Vec<String>,
}

/// The SHA-256 of a request's bytes. Everything said about a request later carries it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Identity(pub [u8; 32]);

impl Request {
    /// The request as bytes, or why it can't be one.
    pub fn encode(&self) -> Result<Vec<u8>, Bad> {
        self.check()?;
        let mut w = vec![PROTOCOL];
        for part in self.program_version {
            w.extend(part.to_be_bytes());
        }
        w.extend(self.surroundings.to_be_bytes());
        w.extend(self.computer);
        w.extend(self.account.uid.to_be_bytes());
        put(&mut w, self.account.name.as_bytes());
        w.extend(self.id);
        put(&mut w, self.file.as_bytes());
        w.extend(u16::try_from(self.arguments.len()).map_err(|_| Bad::TooLarge)?.to_be_bytes());
        for argument in &self.arguments {
            put(&mut w, argument.as_bytes());
        }
        if w.len() > MAX_REQUEST {
            return Err(Bad::TooLarge);
        }
        Ok(w)
    }

    pub fn decode(bytes: &[u8]) -> Result<Request, Bad> {
        if bytes.len() > MAX_REQUEST {
            return Err(Bad::TooLarge);
        }
        let mut r = Reader(bytes);
        r.version()?;
        let request = Request {
            program_version: [r.u16()?, r.u16()?, r.u16()?],
            surroundings: r.u16()?,
            computer: r.array()?,
            account: Account { uid: r.u32()?, name: r.text()? },
            id: r.array()?,
            file: r.text()?,
            arguments: (0..r.u16()?).map(|_| r.text()).collect::<Result<_, _>>()?,
        };
        r.end()?;
        request.check()?;
        Ok(request)
    }

    pub fn identity(&self) -> Result<Identity, Bad> {
        Ok(Identity(hash("pteron-root-request-v1\n", &[&self.encode()?])))
    }

    fn check(&self) -> Result<(), Bad> {
        let arguments = !self.arguments.is_empty() && self.arguments.iter().all(|a| is_visible(a, MAX_REQUEST));
        if arguments && is_visible(&self.account.name, MAX_NAME) && is_clean_path(&self.file) {
            Ok(())
        } else {
            Err(Bad::Text)
        }
    }
}

/// Whether a text looks on a screen like what it is: visible ASCII only. So no space can make
/// one argument look like two, and nothing can turn, hide or imitate a character.
pub(crate) fn is_visible(text: &str, most: usize) -> bool {
    (1..=most).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_graphic())
}

/// Whether a file's path is absolute, visible and already resolved as far as its text can show:
/// no empty, `.` or `..` part and no slash at the end.
fn is_clean_path(path: &str) -> bool {
    is_visible(path, MAX_REQUEST)
        && path.strip_prefix('/').is_some_and(|rest| rest.split('/').all(|part| !matches!(part, "" | "." | "..")))
}

/// What the phone gets when it asks for the request that waits: the seconds left to approve it,
/// and the request.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Asked {
    pub seconds: u16,
    pub request: Request,
}

impl Asked {
    pub fn encode(&self) -> Result<Vec<u8>, Bad> {
        if self.seconds > SECONDS {
            return Err(Bad::Unknown);
        }
        Ok([self.seconds.to_be_bytes().as_slice(), &self.request.encode()?].concat())
    }

    pub fn decode(bytes: &[u8]) -> Result<Asked, Bad> {
        let mut r = Reader(bytes);
        let seconds = r.u16()?;
        if seconds > SECONDS {
            return Err(Bad::Unknown);
        }
        Ok(Asked { seconds, request: Request::decode(r.0)? })
    }
}

/// What the computer says after a signature arrived.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Word {
    Started,
    /// Nothing was started, and this request never will be.
    NotRun,
    /// The pairing is stored on the computer.
    Paired,
}

impl Word {
    pub fn encode(self) -> [u8; 2] {
        let word = match self {
            Word::Started => 1,
            Word::NotRun => 2,
            Word::Paired => 3,
        };
        [PROTOCOL, word]
    }

    pub fn decode(bytes: &[u8]) -> Result<Word, Bad> {
        let mut r = Reader(bytes);
        r.version()?;
        let word = match r.u8()? {
            1 => Word::Started,
            2 => Word::NotRun,
            3 => Word::Paired,
            _ => return Err(Bad::Unknown),
        };
        r.end()?;
        Ok(word)
    }
}

/// Appends bytes with their length in front.
pub(crate) fn put(w: &mut Vec<u8>, bytes: &[u8]) {
    w.extend((bytes.len() as u32).to_be_bytes());
    w.extend(bytes);
}

/// Reads values off the front of a message. It copies only bytes that are there, so a length
/// that promises more costs nothing.
pub(crate) struct Reader<'a>(pub &'a [u8]);

impl<'a> Reader<'a> {
    fn take(&mut self, count: usize) -> Result<&'a [u8], Bad> {
        let (front, rest) = self.0.split_at_checked(count).ok_or(Bad::Length)?;
        self.0 = rest;
        Ok(front)
    }

    pub fn array<const N: usize>(&mut self) -> Result<[u8; N], Bad> {
        Ok(self.take(N)?.try_into().expect("took N bytes"))
    }

    pub fn u8(&mut self) -> Result<u8, Bad> {
        Ok(self.array::<1>()?[0])
    }

    pub fn u16(&mut self) -> Result<u16, Bad> {
        Ok(u16::from_be_bytes(self.array()?))
    }

    pub fn u32(&mut self) -> Result<u32, Bad> {
        Ok(u32::from_be_bytes(self.array()?))
    }

    pub fn bytes(&mut self) -> Result<&'a [u8], Bad> {
        let count = self.u32()? as usize;
        self.take(count)
    }

    pub fn text(&mut self) -> Result<String, Bad> {
        String::from_utf8(self.bytes()?.to_vec()).map_err(|_| Bad::Text)
    }

    pub fn version(&mut self) -> Result<(), Bad> {
        if self.u8()? == PROTOCOL { Ok(()) } else { Err(Bad::Unknown) }
    }

    pub fn end(&self) -> Result<(), Bad> {
        if self.0.is_empty() { Ok(()) } else { Err(Bad::Length) }
    }
}
