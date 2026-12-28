//! Every reader gets changed and random bytes, a fixed number of them from a fixed start, so a
//! failure can be repeated. None may panic, and what one accepts must be the only way to write
//! that message: else two different texts could have one meaning, or one identity two texts.

use super::*;
use crate::format::{Asked, Bad, Word};
use crate::frame::{frame, Ending, Frames, FromRoot, ToRoot};
use crate::pairing::{Offer, Reply};
use crate::phone::FromPhone;
use crate::stored::Pairing;

const ROUNDS: usize = 1_000_000;

struct Dice(u64);

impl Dice {
    /// xorshift64*
    fn roll(&mut self, below: usize) -> usize {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        (self.0.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 33) as usize % below
    }

    fn change(&mut self, bytes: &mut Vec<u8>) {
        const ODD: [u8; 10] = [0, 1, 2, 4, 127, 128, 255, b'/', b'.', b' '];
        let at = self.roll(bytes.len() + 1);
        match self.roll(7) {
            0 => bytes.truncate(at),
            1 => bytes.insert(at, self.roll(256) as u8),
            2 if at < bytes.len() => bytes[at] ^= 1 << self.roll(8),
            3 if at < bytes.len() => bytes[at] = ODD[self.roll(ODD.len())],
            4 if at < bytes.len() => drop(bytes.remove(at)),
            5 => {
                // A piece again, or somewhere else: lengths and texts that don't belong together.
                let from = self.roll(bytes.len() + 1);
                let piece = bytes[from..(from + self.roll(40)).min(bytes.len())].to_vec();
                bytes.splice(at..at, piece);
            }
            _ => bytes.extend((0..self.roll(9)).map(|_| 0)),
        }
    }
}

fn throw<T>(good: &[Vec<u8>], read: impl Fn(&[u8]) -> Result<T, Bad>, write: impl Fn(&T) -> Vec<u8>) {
    let mut dice = Dice(0x5eed_0000_0000_0001);
    let mut accepted = 0;
    for _ in 0..ROUNDS {
        let mut bytes = good[dice.roll(good.len())].clone();
        for _ in 0..=dice.roll(4) {
            dice.change(&mut bytes);
        }
        if let Ok(message) = read(&bytes) {
            accepted += 1;
            assert_eq!(write(&message), bytes);
        }
    }
    // The changes are small enough that some stay valid; else this would test little.
    assert!(accepted > ROUNDS / 1000, "only {accepted} were accepted");
}

#[test]
fn no_reader_panics_or_takes_two_forms_of_one_message() {
    let (_, one) = phone();
    let (_, two) = phone();
    let account = Account { uid: 1000, name: "sam".into() };
    let offer = Offer { computer: count(0), computer_name: "studio".into(), account, key: one, random: [7; 32] };
    let reply = Reply { approve_key: one, read_key: two, random: [9; 32] };
    let about = request().identity().unwrap();
    throw(&[Asked { seconds: 75, request: request() }.encode().unwrap()], Asked::decode, |a| a.encode().unwrap());
    throw(&[offer.encode()], Offer::decode, Offer::encode);
    throw(&[reply.encode()], Reply::decode, Reply::encode);
    throw(&[Word::Started.encode().to_vec(), Word::Paired.encode().to_vec()], Word::decode, |w| w.encode().to_vec());
    let from_phone = [FromPhone::Ask([1; 16]), FromPhone::Approve { about, signature: [5; 64] }, FromPhone::Deny(about), FromPhone::Pair, FromPhone::Reply(reply)];
    throw(&from_phone.map(|m| m.encode()), FromPhone::decode, FromPhone::encode);
    // Between the caller's side and the root program, with the type in front.
    let split = |bytes: &[u8]| bytes.split_first().map(|(kind, body)| (*kind, body.to_vec())).ok_or(Bad::Length);
    let to_root = [ToRoot::Ask(["apt-get", "update"].map(String::from).to_vec()), ToRoot::Result(4821), ToRoot::FromPhone(vec![1, 4])];
    throw(&to_root.map(|m| m.encode()[4..].to_vec()), |b| split(b).and_then(|(kind, body)| ToRoot::decode(kind, &body)), |m| m.encode()[4..].to_vec());
    let from_root = [FromRoot::Waiting(4821), FromRoot::Started, FromRoot::Gap(7), FromRoot::Ended(Ending::Signal(9)), FromRoot::NotRun("no".into())];
    throw(&from_root.map(|m| m.encode()[4..].to_vec()), |b| split(b).and_then(|(kind, body)| FromRoot::decode(kind, &body)), |m| m.encode()[4..].to_vec());
    throw(&[super::serving::pairing().encode()], Pairing::decode, Pairing::encode);
}

#[test]
fn frames_come_out_as_they_went_in_however_they_are_cut() {
    let mut dice = Dice(0x5eed_0000_0000_0003);
    for _ in 0..20_000 {
        let sent: Vec<(u8, Vec<u8>)> = (0..dice.roll(6)).map(|i| (i as u8, vec![dice.roll(256) as u8; dice.roll(60)])).collect();
        let mut bytes: Vec<u8> = sent.iter().flat_map(|(kind, body)| frame(*kind, body)).collect();
        let mut frames = Frames::default();
        let mut got = Vec::new();
        while !bytes.is_empty() {
            let rest = bytes.split_off(dice.roll(bytes.len()) + 1);
            frames.add(&bytes);
            bytes = rest;
            while frames.has_one() {
                got.push(frames.take().unwrap().unwrap());
            }
            assert_eq!(frames.take(), Ok(None));
        }
        assert_eq!(got, sent);
    }
}

#[test]
fn the_list_takes_only_words_that_can_be_shown() {
    use crate::list::{check, Tool};
    let good = [
        "apt-get install -y ripgrep=1.2-3 g++:amd64", "apt-get remove -y -qq foo", "dnf install -y foo-1.2-3.fc45.x86_64", "dnf upgrade -y",
        "pacman -Syu --noconfirm --needed foo", "systemctl enable --now nginx.service", "systemctl restart docker php8.3-fpm",
    ];
    let good: Vec<Vec<u8>> = good.iter().map(|line| line.as_bytes().to_vec()).collect();
    let mut dice = Dice(0x5eed_0000_0000_0002);
    let mut accepted = 0;
    for _ in 0..ROUNDS {
        let mut line = good[dice.roll(good.len())].clone();
        for _ in 0..=dice.roll(3) {
            dice.change(&mut line);
        }
        let words: Vec<String> = String::from_utf8_lossy(&line).split(' ').map(String::from).collect();
        if let Ok(listed) = check(&words, &Tool::ALL) {
            accepted += 1;
            for word in listed.arguments() {
                let plain = |c: char| c.is_ascii_alphanumeric() || "-_.:=+~^".contains(c);
                assert!(!word.is_empty() && word.chars().all(plain), "{word:?}");
            }
            // Asking again with what was shown gives the same.
            assert_eq!(check(listed.arguments(), &Tool::ALL).as_ref(), Ok(&listed));
        }
    }
    assert!(accepted > ROUNDS / 100, "only {accepted} were accepted");
}
