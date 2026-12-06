//! Starting Beacon at logon on Windows, with no administrator: a scheduled task of this
//! user's, or, where Task Scheduler refuses the task, a value under the user's `Run` key, as
//! Rex's own `install --user` does.
//!
//! The task runs `rex-duo-helperw.exe run --log-file` (the windows-subsystem program, so no
//! console window opens) when this user logs on, and again every five minutes, which is what
//! brings Beacon back if it ended. A start while Beacon runs ends at once: Task Scheduler
//! starts no second copy of its own run (`MultipleInstancesPolicy` IgnoreNew), and a copy
//! started another way holds the lock in the state folder. The task runs only while the user
//! is logged on, with the user's own rights and no more, on battery as on mains power, with
//! no time limit; it asks Task Scheduler to start it again a minute after a failed start.
//! The Run value starts the same command at logon, with nothing to bring it back.
//!
//! So Beacon runs while its user is logged on: after a restart, pushes start again once the
//! user logs in, as with Rex's `install --user`.
//!
//! What is decided here is tested on every system; `service.rs` carries it out on the
//! computer (`Logon`).

use std::path::Path;

/// The background run's program, which `install` expects beside `rex-duo-helper.exe`.
pub const RUNNER: &str = "rex-duo-helperw.exe";
/// True for the name of the background run's file (`RUNNER`), and for the names an update
/// gives it while that program may still run: `<RUNNER>.previous` (the version replaced) and
/// `<RUNNER>.failed-<pid>` (a version that did not start). Any case.
pub fn runner_file(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    let Some(rest) = name.strip_prefix(RUNNER) else { return false };
    rest.is_empty() || rest == ".previous" || rest.strip_prefix(".failed-").is_some_and(|pid| !pid.is_empty() && pid.bytes().all(|b| b.is_ascii_digit()))
}

/// The key under `HKEY_CURRENT_USER` that holds the Run value.
pub const RUN_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
/// The Run value's name. It is a name installed computers have: it stays as it is.
pub const RUN_VALUE: &str = crate::beacon_name!();
/// How often the task starts its program again.
const REPEAT: &str = "PT5M";

/// The task's name, in the root folder of Task Scheduler. A task's name is the computer's,
/// not the user's, so it ends in the user's SID, as OneDrive's tasks do. It is a name installed
/// computers have: it stays as it is.
pub fn task_name(sid: &str) -> String {
    format!("{}-{sid}", crate::beacon_name!())
}

/// The arguments the background run is started with: `run --log-file`, then `extra`.
pub fn run_args(extra: &[String]) -> Vec<String> {
    ["run", "--log-file"].iter().map(|a| a.to_string()).chain(extra.iter().cloned()).collect()
}

/// Text as the content of an XML element.
fn xml(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;").replace('\'', "&apos;")
}

/// A path as the task and the Run value hold it: text, with no control character and no
/// quote (Windows allows neither in a file name). None for any other.
fn path_text(path: &Path) -> Option<&str> {
    path.to_str().filter(|t| !t.is_empty() && path.is_absolute() && !t.chars().any(|c| c.is_control() || c == '"'))
}

/// Arguments as one command line, when each is a plain word of letters, digits, `-` and `:`
/// (all of `run_args` are), which needs no quoting.
fn words(args: &[String]) -> Option<String> {
    let plain = |a: &String| !a.is_empty() && a.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == ':');
    args.iter().all(plain).then(|| args.join(" "))
}

/// The task, as the XML that `schtasks /create /xml` registers, for the user `sid` and the
/// program `runner` with `args`. The program and its arguments are two elements, so a path
/// with spaces or any other letters needs no quoting: Task Scheduler starts the program the
/// element names. None for a path or an argument the task can't hold.
pub fn task_xml(runner: &Path, args: &[String], sid: &str) -> Option<String> {
    let program = path_text(runner)?;
    let folder = path_text(runner.parent()?)?;
    let args = words(args)?;
    let sid = xml(sid);
    let description = xml(&format!("{}: push notifications from Rex to the {} app.", crate::brand::BEACON, crate::brand::APP));
    Some(format!(
        r#"<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>{description}</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>{sid}</UserId>
    </LogonTrigger>
    <TimeTrigger>
      <Enabled>true</Enabled>
      <StartBoundary>2020-01-01T00:00:00</StartBoundary>
      <Repetition>
        <Interval>{REPEAT}</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>{sid}</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>false</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>3</Count>
    </RestartOnFailure>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>{}</Command>
      <Arguments>{}</Arguments>
      <WorkingDirectory>{}</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"#,
        xml(program),
        xml(&args),
        xml(folder)
    ))
}

/// The Run value: the program in quotes, so Windows reads a path with spaces as one word,
/// then its arguments. None for a path or an argument the value can't hold.
pub fn run_value(runner: &Path, args: &[String]) -> Option<String> {
    Some(format!("\"{}\" {}", path_text(runner)?, words(args)?))
}

