//! The request a person approves, and the computer's words about it, as bytes.
//!
//! Numbers are big-endian. A text or a list has its length in front (four bytes for a text,
//! two for a list). The order is fixed and nothing may follow, so one request has exactly one
//! encoding, and its hash is its identity.

use crate::{hash, PROTOCOL};

/// The input a command can be given.
pub const MAX_INPUT: usize = 16 * 1024;
/// Arguments, folder and input together.
pub const MAX_CONTENT: usize = 24 * 1024;
/// How many changeable paths a request can name. A request with more is refused, not cut.
pub const MAX_CHANGEABLE: usize = 32;
/// A whole request as bytes. Sealed and as Base64 it stays under Rex's 64 KiB for a message.
pub const MAX_REQUEST: usize = 40_000;

/// Why bytes or values are no valid message.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Bad {
    /// It ended early, or something followed the end.
    Length,
    /// Another protocol version, or a value this version doesn't know.
    Unknown,
    /// A text that isn't UTF-8, has a NUL, is empty where it can't be, or is no clean path.
    Text,
    /// Over one of the limits above.
    TooLarge,
}

/// How far a command reaches. `Full` is the default; `Plain` is only for a program on the
/// short, tested list of those that start no other program and read no settings.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reach {
    Plain,
    Full,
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
    /// Which fixed set of environment, groups, umask and limits the command starts with.
    pub surroundings: u16,
    pub computer: [u8; 16],
    pub account: Account,
    /// New random bytes for each request, so no two have the same identity.
    pub id: [u8; 32],
    /// The file that is started, with every link resolved.
    pub file: String,
    /// The whole argument list. The first is the name as it was typed, which is also the name
    /// the program is started under: many programs choose what they do by it.
    pub arguments: Vec<String>,
    pub folder: String,
    pub input: Vec<u8>,
    pub reach: Reach,
    /// Arguments and folders the account could still change.
    pub changeable: Vec<String>,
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
        put_list(&mut w, &self.arguments)?;
        put(&mut w, self.folder.as_bytes());
        put(&mut w, &self.input);
        w.push(match self.reach {
            Reach::Plain => 1,
            Reach::Full => 2,
        });
        put_list(&mut w, &self.changeable)?;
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
            arguments: r.list()?,
            folder: r.text()?,
            input: r.bytes()?.to_vec(),
            reach: match r.u8()? {
                1 => Reach::Plain,
                2 => Reach::Full,
                _ => return Err(Bad::Unknown),
            },
            changeable: r.list()?,
        };
        r.end()?;
        request.check()?;
        Ok(request)
    }

    pub fn identity(&self) -> Result<Identity, Bad> {
        Ok(Identity(hash("pteron-root-request-v1\n", &[&self.encode()?])))
    }

    fn check(&self) -> Result<(), Bad> {
        let content = self.arguments.iter().map(String::len).sum::<usize>() + self.folder.len() + self.input.len();
        if self.input.len() > MAX_INPUT || content > MAX_CONTENT || self.changeable.len() > MAX_CHANGEABLE {
            return Err(Bad::TooLarge);
        }
        let texts = self.arguments.iter().chain(&self.changeable).chain([&self.account.name]);
        if texts.clone().any(|t| t.contains('\0')) || self.account.name.is_empty() {
            return Err(Bad::Text);
        }
        if self.arguments.first().is_none_or(String::is_empty) || !is_clean_path(&self.file) || !is_clean_path(&self.folder) {
            return Err(Bad::Text);
        }
        Ok(())
    }
}

/// Whether a path is absolute and already resolved as far as its text can show: no empty,
/// `.` or `..` part and no slash at the end.
fn is_clean_path(path: &str) -> bool {
    path == "/"
        || !path.contains('\0')
            && path.strip_prefix('/').is_some_and(|rest| rest.split('/').all(|part| !matches!(part, "" | "." | "..")))
}

/// What the computer says about a request after it sent it. Each is sealed for the phone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Word {
    /// The request still waits: the phone's own random bytes back, and the seconds left.
    Waiting { question: [u8; 16], seconds: u16 },
    Started,
    /// The command itself ended, with its exit code.
    Exited(u8),
    /// A signal ended the command.
    Killed(u8),
    Cancelled,
    Refused,
}

impl Word {
    pub fn encode(self) -> Vec<u8> {
        let mut w = vec![PROTOCOL];
        match self {
            Word::Waiting { question, seconds } => {
                w.push(1);
                w.extend(question);
                w.extend(seconds.to_be_bytes());
            }
            Word::Started => w.push(2),
            Word::Exited(code) => w.extend([3, code]),
            Word::Killed(signal) => w.extend([4, signal]),
            Word::Cancelled => w.push(5),
            Word::Refused => w.push(6),
        }
        w
    }

    pub fn decode(bytes: &[u8]) -> Result<Word, Bad> {
        let mut r = Reader(bytes);
        r.version()?;
        let word = match r.u8()? {
            1 => Word::Waiting { question: r.array()?, seconds: r.u16()? },
            2 => Word::Started,
            3 => Word::Exited(r.u8()?),
            4 => Word::Killed(r.u8()?),
            5 => Word::Cancelled,
            6 => Word::Refused,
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

fn put_list(w: &mut Vec<u8>, texts: &[String]) -> Result<(), Bad> {
    w.extend(u16::try_from(texts.len()).map_err(|_| Bad::TooLarge)?.to_be_bytes());
    for text in texts {
        put(w, text.as_bytes());
    }
    Ok(())
}

/// Reads values off the front of a message.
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

    fn list(&mut self) -> Result<Vec<String>, Bad> {
        (0..self.u16()?).map(|_| self.text()).collect()
    }

    pub fn version(&mut self) -> Result<(), Bad> {
        if self.u8()? == PROTOCOL { Ok(()) } else { Err(Bad::Unknown) }
    }

    pub fn end(&self) -> Result<(), Bad> {
        if self.0.is_empty() { Ok(()) } else { Err(Bad::Length) }
    }
}
