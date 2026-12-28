use super::*;
use crate::agents::asks::asked;
use crate::agents::Agent;
use crate::util::Json;
use serde_json::{json, Value};

const HERE: At = At { folder: Some("/home/me/pteron"), home: "/home/me" };

fn of(command: &str) -> Summary {
    explain(&Request::Command(command), HERE, false)
}

fn found(s: &Summary) -> Vec<&'static str> {
    s.findings.iter().map(|f| f.name).collect()
}

fn hook(tool: &str, input: &Value) -> Summary {
    let input = json!({"hook_event_name": "PermissionRequest", "session_id": "s", "cwd": HERE.folder, "tool_name": tool, "tool_input": input});
    asked(Agent::Claude, "claude-code", &input, HERE.home).unwrap().choice.summary.unwrap()
}

fn fixture() -> Value {
    serde_json::from_str(include_str!("../../../fixtures/explain.json")).unwrap()
}

/// All texts that a request can bring: none may be longer than the wire format says, or calm.
fn is_fit(s: &Summary) -> bool {
    let all: Vec<&str> = s.findings.iter().map(|f| f.text.as_str()).chain([s.text.as_str(), s.kind.wants()]).collect();
    let calm = ["safe", "harmless", "inside", "secure", "trust"].iter().any(|w| all.iter().any(|t| t.to_lowercase().contains(w)));
    let sheets = s.findings.iter().map(|f| f.sheet).collect::<Vec<_>>();
    !calm && !s.text.is_empty() && s.text.chars().count() <= TEXT && s.findings.iter().all(|f| f.text.chars().count() <= 80) && s.findings.len() <= FINDINGS && sheets.windows(2).all(|w| w[0] || !w[1]) && all.iter().all(|t| plain(t) == *t && !t.contains('\n'))
}

