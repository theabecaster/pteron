FROM debian:trixie-20250908
# Packages as they were on that day, so that the upgrade under test is a real one.
RUN rm -f /etc/apt/sources.list.d/*; printf 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/20250908T000000Z trixie main\n' > /etc/apt/sources.list.d/debian.list && rm -f /etc/apt/sources.list \
 && for i in 1 2 3; do apt-get -o Acquire::Retries=5 update && break; sleep 20; done \
 && DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y systemd systemd-sysv dbus needrestart procps sudo libpam-systemd
RUN printf 'deb http://deb.debian.org/debian trixie main\ndeb http://deb.debian.org/debian trixie-updates main\ndeb http://deb.debian.org/debian-security trixie-security main\n' > /etc/apt/sources.list.d/debian.list && rm -f /usr/sbin/policy-rc.d \
 && printf "\$nrconf{restart} = 'a';\n" > /etc/needrestart/conf.d/zz-test.conf
CMD ["/sbin/init"]