/// The program and the arguments of a Run value that `run_value` wrote. None for any other.
pub fn parse_run_value(text: &str) -> Option<(std::path::PathBuf, Vec<String>)> {
    let (program, rest) = text.strip_prefix('"')?.split_once('"')?;
    let args: Vec<String> = rest.split_whitespace().map(String::from).collect();
    let runner = std::path::PathBuf::from(program);
    (run_value(&runner, &args).as_deref() == Some(text)).then_some((runner, args))
}

/// How Beacon starts at logon.
#[derive(Clone, Debug, PartialEq)]
pub enum StartsBy {
    Task,
    /// The Run value, because Task Scheduler refused the task, for the reason given.
    RunValue(String),
}

/// What stopping the running Beacon came to.
#[derive(Clone, Debug, PartialEq)]
pub enum Stopped {
    /// None was running.
    Nothing,
    /// It ended when it was asked to.
    Asked,
    /// It was ended: it could not be asked, or did not end in time.
    Ended,
    /// These processes are still running.
    Left(Vec<u32>),
    /// A Beacon this program could neither look into nor end still runs: it holds the state
    /// folder's lock. One run as administrator, stopped from a terminal that is not, or one
    /// in another logon session that did not hear the ask.
    Hidden,
}

/// Where `Logon::start` started the background run.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Started {
    /// Apart from this program: it runs on when the terminal `install` ran in closes.
    Apart,
    /// In this terminal's job, which let it go no other way: it ends when the terminal closes.
    WithThisWindow,
}

/// What installing and removing do to the computer: the real one is in `service.rs`.
pub trait Logon {
    /// Registers the task from its XML, in place of one of the same name. The error says why not.
    fn register_task(&mut self, xml: &str) -> Result<(), String>;
    /// Asks Task Scheduler to run the task now.
    fn start_task(&mut self) -> Result<(), String>;
    /// Removes the task: true when there was one, false when there was none, an error when
    /// it is there and could not be removed.
    fn remove_task(&mut self) -> Result<bool, String>;
    fn set_run_value(&mut self, text: &str) -> Result<(), String>;
    /// Removes the Run value, as `remove_task` does the task.
    fn remove_run_value(&mut self) -> Result<bool, String>;
    /// Starts the background run now, apart from this program where it can.
    fn start(&mut self, runner: &Path, args: &[String]) -> Result<Started, String>;
    /// Stops the Beacon that runs, if one does: asks it, then ends it after a while.
    fn stop(&mut self) -> Stopped;
}

/// What `install` set up, and what `install` has to say about it.
#[derive(Clone, Debug, PartialEq)]
pub struct Installed {
    pub by: StartsBy,
    /// Lines that say what is not as it should be, though Beacon is installed.
    pub notes: Vec<String>,
}

/// Sets Beacon up to start at logon and starts it now: the task, else the Run value.
///
/// The earlier setup goes first, the task and then the Run value, so that nothing starts the
/// earlier run again while it stops: a task left in place would start it within five minutes
/// with its earlier arguments, and that copy, holding the lock, would keep the new one from
/// running. A task that can't be removed stops the install there, with nothing changed. Then
/// the Beacon that runs is stopped, so the one that starts reads the program and the
/// settings that are there now, and the new task is registered and started. A Run value that
/// can't be removed beside the task is a note, as both start the same run and only one copy
/// runs. Each error after the earlier setup was removed says that nothing starts Beacon now.
pub fn install(host: &mut dyn Logon, runner: &Path, args: &[String], sid: &str) -> Result<Installed, String> {
    let (Some(task), Some(value)) = (task_xml(runner, args, sid), run_value(runner, args)) else {
        return Err(format!("a task can't name the program {}", runner.display()));
    };
    if let Err(e) = host.remove_task() {
        return Err(format!(
            "the task already there could not be removed ({e}), so nothing was changed: the earlier setup runs on. Remove the task in Task Scheduler, then install again."
        ));
    }
    let value_left = host.remove_run_value().err();
    match host.stop() {
        Stopped::Left(pids) => {
            return Err(format!(
                "the running copy (process {}) did not stop. The earlier setup is removed, so nothing starts {} at logon now: end that process in Task Manager, or run install again from a terminal opened as administrator.",
                list(&pids),
                crate::brand::BEACON
            ))
        }
        Stopped::Hidden => {
            return Err(format!(
                "a running copy did not stop, and this terminal can't end it: it runs as administrator, or in another logon session. The earlier setup is removed, so nothing starts {} at logon now: run install again from a terminal opened as administrator, or end it in Task Manager.",
                crate::brand::BEACON
            ))
        }
        Stopped::Nothing | Stopped::Asked | Stopped::Ended => {}
    }
    let mut notes = vec![];
    match host.register_task(&task) {
        Ok(()) => {
            if let Some(e) = value_left {
                notes.push(format!(
                    "The Run value \"{RUN_VALUE}\" from an earlier install could not be removed ({e}): it starts {} at logon as well as the task. Remove it in Registry Editor under HKCU\\{RUN_KEY}.",
                    crate::brand::BEACON
                ));
            }
            // Task Scheduler starts it apart from this terminal. Should it not start it now,
            // it starts as the Run value would, and the task brings it back within five
            // minutes of whatever ends it.
            if host.start_task().is_err() && host.start(runner, args)? == Started::WithThisWindow {
                notes.push(format!("{} runs in this window for now: closing the window ends it, and the task starts it again within five minutes.", crate::brand::BEACON));
            }
            Ok(Installed { by: StartsBy::Task, notes })
        }
        Err(why) => {
            host.set_run_value(&value).map_err(|e| {
                format!(
                    "Task Scheduler refused the task ({why}), and the Run value could not be written ({e}). {} is stopped and nothing starts it: install again.",
                    crate::brand::BEACON
                )
            })?;
            if host.start(runner, args)? == Started::WithThisWindow {
                notes.push(format!("{} could not be started apart from this window: it stops when the window closes, and starts again at your next logon.", crate::brand::BEACON));
            }
            Ok(Installed { by: StartsBy::RunValue(why), notes })
        }
    }
}

