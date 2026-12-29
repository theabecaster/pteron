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
  # Packages of our own: one whose step reads from the terminal, one that is there for this
  # architecture only, and one for another architecture that its name matches as a pattern.
  native=$(dpkg --print-architecture); second=i386; [ "$native" = arm64 ] && second=armhf
  W=$(mktemp -d); R=/srv/test-packages; mkdir -p $R; chmod 755 $R
  make() { # name, architecture, the step after it is installed
    rm -rf $W/p; mkdir -p $W/p/DEBIAN; chmod 755 $W/p $W/p/DEBIAN
    printf 'Package: %s\nVersion: 1\nArchitecture: %s\nMaintainer: none <none@example.com>\nDescription: throwaway\n' $1 $2 > $W/p/DEBIAN/control
    [ -z "${3-}" ] || { printf '#!/bin/sh\n%s\n' "$3" > $W/p/DEBIAN/postinst; chmod 755 $W/p/DEBIAN/postinst; }
    dpkg-deb --root-owner-group -b $W/p $R/$1_$2.deb >/dev/null
    { dpkg-deb -f $R/$1_$2.deb; echo "Filename: ./$1_$2.deb"; echo "Size: $(stat -c %s $R/$1_$2.deb)"; echo "SHA256: $(sha256sum $R/$1_$2.deb | cut -d' ' -f1)"; echo; } >> $R/Packages
  }
  make zz-tty all 'read x </dev/tty || { echo "no terminal"; exit 1; }'
  make zz-one.2 $native; make libzz-one.2-dev $second
  dpkg --add-architecture $second
  echo "deb [trusted=yes arch=$native,$second] file:$R ./" > /etc/apt/sources.list.d/zz-test.list
  apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/zz-test.list -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 update >/dev/null 2>&1

  printf 'Dpkg::Use-Pty "0";\n' > /tmp/without.conf
  check "EXPECTED FAILURE: without our setting apt takes a name for another architecture as a pattern" sh -c "APT_CONFIG=/tmp/without.conf apt-get -s install -y zz-one.2:$second | grep '^Inst libzz-one.2-dev'"
  check "with it apt knows no such package" sh -c "timeout 60 $box approve apt-get install -y zz-one.2:$second > /tmp/arch; grep -q 'Unable to locate package zz-one.2:$second' /tmp/arch && grep -q '== exit 100' /tmp/arch"
  check "and installs nothing" not has libzz-one.2-dev:$second
  check "a name with a dot that is there is installed" approve apt-get install -y zz-one.2:$native
  check "for this architecture" has zz-one.2:$native
  check "nor does a removal read a name as a pattern" sh -c "timeout 60 $box approve apt-get remove -y zz-one.2:$second > /tmp/arch; grep -q '== exit 100' /tmp/arch"
  check "so it is still there" has zz-one.2:$native
  check "a step that wants a terminal fails at once instead of hanging" sh -c "timeout 60 $box approve apt-get install -y zz-tty > /tmp/tty; grep -q 'no terminal' /tmp/tty && grep -q '== exit 100' /tmp/tty"

  dpkg -P --force-all zz-tty >/dev/null 2>&1
  # A source that comes first and names libc6 for another architecture. apt has libc6 then, and
  # one of its two lists hasn't.
  R=$R/first; mkdir $R; make zz-first all; sed -i "/^Package: zz-first/a Depends: libc6:$second" $R/Packages
  echo "deb [trusted=yes] file:$R ./" > /etc/apt/sources.list.d/000-zz.list
  apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/000-zz.list -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 update >/dev/null 2>&1
  check "EXPECTED FAILURE: with such a source apt-cache pkgnames leaves libc6 out" sh -c "! apt-cache pkgnames | grep -qx libc6"
  check "libc6 is found all the same" approve apt-get install -y libc6:$native
  check "a name that others provide never reaches the phone" quiet apt-get install -y awk
  # The list has to come whole and to a good end, and in time. `tree` is in every one of these.
  unread() { quiet apt-get install -y tree > /tmp/unread && grep -q "Can't read the list of packages" /tmp/unread; }
  mv /usr/bin/apt-cache $W/apt-cache
  check "without apt-cache nothing is asked" unread
  list="/tmp/zz-list"; $W/apt-cache dumpavail > $list; at=$(grep -bm1 '^Package: tree$' $list | cut -d: -f1)
  stands_in() { printf '#!/bin/sh\n%s\n' "$1" > /usr/bin/apt-cache; chmod 755 /usr/bin/apt-cache; }
  stands_in "cat $list"; check "with its whole output the phone is asked" approve apt-get install -y tree
  stands_in "sleep 10; cat $list"; check "a list that takes 10 seconds doesn't hold up the word after the approval" approve apt-get install -y tree
  check "a list that changed while the phone was asked ends the request" timeout 60 "$box" changed /etc/apt/sources.list.d/zz-test.list apt-get remove -y tree
  check "and nothing was run" has tree
  stands_in "head -c $((at + 60)) $list"; check "an output that is cut inside a record" unread
  stands_in "cat $list; exit 1"; check "a bad end" unread
  stands_in "cat $list; kill -9 \$\$"; check "an end by a signal" unread
  stands_in "cat $list; exec sleep 100"; check "no end within 20 seconds" unread
  stands_in "cat $list; exec sleep 100 >&-"; check "nor after the output has ended" unread
  stands_in "head -c 2000000 /dev/zero; cat $list"; check "a line that is too long" unread
  mv $W/apt-cache /usr/bin/apt-cache; rm -f $list /etc/apt/sources.list.d/000-zz.list
  check "after all that, tree is removed" approve apt-get remove -y tree
  dpkg -P --force-all zz-one.2 >/dev/null 2>&1; dpkg --remove-architecture $second; rm -rf $W /srv/test-packages /etc/apt/sources.list.d/zz-test.list;;
esac
systemctl stop zz-test; rm -f /etc/systemd/system/zz-test.service; systemctl daemon-reload
echo "$failed failed"
[ $failed = 0 ]
