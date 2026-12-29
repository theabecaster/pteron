//! The list, line by line, and the check of the program file.

use crate::list::{check, Listed, Search, Tool};
use crate::program::{file, on_disk, Entry, What};
use std::collections::HashMap;
use std::io;
use std::path::Path;

fn words(line: &str) -> Vec<String> {
    line.split(' ').map(String::from).collect()
}

fn ask(line: &str) -> Result<Listed, String> {
    check(&words(line), &Tool::ALL)
}

#[test]
fn these_lines_can_be_asked_for() {
    let same = [
        "apt-get update", "apt-get update -q", "apt-get -qq update",
        "apt-get install -y ripgrep", "apt-get -y install ripgrep fd-find", "apt-get install ripgrep -y",
        "apt-get install -y -qq --no-install-recommends g++ libstdc++6 python3.12 0ad",
        "apt-get install -y nginx=1.24.0-2ubuntu7.5", "apt-get install -y libc6:i386=2.39-0ubuntu8~rc1+b1", "apt-get install -y vim=2:9.1.0016-1",
        "apt-get upgrade -y", "apt-get upgrade -y --no-install-recommends", "apt-get remove -y nginx nginx-common:amd64",
        "apt-get autoremove -y -q", "apt-get install -y sudo",
        "dnf install -y ripgrep", "dnf install -y -q gcc-c++ java-21-openjdk.x86_64 vim-enhanced-9.1.100-1.fc45", "dnf upgrade -y", "dnf upgrade -y glibc",
        "dnf remove -y nginx", "dnf autoremove -y", "dnf install -y NetworkManager",
        "pacman -S --noconfirm ripgrep", "pacman -S --noconfirm --needed base-devel gtk2+extra", "pacman -Syu --noconfirm", "pacman --noconfirm -Syu ripgrep",
        "pacman -R --noconfirm nginx", "pacman -Rs --noconfirm nginx",
        "systemctl restart nginx.service", "systemctl start docker.socket", "systemctl enable --now fstrim.timer", "systemctl stop a.service b.service",
        "systemctl disable --now nginx.service", "systemctl restart systemd-resolved.service", "systemctl reload snapd.apparmor.service",
    ];
    for line in same {
        assert_eq!(ask(line).unwrap_or_else(|why| panic!("{line}: {why}")).arguments(), words(line), "{line}");
    }
    let named = [
        ("systemctl restart nginx", "systemctl restart nginx.service"),
        ("systemctl enable docker php8.3-fpm --now", "systemctl enable --now docker.service php8.3-fpm.service"),
        ("systemctl start foo.bar", "systemctl start foo.bar.service"),
    ];
    for (line, full) in named {
        assert_eq!(ask(line).unwrap().arguments(), words(full), "{line}");
    }
}