/// What `uninstall` did: what became of the task and the Run value (true for one that was
/// removed, false where there was none, the reason one could not be), and how the running
/// Beacon stopped.
#[derive(Debug, PartialEq)]
pub struct Removed {
    pub task: Result<bool, String>,
    pub run_value: Result<bool, String>,
    pub stopped: Stopped,
}

impl Removed {
    /// True when nothing that starts Beacon is left.
    pub fn complete(&self) -> bool {
        self.task.is_ok() && self.run_value.is_ok()
    }
}

/// Takes both ways to start away first, so nothing starts Beacon again while it stops, then
/// stops it, whether or not they could be.
pub fn uninstall(host: &mut dyn Logon) -> Removed {
    let task = host.remove_task();
    let run_value = host.remove_run_value();
    Removed { task, run_value, stopped: host.stop() }
}

/// A running Beacon that `stop` acts on: held from the moment it was found until it is known
/// to have ended, so that waiting for it and ending it reach that process and no other.
pub trait Running {
    fn pid(&self) -> u32;
    /// When the process was created, as the system tells it through the held process: None
    /// when it won't say.
    fn created(&self) -> Option<u64>;
}

/// The process a status.json names, held, kept only when it is the Beacon that wrote that
/// file: created when the file says its writer was. A process id is free again once its
/// process ends, so after a Beacon that ended without removing its status.json, the id there
/// may name another process of this user's with the same program (an `install` waiting for
/// its setup code), which `stop` must not end. A file with no creation time names nothing.
pub fn wrote_status<P: Running>(found: Option<P>, recorded: Option<u64>) -> Option<P> {
    found.filter(|p| recorded.is_some() && p.created() == recorded)
}

/// What `stop` does to the computer, on the processes it was given.
pub trait Ending<P: Running> {
    /// Asks every Beacon of this logon session to stop. False when none listens.
    fn ask(&mut self) -> bool;
    /// Waits up to `limit` for `running` to end; gives back the ones that did not.
    fn wait(&mut self, running: Vec<P>, limit: std::time::Duration) -> Vec<P>;
    /// Ends one at once.
    fn end(&mut self, running: &P) -> bool;
    /// True when a Beacon still holds the state folder's lock after waiting up to `limit`
    /// for it to let go.
    fn locked_after(&mut self, limit: std::time::Duration) -> bool;
}

/// Stops the Beacons `running`: asks them, waits `patience`, then ends what still runs and
/// waits for that a little. Each is the same held process throughout, never looked up again.
///
/// A Beacon this program can't hold is not in `running`: Windows lets a terminal that is not
/// an administrator's neither look into nor end one that runs as administrator. The state
/// folder's lock still tells it runs. So the ask goes out while the lock is held, even with
/// no Beacon in `running`, and once every one held has ended, a lock still held after the
/// wait means one runs that this program can't stop: never a stop that succeeded.
pub fn stop<P: Running>(running: Vec<P>, how: &mut dyn Ending<P>, patience: std::time::Duration) -> Stopped {
    let none_held = running.is_empty();
    if none_held && !how.locked_after(std::time::Duration::ZERO) {
        return Stopped::Nothing;
    }
    let asked = how.ask();
    let left = if asked { how.wait(running, patience) } else { running };
    let ended = !left.is_empty();
    if ended {
        for p in &left {
            how.end(p);
        }
        let still = how.wait(left, std::time::Duration::from_secs(3));
        if !still.is_empty() {
            return Stopped::Left(still.iter().map(Running::pid).collect());
        }
    }
    // Every one held has ended, and with it its hold on the lock: a Beacon that holds it
    // still is one this program could not hold. One that heard the ask has `patience` to end.
    let grace = if asked { patience } else { std::time::Duration::from_secs(1) };
    if how.locked_after(grace) {
        return Stopped::Hidden;
    }
    if ended { Stopped::Ended } else { Stopped::Asked }
}

