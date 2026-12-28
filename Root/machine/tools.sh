#!/bin/sh
# The real package tools through the root program, approved by the stand-in: names that don't
# exist, an install, a removal, a service, a step that wants a terminal, and the upgrade of libc
# and systemd by the program that they run under. Run as root after prepare.sh.
#   tools.sh <folder with stand_in>
set -u
box=$1/stand_in
failed=0
. /etc/os-release
echo "### $PRETTY_NAME, $(systemctl --version | head -1)"
check() { # name, command...
  name=$1; shift
  if "$@" > /tmp/said 2>&1; then echo "ok     $name"; else echo "FAILED $name"; tail -25 /tmp/said | cut -c1-300; failed=$((failed+1)); fi
}
approve() { rm -f /run/pteron-root/counts; timeout 1500 "$box" approve "$@"; }
quiet() { timeout 60 "$box" quiet "$@"; }
not() { ! "$@"; }
has() { case $ID in fedora) rpm -q "$1";; arch) pacman -Q "$1";; *) dpkg-query -W -f '${db:Status-Abbrev}\n' "$1" | grep -q '^ii';; esac; }
whole() { case $ID in fedora) rpm -V glibc;; arch) pacman -Dk;; *) [ -z "$(dpkg --audit)" ];; esac; }
versions() { case $ID in fedora) rpm -q glibc systemd;; arch) pacman -Q glibc systemd;; *) dpkg-query -W -f '${Package}=${Version}\n' libc6 systemd;; esac | tr '\n' ' '; }

cat > /etc/systemd/system/zz-test.service <<'U'
[Service]
ExecStart=/usr/bin/sleep 1000
U
systemctl daemon-reload
check "a service is started" approve systemctl start zz-test
check "it runs" systemctl is-active zz-test.service
check "a service that doesn't exist: the tool's own error" sh -c "timeout 60 $box approve systemctl restart zz-none | grep -q '== exit 5'"
check "a service is stopped" approve systemctl stop zz-test.service
check "it doesn't run" not systemctl is-active zz-test.service

case $ID in
fedora) install="dnf install -y"; remove="dnf remove -y"; upgrade="dnf upgrade -y glibc systemd";;
arch) install="pacman -S --noconfirm"; remove="pacman -Rs --noconfirm"; upgrade="pacman -Syu --noconfirm";;
*) install="apt-get install -y"; remove="apt-get remove -y"
  approve apt-get update > /tmp/said 2>&1 || { tail -5 /tmp/said; failed=$((failed+1)); }
  upgrade="apt-get install -y $(dpkg-query -W -f '${source:Package} ${db:Status-Abbrev} ${binary:Package}\n' | awk '($1=="glibc"||$1=="systemd") && $2=="ii" {print $3}' | tr '\n' ' ')";;
esac

echo "before: $(versions)"
start=$(date '+%Y-%m-%d %H:%M:%S')
check "libc and systemd are upgraded" approve $upgrade
grep -v '^\(Get:\|Selecting\|Preparing\|Unpacking\|Setting up\|(Reading\)' /tmp/said | tail -6 | cut -c1-200
echo "after:  $(versions)"
check "nothing is half installed" whole
echo "journal:"; journalctl --no-pager -o cat --since "$start" | grep -E '^request|Reexecuting|needrestart' | cut -c1-160 | tail -12
check "the next request works" approve systemctl start zz-test

check "a package is installed" approve $install tree
check "it is there" has tree
check "a package is removed" approve $remove tree
check "it is gone" not has tree
case $ID in debian|ubuntu)
  check "a name that apt doesn't know never reaches the phone" quiet apt-get install -y no-such-package
  check "nor does one that apt would read as a pattern" quiet apt-get install -y tre.
  check "nor one good name beside it" quiet apt-get install -y tree tre.
  W=$(mktemp -d); R=/srv/test-packages; mkdir -p $W/DEBIAN $R; chmod 755 $W $R
  printf 'Package: zz-tty\nVersion: 1\nArchitecture: all\nMaintainer: none <none@example.com>\nDescription: throwaway\n' > $W/DEBIAN/control
  printf '#!/bin/sh\nread x </dev/tty || { echo "no terminal"; exit 1; }\n' > $W/DEBIAN/postinst; chmod 755 $W/DEBIAN/postinst
  dpkg-deb --root-owner-group -b $W $R/zz-tty_1.deb >/dev/null
  { dpkg-deb -f $R/zz-tty_1.deb; echo "Filename: ./zz-tty_1.deb"; echo "Size: $(stat -c %s $R/zz-tty_1.deb)"; echo "SHA256: $(sha256sum $R/zz-tty_1.deb | cut -d' ' -f1)"; } > $R/Packages
  echo "deb [trusted=yes] file:$R ./" > /etc/apt/sources.list.d/zz-test.list; apt-get update >/dev/null 2>&1
  check "a step that wants a terminal fails at once instead of hanging" sh -c "timeout 60 $box approve apt-get install -y zz-tty > /tmp/tty; grep -q 'no terminal' /tmp/tty && grep -q '== exit 100' /tmp/tty"
  dpkg -P --force-all zz-tty >/dev/null 2>&1; rm -rf $W $R /etc/apt/sources.list.d/zz-test.list;;
esac
systemctl stop zz-test; rm -f /etc/systemd/system/zz-test.service; systemctl daemon-reload
echo "$failed failed"
[ $failed = 0 ]
