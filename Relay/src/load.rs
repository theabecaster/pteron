//! How busy this computer is, in one word for `helper_status`: short of processor or memory, or
//! not. A figure would mislead: a load of 8 is nothing on one computer and too much on another.
//!
//! Read when a phone asks and at no other time. The readings (`idle::Sense::load`) come from the
//! kernel in microseconds, so they are taken on Beacon's one thread. Windows has no average, only
//! counters that grow: there it is what passed between two readings, and the wait for a second
//! one, when the last is too old, is a timer's.

use std::time::{Duration, Instant};

/// Busy from this much waiting work for each processor, on average over the last minute.
const LOAD: f64 = 1.0;
/// Busy from this share of the processors' time, where there is no such average.
const TIME: f64 = 0.9;
/// The shortest time between two readings of the counters that says something.
pub const SPAN: Duration = Duration::from_millis(250);
/// A reading of the counters older than this says nothing about now.
const OLD: Duration = Duration::from_secs(300);

/// What the system says at one moment. None: it could not be read.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Sample {
    pub cpu: Option<Cpu>,
    /// It is short of memory.
    pub memory_short: Option<bool>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
#[allow(dead_code)] // a system gives one of the two
pub enum Cpu {
    /// The 1-minute load average for each processor.
    Load(f64),
    /// The processors' busy time and all their time since the start, in any unit.
    Times { busy: u64, all: u64 },
}

#[derive(Debug, PartialEq)]
pub enum Reading {
    /// Busy or not; None: that can't be told.
    Is(Option<bool>),
    /// Read again after `SPAN`.
    Again,
}

/// The counters as they were read last, and what they said.
#[derive(Default)]
pub struct Meter(Option<(Instant, u64, u64, Option<bool>)>);

impl Meter {
    pub fn read(&mut self, sample: Sample, now: Instant) -> Reading {
        let cpu = match sample.cpu {
            None => None,
            Some(Cpu::Load(load)) => load.is_finite().then_some(load >= LOAD),
            Some(Cpu::Times { busy, all }) => match self.0 {
                Some((at, _, _, said)) if now.saturating_duration_since(at) < SPAN => {
                    if said.is_none() {
                        return Reading::Again;
                    }
                    said
                }
                last => {
                    let said = last.filter(|(at, ..)| now.saturating_duration_since(*at) < OLD).and_then(|(_, busy_then, all_then, _)| {
                        let (busy, all) = (busy.checked_sub(busy_then)?, all.checked_sub(all_then)?);
                        (all > 0).then(|| busy as f64 / all as f64 > TIME)
                    });
                    self.0 = Some((now, busy, all, said));
                    if said.is_none() {
                        return Reading::Again;
                    }
                    said
                }
            },
        };
        // Without one of the two it can only be told that it is busy.
        Reading::Is(match (cpu, sample.memory_short) {
            (Some(true), _) | (_, Some(true)) => Some(true),
            (Some(false), Some(false)) => Some(false),
            _ => None,
        })
    }
}

/// Linux's reading, from `/proc/loadavg` and `/proc/meminfo`. Short of memory: less than a tenth
/// is available.
#[cfg(any(target_os = "linux", test))]
pub fn linux(loadavg: &str, meminfo: &str, processors: usize) -> Sample {
    let load = loadavg.split_whitespace().next().and_then(|l| l.parse::<f64>().ok());
    let kb = |name: &str| meminfo.lines().find_map(|l| l.strip_prefix(name)?.strip_prefix(':')?.split_whitespace().next()?.parse::<u64>().ok());
    Sample {
        cpu: load.map(|l| Cpu::Load(l / processors.max(1) as f64)),
        memory_short: kb("MemTotal").zip(kb("MemAvailable")).map(|(all, free)| free < all / 10),
    }
}

/// The processors this computer has for programs.
#[cfg(unix)]
pub fn processors() -> usize {
    std::thread::available_parallelism().map_or(1, |n| n.get())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn busy_is_short_of_processor_or_of_memory() {
        let is = |load: Option<f64>, memory_short: Option<bool>| Meter::default().read(Sample { cpu: load.map(Cpu::Load), memory_short }, Instant::now());
        assert_eq!(is(Some(0.99), Some(false)), Reading::Is(Some(false)));
        assert_eq!(is(Some(1.0), Some(false)), Reading::Is(Some(true)));
        assert_eq!(is(Some(0.1), Some(true)), Reading::Is(Some(true)));
        // Half a reading never says that it is not busy.
        assert_eq!((is(None, Some(true)), is(Some(2.0), None)), (Reading::Is(Some(true)), Reading::Is(Some(true))));
        for (load, memory) in [(None, Some(false)), (Some(0.1), None), (None, None), (Some(f64::NAN), Some(false))] {
            assert_eq!(is(load, memory), Reading::Is(None));
        }
    }

    #[test]
    fn counters_are_compared_with_the_last_reading() {
        let start = Instant::now();
        let mut m = Meter::default();
        let mut read = |ms: u64, busy: u64, all: u64| m.read(Sample { cpu: Some(Cpu::Times { busy, all }), memory_short: Some(false) }, start + Duration::from_millis(ms));
        assert_eq!(read(0, 1000, 10_000), Reading::Again, "nothing to compare with");
        assert_eq!(read(100, 1000, 10_000), Reading::Again, "too soon");
        assert_eq!(read(250, 1095, 10_100), Reading::Is(Some(true)));
        assert_eq!(read(300, 1095, 10_150), Reading::Is(Some(true)), "asked again at once: what it said");
        assert_eq!(read(60_000, 1100, 11_000), Reading::Is(Some(false)), "since the last one, without a wait");
        assert_eq!(read(500_000, 90_000, 100_000), Reading::Again, "too old");
        assert_eq!(read(500_250, 80_000, 100_100), Reading::Again, "counters that went back");
        assert_eq!(read(500_500, 80_010, 100_200), Reading::Is(Some(false)));
        assert_eq!(read(500_750, 80_010, 100_200), Reading::Again, "counters that stand still");
    }

    #[test]
    fn linux_is_read_from_proc() {
        let memory = "MemTotal:       16000000 kB\nMemFree:          200000 kB\nMemAvailable:    1599999 kB\n";
        assert_eq!(linux("8.00 4.00 2.00 3/512 12345\n", memory, 4), Sample { cpu: Some(Cpu::Load(2.0)), memory_short: Some(true) });
        let memory = memory.replace("1599999", "1600000");
        assert_eq!(linux("0.40 4.00 2.00 3/512 12345\n", &memory, 4).memory_short, Some(false));
        assert_eq!(linux("", "MemTotal: 5 kB\n", 0), Sample::default());
    }
}