/// Process ids as a list to read.
pub fn list(pids: &[u32]) -> String {
    pids.iter().map(u32::to_string).collect::<Vec<_>>().join(", ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    const SID: &str = "S-1-5-21-1004336348-1177238915-682003330-1001";

    fn dry() -> Vec<String> {
        vec!["--dry-run".into()]
    }

    /// A Windows path on any system: what the task and the value hold is its text.
    fn runner(folder: &str) -> PathBuf {
        let path = PathBuf::from(format!("{folder}\\{RUNNER}"));
        // `is_absolute` is the system's own notion: on macOS and Linux a Windows path is
        // not one, so the tests there use a path from the root with the same characters.
        if cfg!(windows) { path } else { PathBuf::from(format!("/{folder}/{RUNNER}")) }
    }

    fn between<'a>(text: &'a str, tag: &str) -> &'a str {
        text.split(&format!("<{tag}>")).nth(1).and_then(|rest| rest.split(&format!("</{tag}>")).next()).unwrap_or_else(|| panic!("no <{tag}>"))
    }

    #[test]
    fn the_task_runs_the_runner_at_logon_and_every_five_minutes() {
        let program = runner(r"C:\Users\alex\AppData\Local\Programs\Beacon");
        let task = task_xml(&program, &run_args(&[]), SID).unwrap();
        assert!(task.starts_with("<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n<Task version=\"1.2\" "));
        assert_eq!(between(&task, "Command"), program.to_str().unwrap());
        assert_eq!(between(&task, "Arguments"), "run --log-file");
        assert_eq!(between(&task, "WorkingDirectory"), program.parent().unwrap().to_str().unwrap());
        // This user's logon, and every five minutes with no end.
        let logon = between(&task, "LogonTrigger");
        assert!(logon.contains(&format!("<UserId>{SID}</UserId>")));
        let repeat = between(&task, "Repetition");
        assert!(repeat.contains("<Interval>PT5M</Interval>") && !repeat.contains("<Duration>"));
        // Only while the user is logged on, with the user's own rights.
        let principal = between(&task, "Principals");
        assert!(principal.contains(&format!("<UserId>{SID}</UserId>")));
        assert!(principal.contains("<LogonType>InteractiveToken</LogonType>") && principal.contains("<RunLevel>LeastPrivilege</RunLevel>"));
        // On battery too, with no time limit, one run at a time, started again after a failed start.
        let settings = between(&task, "Settings");
        for line in [
            "<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>",
            "<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>",
            "<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>",
            "<ExecutionTimeLimit>PT0S</ExecutionTimeLimit>",
            "<StopOnIdleEnd>false</StopOnIdleEnd>",
            "<Interval>PT1M</Interval>",
        ] {
            assert!(settings.contains(line), "{line}");
        }
        // A dry run is the one difference a test install makes.
        let dry = task_xml(&program, &run_args(&dry()), SID).unwrap();
        assert_eq!(between(&dry, "Arguments"), "run --log-file --dry-run");
        assert_eq!(dry.replace(" --dry-run", ""), task);
    }

    #[test]
    fn a_path_with_spaces_and_other_letters_is_one_element_as_it_is() {
        let odd = runner(r"C:\Users\Zoë & Ana <x> 'y'\AppData\Local\zz beacon\Beta 1");
        let task = task_xml(&odd, &run_args(&[]), SID).unwrap();
        let text = odd.to_str().unwrap();
        assert_eq!(between(&task, "Command"), text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('\'', "&apos;"));
        assert!(between(&task, "Command").contains("Zoë &amp; Ana &lt;x&gt; &apos;y&apos;") && !between(&task, "Command").starts_with('"'));
        // The markup is the same as for a plain path, element for element.
        let plain = task_xml(&runner(r"C:\b"), &run_args(&[]), SID).unwrap();
        for tag in ["<Command>", "<Arguments>", "<Exec>", "<Task ", "</Task>", "<UserId>"] {
            assert_eq!(task.matches(tag).count(), plain.matches(tag).count(), "{tag}");
        }
        // The Run value quotes the program, which takes the spaces and letters as they are.
        assert_eq!(run_value(&odd, &run_args(&dry())).unwrap(), format!("\"{text}\" run --log-file --dry-run"));
        // A path the task can't hold, and an argument that is not a plain word, are not written.
        for bad in [runner("C:\\a\"b"), runner("C:\\a\nb"), runner("C:\\a\tb"), PathBuf::from(RUNNER)] {
            assert_eq!(task_xml(&bad, &run_args(&[]), SID), None, "{bad:?}");
            assert_eq!(run_value(&bad, &run_args(&[])), None, "{bad:?}");
        }
        let args = |words: &[&str]| words.iter().map(|w| w.to_string()).collect::<Vec<_>>();
        assert_eq!(task_xml(&odd, &args(&["run", "--log-file x"]), SID), None);
        assert_eq!(run_value(&odd, &args(&["run", "a\"b"])), None);
        assert_eq!(run_value(&odd, &args(&["run", ""])), None);
        // A session id is a word as it is.
        let watch = args(&["--dry-run", "--session", "session:01a24acc-9d78"]);
        assert_eq!(between(&task_xml(&odd, &run_args(&watch), SID).unwrap(), "Arguments"), "run --log-file --dry-run --session session:01a24acc-9d78");
    }

    #[test]
    fn the_background_run_is_found_under_the_names_an_update_gives_its_file() {
        for name in [RUNNER, "rex-duo-HELPERW.EXE", "rex-duo-helperw.exe.previous", "rex-duo-helperw.exe.failed-4242"] {
            assert!(runner_file(name), "{name}");
        }
        for name in ["rex-duo-helper.exe", "rex-duo-helper.exe.previous", "rex-duo-helperw.exe.failed-", "rex-duo-helperw.exe.failed-x", "rex-duo-helperw.exe.old", "xrex-duo-helperw.exe", ""] {
            assert!(!runner_file(name), "{name}");
        }
    }

    #[test]
    fn an_update_restarts_the_run_value_as_it_was_written() {
        let odd = runner(r"C:\Users\Zoë Ana\AppData\Local\zz beacon");
        let args = run_args(&["--dry-run".into(), "--session".into(), "session:01a24acc-9d78".into()]);
        let value = run_value(&odd, &args).unwrap();
        assert_eq!(parse_run_value(&value), Some((odd.clone(), args)));
        // Only what `run_value` writes: anything else names no program to start.
        let text = odd.to_str().unwrap();
        for other in [
            format!("{text} run --log-file"),
            format!("\"{text}\"run --log-file"),
            format!("\"{text}\" run  --log-file"),
            format!("\"{text}\" run --log-file \"x\""),
            format!("\"{text}"),
            "\"relative\\rex-duo-helperw.exe\" run --log-file".to_string(),
            String::new(),
        ] {
            assert_eq!(parse_run_value(&other), None, "{other}");
        }
    }

    #[test]
    fn the_task_is_named_for_its_user() {
        assert_eq!(task_name(SID), format!("{}-{SID}", crate::brand::BEACON));
        assert_eq!(RUN_VALUE, crate::brand::BEACON);
        // A task's name may not hold these.
        assert!(!task_name(SID).contains(['\\', '/', ':', '*', '?', '"', '<', '>', '|']));
    }

    /// Records what was done to the computer, and answers as it is told to.
    #[derive(Default)]
    struct Fake {
        refuse_task: Option<String>,
        refuse_start_task: bool,
        refuse_value: bool,
        /// What removing the task and the value answer: there was one (default), none, or
        /// it could not be removed.
        task_there: Option<Result<bool, String>>,
        value_there: Option<Result<bool, String>>,
        start_in_window: bool,
        running: Option<Stopped>,
        did: Vec<String>,
    }

    impl Logon for Fake {
        fn register_task(&mut self, xml: &str) -> Result<(), String> {
            self.did.push(format!("register {}", between(xml, "Arguments")));
            self.refuse_task.clone().map_or(Ok(()), Err)
        }
        fn start_task(&mut self) -> Result<(), String> {
            self.did.push("start task".into());
            if self.refuse_start_task { Err("no".into()) } else { Ok(()) }
        }
        fn remove_task(&mut self) -> Result<bool, String> {
            self.did.push("remove task".into());
            self.task_there.clone().unwrap_or(Ok(true))
        }
        fn set_run_value(&mut self, text: &str) -> Result<(), String> {
            self.did.push(format!("set value {text}"));
            if self.refuse_value { Err("access denied".into()) } else { Ok(()) }
        }
        fn remove_run_value(&mut self) -> Result<bool, String> {
            self.did.push("remove value".into());
            self.value_there.clone().unwrap_or(Ok(false))
        }
        fn start(&mut self, _runner: &Path, args: &[String]) -> Result<Started, String> {
            self.did.push(format!("start {}", args.join(" ")));
            Ok(if self.start_in_window { Started::WithThisWindow } else { Started::Apart })
        }
        fn stop(&mut self) -> Stopped {
            self.did.push("stop".into());
            self.running.take().unwrap_or(Stopped::Nothing)
        }
    }

    fn task_only() -> Installed {
        Installed { by: StartsBy::Task, notes: vec![] }
    }

    #[test]
    fn install_stops_the_running_copy_registers_the_task_and_starts_it() {
        let program = runner(r"C:\Beacon");
        let mut fake = Fake::default();
        assert_eq!(install(&mut fake, &program, &run_args(&dry()), SID), Ok(task_only()));
        assert_eq!(fake.did, ["remove task", "remove value", "stop", "register run --log-file --dry-run", "start task"]);
        // Task Scheduler took the task but did not start it: started directly.
        let mut lazy = Fake { refuse_start_task: true, ..Fake::default() };
        assert_eq!(install(&mut lazy, &program, &run_args(&[]), SID), Ok(task_only()));
        assert_eq!(lazy.did[4..], ["start task", "start run --log-file"]);
        // ... in this window, which install says, and that the task brings it back.
        let mut tied = Fake { refuse_start_task: true, start_in_window: true, ..Fake::default() };
        let notes = install(&mut tied, &program, &run_args(&[]), SID).unwrap().notes;
        assert!(notes.len() == 1 && notes[0].contains("closing the window ends it") && notes[0].contains("five minutes"), "{notes:?}");
    }

    /// The earlier task, with its earlier arguments, is gone before Beacon is stopped: one
    /// that still stood could start the earlier run between the stop and the new task, and
    /// that copy would hold the lock (a production run left behind a dry-run install).
    #[test]
    fn the_earlier_setup_is_removed_before_beacon_stops() {
        let program = runner(r"C:\Beacon");
        let refused = || Fake { refuse_task: Some("Access is denied.".into()), ..Fake::default() };
        for mut fake in [Fake::default(), Fake { refuse_start_task: true, ..Fake::default() }, refused()] {
            install(&mut fake, &program, &run_args(&dry()), SID).unwrap();
            let at = |what: &str| fake.did.iter().position(|d| d == what).unwrap_or_else(|| panic!("no {what}: {:?}", fake.did));
            assert!(at("remove task") < at("stop") && at("remove value") < at("stop"), "{:?}", fake.did);
            // Nothing new is registered, written or started until it has stopped.
            assert!(fake.did[..at("stop")].iter().all(|d| d.starts_with("remove")), "{:?}", fake.did);
        }
        // Nothing starts Beacon after a refused task and a refused Run value: said.
        let mut neither = Fake { refuse_value: true, ..refused() };
        let e = install(&mut neither, &program, &run_args(&[]), SID).unwrap_err();
        assert!(e.contains("is stopped and nothing starts it") && e.contains("install again"), "{e}");
        assert_eq!(neither.did[..3], ["remove task", "remove value", "stop"]);
    }

    #[test]
    fn a_run_value_left_beside_the_task_is_said() {
        let mut stuck = Fake { value_there: Some(Err("Access is denied. (os error 5)".into())), ..Fake::default() };
        let done = install(&mut stuck, &runner(r"C:\b"), &run_args(&[]), SID).unwrap();
        assert_eq!(done.by, StartsBy::Task);
        assert!(done.notes.len() == 1 && done.notes[0].contains("could not be removed (Access is denied. (os error 5))"), "{:?}", done.notes);
        assert!(done.notes[0].contains(r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run"), "{:?}", done.notes);
        // Still started: both start the same run.
        assert_eq!(stuck.did.last().unwrap(), "start task");
    }

    #[test]
    fn a_refused_task_falls_back_to_the_run_value() {
        let program = runner(r"C:\zz beacon");
        let mut fake = Fake { refuse_task: Some("Access is denied.".into()), task_there: Some(Ok(false)), ..Fake::default() };
        assert_eq!(install(&mut fake, &program, &run_args(&[]), SID), Ok(Installed { by: StartsBy::RunValue("Access is denied.".into()), notes: vec![] }));
        let value = run_value(&program, &run_args(&[])).unwrap();
        assert_eq!(fake.did, ["remove task".into(), "remove value".into(), "stop".into(), "register run --log-file".into(), format!("set value {value}"), "start run --log-file".into()]);
        // Neither way works: nothing is started, and the error says both.
        let mut neither = Fake { refuse_task: Some("Access is denied.".into()), refuse_value: true, ..Fake::default() };
        let e = install(&mut neither, &program, &run_args(&[]), SID).unwrap_err();
        assert!(e.contains("Access is denied.") && e.contains("access denied"), "{e}");
        assert!(!neither.did.iter().any(|d| d.starts_with("start")));
        // Started in the window only: said, with when it comes back.
        let mut tied = Fake { refuse_task: Some("no".into()), start_in_window: true, ..Fake::default() };
        let notes = install(&mut tied, &program, &run_args(&[]), SID).unwrap().notes;
        assert!(notes.len() == 1 && notes[0].contains("stops when the window closes") && notes[0].contains("next logon"), "{notes:?}");
    }

    #[test]
    fn a_task_that_cannot_be_removed_changes_nothing() {
        let mut stuck = Fake { task_there: Some(Err("Access is denied. (os error 5)".into())), running: Some(Stopped::Ended), ..Fake::default() };
        let e = install(&mut stuck, &runner(r"C:\b"), &run_args(&[]), SID).unwrap_err();
        assert!(e.contains("could not be removed (Access is denied. (os error 5))") && e.contains("nothing was changed") && e.contains("Task Scheduler"), "{e}");
        // Not stopped, and no Run value removed or written: the earlier setup runs on as it was.
        assert_eq!(stuck.did, ["remove task"]);
    }

    #[test]
    fn install_goes_no_further_when_the_running_copy_does_not_stop() {
        let mut stuck = Fake { running: Some(Stopped::Left(vec![4242, 77])), ..Fake::default() };
        let e = install(&mut stuck, &runner(r"C:\b"), &run_args(&[]), SID).unwrap_err();
        assert!(e.contains("4242, 77") && e.contains("nothing starts") && e.contains("Task Manager"), "{e}");
        assert_eq!(stuck.did, ["remove task", "remove value", "stop"]);
        // One this terminal can't end: the way to stop it is said, and nothing is registered.
        let mut hidden = Fake { running: Some(Stopped::Hidden), ..Fake::default() };
        let e = install(&mut hidden, &runner(r"C:\b"), &run_args(&[]), SID).unwrap_err();
        assert!(e.contains("administrator") && e.contains("nothing starts"), "{e}");
        assert_eq!(hidden.did, ["remove task", "remove value", "stop"]);
        // A path a task can't hold stops it before anything is done.
        let mut fake = Fake::default();
        assert!(install(&mut fake, &runner("C:\\a\"b"), &run_args(&[]), SID).is_err());
        assert!(fake.did.is_empty());
    }

    #[test]
    fn uninstall_removes_both_ways_to_start_before_it_stops_beacon() {
        let mut fake = Fake { running: Some(Stopped::Ended), ..Fake::default() };
        let removed = uninstall(&mut fake);
        assert_eq!(removed, Removed { task: Ok(true), run_value: Ok(false), stopped: Stopped::Ended });
        assert!(removed.complete());
        assert_eq!(fake.did, ["remove task", "remove value", "stop"]);
        let mut asked = Fake { running: Some(Stopped::Asked), ..Fake::default() };
        assert_eq!(uninstall(&mut asked).stopped, Stopped::Asked);
    }

    #[test]
    fn uninstall_tells_what_was_not_there_from_what_could_not_be_removed() {
        // Nothing there: complete.
        let mut none = Fake { task_there: Some(Ok(false)), ..Fake::default() };
        let removed = uninstall(&mut none);
        assert_eq!((removed.task.clone(), removed.run_value.clone()), (Ok(false), Ok(false)));
        assert!(removed.complete());
        // A task that stays: not complete, with the reason, and the value is still removed
        // and Beacon still stopped.
        let mut stuck = Fake { task_there: Some(Err("Access is denied. (os error 5)".into())), value_there: Some(Ok(true)), ..Fake::default() };
        let removed = uninstall(&mut stuck);
        assert_eq!(removed.task, Err("Access is denied. (os error 5)".into()));
        assert_eq!(removed.run_value, Ok(true));
        assert!(!removed.complete());
        assert_eq!(stuck.did, ["remove task", "remove value", "stop"]);
        let mut value = Fake { value_there: Some(Err("denied".into())), ..Fake::default() };
        assert!(!uninstall(&mut value).complete());
    }

    /// A held process: its id, and which one of the held it is, which a lookup by id could
    /// not tell apart from a newer process given the same id.
    #[derive(Debug, PartialEq)]
    struct Proc {
        pid: u32,
        handle: u32,
        created: Option<u64>,
    }

    impl Running for Proc {
        fn pid(&self) -> u32 {
            self.pid
        }
        fn created(&self) -> Option<u64> {
            self.created
        }
    }

    #[test]
    fn a_status_file_names_only_the_process_that_wrote_it() {
        let found = |created| Some(Proc { pid: 4242, handle: 1, created });
        // The Beacon that wrote it: created when the file says.
        assert_eq!(wrote_status(found(Some(133_000_000_000_000_000)), Some(133_000_000_000_000_000)).map(|p| p.handle), Some(1));
        // The id given to another process since: another creation time.
        assert_eq!(wrote_status(found(Some(133_000_000_000_000_777)), Some(133_000_000_000_000_000)), None);
        // A file with no time (or a process that won't say) names nothing.
        assert_eq!(wrote_status(found(Some(133_000_000_000_000_000)), None), None);
        assert_eq!(wrote_status(found(None), Some(133_000_000_000_000_000)), None);
        assert_eq!(wrote_status(found(None), None), None);
        assert_eq!(wrote_status::<Proc>(None, Some(1)), None);
    }

    /// Answers as it is told: whether the ask is heard, which handles end when asked or
    /// when ended, and whether a Beacon that was not held holds the lock and ends when asked.
    /// Records the handles it acted on and how long the lock was waited for.
    #[derive(Default)]
    struct Machine {
        listens: bool,
        end_when_asked: Vec<u32>,
        cannot_end: Vec<u32>,
        hidden: bool,
        hidden_ends_when_asked: bool,
        asked: bool,
        ended: Vec<u32>,
        waited: Vec<Vec<u32>>,
        lock_waits: Vec<std::time::Duration>,
    }

    impl Ending<Proc> for Machine {
        fn ask(&mut self) -> bool {
            self.asked = true;
            self.listens
        }
        fn wait(&mut self, running: Vec<Proc>, _limit: std::time::Duration) -> Vec<Proc> {
            self.waited.push(running.iter().map(|p| p.handle).collect());
            running
                .into_iter()
                .filter(|p| !(self.asked && self.listens && self.end_when_asked.contains(&p.handle)) && !(self.ended.contains(&p.handle) && !self.cannot_end.contains(&p.handle)))
                .collect()
        }
        fn end(&mut self, running: &Proc) -> bool {
            self.ended.push(running.handle);
            !self.cannot_end.contains(&running.handle)
        }
        fn locked_after(&mut self, limit: std::time::Duration) -> bool {
            self.lock_waits.push(limit);
            self.hidden && !(self.asked && self.listens && self.hidden_ends_when_asked)
        }
    }

    #[test]
    fn stop_acts_on_the_processes_it_was_given_throughout() {
        let held = || vec![Proc { pid: 10, handle: 1, created: None }, Proc { pid: 20, handle: 2, created: None }];
        let wait = std::time::Duration::from_secs(10);
        assert_eq!(stop::<Proc>(vec![], &mut Machine::default(), wait), Stopped::Nothing);
        // Both end when asked: nothing is ended.
        let mut m = Machine { listens: true, end_when_asked: vec![1, 2], ..Machine::default() };
        assert_eq!(stop(held(), &mut m, wait), Stopped::Asked);
        assert!(m.ended.is_empty());
        // One ends when asked; the other is ended through the handle it was found with.
        let mut m = Machine { listens: true, end_when_asked: vec![1], ..Machine::default() };
        assert_eq!(stop(held(), &mut m, wait), Stopped::Ended);
        assert_eq!(m.ended, [2]);
        assert_eq!(m.waited, [vec![1, 2], vec![2]]);
        // No one listens: both are ended at once, with no wait first.
        let mut m = Machine::default();
        assert_eq!(stop(held(), &mut m, wait), Stopped::Ended);
        assert_eq!((m.ended.clone(), m.waited.clone()), (vec![1, 2], vec![vec![1, 2]]));
        // One can't be ended: its id is given back.
        let mut m = Machine { cannot_end: vec![2], ..Machine::default() };
        assert_eq!(stop(held(), &mut m, wait), Stopped::Left(vec![20]));
    }

    #[test]
    fn a_beacon_that_could_not_be_held_is_asked_and_never_said_to_be_stopped() {
        let wait = std::time::Duration::from_secs(10);
        // No lock held and none held: nothing is asked.
        let mut m = Machine { listens: true, ..Machine::default() };
        assert_eq!(stop::<Proc>(vec![], &mut m, wait), Stopped::Nothing);
        assert!(!m.asked);
        // One run as administrator, in this logon session: it hears the ask and lets go of
        // the lock within the wait.
        let mut m = Machine { listens: true, hidden: true, hidden_ends_when_asked: true, ..Machine::default() };
        assert_eq!(stop::<Proc>(vec![], &mut m, wait), Stopped::Asked);
        assert_eq!(m.lock_waits, [std::time::Duration::ZERO, wait]);
        // One that does not stop when asked, or one in another logon session, which the ask
        // does not reach: it still runs, and that is said.
        let mut m = Machine { listens: true, hidden: true, ..Machine::default() };
        assert_eq!(stop::<Proc>(vec![], &mut m, wait), Stopped::Hidden);
        let mut m = Machine { hidden: true, hidden_ends_when_asked: true, ..Machine::default() };
        assert_eq!(stop::<Proc>(vec![], &mut m, wait), Stopped::Hidden);
        assert!(m.asked);
        // Beside ones that were held and ended: still not stopped.
        let held = vec![Proc { pid: 10, handle: 1, created: None }];
        let mut m = Machine { hidden: true, ..Machine::default() };
        assert_eq!(stop(held, &mut m, wait), Stopped::Hidden);
        assert_eq!(m.ended, [1]);
    }
}
