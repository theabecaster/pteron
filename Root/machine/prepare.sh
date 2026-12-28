#!/bin/sh
# Puts the root program on a disposable machine, as `install` will do it, with two accounts and
# a probe under the name of a package tool that the machine doesn't have. Run it as root, never on
# a computer that somebody uses.   DISPOSABLE=yes prepare.sh <folder with pteron-root and stand_in>
set -eu
[ "${DISPOSABLE-}" = yes ] || { echo "This is only for machines that are thrown away afterwards."; exit 1; }
here=$(cd "$(dirname "$0")/.." && pwd)
umask 022
if command -v apt-get >/dev/null || command -v dnf >/dev/null; then probe=/usr/bin/pacman; else probe=/usr/bin/dnf5; fi
[ ! -e "$probe" ] || cmp -s "$1/stand_in" "$probe" || { echo "$probe is here already"; exit 1; }
id asker >/dev/null 2>&1 || useradd -m asker
id other >/dev/null 2>&1 || useradd -m other
if grep -q '^sudo:' /etc/group; then usermod -aG sudo asker; else usermod -aG wheel asker; fi

install -d -m 755 /opt/pteron-root /opt/pteron-root/bin /usr/local/bin
install -m 755 "$1/pteron-root" /opt/pteron-root/bin/pteron-root
printf 'Dpkg::Use-Pty "0";\nAPT::Cmd::Pattern-Only "true";\n' > /opt/pteron-root/apt.conf
# The stand-in works only where this is.
echo "This machine is thrown away." > /opt/pteron-root/disposable
ln -sf /opt/pteron-root/bin/pteron-root /usr/local/bin/pteron-sudo
sed 's/=ACCOUNT$/=asker/' "$here/units/pteron-root.socket" > /etc/systemd/system/pteron-root.socket
cat "$here/units/pteron-root@.service" > /etc/systemd/system/pteron-root@.service
install -m 755 "$1/stand_in" "$probe"
[ "$probe" = /usr/bin/pacman ] || ln -sf dnf5 /usr/bin/dnf
if command -v restorecon >/dev/null; then restorecon -R /opt/pteron-root /usr/local/bin /etc/systemd/system "$probe"; fi
systemctl daemon-reload
systemctl restart pteron-root.socket
