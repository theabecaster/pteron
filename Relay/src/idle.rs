//! What the operating system says about the person at this computer: the idle time, whether
//! the screen is locked or another user has it, whether the display sleeps, the computer's
//! sleep and wake, and the program behind a process id. `desk.rs` decides what it means.
//!
//! macOS only, through the system's own frameworks (no crate). Each reading takes microseconds
//! and asks nothing of the person: no permission prompt. On Linux every reading is unknown,
//! which means nobody is at the desk, so pushes go out as before.
//!
//! It is read only while it matters: when an event comes, every 30 s while a question is held,
//! and every 30 s while a Rex desktop app runs here and a phone holds a presence key.
//!
//! On every system: where the power comes from and the hold that keeps the computer from going
//! to sleep by itself (`awake.rs`), and how busy it is (`load.rs`).

use crate::desk::{Process, Reading};
use crate::platform::{Birth, Invocation};

/// The readings Beacon takes, so tests can stand in for the computer.
pub trait Sense: Send + Sync {
    fn read(&self) -> Reading;
    fn process(&self, pid: u32) -> Option<Process>;
    /// How a process was started (`port_owner`). None: it can't be read.
    fn invocation(&self, _pid: u32) -> Option<Invocation> {
        None
    }
    /// When a process started, as the system keeps it (`agents`). None: it can't be told.
    fn birth(&self, _pid: u32) -> Option<Birth> {
        None
    }
    /// The processes of a process group (`port_owner`). None: it can't be listed.
    fn group(&self, _pgid: u32) -> Option<Vec<u32>> {
        None
    }
    /// The computer's sleep and wake (`watch_power`). None: not watched.
    fn watch_power(&self) -> Option<tokio::sync::mpsc::UnboundedReceiver<Power>> {
        None
    }
    /// What the computer runs on. This and the next three may block: not on Beacon's thread.
    fn supply(&self) -> Supply {
        Supply::Unknown
    }
    /// Whether this system has a way to `hold_awake`.
    fn can_hold_awake(&self) -> bool {
        false
    }
    /// Keeps the computer from going to sleep by itself, for `awake::LEASE` at most and only as
    /// long as what it gives lives. The display may sleep. None: the system refused.
    fn hold_awake(&self) -> Option<Box<dyn Held>> {
        None
    }
    /// How busy the computer is, from the kernel's counters.
    fn load(&self) -> crate::load::Sample {
        crate::load::Sample::default()
    }
}

/// What the computer runs on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Supply {
    /// Mains power, or a computer without a battery.
    Mains,
    /// A battery, a UPS's too.
    Battery,
    Unknown,
}

/// A hold on the computer's sleep. Dropping it ends it at once.
pub trait Held: Send {
    /// False when the system ended it early.
    fn holds(&mut self) -> bool {
        true
    }
}

/// This computer.
pub struct System;

impl Sense for System {
    fn read(&self) -> Reading {
        #[cfg(target_os = "macos")]
        {
            mac::read()
        }
        #[cfg(not(target_os = "macos"))]
        {
            Reading::default()
        }
    }

    fn process(&self, pid: u32) -> Option<Process> {
        crate::platform::process(pid)
    }

    fn invocation(&self, pid: u32) -> Option<Invocation> {
        crate::platform::invocation(pid)
    }

    fn birth(&self, pid: u32) -> Option<Birth> {
        crate::platform::birth(pid)
    }

    fn group(&self, pgid: u32) -> Option<Vec<u32>> {
        crate::platform::group_pids(pgid)
    }

    fn watch_power(&self) -> Option<tokio::sync::mpsc::UnboundedReceiver<Power>> {
        watch_power()
    }

    fn supply(&self) -> Supply {
        sys::supply()
    }

    fn can_hold_awake(&self) -> bool {
        sys::can_hold_awake()
    }

    fn hold_awake(&self) -> Option<Box<dyn Held>> {
        sys::hold_awake()
    }

    fn load(&self) -> crate::load::Sample {
        sys::load()
    }
}

#[cfg(target_os = "macos")]
use mac as sys;
#[cfg(not(target_os = "macos"))]
use crate::platform as sys;

