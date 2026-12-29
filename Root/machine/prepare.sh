#!/bin/sh
# Puts the root program on a disposable machine with its own `install`, with two accounts and a
# probe under the name of a package tool that the machine doesn't have. Run it as root, never on
# a computer that somebody uses.   DISPOSABLE=yes prepare.sh <folder with pteron-root and stand_in>
set -eu
[ "${DISPOSABLE-}" = yes ] || { echo "This is only for machines that are thrown away afterwards."; exit 1; }
umask 022
if command -v apt-get >/dev/null || command -v dnf >/dev/null; then probe=/usr/bin/pacman; else probe=/usr/bin/dnf5; fi
[ ! -e "$probe" ] || cmp -s "$1/stand_in" "$probe" || { echo "$probe is here already"; exit 1; }
id asker >/dev/null 2>&1 || useradd -m asker
id other >/dev/null 2>&1 || useradd -m other
if grep -q '^sudo:' /etc/group; then usermod -aG sudo asker; else usermod -aG wheel asker; fi

echo asker:zz-only-here | chpasswd
# Arch gives its administrators nothing until somebody does.
[ ! -d /etc/sudoers.d ] || [ "$(. /etc/os-release; echo $ID)" != arch ] || echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/zz-test

install -m 755 "$1/stand_in" "$probe"
[ "$probe" = /usr/bin/pacman ] || ln -sf dnf5 /usr/bin/dnf
if command -v restorecon >/dev/null; then restorecon "$probe"; fi
# The stand-in works only where this is.
echo "This machine is thrown away." > /etc/pteron-disposable
"$1/stand_in" install "$1/pteron-root"
