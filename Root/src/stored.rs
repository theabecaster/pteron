//! The pairing as the computer keeps it, in a file that only root can read.

use crate::format::{is_visible, put, Account, Bad, Reader, MAX_NAME};
use crate::pairing::PublicKey;
use crate::seal::ComputerKey;
use crate::PROTOCOL;

/// Who may ask on this computer, and which phone answers.
pub struct Pairing {
    /// New for each pairing. So two of them are never the same bytes, even with the same phone.
    pub random: [u8; 32],
    pub computer: [u8; 16],
    pub key: ComputerKey,
    pub account: Account,
    /// The administrators' group the account was in: `sudo` or `wheel`.
    pub group: String,
    pub approve_key: PublicKey,
    pub read_key: PublicKey,
}

/// An account that is an administrator of this computer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Administrator {
    pub uid: u32,
    /// Its first group.
    pub gid: u32,
    pub name: String,
    pub home: String,
    /// What makes it an administrator: `sudo` or `wheel`.
    pub group: &'static str,
}

impl Administrator {
    /// The account with this uid, by what `/etc/passwd` and `/etc/group` say, or why it can't be
    /// paired.
    pub fn find(uid: u32, passwd: &str, group: &str) -> Result<Administrator, String> {
        if uid == 0 {
            return Err("This is for the account whose programs will ask, and that can't be root.".into());
        }
        let account = passwd.lines().find_map(|line| match line.split(':').collect::<Vec<_>>()[..] {
            [name, _, number, gid, _, home, ..] if number.parse() == Ok(uid) => Some((name, gid.parse().ok()?, home)),
            _ => None,
        });
        let Some((name, gid, home)) = account else {
            return Err(format!("There is no account with the number {uid} in /etc/passwd."));
        };
        if !is_visible(name, MAX_NAME) {
            return Err("The iPhone can't show the name of this account.".into());
        }
        let Some(group) = ["sudo", "wheel"].into_iter().find(|name_of| is_in(name, uid, name_of, passwd, group)) else {
            return Err(format!("{name} isn't an administrator of this computer."));
        };
        Ok(Administrator { uid, gid, name: name.into(), home: home.into(), group })
    }
}

/// Whether the account has this name and uid and is in the group, as its first one or as a member.
fn is_in(name: &str, uid: u32, group_name: &str, passwd: &str, group: &str) -> bool {
    let entry = |text: &str, name: &str| -> Option<Vec<String>> {
        let fields = |line: &str| line.split(':').map(String::from).collect::<Vec<_>>();
        text.lines().map(fields).find(|f| f[0] == name)
    };
    let (Some(account), Some(group)) = (entry(passwd, name), entry(group, group_name)) else { return false };
    let ([_, _, number, first, ..], [_, _, gid, members]) = (&account[..], &group[..]) else { return false };
    number.parse() == Ok(uid) && (first == gid || members.split(',').any(|m| m == name))
}

impl Pairing {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = vec![PROTOCOL];
        w.extend(self.random);
        w.extend(self.computer);
        w.extend(self.key.to_bytes());
        w.extend(self.account.uid.to_be_bytes());
        put(&mut w, self.account.name.as_bytes());
        put(&mut w, self.group.as_bytes());
        w.extend(self.approve_key.0);
        w.extend(self.read_key.0);
        w
    }

    pub fn decode(bytes: &[u8]) -> Result<Pairing, Bad> {
        let mut r = Reader(bytes);
        r.version()?;
        let pairing = Pairing {
            random: r.array()?,
            computer: r.array()?,
            key: ComputerKey::from_bytes(&r.array()?)?,
            account: Account { uid: r.u32()?, name: r.text()? },
            group: r.text()?,
            approve_key: PublicKey::read(&mut r)?,
            read_key: PublicKey::read(&mut r)?,
        };
        r.end()?;
        let named = is_visible(&pairing.account.name, MAX_NAME) && is_visible(&pairing.group, MAX_NAME);
        // Root needs nobody's approval, and one key for both would let opening stand in for Face ID.
        if !named || pairing.account.uid == 0 || pairing.approve_key == pairing.read_key {
            return Err(Bad::Unknown);
        }
        Ok(pairing)
    }

    /// Whether the account still is who it was when it was paired and still an administrator,
    /// by what `/etc/passwd` and `/etc/group` say.
    pub fn stands(&self, passwd: &str, group: &str) -> bool {
        is_in(&self.account.name, self.account.uid, &self.group, passwd, group)
    }
}