/// `--desk-file` (a dry run only): this computer, but with the person at the desk or away as a
/// file says, so a test can come and go without touching the keyboard. The file holds `present`
/// or `away`; anything else, or no file, is the real reading. Processes and sleep are the
/// computer's own.
pub struct DeskFile {
    pub inner: std::sync::Arc<dyn Sense>,
    pub path: std::path::PathBuf,
}

impl Sense for DeskFile {
    fn read(&self) -> Reading {
        let present = Reading {
            idle: Some(1.0),
            session: Some(crate::desk::Session { locked: false, on_console: true }),
            display_asleep: Some(false),
        };
        match std::fs::read_to_string(&self.path).unwrap_or_default().trim() {
            "present" => present,
            "away" => Reading { idle: Some(f64::from(u32::MAX)), ..present },
            _ => self.inner.read(),
        }
    }

    fn process(&self, pid: u32) -> Option<Process> {
        self.inner.process(pid)
    }

    fn invocation(&self, pid: u32) -> Option<Invocation> {
        self.inner.invocation(pid)
    }

    fn birth(&self, pid: u32) -> Option<Birth> {
        self.inner.birth(pid)
    }

    fn group(&self, pgid: u32) -> Option<Vec<u32>> {
        self.inner.group(pgid)
    }

    fn watch_power(&self) -> Option<tokio::sync::mpsc::UnboundedReceiver<Power>> {
        self.inner.watch_power()
    }

    fn supply(&self) -> Supply {
        self.inner.supply()
    }

    fn can_hold_awake(&self) -> bool {
        self.inner.can_hold_awake()
    }

    fn hold_awake(&self) -> Option<Box<dyn Held>> {
        self.inner.hold_awake()
    }

    fn load(&self) -> crate::load::Sample {
        self.inner.load()
    }
}

/// The computer's sleep and wake. Only macOS sends them.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub enum Power {
    /// It is about to sleep. Send on the channel (or drop it) once the held pushes have gone;
    /// sleep is allowed then, or after `desk::SLEEP_GRACE` at the latest.
    WillSleep(std::sync::mpsc::SyncSender<()>),
    /// It woke up.
    PoweredOn,
}

