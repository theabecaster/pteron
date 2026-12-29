FROM archlinux:base
# Packages as they were on that day, so that the upgrade under test is a real one.
RUN sed -i 's/^#*DownloadUser.*/#&/; s/^NoExtract/#&/' /etc/pacman.conf; cp /etc/pacman.d/mirrorlist /etc/pacman.d/now \
 && echo 'Server=https://archive.archlinux.org/repos/2026/10/01/$repo/os/$arch' > /etc/pacman.d/mirrorlist \
 && pacman -Syyuu --noconfirm && pacman -S --noconfirm --needed procps-ng sudo && cp /etc/pacman.d/now /etc/pacman.d/mirrorlist
CMD ["/sbin/init"]