#[test]
fn these_lines_are_refused() {
    let lines = [
        // No row.
        "docker restart web", "git status", "sh", "env apt-get update", "sudo apt-get update", "/usr/bin/apt-get update", "./apt-get update", "snap install x",
        "apt-cache dumpavail", "APT-GET update", "",
        // apt-get: other verbs, options that change what it reads or runs, short options in one word.
        "apt-get", "apt-get -y", "apt-get purge -y x", "apt-get dist-upgrade -y", "apt-get full-upgrade -y", "apt-get build-dep -y x", "apt-get source x",
        "apt-get satisfy -y x", "apt-get reinstall -y x", "apt-get autopurge -y", "apt-get clean", "apt-get Install -y x",
        "apt-get update -o APT::Update::Pre-Invoke::=/tmp/x", "apt-get -oDPkg::Pre-Invoke::=/tmp/x install -y x", "apt-get install -y -c /tmp/x y",
        "apt-get install -y -c=/tmp/x y", "apt-get install -y --option=x y", "apt-get install -y --config-file=/tmp/x y", "apt-get install -y -t sid x",
        "apt-get install -y --with-source=/tmp/x y", "apt-get install -y --allow-unauthenticated x", "apt-get install -y --reinstall x",
        "apt-get install -yq x", "apt-get install -y -q=2 x", "apt-get install --yes x", "apt-get install --assume-no -y x", "apt-get install -y -- x", "apt-get install -y - x",
        "apt-get upgrade -y x", "apt-get autoremove -y x", "apt-get update x", "apt-get install -y", "apt-get remove -y --purge x",
        // Names that apt-get reads as something else.
        "apt-get install -y foo-", "apt-get install -y foo=1.0-", "apt-get install -y foo=1.0+", "apt-get install -y foo:amd64-", "apt-get remove -y foo+", "apt-get remove -y g++",
        "apt-get install -y foo/sid", "apt-get install -y ./x.deb", "apt-get install -y /tmp/x.deb", "apt-get install -y x.deb", "apt-get install -y x.dsc",
        "apt-get install -y x.changes", "apt-get install -y ~i", "apt-get install -y ~nfoo", "apt-get install -y ?installed", "apt-get install -y ^foo", "apt-get install -y task^",
        "apt-get install -y foo.*", "apt-get install -y foo*", "apt-get install -y foo[12]", "apt-get install -y foo$", "apt-get install -y foo=1.*",
        "apt-get install -y foo=", "apt-get install -y foo==1", "apt-get install -y =1", "apt-get install -y foo:", "apt-get install -y foo:any", "apt-get install -y foo:amd64:i386",
        "apt-get install -y Foo", "apt-get install -y x", "apt-get install -y .foo", "apt-get install -y +foo", "apt-get install -y foo,bar", "apt-get install -y foo;id",
        "apt-get install -y $(id)", "apt-get install -y foo\nbar", "apt-get install -y foo\tbar", "apt-get install -y foo\\bar", "apt-get install -y 'foo'", "apt-get install -y f\u{043e}o",
        "apt-get install -y  foo", "apt-get remove -y foo=1.0",
        "apt-get remove -y sudo", "apt-get remove -y sudo:amd64", "apt-get remove -y sudo-rs", "apt-get remove -y sudo-ldap", "apt-get remove -y libpam0g", "apt-get remove -y libpam-modules",
        // dnf
        "dnf install -y @development-tools", "dnf install -y /tmp/x", "dnf install -y ./x.rpm", "dnf install -y x.rpm", "dnf install -y x.RPM", "dnf install -y https://example.com/x.rpm",
        "dnf install -y foo*", "dnf install -y foo>=1", "dnf install -y foo=1", "dnf install -y nodejs:20", "dnf install -y libfoo.so.1()(64bit)", "dnf install -y {a,b}",
        "dnf install -y --setopt=pluginpath=/tmp x", "dnf install -y --repofrompath=a,/tmp/a x", "dnf install -y --nogpgcheck x", "dnf install -y --installroot=/tmp x",
        "dnf install -y --allowerasing x", "dnf install -y --use-host-config x", "dnf --config=/tmp/x install -y y", "dnf install -yq x", "dnf upgrade --assumeyes", "dnf install -y",
        "dnf autoremove -y x", "dnf system-upgrade reboot -y", "dnf distro-sync -y", "dnf downgrade -y x", "dnf swap -y a b", "dnf copr enable x", "dnf do -y x", "dnf update -y",
        "dnf remove -y sudo", "dnf remove -y sudo.x86_64", "dnf remove -y sudo-1.9.17-3.fc45", "dnf remove -y SUDO", "dnf remove -y visudo", "dnf remove -y pam", "dnf remove -y pam-libs",
        "dnf remove -y pam.x86_64", "dnf remove -y libpam.so.0",
        // pacman
        "pacman", "pacman foo", "pacman -U --noconfirm x.pkg.tar.zst", "pacman -Sy --noconfirm x", "pacman -Sy --noconfirm", "pacman -Su --noconfirm", "pacman -Syyu --noconfirm",
        "pacman -Syuu --noconfirm", "pacman -S --noconfirm", "pacman -S --noconfirm -", "pacman -S --noconfirm --", "pacman -S --noconfirm core/bash", "pacman -S --noconfirm bash>=5",
        "pacman -S --noconfirm bash=5", "pacman -S -S --noconfirm x", "pacman -S -R --noconfirm x", "pacman -S --noconfirm --overwrite=* x", "pacman -S --noconfirm --hookdir /tmp x",
        "pacman -S --noconfirm --hookdir=/tmp x", "pacman -S --noconfirm --config=/tmp/x y", "pacman -S --noconfirm --root /tmp x", "pacman -S --noconfirm --dbpath=/tmp x",
        "pacman -S --noconfirm --gpgdir=/tmp x", "pacman -S --noconfirm -dd x", "pacman -S --noconfirm --asdeps x", "pacman -S --noconfirm --confirm x", "pacman -S --noconf x",
        "pacman -Rns --noconfirm x", "pacman -Rsc --noconfirm x", "pacman -Rdd --noconfirm x", "pacman -Rss --noconfirm x", "pacman -R --noconfirm --needed x", "pacman -R --noconfirm",
        "pacman --sync --noconfirm x", "pacman -S --noconfirm @x", "pacman -S --noconfirm x*", "pacman -R --noconfirm sudo", "pacman -Rs --noconfirm pam", "pacman -R --noconfirm pambase",
        // systemctl
        "systemctl", "systemctl start", "systemctl --now", "systemctl reboot", "systemctl poweroff", "systemctl edit nginx", "systemctl link /home/abe/x.service", "systemctl daemon-reload",
        "systemctl daemon-reexec", "systemctl set-environment A=b", "systemctl import-environment", "systemctl mask nginx", "systemctl unmask nginx", "systemctl isolate rescue.target",
        "systemctl kill nginx", "systemctl set-property nginx a=b", "systemctl bind nginx /a", "systemctl mount-image nginx /a", "systemctl switch-root /a", "systemctl reenable nginx",
        "systemctl preset nginx", "systemctl try-restart nginx", "systemctl status nginx", "systemctl enable /home/abe/x.service", "systemctl enable ./x.service", "systemctl start ../x",
        "systemctl start --now nginx", "systemctl enable --runtime nginx", "systemctl enable --force nginx", "systemctl enable --root=/tmp nginx", "systemctl enable --user nginx",
        "systemctl -H host restart nginx", "systemctl -M box restart nginx", "systemctl restart --no-block nginx", "systemctl restart -- nginx", "systemctl enable --no nginx",
        "systemctl start graphical.target", "systemctl start home.mount", "systemctl start /home", "systemctl start x.device", "systemctl start x.path", "systemctl stop user.slice",
        "systemctl stop session-1.scope", "systemctl stop swap.swap", "systemctl start x.automount", "systemctl restart *", "systemctl restart ngin?", "systemctl restart ngin[x]",
        "systemctl restart getty@tty1", "systemctl start debug-shell@x.service", "systemctl start -.mount", "systemctl start a\\x2db.service", "systemctl start .service", "systemctl restart a%b",
        "systemctl start systemd-reboot", "systemctl start systemd-reboot.service", "systemctl start reboot", "systemctl start systemd-poweroff.service", "systemctl start systemd-halt",
        "systemctl start systemd-kexec", "systemctl start systemd-soft-reboot", "systemctl start systemd-suspend", "systemctl start systemd-hibernate", "systemctl start rescue",
        "systemctl start emergency.service", "systemctl enable debug-shell", "systemctl start debug-shell.service", "systemctl enable debug-shell.socket", "systemctl start initrd-switch-root",
        "systemctl start systemd-factory-reset-request", "systemctl start system-update-cleanup", "systemctl start selinux-autorelabel", "systemctl start friendly-recovery.service", "systemctl start kmscon",
        "systemctl start dbus-org.freedesktop.sysupdate1", "systemctl start console-getty", "systemctl start snapd.system-shutdown.service", "systemctl start plymouth", "systemctl start dnf5-offline-transaction-cleanup", "systemctl start systemd-sysinstall",
        "systemctl start systemd-storagetm", "systemctl start systemd-sysupdate-reboot.timer", "systemctl start systemd-", "systemctl stop pteron-root.socket", "systemctl restart pteron-root", "systemctl restart pteron-root.service.service",
        "systemctl stop pteron-root-command-1",
    ];
    for line in lines {
        let why = ask(line).err().unwrap_or_else(|| panic!("allowed: {line:?}"));
        assert!(why.contains("Nothing was asked or run."), "{line:?}: {why}");
        assert!(why.bytes().all(|b| (32..127).contains(&b)) || why.contains('…'), "{why:?}");
        assert!(!why.contains(['\n', '\t', '\u{43e}']), "{why:?}");
    }
    assert!(ask(&format!("apt-get install -y {}", "x".repeat(256))).is_err());
    assert!(ask(&format!("systemctl start {}", "x".repeat(248))).is_err());
    assert!(check(&[], &Tool::ALL).is_err());
    assert!(check(&words("apt-get install -y foo bar"), &[Tool::AptGet]).is_ok());
    assert!(check(&["apt-get".into(), "install".into(), "-y".into(), "foo bar".into()], &Tool::ALL).is_err());
}