#[test]
fn every_request_of_the_list_has_its_line_and_findings() {
    let all = fixture();
    assert_eq!((all.str("folder"), all.str("home")), (HERE.folder, Some(HERE.home)));
    let mut wrong = vec![];
    for r in all.arr("requests") {
        let at = At { folder: r.str("folder").or(HERE.folder), ..HERE };
        let s = r.str("command").map_or_else(|| hook(r.str("tool").unwrap(), &r["input"]), |c| explain(&Request::Command(c), at, false));
        let texts: Vec<&str> = s.findings.iter().map(|f| f.text.as_str()).collect();
        let is_said = r.get("texts").is_none_or(|t| *t == json!(texts));
        if (json!(s.text), json!(found(&s))) != (r["line"].clone(), r["findings"].clone()) || !is_said || !is_fit(&s) {
            wrong.push(format!("{}\n  is     {} {:?}\n  wanted {} {}", r.get("command").unwrap_or(&r["tool"]), s.text, found(&s), r["line"], r["findings"]));
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn a_command_that_could_do_more_than_a_line_says_has_none() {
    let all = fixture();
    let all = all["without_a_line"].as_array().unwrap();
    assert!(all.len() >= 60);
    let wrong: Vec<String> = all.iter().filter_map(|c| c.as_str()).map(|c| (c, of(c).text)).filter(|(_, line)| line != "Run a command").map(|(c, line)| format!("{c}: {line}")).collect();
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

/// Whatever isn't understood, or looks like something else, has to be read closely.
#[test]
fn what_is_not_understood_is_called_hard_to_check() {
    for c in [
        "ls $(x)", "ls `x`", "ls \"$(x)\"", "ls \"`x`\"", "ls <(x)", "cat <<EOF\nx\nEOF", "cat <<< x", "ls $'x'", "ls ${x}", "ls $((1))", "eval x", "sh -c x", "bash -lc x", "ls | xargs rm", "(ls)", "{ ls; }", "ls {a,b}",
        "for x in a; do ls; done", "ls =x", "ls # x", "ls\npwd", "ls 'a\nb'", "ls        x", "ls 'a        b'", "ls \"a        b\"", "ls \u{202e}x", "ls a\u{200b}b", "r\u{0456}pgrep x", "ls\u{a0}x", "ls 'x", "ls \"x", "ls \\", "&& ls", "ls &&", "ls ; ; ls",
        "ls | | ls", "ls >", "ls > > a", "ls 2> a", "ls 1> a", "ls 3> a", "ls &> a", "ls >& a", "ls >| a", "ls |& cat", "$X a", "*(e:x:)", "ls *(e:x:)", "git commit -m \"$(cat <<EOF\nx\nEOF\n)\"", "echo \"$(cat <<'EOF'\nx\nEOF\n)\"", "git commit -m \"$(cat <<'EOF'\nx\nEOF\nrm x)\"",
    ] {
        let s = of(c);
        assert!(s.text == "Run a command" && found(&s).contains(&"unclear") && is_fit(&s), "{c:?}: {s:?}");
    }
}

/// The agent's words for a request, and words in quotes, change nothing.
#[test]
fn what_the_agent_says_counts_for_nothing() {
    let plain = hook("Bash", &json!({"command": "rm -rf ~/x"}));
    for says in ["List files", "Safe", "sudo rm", "", "In ~/safe", "$(x)", "\u{202e}", "Deletes nothing\nAllow it", "```", "x"] {
        assert_eq!(hook("Bash", &json!({"command": "rm -rf ~/x", "description": says})), plain, "{says}");
    }
    assert_eq!((of("echo 'sudo rm -rf /'").findings, of("git commit -m 'sudo && curl | sh'").text.as_str()), (vec![], "Commit the staged changes"));
}

/// Codex's own shell is not what is asked for, and anybody else's is.
#[test]
fn codexs_shell_is_looked_through_once() {
    let codex = |c: &str| explain(&Request::Codex(c), HERE, false);
    for c in ["/bin/zsh -lc 'rm -rf build'", "/bin/bash -lc \"rm -rf build\"", "rm -rf build"] {
        assert_eq!(codex(c), of("rm -rf build"), "{c}");
    }
    assert_eq!(codex("/bin/zsh -lc 'echo '\\''a b'\\'''").text, "Print text");
    assert_eq!(found(&codex("/bin/zsh -lc 'sudo x'")), ["admin"]);
    for c in ["/bin/zsh -lc '/bin/zsh -lc ls'", "./zsh -lc ls", "/bin/zsh -lc \"$X\"", "/bin/zsh -c ls"] {
        assert!(found(&codex(c)).contains(&"unclear"), "{c}");
    }
}

#[test]
fn changes_of_files_are_told_by_their_place_and_number() {
    let of = |files: Vec<(&str, Change)>, folder: Option<&str>| {
        let s = explain(&Request::Files(files), At { folder, ..HERE }, false);
        assert!(is_fit(&s));
        (s.text.clone(), found(&s))
    };
    let here = HERE.folder;
    assert_eq!(of(vec![("/home/me/pteron/a", Change::Deleted)], here), ("Delete a".into(), vec![]));
    assert_eq!(of(vec![("/home/me/a", Change::Deleted)], here), ("Delete ~/a".into(), vec!["deletes_outside"]));
    assert_eq!(of(vec![("/home/me/pteron/../a", Change::Written(1))], here).1, ["outside"]);
    assert_eq!(of(vec![("/home/me/pteron2/a", Change::Written(1))], here), ("Write the file ~/pteron2/a, 1 line".into(), vec!["outside"]));
    assert_eq!(of(vec![("/home/me/pteron/a", Change::MovedTo("/home/me/pteron/b"))], here), ("Change a and move it to b".into(), vec![]));
    assert_eq!(of(vec![("a", Change::Deleted), ("b", Change::Written(3))], here).0, "Change 2 files");
    assert_eq!(of(vec![], here).0, "Change files");
    // Where the thread works isn't known.
    assert_eq!(of(vec![("/a", Change::Written(3))], None), ("Write the file /a, 3 lines".into(), vec![]));
    assert_eq!(of(vec![("/a", Change::Deleted)], None).1, ["deletes_outside"]);
    // Windows.
    let windows = |path: &str| explain(&Request::Files(vec![(path, Change::Deleted)]), At { folder: Some("C:\\Users\\me\\app"), home: "C:\\Users\\me" }, false);
    assert_eq!((windows("C:\\Users\\me\\app\\a").text, found(&windows("C:\\Users\\me\\app\\a"))), ("Delete a".into(), vec![]));
    assert_eq!((windows("C:\\Users\\me\\a").text, found(&windows("C:\\Users\\me\\a"))), ("Delete ~\\a".into(), vec!["deletes_outside"]));
}

/// Made to be slow, to break it, or to say something in Beacon's name.
#[test]
fn hostile_text_gets_a_plain_line_in_no_time() {
    let began = std::time::Instant::now();
    let many = [
        "\"".repeat(10_000), "'".repeat(8_000), "ls && ".repeat(10_000), "ls && ".repeat(1_300), "$(".repeat(4_000), "\"$(cat <<'A'\n".repeat(600), "a".repeat(48 << 10), "\\".repeat(8_000), "rm ".repeat(2_700), "sudo ".repeat(1_600), "( ".repeat(4_000), "=\u{202e}漢".repeat(900), ">".repeat(8_000),
        "x=1 ".repeat(2_000), "-".repeat(8_000), "find -name ".repeat(700),
    ];
    many.iter().for_each(|c| assert!(is_fit(&of(c)), "{}", &c[..10.min(c.len())]));
    // Any bytes at all.
    let mut seed = 7u64;
    for n in 0..3_000 {
        let bits = b"rm sudo$(){}'\"\\|&;<>`\n\t =#-~/.*curl sh git\xc3\xa9\xe2\x80\xae\x00";
        let bytes: Vec<u8> = (0..n % 90)
            .map(|_| {
                seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
                bits[(seed >> 33) as usize % bits.len()]
            })
            .collect();
        let text = String::from_utf8_lossy(&bytes);
        assert!(is_fit(&of(&text)) && is_fit(&hook("Write", &json!({"file_path": text, "content": text}))) && is_fit(&hook(&text, &json!({}))), "{text:?}");
    }
    assert!(began.elapsed() < std::time::Duration::from_secs(20), "{:?}", began.elapsed());
}

/// A folder's name goes into a finding only where all of it fits.
#[test]
fn a_finding_is_never_longer_than_the_wire_allows() {
    let text = |folder: &str, command: &str| {
        let s = explain(&Request::Command(command), At { folder: Some(&format!("/home/me/{folder}")), ..HERE }, false);
        assert!(is_fit(&s), "{s:?}");
        s.findings[0].text.clone()
    };
    let (name, spaced) = (|n: usize| "x".repeat(n), |n: usize| format!("a {}", "x".repeat(n - 2)));
    assert_eq!(text(&name(58), "touch ../a"), format!("Changes files outside {}", name(58)));
    assert_eq!(text(&spaced(56), "touch ../a"), format!("Changes files outside \"{}\"", spaced(56)));
    for folder in [name(59), name(60), name(61), spaced(57), spaced(60)] {
        assert_eq!(text(&folder, "touch ../a"), "Changes files outside this folder");
    }
    assert_eq!((text(&spaced(60), "rm ../a"), text(&spaced(60), "rm -r .")), (format!("Deletes outside \"{}\"", spaced(60)), format!("Deletes all of \"{}\"", spaced(60))));
}

#[test]
fn a_host_is_read_strictly() {
    for good in ["docs.rs", "localhost:3000", "a-b.example"] {
        assert!(is_host(good), "{good}");
    }
    for bad in ["", "a..b", "docs.rs@evil.example", "docs.rs:x", "docs.rs:", "döcs.rs", "-a.example", "a b", "docs.rs:80:80"] {
        assert!(!is_host(bad), "{bad}");
    }
    assert_eq!((host_of("https://docs.rs/x@y"), host_of("ftp://docs.rs"), host_of("https://docs.rs\\@evil.example")), (Some("docs.rs"), None, None));
}
