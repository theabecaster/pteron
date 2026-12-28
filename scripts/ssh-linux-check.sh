#!/usr/bin/env bash
# RexSSH against OpenSSH on Linux: runs SSHLinuxTests and SSHScriptTests with a container of Debian
# that has one account for each login shell (sh, bash, zsh, fish).
#
#   scripts/ssh-linux-check.sh
#
# Needs Docker. The container's sshd is reachable from this Mac only, and the container, its image
# and the folder are gone at the end. macOS's own sshd is what scripts/ssh-check.sh is for.
set -euo pipefail
cd "$(dirname "$0")/.."

name=pteron-ssh-check-$$
dir=$(mktemp -d /tmp/ssh-linux.XXXXXX)
cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker image rm "$name" >/dev/null 2>&1 || true
  rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
mkdir "$dir/image"
password=$(uuidgen)

cat > "$dir/image/rex" <<'REX'
#!/bin/sh
# A made-up Rex: its server is a socket that takes connections.
s=$HOME/run/rex.sock
case "$*" in
  "--autostart=false --timeout 3s server status --json")
    [ -S "$s" ] && { echo "{\"endpoint\": \"unix:$s\", \"pid\": 1}"; exit 0; }
    echo "Error: rex server is not running: dial" >&2; exit 1 ;;
  "server start")
    mkdir -p "$HOME/run"
    setsid python3 -c 'import socket,sys,time
s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(9)
while True: s.accept()[0].recv(1)' "$s" </dev/null >/dev/null 2>&1 &
    while [ ! -S "$s" ]; do sleep 0.05; done ;;
  *) echo "$*" >>"$HOME/other"; exit 2 ;;
esac
REX
cat > "$dir/image/Dockerfile" <<'DOCKER'
FROM debian:bookworm-slim
RUN apt-get update -qq && apt-get install -yqq --no-install-recommends openssh-server bash zsh fish python3 >/dev/null
COPY rex /tmp/rex
RUN mkdir -p /run/sshd && for s in sh bash zsh fish; do \
  useradd -m -s "$(command -v $s)" "u$s" && install -D -m 755 -o "u$s" /tmp/rex "/home/u$s/.local/bin/rex"; done \
  && echo 'echo hello from bashrc' | tee -a /home/ubash/.bashrc /home/uzsh/.zshenv >/dev/null \
  && mkdir -p /home/ufish/.config/fish && echo 'echo hello from fish' > /home/ufish/.config/fish/config.fish \
  && sed -i '1i echo hello before anything' /home/ubash/.bashrc
DOCKER
docker build -q -t "$name" "$dir/image" >/dev/null
docker run -d --name "$name" -p 127.0.0.1::22 "$name" \
  /usr/sbin/sshd -D -e -o PasswordAuthentication=yes -o UsePAM=no >/dev/null
for s in sh bash zsh fish; do echo "u$s:$password"; done | docker exec -i "$name" chpasswd
port=$(docker port "$name" 22 | sed 's/.*://')
docker exec "$name" sh -c '. /etc/os-release; echo "$PRETTY_NAME"; ssh -V; fish --version' 2>&1

# Runs one command with a home folder of this Mac's: the folder goes into the container and comes
# back, so the files are Linux's own while the command runs.
cat > "$dir/run" <<RUN
#!/bin/bash
set -e
exec 3<&0 </dev/null
box() { docker exec -i -u ubash -e HOME="/tmp/\$(basename "\$home")" "$name" "\$@"; }
home=\$1
COPYFILE_DISABLE=1 tar -C "\$home" --no-xattrs -cf - . | box sh -c 'mkdir "\$HOME" && tar -C "\$HOME" -xpf -'
box "\$2" -c "\$3" <&3 || true
find "\$home" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
box sh -c 'tar -C "\$HOME" -cf - . && rm -rf "\$HOME"' | tar -C "\$home" -xpf -
RUN
chmod +x "$dir/run"
SSH_CHECK_LINUX_PORT=$port SSH_CHECK_LINUX_PASSWORD=$password SSH_CHECK_RUN=$dir/run \
  swift test --package-path Packages/RexSSH --force-resolved-versions --filter 'SSHLinuxTests|SSHScriptTests'
