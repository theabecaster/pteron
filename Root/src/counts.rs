//! The number of the next request, and the pauses that keep an agent from asking again and
//! again (plan 08, 5.5). Times are seconds since the computer started, sleep included.

use crate::format::{Bad, Reader};

/// How long nothing can be asked after a Deny, and how far back requests count.
const PAUSE: u64 = 10 * 60;
/// So many requests without an approval within that time have the effect of a Deny.
const MOST: usize = 3;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Counts {
    number: u32,
    /// Nothing can be asked before this time.
    until: u64,
    /// When the last requests without an approval were made. 0: none.
    unanswered: [u64; MOST],
}

impl Counts {
    /// Its length as bytes. It is always the same, so that it can be written over in place, which
    /// needs no room on a full disk.
    pub const LENGTH: usize = 4 + 8 + 8 * MOST;

    /// After a start of the computer. The first number is random, so that one from before is
    /// most likely unknown and not somebody else's.
    pub fn new(random: u32) -> Counts {
        Counts { number: 1000 + random % 1_000_000, until: 0, unanswered: [0; MOST] }
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut w = self.number.to_be_bytes().to_vec();
        w.extend(self.until.to_be_bytes());
        w.extend(self.unanswered.iter().flat_map(|t| t.to_be_bytes()));
        w
    }

    pub fn decode(bytes: &[u8]) -> Result<Counts, Bad> {
        let mut r = Reader(bytes);
        let mut counts = Counts { number: r.u32()?, until: u64::from_be_bytes(r.array()?), unanswered: [0; MOST] };
        for time in &mut counts.unanswered {
            *time = u64::from_be_bytes(r.array()?);
        }
        r.end()?;
        Ok(counts)
    }

    /// How many more minutes nothing can be asked, if so.
    pub fn paused(&self, now: u64) -> Option<u64> {
        (self.until > now).then(|| (self.until - now).div_ceil(60))
    }

    /// A request is made now, and this is its number. It counts as unanswered from here on, so
    /// that a program that is killed counts as well.
    pub fn ask(&mut self, now: u64) -> u32 {
        self.number = self.number.wrapping_add(1);
        self.unanswered.rotate_left(1);
        self.unanswered[MOST - 1] = now.max(1);
        self.limit(now);
        self.number
    }

    /// The person approved.
    pub fn approved(&mut self) {
        (self.until, self.unanswered) = (0, [0; MOST]);
    }

    pub fn denied(&mut self, now: u64) {
        (self.until, self.unanswered) = (now + PAUSE, [0; MOST]);
    }

    /// The request ended without an answer.
    pub fn unanswered(&mut self, now: u64) {
        self.limit(now);
    }

    fn limit(&mut self, now: u64) {
        if self.unanswered[0] > 0 && self.unanswered[0] + PAUSE > now {
            self.until = now + PAUSE;
        }
    }
}
