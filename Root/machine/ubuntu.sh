#!/bin/sh
# Gives GitHub's Ubuntu normal modes again and installs older versions of libc and systemd, so
# that the upgrade under test is a real one. Run as root on such a machine only.
#   DISPOSABLE=yes ubuntu.sh hazards|tools     hazards: only the modes
set -eu
[ "${DISPOSABLE-}" = yes ] || { echo "only for GitHub's machines"; exit 1; }
echo "before: $(stat -c '%a %n' /opt /usr/share | tr '\n' ' ')"
chmod -R go-w /opt /usr/share /usr/local 2>/dev/null || true
[ "$1" = tools ] || exit 0
. /etc/os-release
apt-get update -q >/dev/null
command -v needrestart >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q needrestart >/dev/null
# Automatic restarts are the worst case. GitHub's own agent is left alone, or the job ends.
cat > /etc/needrestart/conf.d/zz-test.conf <<'P'
$nrconf{restart} = 'a';
$nrconf{override_rc}{qr(runner|hosted|provision|walinux|waagent|docker|containerd|ssh)} = 0;
P
these=$(dpkg-query -W -f '${source:Package} ${db:Status-Abbrev} ${binary:Package}\n' | awk '($1=="glibc"||$1=="systemd") && $2=="ii" {print $3}')
old=$(for p in $these; do v=$(apt-cache madison "$p" | awk -F'|' -v r="$VERSION_CODENAME/main" '$3 ~ r {gsub(/ /,"",$2); print $2}' | tail -1); [ -n "$v" ] && echo "$p=$v"; done)
echo "older versions:" $old
DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get install -y -q --allow-downgrades $old 2>&1 | tail -3
