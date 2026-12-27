# syntax=docker/dockerfile:1
#
# Arch Linux bootc base image (composefs-native backend)
#
# Build:
#   podman build -t localhost/arch-bootc:latest .
#
# The image is intentionally minimal: a bootable, upgradeable Arch userspace
# with systemd-networkd, resolved, timesyncd, sshd and a single kernel.
# Everything else belongs in derived images.

ARG ARCH_IMAGE=docker.io/archlinux:latest
ARG BOOTC_VERSION=v1.17.5

# ---------------------------------------------------------------------------
# Stage 1: build bootc from source
#
# Arch has no official bootc package (AUR only), so we build upstream at a
# pinned tag. SELinux is not used on Arch: build without default features and
# only enable install-to-disk.
# ---------------------------------------------------------------------------
FROM ${ARCH_IMAGE} AS bootc-build

ARG BOOTC_VERSION

RUN pacman -Syu --noconfirm --needed \
        make git rust go-md2man ostree glibc pkgconf

RUN --mount=type=tmpfs,dst=/tmp --mount=type=tmpfs,dst=/root \
    set -eux; \
    git clone --depth 1 --branch "${BOOTC_VERSION}" https://github.com/bootc-dev/bootc.git /tmp/bootc; \
    make -C /tmp/bootc \
        CARGO_PROFILE_RELEASE_DEBUG=false \
        CARGO_OPTIONS="--no-default-features --features install-to-disk" \
        bin; \
    make -C /tmp/bootc SKIP_BUILD=1 DISABLE_DOCS=1 DESTDIR=/out install

# ---------------------------------------------------------------------------
# Stage 2: the OS image
# ---------------------------------------------------------------------------
FROM ${ARCH_IMAGE} AS system

# Link the GHCR package to this repository (source label -> repo sidebar,
# inherit-access eligible). The publish workflow's GITHUB_TOKEN still needs
# the package's "Manage Actions access" grant -- see the workflow header.
LABEL org.opencontainers.image.source="https://github.com/wegweg7979/arch-bootc"

# Move pacman's database / cache / log from /var to /usr/lib/sysimage.
# /var is machine-local state and must not own the OS package database.
COPY build_files/relocate-pacman.sh /build_files/relocate-pacman.sh
RUN bash -euo pipefail /build_files/relocate-pacman.sh

RUN pacman -Syu --noconfirm --needed

# bootc binary, systemd units, dracut module, tmpfiles, docs, ...
COPY --from=bootc-build /out/ /

