#!/bin/bash
# Starts Fedora as a virtual machine, since a container has no SELinux of its own, and runs the
# tests in it.   fedora.sh hazards|tools <folder with pteron-root and stand_in>
set -u
here=$(cd "$(dirname "$0")/.." && pwd); part=$1; box=$(cd "$2" && pwd)
work=$(mktemp -d); cd "$work"
sudo chmod 666 /dev/kvm
sudo apt-get update -q >/dev/null; sudo apt-get install -y -q qemu-system-x86 qemu-utils cloud-image-utils >/dev/null
from=https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images
image=Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2
curl -sfLO --retry 5 $from/$image && curl -sfL --retry 5 $from/Fedora-Cloud-45-1.4-x86_64-CHECKSUM | grep "SHA256.*$image" | sha256sum -c || exit 1
qemu-img resize -q $image 15G
ssh-keygen -q -t ed25519 -N '' -f key
printf '#cloud-config\nusers:\n  - name: admin\n    groups: wheel\n    sudo: "ALL=(ALL) NOPASSWD:ALL"\n    ssh_authorized_keys: ["%s"]\n' "$(cat key.pub)" > user; echo 'instance-id: a' > meta
cloud-localds seed.img user meta
qemu-system-x86_64 -machine accel=kvm -cpu host -smp 4 -m 6000 -display none -serial file:console -monitor unix:monitor,server,nowait \
  -global ICH9-LPC.disable_s3=0 -global PIIX4_PM.disable_s3=0 \
  -drive file=$image,if=virtio -drive file=seed.img,if=virtio,format=raw -nic user,model=virtio,hostfwd=tcp:127.0.0.1:2222-:22 & vm=$!
trap 'kill $vm' EXIT
options=(-i key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=60)
in_vm() { ssh "${options[@]}" -p 2222 admin@127.0.0.1 "$@"; }
for i in $(seq 60); do in_vm true 2>/dev/null && break; sleep 3; done
in_vm 'getenforce; rpm -q dnf5 systemd glibc; mkdir box' || { tail -30 console; exit 1; }
scp -q "${options[@]}" -P 2222 -r "$here/machine" "$box/pteron-root" "$box/stand_in" admin@127.0.0.1:box/
in_vm "sudo DISPOSABLE=yes sh box/machine/test.sh $part box" || exit 1

if [ "$part" = hazards ]; then
  # The computer sleeps for longer than the 90 seconds while a request waits.
  in_vm 'sudo rm -f /run/pteron-root/counts; sudo sh -c "setsid ./box/stand_in sleep > /tmp/sleep 2>&1 < /dev/null &"; sleep 3; sudo systemctl --no-block suspend' ; sleep 100
  printf 'system_wakeup\n' | timeout 5 nc -U monitor >/dev/null
  sleep 15
  in_vm 'tail -3 /tmp/sleep; grep -q "^ok" /tmp/sleep' || exit 1
fi

# (`ausearch` reads its input instead of the log when it isn't a terminal, unless it is told to.)
# SELinux was on all the time and stopped nothing of ours, nor of a command that ours started.
# That the log is really kept is seen from the starts of our service in it.
denied='sudo ausearch --input-logs -m avc,user_avc,selinux_err -ts boot 2>/dev/null | grep -E "denied|SELINUX_ERR" | grep -E "pteron|unconfined_service_t"'
in_vm 'getenforce; ls -Z /opt/pteron-root/bin/pteron-root
  starts=$(sudo ausearch --input-logs -m service_start -ts boot 2>/dev/null | grep -c pteron-root); echo "starts of the service in the log: $starts"
  [ "$(getenforce)" = Enforcing ] && [ "$starts" -gt 0 ]' || exit 1
if in_vm "$denied"; then echo "FAILED: SELinux denied something"; exit 1; fi
echo "ok     SELinux denied nothing"
# With a wrong label it does, so the look at the log can find something.
in_vm 'sudo chcon -t admin_home_t /opt/pteron-root/bin/pteron-root; sudo ./box/stand_in quiet systemctl restart zz-test; sleep 2' > /dev/null 2>&1
if in_vm "$denied" > found; then echo "EXPECTED FAILURE: a program with a wrong label"; head -2 found; else echo "FAILED: a denial isn't seen"; exit 1; fi