/// Starts listening for sleep and wake, on a dispatch queue of its own (no run loop). Only the
/// first call in a process gets the events; None on Linux, after the first call, or when macOS
/// refused.
pub fn watch_power() -> Option<tokio::sync::mpsc::UnboundedReceiver<Power>> {
    #[cfg(target_os = "macos")]
    {
        mac::watch_power()
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

#[cfg(target_os = "macos")]
mod mac {
    use super::{Held, Power, Supply};
    use crate::desk::{Reading, Session, SLEEP_GRACE};
    use std::ffi::{c_char, c_void};
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::OnceLock;

    type CFTypeRef = *const c_void;
    type IONotificationPortRef = *mut c_void;

    const UTF8: u32 = 0x0800_0100;
    const SINT64: isize = 4;
    // iokit_common_msg(…): sys_iokit | sub_iokit_common | message.
    const CAN_SYSTEM_SLEEP: u32 = 0xE000_0270;
    const SYSTEM_WILL_SLEEP: u32 = 0xE000_0280;
    const SYSTEM_HAS_POWERED_ON: u32 = 0xE000_0300;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFStringCreateWithCString(alloc: CFTypeRef, s: *const c_char, encoding: u32) -> CFTypeRef;
        fn CFDictionaryGetValue(dict: CFTypeRef, key: CFTypeRef) -> CFTypeRef;
        fn CFGetTypeID(cf: CFTypeRef) -> usize;
        fn CFNumberGetTypeID() -> usize;
        fn CFBooleanGetTypeID() -> usize;
        fn CFDataGetTypeID() -> usize;
        fn CFNumberGetValue(n: CFTypeRef, kind: isize, out: *mut c_void) -> u8;
        fn CFBooleanGetValue(b: CFTypeRef) -> u8;
        fn CFDataGetLength(d: CFTypeRef) -> isize;
        fn CFDataGetBytePtr(d: CFTypeRef) -> *const u8;
        fn CFRelease(cf: CFTypeRef);
        fn CFEqual(a: CFTypeRef, b: CFTypeRef) -> u8;
    }

    #[link(name = "IOKit", kind = "framework")]
    extern "C" {
        fn IOServiceMatching(name: *const c_char) -> CFTypeRef;
        fn IOServiceGetMatchingService(main_port: u32, matching: CFTypeRef) -> u32;
        fn IORegistryEntryCreateCFProperty(entry: u32, key: CFTypeRef, alloc: CFTypeRef, options: u32) -> CFTypeRef;
        fn IOObjectRelease(object: u32) -> i32;
        fn IORegisterForSystemPower(
            refcon: *mut c_void,
            port: *mut IONotificationPortRef,
            callback: extern "C" fn(*mut c_void, u32, u32, *mut c_void),
            notifier: *mut u32,
        ) -> u32;
        fn IONotificationPortSetDispatchQueue(port: IONotificationPortRef, queue: *mut c_void);
        fn IOAllowPowerChange(root: u32, id: isize) -> i32;
        fn IOPSCopyPowerSourcesInfo() -> CFTypeRef;
        fn IOPSGetProvidingPowerSourceType(snapshot: CFTypeRef) -> CFTypeRef;
        #[allow(clippy::too_many_arguments)]
        fn IOPMAssertionCreateWithDescription(
            kind: CFTypeRef,
            name: CFTypeRef,
            details: CFTypeRef,
            reason: CFTypeRef,
            bundle: CFTypeRef,
            timeout: f64,
            action: CFTypeRef,
            id: *mut u32,
        ) -> i32;
        fn IOPMAssertionRelease(id: u32) -> i32;
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGSessionCopyCurrentDictionary() -> CFTypeRef;
        fn CGMainDisplayID() -> u32;
        fn CGDisplayIsAsleep(display: u32) -> u32;
    }

    // libSystem.
    extern "C" {
        fn dispatch_queue_create(label: *const c_char, attr: *const c_void) -> *mut c_void;
        fn getloadavg(loads: *mut f64, n: i32) -> i32;
        fn sysctlbyname(name: *const c_char, out: *mut c_void, len: *mut usize, new: *mut c_void, new_len: usize) -> i32;
    }

    /// A CF object this code made or copied, released when it goes.
    struct Owned(CFTypeRef);

    impl Owned {
        fn new(p: CFTypeRef) -> Option<Owned> {
            (!p.is_null()).then_some(Owned(p))
        }
    }

    impl Drop for Owned {
        fn drop(&mut self) {
            // Safe: a non-null object this code owns one reference to.
            unsafe { CFRelease(self.0) }
        }
    }

    fn cf_string(s: &std::ffi::CStr) -> Option<Owned> {
        // Safe: a NUL-terminated string; the result is owned and released by `Owned`.
        Owned::new(unsafe { CFStringCreateWithCString(std::ptr::null(), s.as_ptr(), UTF8) })
    }

    /// A CFBoolean, or None for anything else.
    fn boolean(v: CFTypeRef) -> Option<bool> {
        // Safe: `v` is checked to be a CFBoolean before it is read as one.
        unsafe { (!v.is_null() && CFGetTypeID(v) == CFBooleanGetTypeID()).then(|| CFBooleanGetValue(v) != 0) }
    }

    /// Seconds since the last input: IOHIDSystem's `HIDIdleTime`, in nanoseconds.
    fn idle() -> Option<f64> {
        // Safe: each object is checked for null, its type checked before it is read, and
        // released (IOObjectRelease, `Owned`). IOServiceGetMatchingService consumes `matching`.
        unsafe {
            let matching = IOServiceMatching(c"IOHIDSystem".as_ptr());
            if matching.is_null() {
                return None;
            }
            let service = IOServiceGetMatchingService(0, matching);
            if service == 0 {
                return None;
            }
            let key = cf_string(c"HIDIdleTime");
            let value = key.and_then(|k| Owned::new(IORegistryEntryCreateCFProperty(service, k.0, std::ptr::null(), 0)));
            IOObjectRelease(service);
            let value = value?;
            let id = CFGetTypeID(value.0);
            let mut ns: i64 = 0;
            if id == CFNumberGetTypeID() {
                if CFNumberGetValue(value.0, SINT64, (&mut ns as *mut i64).cast()) == 0 {
                    return None;
                }
            } else if id == CFDataGetTypeID() && CFDataGetLength(value.0) == 8 {
                let mut b = [0u8; 8];
                std::ptr::copy_nonoverlapping(CFDataGetBytePtr(value.0), b.as_mut_ptr(), 8);
                ns = i64::from_ne_bytes(b);
            } else {
                return None;
            }
            (ns >= 0).then(|| ns as f64 / 1e9)
        }
    }

    /// The login session: locked, and whether this user has the console. None when the window
    /// server gives no session (no GUI login, or a process outside it).
    fn session() -> Option<Session> {
        // Safe: the copied dictionary is owned and released; values are type-checked.
        unsafe {
            let dict = Owned::new(CGSessionCopyCurrentDictionary())?;
            let get = |name: &std::ffi::CStr| cf_string(name).map(|k| CFDictionaryGetValue(dict.0, k.0)).unwrap_or(std::ptr::null());
            // The lock key is there only while the screen is locked.
            let locked = boolean(get(c"CGSSessionScreenIsLocked")).unwrap_or(false);
            // An unreadable console key counts as someone else's console.
            let on_console = boolean(get(c"kCGSSessionOnConsoleKey")).unwrap_or(false);
            Some(Session { locked, on_console })
        }
    }

    fn display_asleep() -> Option<bool> {
        // Safe: plain calls on the main display's id; neither touches memory of ours.
        unsafe {
            let display = CGMainDisplayID();
            (display != 0).then(|| CGDisplayIsAsleep(display) != 0)
        }
    }

    pub fn read() -> Reading {
        Reading { idle: idle(), session: session(), display_asleep: display_asleep() }
    }

    /// Mains only when macOS says "AC Power": the others are a battery and a UPS.
    pub fn supply() -> Supply {
        // Safe: the copied snapshot is owned and released after the string it holds was compared.
        unsafe {
            let Some(all) = Owned::new(IOPSCopyPowerSourcesInfo()) else { return Supply::Unknown };
            let from = IOPSGetProvidingPowerSourceType(all.0);
            match cf_string(c"AC Power") {
                Some(mains) if !from.is_null() => if CFEqual(from, mains.0) != 0 { Supply::Mains } else { Supply::Battery },
                _ => Supply::Unknown,
            }
        }
    }

    /// A power assertion. macOS ends it with this process, or after `awake::LEASE`.
    struct Assertion(u32);

    impl Held for Assertion {}

    impl Drop for Assertion {
        fn drop(&mut self) {
            let id = self.0;
            // Safe: an assertion this process made, released once.
            let release = move || {
                unsafe { IOPMAssertionRelease(id) };
            };
            // It asks another process, so not on Beacon's thread.
            match tokio::runtime::Handle::try_current() {
                Ok(beacon) => drop(beacon.spawn_blocking(release)),
                Err(_) => release(),
            }
        }
    }

    pub fn can_hold_awake() -> bool {
        true
    }

    /// The assertion `caffeinate -i` takes: only the sleep for want of input is held off.
    pub fn hold_awake() -> Option<Box<dyn Held>> {
        let name = std::ffi::CString::new(concat!(crate::beacon_name!(), ": an agent is working")).ok()?;
        let (kind, name, action) = (cf_string(c"PreventUserIdleSystemSleep")?, cf_string(&name)?, cf_string(c"TimeoutActionRelease")?);
        let none = std::ptr::null();
        let mut id = 0;
        // Safe: the strings live through the call, what is null may be, and `id` is ours to write.
        let refused = unsafe { IOPMAssertionCreateWithDescription(kind.0, name.0, none, none, none, crate::awake::LEASE.as_secs_f64(), action.0, &mut id) };
        (refused == 0).then(|| Box::new(Assertion(id)) as Box<dyn Held>)
    }

    /// The load average, and the kernel's own word on memory: 1 is normal, 2 a warning, 4 critical.
    pub fn load() -> crate::load::Sample {
        let mut average = 0f64;
        let mut pressure = 0i32;
        let mut len = std::mem::size_of::<i32>();
        // Safe: each call writes at most the one value it is given room for.
        let (averages, failed) = unsafe {
            (
                getloadavg(&mut average, 1),
                sysctlbyname(c"kern.memorystatus_vm_pressure_level".as_ptr(), (&mut pressure as *mut i32).cast(), &mut len, std::ptr::null_mut(), 0),
            )
        };
        crate::load::Sample {
            cpu: (averages == 1).then(|| crate::load::Cpu::Load(average / crate::load::processors() as f64)),
            memory_short: (failed == 0 && pressure > 0).then_some(pressure > 1),
        }
    }

    struct Watch {
        events: tokio::sync::mpsc::UnboundedSender<Power>,
        root: AtomicU32,
    }

    static WATCH: OnceLock<Watch> = OnceLock::new();

    /// Runs on the private dispatch queue. "Can sleep" is allowed at once. "Will sleep" waits
    /// for the relay to send what it holds, `SLEEP_GRACE` at most, then allows the sleep.
    extern "C" fn on_power(_refcon: *mut c_void, _service: u32, message: u32, argument: *mut c_void) {
        let Some(w) = WATCH.get() else { return };
        let root = w.root.load(Ordering::SeqCst);
        match message {
            CAN_SYSTEM_SLEEP => {
                // Safe: answers the notification this callback was given, on the root port.
                unsafe { IOAllowPowerChange(root, argument as isize) };
            }
            SYSTEM_WILL_SLEEP => {
                let (done, wait) = std::sync::mpsc::sync_channel(1);
                if w.events.send(Power::WillSleep(done)).is_ok() {
                    let _ = wait.recv_timeout(SLEEP_GRACE);
                }
                // Safe: as above.
                unsafe { IOAllowPowerChange(root, argument as isize) };
            }
            SYSTEM_HAS_POWERED_ON => {
                let _ = w.events.send(Power::PoweredOn);
            }
            _ => {}
        }
    }

    pub fn watch_power() -> Option<tokio::sync::mpsc::UnboundedReceiver<Power>> {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        WATCH.set(Watch { events: tx, root: AtomicU32::new(0) }).ok()?;
        let mut port: IONotificationPortRef = std::ptr::null_mut();
        let mut notifier: u32 = 0;
        // Safe: out-pointers to locals; the callback is a plain function that only reads
        // WATCH, which lives for the whole process. The queue is never released.
        unsafe {
            let root = IORegisterForSystemPower(std::ptr::null_mut(), &mut port, on_power, &mut notifier);
            if root == 0 || port.is_null() {
                return None;
            }
            WATCH.get()?.root.store(root, Ordering::SeqCst);
            let queue = dispatch_queue_create(c"dev.abrahamgonzalez.rexduo.power".as_ptr(), std::ptr::null());
            if queue.is_null() {
                return None;
            }
            IONotificationPortSetDispatchQueue(port, queue);
        }
        Some(rx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// This computer's own, whatever it is: read, and never changed.
    #[test]
    fn the_supply_and_the_load_can_be_read() {
        let began = std::time::Instant::now();
        let (supply, load) = (System.supply(), System.load());
        println!("{supply:?}, {load:?}, read in {:?}", began.elapsed());
        assert!(load.cpu.is_some() && load.memory_short.is_some());
        assert_ne!(supply, Supply::Unknown);
    }

    /// The assertions macOS lists for this process.
    #[cfg(target_os = "macos")]
    fn assertions() -> Vec<String> {
        let all = crate::tools::command("/usr/bin/pmset").unwrap().args(["-g", "assertions"]).output().unwrap();
        let own = format!("pid {}(", std::process::id());
        String::from_utf8_lossy(&all.stdout).lines().filter(|l| l.contains(&own) && l.contains(crate::beacon_name!())).map(String::from).collect()
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_hold_is_an_assertion_that_goes_with_it() {
        let first = System.hold_awake().unwrap();
        let listed = assertions();
        assert!(listed.len() == 1 && listed[0].contains("PreventUserIdleSystemSleep"), "{listed:?}");
        let second = System.hold_awake().unwrap();
        drop(first);
        assert_eq!(assertions().len(), 1);
        drop(second);
        assert!(assertions().is_empty());
    }
}