RUN pacman -S --noconfirm --needed \
        base \
        bubblewrap \
        btrfs-progs \
        dbus \
        dbus-glib \
        dosfstools \
        dracut \
        e2fsprogs \
        linux \
        linux-firmware \
        openssh \
        ostree \
        podman \
        polkit \
        sbctl \
        shadow \
        skopeo \
        sudo \
        xfsprogs \
    && rm -rf /usr/lib/sysimage/cache/pacman/pkg/*

# Composefs-native marker (also allows bootc container lint to skip the
# ostree-specific /ostree symlink requirements).
COPY configs/composefs/setup-root-conf.toml /usr/lib/composefs/setup-root-conf.toml

# Dual-backend image: also ship ostree's prepare-root.conf (content copied
# byte-for-byte from Fedora's hurunagus images). Anaconda installs via
# bootc's ostree backend (its installer-side fake prepare-root.conf poisons
# bootc 1.17.5 backend detection; ks --composefs is unplumbed upstream), and
# that deployment dies at initrd-switch-root if prepare-root.conf is missing
# from both the deployed /usr and the initramfs (50ostree copies it from
# /usr/lib at dracut time - hence this COPY sits before the initramfs RUN).
# Backend detection reads the RUNNING root (install.rs: rootfs = "/"), so
# an external installer (--source-imgref) is unaffected by the image copy;
# a self-install from this image (bcvk to-disk reuses the image as the
# installer) sees it - pass --composefs-backend to bcvk to keep the
# composefs-native default there. See README "Bootloader (bootupd)".
COPY configs/ostree/prepare-root.conf /usr/lib/ostree/prepare-root.conf

# Install defaults: ext4 root + discoverable partitions.
COPY configs/bootc/install/00-arch.toml /usr/lib/bootc/install/00-arch.toml

# First-boot /etc/skel population (see configs/systemd/bootc-skel-populate.service):
# Anaconda creates the human user before the deployment exists at the
# sysroot, so its home (made with no /etc/skel visible) stays empty.
# --chmod guarantees the executable bit independent of the build context.
COPY --chmod=0755 build_files/bootc-skel-populate.sh /usr/lib/bootc/bootc-skel-populate.sh
COPY configs/systemd/bootc-skel-populate.service /usr/lib/systemd/system/bootc-skel-populate.service

# %wheel may run any command: Arch's sudo ships that line commented out in
# /etc/sudoers and the Omarchy sudoers.d entries are NOPASSWD helpers only,
# so without this a wheel user cannot sudo anything else -- not `bootc
# upgrade`. 0440 root:root.
COPY --chmod=0440 configs/sudoers/10-wheel /etc/sudoers.d/10-wheel

# Kernel arguments consumed by `bootc container ukify` (and BLS installs).
COPY configs/bootc/kargs.d/10-rootfs-rw.toml /usr/lib/bootc/kargs.d/10-rootfs-rw.toml

# Basic wired DHCP for systemd-networkd.
COPY configs/systemd/20-wired.network /usr/lib/systemd/network/20-wired.network

# Dracut: build one generic initramfs that includes bootc's 51bootc module.
COPY configs/dracut/10-arch-bootc.conf /usr/lib/dracut/dracut.conf.d/10-arch-bootc.conf
COPY configs/dracut/20-systemd-dirs.conf /usr/lib/dracut/dracut.conf.d/20-systemd-dirs.conf

RUN systemctl enable systemd-networkd.service systemd-resolved.service \
        systemd-timesyncd.service sshd.service bootc-skel-populate.service \
        bootc-fetch-apply-updates.timer \
    && systemctl mask systemd-firstboot.service

# The timer stages new deployments, never reboots: upstream's service runs
# `bootc upgrade --apply --quiet` and --apply reboots as soon as an update is
# staged. The drop-in replaces that with the plain staging command; the queued
# deployment becomes active on the next reboot/shutdown. Image-owned path
# (/usr, not /etc) so it travels with the image.
COPY configs/systemd/bootc-fetch-apply-updates.service.d/10-stage-only.conf \
    /usr/lib/systemd/system/bootc-fetch-apply-updates.service.d/10-stage-only.conf

# Deterministic defaults; systemd will generate a real machine-id on first boot.
RUN echo "uninitialized" > /etc/machine-id \
    && ln -sf /usr/share/zoneinfo/UTC /etc/localtime

# Build the initramfs into /usr/lib/modules/$kver/initramfs.img.
COPY build_files/initramfs.sh /build_files/initramfs.sh
RUN --mount=type=tmpfs,dst=/tmp --mount=type=tmpfs,dst=/root \
    bash -euo pipefail /build_files/initramfs.sh

# Relocate mutable paths to /var and clean up build-only state.
COPY build_files/bootc-rootfs.sh /build_files/bootc-rootfs.sh
RUN bash -euo pipefail /build_files/bootc-rootfs.sh \
    && rm -rf /build_files \
    && find /run /tmp /var/tmp -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

LABEL containers.bootc=1 \
      org.opencontainers.image.title="Arch Linux bootc base" \
      org.opencontainers.image.description="Minimal Arch Linux bootc base image (composefs-native)" \
      org.opencontainers.image.licenses="Apache-2.0"

ENV container=oci
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]

RUN bootc container lint --no-truncate