#[test]
fn a_refusal_says_what_would_work() {
    let here = [Tool::AptGet, Tool::Systemctl];
    let why = |line: &str| check(&words(line), &here).unwrap_err();
    assert_eq!(
        why("docker ps"),
        "pteron-sudo can't ask for docker. Nothing was asked or run. It can ask for: apt-get, systemctl. For anything else, the person uses sudo in a terminal."
    );
    assert_eq!(
        why("apt-get install ripgrep"),
        "Add -y: nobody can answer questions here. Nothing was asked or run. Use: pteron-sudo apt-get install -y ripgrep"
    );
    assert_eq!(why("apt install -y ripgrep"), "Use apt-get. Nothing was asked or run. Use: pteron-sudo apt-get install -y ripgrep");
    assert_eq!(why("apt install ripgrep"), why("apt-get install ripgrep"));
    assert!(why("dnf install -y ripgrep").starts_with("pteron-sudo can't ask for dnf."));
    assert_eq!(why("apt-get install -y foo-"), "pteron-sudo can't ask for apt-get foo-: that is not a plain name. Nothing was asked or run.");
    // A line that is put right can be asked for as it is printed.
    for line in ["apt install a1", "apt-get -q upgrade", "dnf5 install a", "yum upgrade", "pacman -Syu", "pacman -S a", "pacman a -Rs"] {
        let why = ask(line).unwrap_err();
        let better = why.split("Use: pteron-sudo ").nth(1).unwrap_or_else(|| panic!("{why}"));
        ask(better).unwrap_or_else(|why| panic!("{better}: {why}"));
    }
}

