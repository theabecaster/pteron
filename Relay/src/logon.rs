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
}

/// What installing and removing do to the computer: the real one is in `service.rs`.
pub trait Logon {
    /// Registers the task from its XML, in place of one of the same name. The error says why not.
    fn register_task(&mut self, xml: &str) -> Result<(), String>;
    /// Asks Task Scheduler to run the task now.
    fn start_task(&mut self) -> Result<(), String>;
    /// Removes the task; true when there was one.
    fn remove_task(&mut self) -> bool;
    fn set_run_value(&mut self, text: &str) -> Result<(), String>;
    /// Removes the Run value; true when there was one.
    fn remove_run_value(&mut self) -> bool;
    /// Starts the background run now, apart from this program.
    fn start(&mut self, runner: &Path, args: &[String]) -> Result<(), String>;
    /// Stops the Beacon that runs, if one does: asks it, then ends it after a while.
    fn stop(&mut self) -> Stopped;
}

/// Sets Beacon up to start at logon and starts it now: the task, else the Run value. A
/// Beacon that runs is stopped first, so the one that starts reads the program and the
/// settings that are there now. The way not taken is removed, so only one is ever set up.
pub fn install(host: &mut dyn Logon, runner: &Path, args: &[String], sid: &str) -> Result<StartsBy, String> {
    let (Some(task), Some(value)) = (task_xml(runner, args, sid), run_value(runner, args)) else {
        return Err(format!("a task can't name the program {}", runner.display()));
    };
    if let Stopped::Left(pids) = host.stop() {
        return Err(format!("the running copy (process {}) did not stop", list(&pids)));
    }
    match host.register_task(&task) {
        Ok(()) => {
            host.remove_run_value();
            // Should Task Scheduler not start it now, it starts as the Run value would.
            if host.start_task().is_err() {
                host.start(runner, args)?;
            }
            Ok(StartsBy::Task)
        }
        Err(why) => {
            host.remove_task();
            host.set_run_value(&value).map_err(|e| format!("Task Scheduler refused the task ({why}), and the Run value could not be written: {e}"))?;
            host.start(runner, args)?;
            Ok(StartsBy::RunValue(why))
        }
    }
}

/// What `uninstall` did: whether there was a task and a Run value to remove, and how the
/// running Beacon stopped.
#[derive(Debug, PartialEq)]
pub struct Removed {
    pub task: bool,
    pub run_value: bool,
    pub stopped: Stopped,
}

/// Takes both ways to start away first, so nothing starts Beacon again while it stops, then
/// stops it.
pub fn uninstall(host: &mut dyn Logon) -> Removed {
    let task = host.remove_task();
    let run_value = host.remove_run_value();
    Removed { task, run_value, stopped: host.stop() }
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
        fn remove_task(&mut self) -> bool {
            self.did.push("remove task".into());
            true
        }
        fn set_run_value(&mut self, text: &str) -> Result<(), String> {
            self.did.push(format!("set value {text}"));
            if self.refuse_value { Err("access denied".into()) } else { Ok(()) }
        }
        fn remove_run_value(&mut self) -> bool {
            self.did.push("remove value".into());
            false
        }
        fn start(&mut self, _runner: &Path, args: &[String]) -> Result<(), String> {
            self.did.push(format!("start {}", args.join(" ")));
            Ok(())
        }
        fn stop(&mut self) -> Stopped {
            self.did.push("stop".into());
            self.running.take().unwrap_or(Stopped::Nothing)
        }
    }

    #[test]
    fn install_stops_the_running_copy_registers_the_task_and_starts_it() {
        let program = runner(r"C:\Beacon");
        let mut fake = Fake::default();
        assert_eq!(install(&mut fake, &program, &run_args(&dry()), SID), Ok(StartsBy::Task));
        assert_eq!(fake.did, ["stop", "register run --log-file --dry-run", "remove value", "start task"]);
        // Task Scheduler took the task but did not start it: started directly.
        let mut lazy = Fake { refuse_start_task: true, ..Fake::default() };
        assert_eq!(install(&mut lazy, &program, &run_args(&[]), SID), Ok(StartsBy::Task));
        assert_eq!(lazy.did[3..], ["start task", "start run --log-file"]);
    }

    #[test]
    fn a_refused_task_falls_back_to_the_run_value() {
        let program = runner(r"C:\zz beacon");
        let mut fake = Fake { refuse_task: Some("Access is denied.".into()), ..Fake::default() };
        assert_eq!(install(&mut fake, &program, &run_args(&[]), SID), Ok(StartsBy::RunValue("Access is denied.".into())));
        let value = run_value(&program, &run_args(&[])).unwrap();
        assert_eq!(fake.did, ["stop".into(), "register run --log-file".into(), "remove task".into(), format!("set value {value}"), "start run --log-file".into()]);
        // Neither way works: nothing is started, and the error says both.
        let mut neither = Fake { refuse_task: Some("Access is denied.".into()), refuse_value: true, ..Fake::default() };
        let e = install(&mut neither, &program, &run_args(&[]), SID).unwrap_err();
        assert!(e.contains("Access is denied.") && e.contains("access denied"), "{e}");
        assert!(!neither.did.iter().any(|d| d.starts_with("start")));
    }

    #[test]
    fn install_goes_no_further_when_the_running_copy_does_not_stop() {
        let mut stuck = Fake { running: Some(Stopped::Left(vec![4242, 77])), ..Fake::default() };
        let e = install(&mut stuck, &runner(r"C:\b"), &run_args(&[]), SID).unwrap_err();
        assert!(e.contains("4242, 77"), "{e}");
        assert_eq!(stuck.did, ["stop"]);
        // A path a task can't hold stops it before anything is done.
        let mut fake = Fake::default();
        assert!(install(&mut fake, &runner("C:\\a\"b"), &run_args(&[]), SID).is_err());
        assert!(fake.did.is_empty());
    }

    #[test]
    fn uninstall_removes_both_ways_to_start_before_it_stops_beacon() {
        let mut fake = Fake { running: Some(Stopped::Ended), ..Fake::default() };
        assert_eq!(uninstall(&mut fake), Removed { task: true, run_value: false, stopped: Stopped::Ended });
        assert_eq!(fake.did, ["remove task", "remove value", "stop"]);
        let mut asked = Fake { running: Some(Stopped::Asked), ..Fake::default() };
        assert_eq!(uninstall(&mut asked).stopped, Stopped::Asked);
    }
}
