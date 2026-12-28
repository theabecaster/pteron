#!/usr/bin/env bash
# RexSSH against a real OpenSSH server: runs SSHDaemonTests in front of an sshd of its own.
#
#   scripts/ssh-check.sh
#
# The server listens on 127.0.0.1 only, on a free high port, as this user, and is gone at the end.
# Its keys, its configuration and its list of allowed keys are in a temporary folder; ~/.ssh and the
# system's own sshd are not read or touched. It lets nobody do anything on this Mac: no command, no
# shell, no password, and no forwarding but to the test's own sockets in that folder.
# New keys are due every megabyte, so the traffic tests run through many key exchanges.
#
# macOS only (RexSSH uses Network). It needs nothing installed.
set -euo pipefail
cd "$(dirname "$0")/.."

# Short: the path of a Unix socket has at most 103 characters.
dir=$(mktemp -d /tmp/ssh-check.XXXXXX)
daemon=
cleanup() {
  if [ -n "$daemon" ]; then
    kill "$daemon" 2>/dev/null || true
    wait "$daemon" 2>/dev/null || true
  fi
  rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
chmod 700 "$dir"

ssh-keygen -q -t ed25519 -N '' -C '' -f "$dir/host_ed25519"
ssh-keygen -q -t ecdsa -b 256 -N '' -C '' -f "$dir/host_ecdsa"
: > "$dir/authorized_keys"

start() {
  cat > "$dir/config" <<CONFIG
ListenAddress 127.0.0.1:$1
HostKey $dir/host_ed25519
HostKey $dir/host_ecdsa
PidFile none
AuthorizedKeysFile $dir/authorized_keys
# The folder is in /tmp, which others may write to; the folder itself is this user's alone.
StrictModes no
AllowUsers $(id -un)
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
ForceCommand /usr/bin/false
PermitTTY no
MaxSessions 0
X11Forwarding no
AllowAgentForwarding no
PermitTunnel no
PermitUserRC no
PermitListen none
AllowTcpForwarding local
AllowStreamLocalForwarding local
PermitOpen [$dir/rex.sock]:* [$dir/data.sock]:* [$dir/absent.sock]:*
RekeyLimit 1M
LogLevel DEBUG1
CONFIG
  /usr/sbin/sshd -t -f "$dir/config"
  /usr/sbin/sshd -D -e -f "$dir/config" 2>> "$dir/log" &
  daemon=$!
  for _ in $(seq 100); do
    grep -q 'Server listening' "$dir/log" && return 0
    kill -0 "$daemon" 2>/dev/null || break
    sleep 0.1
  done
  return 1
}

for try in 1 2 3 4 5; do
  port=$((20000 + RANDOM % 25000))
  start "$port" && break
  [ -z "$daemon" ] || kill "$daemon" 2>/dev/null || true
  [ "$try" -lt 5 ] || { cat "$dir/log"; echo "sshd did not start"; exit 1; }
done

/usr/sbin/sshd -V 2>&1 | head -1
status=0
SSH_CHECK_DIR=$dir SSH_CHECK_PORT=$port swift test --package-path Packages/RexSSH --filter SSHDaemonTests || status=$?
# The tests can't see the server's new keys, so this does: about one per megabyte of traffic.
exchanges=$(grep -c 'SSH2_MSG_NEWKEYS received' "$dir/log" || true)
echo "key exchanges: $exchanges"
[ "$exchanges" -ge 50 ] || { echo "too few: the traffic did not run through new keys"; status=1; }
# What README.md says of recorded traffic: every connection agrees on it where both sides have it.
algorithms=$(tr -d '\r' < "$dir/log" | sed -n 's/.*kex: algorithm: \([^ ]*\).*/\1/p' | sort -u)
echo "agreed on: $algorithms"
if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ] && ssh -Q kex | grep -q '^mlkem768x25519-sha256$'; then
  [ "$algorithms" = mlkem768x25519-sha256 ] || { echo "not mlkem768x25519-sha256"; status=1; }
fi
if [ "$status" != 0 ]; then
  echo "--- the server's log"
  tail -40 "$dir/log"
fi
exit "$status"