/// As `apt-cache dumpavail` writes it, with names that stand anywhere but in a name's place.
const RECORDS: &str = "Package: g++\nProvides: awk, c++-compiler\nDescription: a compiler\n Package: ripgre\n\n\
    Package: install\nVersion: 1\n\nPackage: python3.12\nVersion: 3\nReplaces: python3.1\n\nPackage: ripgrep\nVersion: 14\n\n";

#[test]
fn a_package_apt_does_not_know_is_named() {
    let unknown = |line: &str| {
        let listed = ask(line).unwrap();
        // However the output is cut into parts.
        let found = [1, 7, RECORDS.len()].map(|size| {
            let mut search = Search::new(listed.packages());
            RECORDS.as_bytes().chunks(size).for_each(|part| search.read(part).unwrap());
            search.end().unwrap().map(String::from)
        });
        assert!(found[0] == found[1] && found[1] == found[2], "{line}");
        found[0].clone()
    };
    assert_eq!(unknown("apt-get install -y ripgrep g++:amd64 python3.12=3.12.3-1"), None);
    // Unknown, a pattern for another, one that others provide, and one in a description.
    for name in ["zz-none", "python3.1", "ripgrep.", "awk", "ripgre"] {
        assert_eq!(unknown(&format!("apt-get install -y g++ {name}")), Some(name.into()));
    }
    // A name that is also a verb is a name here.
    assert_eq!(unknown("apt-get install -y update"), Some("update".into()));
    assert_eq!(unknown("apt-get install -y install"), None);
    assert!(ask("apt-get upgrade -y").unwrap().packages().is_empty());
    assert!(ask("dnf install -y whatever").unwrap().packages().is_empty());
}

#[test]
fn a_list_of_packages_that_stops_early_is_refused() {
    let read = |bytes: &[u8]| {
        let mut search = Search::new(vec!["g++"]);
        search.read(bytes).and_then(|()| search.end().map(|missing| missing.is_none()))
    };
    // Between two records only the program's end tells, and that is looked at as well.
    let ends: Vec<usize> = RECORDS.match_indices("\n\n").map(|(at, _)| at + 2).collect();
    for count in 0..=RECORDS.len() {
        assert_eq!(read(&RECORDS.as_bytes()[..count]).is_ok(), ends.contains(&count), "{count}");
    }
    let long = |count: usize| [b"Package: g++\nX: ".as_slice(), &vec![b'x'; count], b"\n\n"].concat();
    assert_eq!(read(&long(100_000)), Ok(true));
    assert!(read(&long(Search::MOST)).is_err());
}

