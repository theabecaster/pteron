//! Which certificate authorities a TLS connection believes.
//!
//! First the ones built in (`webpki-roots`), alone, as in every Beacon before. Only when a
//! server shows a certificate that none of them vouches for is the computer's own store read,
//! and the connection made once more with both. So a store that is empty, damaged or slow
//! changes nothing for a computer that needs none of this, and most never read theirs. On a
//! network whose owner inspects TLS, the owner's authority is in that store.
//!
//! This decides who Beacon talks to and nothing else. What an update may install is decided by
//! the signatures in update.rs, which know nothing of this file.

use rustls::pki_types::CertificateDer;
use rustls::RootCertStore;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

/// How long the computer's certificates are used before they are read again: an authority
/// that was taken out of the store is believed no longer than this.
const KEEP: Duration = Duration::from_secs(3600);
/// The least time between two readings, however often a server is refused.
const APART: Duration = Duration::from_secs(5 * 60);
/// How long a connection waits for the store. A reading that takes longer goes on, and the
/// next connection has what it found.
const READING: Duration = Duration::from_secs(3);

type Read = dyn Fn() -> Vec<CertificateDer<'static>> + Send + Sync;

pub struct Trust {
    read: Arc<Read>,
    state: Arc<Mutex<State>>,
    /// Held while one connection waits for a reading, so that another waits for the same one.
    turn: tokio::sync::Mutex<()>,
}

#[derive(Default)]
struct State {
    /// The built-in authorities with the computer's, and when they were read.
    both: Option<(Arc<RootCertStore>, Instant)>,
    last_read: Option<Instant>,
    reading: bool,
}

fn built_in() -> &'static Arc<RootCertStore> {
    static ROOTS: OnceLock<Arc<RootCertStore>> = OnceLock::new();
    ROOTS.get_or_init(|| Arc::new(RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() }))
}

/// A panic ends the program (Cargo.toml), so a lock is never left poisoned; were it, what it
/// guards is still whole.
fn locked(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(|e| e.into_inner())
}

impl Trust {
    pub fn new(read: Arc<Read>) -> Trust {
        Trust { read, state: Arc::default(), turn: tokio::sync::Mutex::new(()) }
    }

    /// The authorities to believe now.
    pub fn roots(&self) -> Arc<RootCertStore> {
        match &locked(&self.state).both {
            Some((roots, read)) if read.elapsed() < KEEP => roots.clone(),
            _ => built_in().clone(),
        }
    }

    /// After a server was refused with `used`: true when there are other authorities to try
    /// it with now, which `roots` gives.
    pub async fn more_than(&self, used: &Arc<RootCertStore>) -> bool {
        let _turn = self.turn.lock().await;
        if !Arc::ptr_eq(&self.roots(), used) {
            return true;
        }
        {
            let mut s = locked(&self.state);
            if s.reading || s.last_read.is_some_and(|at| at.elapsed() < APART) {
                return false;
            }
            s.reading = true;
            s.last_read = Some(Instant::now());
        }
        let (read, state) = (self.read.clone(), self.state.clone());
        let reading = crate::util::aside("certificates", move || {
            let mut both = RootCertStore::clone(built_in());
            // One that can't be parsed is left out; the others count.
            let (added, _) = both.add_parsable_certificates(read());
            let mut s = locked(&state);
            s.both = (added > 0).then(|| (Arc::new(both), Instant::now()));
            s.reading = false;
        });
        let Some(reading) = reading else {
            locked(&self.state).reading = false;
            return false;
        };
        let _ = tokio::time::timeout(READING, reading).await;
        !Arc::ptr_eq(&self.roots(), used)
    }
}

/// True when a handshake failed because nobody Beacon believes vouches for the server.
/// `BadSignature` is what comes of an authority that has the name of a built-in one.
pub fn unknown_authority(e: &std::io::Error) -> bool {
    use rustls::CertificateError::{BadSignature, UnknownIssuer};
    let inner = e.get_ref().and_then(|e| e.downcast_ref::<rustls::Error>());
    matches!(inner, Some(rustls::Error::InvalidCertificate(UnknownIssuer | BadSignature)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::outbound::testing::Authority;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn counting(certs: Vec<CertificateDer<'static>>) -> (Trust, Arc<AtomicUsize>) {
        let reads = Arc::new(AtomicUsize::new(0));
        let count = reads.clone();
        let read = move || {
            count.fetch_add(1, Ordering::Relaxed);
            certs.clone()
        };
        (Trust::new(Arc::new(read)), reads)
    }

    #[tokio::test]
    async fn the_store_is_read_on_demand_and_adds_to_the_built_in_authorities() {
        let (trust, reads) = counting(vec![Authority::new().root, b"not a certificate".to_vec().into()]);
        let used = trust.roots();
        assert!(used.len() > 100);
        assert_eq!(reads.load(Ordering::Relaxed), 0);
        assert!(trust.more_than(&used).await);
        let both = trust.roots();
        assert_eq!(both.len(), used.len() + 1);
        // Another connection that was refused with the old ones has them without a reading,
        // and one refused with both does not read again at once.
        assert!(trust.more_than(&used).await);
        assert!(!trust.more_than(&both).await);
        assert_eq!(reads.load(Ordering::Relaxed), 1);
        // They are not kept for ever.
        locked(&trust.state).both.as_mut().unwrap().1 = Instant::now().checked_sub(KEEP).unwrap();
        assert!(Arc::ptr_eq(&trust.roots(), &used));
        locked(&trust.state).last_read = Instant::now().checked_sub(APART);
        assert!(trust.more_than(&used).await);
        assert_eq!(reads.load(Ordering::Relaxed), 2);
    }

    #[tokio::test]
    async fn an_empty_or_unusable_store_leaves_the_built_in_authorities() {
        for certs in [vec![], vec![vec![].into(), b"\x30\x82\xff\xff".to_vec().into()]] {
            let (trust, reads) = counting(certs);
            let used = trust.roots();
            for _ in 0..3 {
                assert!(!trust.more_than(&used).await);
                assert!(Arc::ptr_eq(&trust.roots(), &used));
            }
            assert_eq!(reads.load(Ordering::Relaxed), 1);
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_store_that_hangs_holds_no_connection_up_for_long() {
        let (release, wait) = std::sync::mpsc::channel::<()>();
        let wait = Mutex::new(wait);
        let root = Authority::new().root;
        let trust = Trust::new(Arc::new(move || {
            let _ = wait.lock().unwrap().recv();
            vec![root.clone()]
        }));
        let used = trust.roots();
        let began = tokio::time::Instant::now();
        assert!(!trust.more_than(&used).await);
        assert_eq!(began.elapsed().as_secs(), READING.as_secs());
        // No second thread while the first one is at it, however late it is.
        locked(&trust.state).last_read = Instant::now().checked_sub(APART);
        assert!(!trust.more_than(&used).await);
        assert_eq!(began.elapsed().as_secs(), READING.as_secs());
        // What it finds in the end is there for the next connection.
        release.send(()).unwrap();
        while Arc::ptr_eq(&trust.roots(), &used) {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(trust.more_than(&used).await);
    }

    /// This computer's own store, read and never changed. Every system Beacon is tested on has
    /// one, except a bare container.
    #[test]
    fn this_computers_store_can_be_read() {
        let began = Instant::now();
        let certs = crate::platform::certificate_authorities();
        let mut roots = RootCertStore::empty();
        let (added, ignored) = roots.add_parsable_certificates(certs);
        println!("{added} authorities read, {ignored} left out, in {:?}", began.elapsed());
        #[cfg(any(windows, target_os = "macos"))]
        assert!(added > 0);
    }
}