/// A made-up file system: root owns everything, 0755, unless a line says otherwise.
fn disk(changes: &[(&'static str, Entry)]) -> impl Fn(&Path) -> io::Result<Entry> {
    let mut all = HashMap::new();
    for folder in ["/", "/usr", "/usr/bin", "/usr/lib", "/etc", "/etc/alternatives"] {
        all.insert(folder, entry(What::Folder));
    }
    for program in ["/usr/bin/apt-get", "/usr/bin/dnf5", "/usr/bin/pacman", "/usr/bin/systemctl"] {
        all.insert(program, entry(What::File));
    }
    all.insert("/usr/bin/dnf", entry(What::Link("dnf5".into())));
    all.extend(changes.iter().cloned());
    move |path: &Path| all.get(path.to_str().unwrap()).cloned().ok_or_else(|| io::ErrorKind::NotFound.into())
}

fn entry(what: What) -> Entry {
    Entry { uid: 0, mode: 0o100755, what }
}

fn link(to: &str) -> Entry {
    Entry { uid: 0, mode: 0o120777, what: What::Link(to.into()) }
}

#[test]
fn a_program_only_root_can_change_is_found() {
    assert_eq!(file(Tool::AptGet, disk(&[])).unwrap(), "/usr/bin/apt-get");
    assert_eq!(file(Tool::Dnf, disk(&[])).unwrap(), "/usr/bin/dnf5");
    for to in ["../lib/apt", "/usr/lib/apt", "/usr/../usr/bin/../lib/apt", "/../usr/lib/apt"] {
        let there = [("/usr/bin/apt-get", link(to)), ("/usr/lib/apt", entry(What::File))];
        assert_eq!(file(Tool::AptGet, disk(&there)).unwrap(), "/usr/lib/apt", "{to}");
    }
    let alternatives = [("/usr/bin/apt-get", link("/etc/alternatives/a")), ("/etc/alternatives/a", link("/usr/lib/apt")), ("/usr/lib/apt", entry(What::File))];
    assert_eq!(file(Tool::AptGet, disk(&alternatives)).unwrap(), "/usr/lib/apt");
}

#[test]
fn a_program_others_can_change_is_refused() {
    let mode = |mode| Entry { mode, ..entry(What::Folder) };
    let theirs = |what| Entry { uid: 1000, ..entry(what) };
    let cases: Vec<Vec<(&'static str, Entry)>> = vec![
        vec![("/usr/bin/apt-get", theirs(What::File))],
        vec![("/usr/bin/apt-get", Entry { mode: 0o100775, ..entry(What::File) })],
        vec![("/usr/bin/apt-get", Entry { mode: 0o100757, ..entry(What::File) })],
        vec![("/usr/bin/apt-get", Entry { mode: 0o100644, ..entry(What::File) })],
        vec![("/usr/bin/apt-get", entry(What::Folder))],
        vec![("/usr/bin/apt-get", entry(What::Other))],
        vec![("/usr/bin", theirs(What::Folder))],
        vec![("/usr/bin", mode(0o040777))],
        vec![("/usr/bin", mode(0o041777))],
        vec![("/usr", mode(0o040775))],
        vec![("/", mode(0o040777))],
        vec![("/usr/bin/apt-get", link("/home/abe/apt-get"))],
        vec![("/usr/bin/apt-get", Entry { uid: 1000, ..link("/usr/lib/apt") }), ("/usr/lib/apt", entry(What::File))],
        vec![("/usr/bin/apt-get", link("/opt/x/apt")), ("/opt", mode(0o040777)), ("/opt/x", mode(0o040755)), ("/opt/x/apt", entry(What::File))],
        vec![("/usr/bin/apt-get", link("apt-get"))],
        vec![("/usr/bin/apt-get", link("/usr/lib/apt/x")), ("/usr/lib/apt", entry(What::File)), ("/usr/lib/apt/x", entry(What::File))],
        vec![("/usr/bin/apt-get", link("/"))],
    ];
    for (i, case) in cases.iter().enumerate() {
        assert!(file(Tool::AptGet, disk(case)).is_err(), "case {i}");
    }
    // dnf 4, which reads other names and options.
    let four = [("/usr/bin/dnf", link("dnf-3")), ("/usr/bin/dnf-3", entry(What::File))];
    assert!(file(Tool::Dnf, disk(&four)).is_err());
}

#[test]
fn the_real_disk_is_read_without_following_links() {
    assert_eq!(on_disk(Path::new("/")).unwrap().what, What::Folder);
    let folder = std::env::temp_dir().join(format!("pteron-root-test-{}", std::process::id()));
    std::fs::create_dir(&folder).unwrap();
    std::os::unix::fs::symlink("/nowhere", folder.join("link")).unwrap();
    let found = on_disk(&folder.join("link")).map(|e| e.what);
    std::fs::remove_dir_all(&folder).unwrap();
    assert_eq!(found.unwrap(), What::Link("/nowhere".into()));
}
