# Research notes: a working bootc Arch distro (Dec 2026)

These are the working notes from investigating and prototyping an Arch Linux
bootc image on 2026-12-26. The prototype lives in the repository root and was
built and boot-tested on the host.

## 1. Where Arch + bootc stands

`bootc` is distro-agnostic at the OCI layer, but most examples and all
official base images are Fedora/CentOS/RHEL. Arch has no official bootc
package or base image; the current state is community work:

- **[bootcrew/mono](https://github.com/bootcrew/mono)** (`arch/Containerfile`,
  Apache-2.0): the most current Arch bootc reference. It builds bootc from
  source (pinned tag, currently around v1.17.5), starts from
  `docker.io/archlinux:latest`, relocates pacman state, installs a minimal
  set, enables `systemd-networkd`/`sshd`, builds a dracut initramfs with the
  `bootc` module, and marks the image `containers.bootc=1`. It is CI-tested
  with `bcvk`. `bootcrew/arch-bootc` is archived and moved to this monorepo.
- **[Shandoo94/bootc-arch-base](https://github.com/Shandoo94/bootc-arch-base)**:
  a more minimal variant of the same approach (two-stage build from the
  official Arch container; pacman DB in `/usr/lib/sysimage`, os-tree
  prepare-root.conf originally, UKI boot experiments).
- **bootc upstream**: composefs-native support is in `bootc` 1.16+/1.17. An
  image selects the composefs backend instead of ostree when it ships
  `/usr/lib/composefs/setup-root-conf.toml` (may be empty) and does not ship
  an ostree `prepare-root.conf`. With composefs-native, bootc supports
  `install`, `upgrade`, `switch`, `rollback`, `status`, `usr-overlay`, soft
  reboots, systemd-boot and UKIs, and sealed images. GRUB support is via
  `bootupd`; systemd-boot is the composefs-native default when bootupd is
  absent. No `/ostree` symlink is needed.
- **Arch AUR `bootc`**: package currently at 1.17.7 (builds upstream with
  default features; depends on ostree, glib2, openssl, zlib, zstd).
- **Earlier experiments** ([bootc#865](https://github.com/bootc-dev/bootc/issues/865),
  `M1cha/archlinux-ostree`, `bootupd`) showed the hard parts were bootupd's
  Fedora assumptions (grub2 paths, RPM metadata) rather than bootc itself.
  The composefs-native + systemd-boot path avoids bootupd entirely.
- Everything below uses the **composefs-native** backend, not ostree: no
  rpm-ostree, no ostree repo, no bootupd, no shim.

As of this snapshot the pieces needed from Arch official repos are:
`linux`, `linux-firmware`, `dracut`, `ostree`, `podman`, `skopeo`, `openssh`,
`dbus`, `bubblewrap`, `e2fsprogs`, `btrfs-progs`, `xfsprogs`, `dosfstools`,
`sbctl`; for sealed images additionally `systemd-ukify` and `sbsigntools`
(plus bootc itself from source). `bootc` links `libostree` even for the
composefs backend (the `ostree` package is required).

## 2. How the prototype works

### Build

`Containerfile` has two stages:

1. `bootc-build` — starts from `archlinux:latest`, installs
   `make git rust go-md2man ostree glibc pkgconf`, clones bootc at the pinned
   tag, builds with
   `CARGO_OPTIONS="--no-default-features --features install-to-disk"` and
   `CARGO_PROFILE_RELEASE_DEBUG=false`, and runs
   `make install DESTDIR=/out DISABLE_DOCS=1`. Disabling default features
   drops the SELinux crate/feature (Arch does not ship libselinux/policy).
2. the OS image — starts from `archlinux:latest`, relocates pacman state,
   `pacman -Syu`, copies the bootc output from stage 1, installs the minimal
   package set, enables/disables services, writes configs, builds the
   initramfs with dracut, then mutates the rootfs layout and cleans up.

`bootc` is not registered in pacman's database (it's built from source). This
is fine at runtime; if desired, turn it into a proper `PKGBUILD` later (AUR
has one). The prototype deliberately stays close to bootcrew's approach so
that upgrades of the bootc version are one `--build-arg`.

### pacman state

Arch's `/etc/pacman.conf` defaults put `DBPath`, `CacheDir` and `LogFile`
under `/var`. Under bootc `/var` is machine-local persistent state and is
empty in the image; package state must live in the immutable image. So the
dirs are moved to `/usr/lib/sysimage/{lib,cache,log}` and `/etc/pacman.conf`
is rewritten, `DownloadUser` is removed. Observed result in a booted system:

```
DBPath      = /usr/lib/sysimage/lib/pacman/
CacheDir    = /usr/lib/sysimage/cache/pacman/pkg/
LogFile     = /usr/lib/sysimage/log/pacman.log
```

`bootc usroverlay` makes `/usr` writable temporarily; pacman then works
within that session and is discarded at reboot (tested: touching a file in
`/usr` worked, and disappeared after upgrade/reboot).

### Filesystem layout / composefs-native

- `/usr` immutable; `/etc` bind-mounted from per-deployment state at boot;
  `/var` bind-mounted from `/state/os/default/var`.
- `/home`, `/root`, `/srv`, `/opt`, `/mnt` -> symlinks into `/var`;
  `/usr/local` is left a real directory (bootc's guidance for derivable base
  images; bootcrew instead symlinks it to `/var/usrlocal`).
- `/var` is empty in the image; `bootc-base-dirs.conf` tmpfiles creates
  `/var/{opt,home,srv,mnt,roothome}` and `/run/media` at boot. Lint's
  `var-tmpfiles` and `nonempty-run-tmp` checks pass.
- `/usr/lib/composefs/setup-root-conf.toml` is the composefs-native marker
  (`[etc] mount = "bind"`, `[var] mount = "bind"`). No ostree
  `prepare-root.conf`, no `/ostree` symlink. `bootc install` auto-selects
  composefs; `bootc container lint` passes 13 checks.
- Install defaults: `/usr/lib/bootc/install/00-arch.toml` with ext4 +
  `discoverable-partitions = true`. With systemd-boot no `root=` karg is
  needed; GPT partition types are used.
- `/boot` is empty in the image; bootc places BLS entries + UKI + bootloader
  on the ESP (or XBOOTLDR if present).

### initramfs

Arch uses `mkinitcpio` normally; bootc needs dracut because of its `51bootc`
module (composefs root setup + `/etc`/`/var` state mounts). Config:

```
# /usr/lib/dracut/dracut.conf.d/10-arch-bootc.conf
hostonly=no
reproducible=yes
compress=zstd
add_dracutmodules+=" bootc "
# 20-systemd-dirs.conf
systemdsystemconfdir=/etc/systemd/system
systemdsystemunitdir=/usr/lib/systemd/system
```

The second file works around Arch's usr-merged unit path
(`/usr/lib/systemd/system`) vs dracut's assumptions. dracut is invoked with
an explicit `--kver` (the container's `uname -r` is the host kernel, not the
Arch kernel in `/usr/lib/modules`). Output:
`/usr/lib/modules/7.3.11-arch1-2/initramfs.img` (~56 MiB). The 51bootc
module pulls `bootc-root-setup.service`, `initramfs-setup`, and the
`setup-root-conf.toml` file into the initramfs.

### Networking / services

`systemd-networkd` + `20-wired.network` (DHCP on `Type=ether`), resolved,
timesyncd, sshd enabled; `systemd-firstboot.service` masked; `machine-id` set
to `uninitialized`, localtime UTC. In the QEMU VM: DHCP on `enp0s4`, DNS via
`127.0.0.53` worked, SSH host keys generated on first boot. Hostname is
transient `archlinux` unless configured.

## 3. Test results in detail

Host: `hurunagus-hyprland-lean` (Fedora 45), 20 cores, KVM, rootless podman
6.2.1, `bcvk` 0.22.0, QEMU 11.1.4, OVMF 20261117.

### Plain install + boot

`bcvk to-disk --format qcow2 --disk-size 12G localhost/arch-bootc:latest out.qcow2`
created a GPT disk with 1 MiB BIOS boot, 2 GiB ESP, 10 GiB ext4 root
(`mkfs.ext4 ... -O verity`), installed systemd-boot and composefs images,
and completed. Booting under OVMF took ~4 s to SSH. In the VM:

- `uname -r` = `7.3.11-arch1-2`
- `/` = `overlay ro,relatime,lowerdir=...,verity=require`
- `/proc/cmdline` = `initrd=\EFI\Linux\bootc_composefs-<digest>\initrd rw composefs.digest=v1-sha512-12:<digest>`
- `bootc status`: composefs verity digest, `bootType: Bls`,
  `bootloader: systemd`
- `systemctl --failed`: empty; `systemctl is-system-running`: `running`
- `/etc/resolv.conf -> ../run/systemd/resolve/stub-resolv.conf`, DNS resolves
- `bootc usroverlay` works; writes to `/usr` are discarded at reboot.

### Upgrade / rollback (`test/upgrade-test.sh`)

- v1 built from `test/Containerfile.dev` on top of the base, tagged
  `10.0.2.2:5555/arch-bootc-dev:latest`, installed by `bcvk to-disk`.
- Booted v1, made local changes: `/etc/arch-bootc-test-local.conf`
  modified, `/etc/arch-bootc-test-local-only.conf` added,
  `/var/lib/arch-bootc-test/state` created, and a temporary `/usr` overlay
  file via `bootc usroverlay`.
- Pushed v2 (new `/usr/share/arch-bootc-test-version`, changed default
  `/etc/arch-bootc-test-pkg.conf`, unchanged default
  `/etc/arch-bootc-test-local.conf`) to the same tag in a local registry and
  ran `bootc upgrade` inside the VM.
- `bootc status` showed `staged` with the v2 digest; reboot booted v2.
- After reboot: `/usr` version file = `v2`; default etc file updated to
  `default from v2`; locally modified file stayed `modified locally`; local
  only file still present; `/var` state persisted; `/usr` overlay file gone;
  `rollback` digest = v1.
- `bootc rollback`, reboot: booted v1 digest; `/usr` version = `v1`; default
  etc file = `default from v1`; local modification and `/var` state still
  present; 0 failed units.
- Also observed: `bootc status --booted --format json` filters to the booted
  deployment; the test uses plain `bootc status --format json` to see
  `staged`/`rollback`.

### Sealed image + Secure Boot (`test/sealed-test.sh`)

`Containerfile.sealed` builds:

- `tools` (base + `systemd-ukify`, `sbsigntools`),
- `sdboot-signed`: `sbsign --key db.key --cert db.crt` over
  `/usr/lib/systemd/boot/efi/systemd-bootx64.efi`,
- `sealed-rootfs`: base + signed systemd-boot,
- `split`: copies that rootfs to `/target-rootfs` and runs
  `bootc container split-kernel-and-rootfs --rootfs /target-rootfs --output /kernel`
  (outside the rootfs),
- `uki-build`: `bootc container ukify --rootfs /target --kernel-dir /kernel/$kver`
  with `--signtool sbsign --secureboot-private-key ... --secureboot-certificate ...`,
- `sealed`: `FROM scratch`, copies `/target-rootfs/` and the UKI to
  `/boot/EFI/Linux/$kver.efi`, re-adds labels/env/cmd, lints.

Results with self-signed test keys and OVMF (`q35,smm=on`,
`OVMF_CODE.secboot.fd`, `virt-fw-vars`-enrolled OVMF_VARS with our
PK/KEK/db):

- `bootctl status`: `Secure Boot: enabled (user)`, `systemd-boot 263-1-arch`
- `bootc status`: `bootType: Uki`, verity digest present, `bootloader: systemd`
- kernel cmdline: `rw composefs.digest=v1-sha512-12:<digest> composefs=<v2 digest> console=...`
- no raw `vmlinuz`/`initramfs.img` in `/usr/lib/modules`
- `/etc` writable, `/var` populated by tmpfiles, 0 failed units, `running`.

The UKI contains `.linux`, `.initrd`, `.cmdline`, `.osrel`, `.uname`, `.sbat`.
The ESP has `/EFI/Linux/bootc/bootc_composefs-<digest>.efi` and a BLS entry
with the `uki` directive.

## 4. Gotchas found while making it work

These cost the most debugging time; they are worth knowing before building a
real distro on this base.

1. **UKIs need `rw` in `kargs.d`.** Normal BLS installs add `rw` to the
   boot entry; `bootc container ukify` builds the cmdline from
   `/usr/lib/bootc/kargs.d` only. Without `kargs = ["rw"]` (Fedora base ships
   `10-rootfs-rw.toml`), the root partition is mounted read-only, the
   `/etc`/`/var` binds are read-only, and systemd comes up "degraded" with
   dbus/sshd/logind failing on read-only filesystem, even though
   `bootc-root-setup` itself reports success. Adding
   `/usr/lib/bootc/kargs.d/10-rootfs-rw.toml` fixed it. (The sealed build
   also saw a synthetic `console=` karg from systemd-stub; that's normal.)
2. **Sealed digest scope.** The composefs digest covers the final rootfs
   **except `/boot`** (the UKI lives there and is verified by Secure Boot).
   Therefore:
   - replace the unsigned systemd-boot inside `/usr` **before** computing
     the digest (signed bootloader is part of the verified rootfs);
   - split the kernel into a directory **outside** the target rootfs
     (`/kernel`, not `/target-rootfs/kernel`), otherwise the copied kernel
     files are inside the digest and bloat the image;
   - any later change to `/usr` requires re-sealing.
   If the digest does not match, `bootc install` fails with
   `The UKI '...efi' embedded composefs= digest ... doesn't match any of 4
   supported xattr filtering mode/EROFS format version combinations`.
3. **`bootc container ukify` needs `/var/tmp` in the build container.** The
   base image removes `/var`, so a `RUN --mount=type=tmpfs,dst=/var/tmp`
   mount is needed in the ukify stage (otherwise: `Creating new temp composefs
   repo: No such file or directory at /var/tmp/...`).
4. **`FROM scratch` and metadata.** Our sealed final stage is `FROM scratch`
   (rootfs is at `/target-rootfs` in the split stage); it must re-add
   `LABEL`, `ENV`, `STOPSIGNAL`, `CMD` explicitly. If avoidable, keep a normal
   base stage instead.
5. **Test disk images on tmpfs.** `bcvk to-disk` creates a 12 GiB qcow2 that
   actually writes ~5 GiB. Putting several under `/tmp` (16 GiB tmpfs here)
   silently ran out of space inside the guest, surfacing as
   `FS_IOC_ENABLE_VERITY: Input/output error` while bootc imported a layer —
   not an obvious ENOSPC. Keep disk images in `test/tmp/` on the large
   filesystem and clean them up.
6. **Don't override `AuthorizedKeysFile` without keeping `.ssh/authorized_keys`.**
   bcvk injects its ephemeral SSH key through a `tmpfiles.d` credential that
   writes `/root/.ssh/authorized_keys`. Setting `AuthorizedKeysFile` to only
   a custom path broke bcvk's SSH handshake (looked like a PAM `bad_ident`
   auth loop). For test overlays use
   `AuthorizedKeysFile .ssh/authorized_keys .ssh/authorized_keys2 /etc/ssh/authorized_keys/%u`.
7. **`/root` is a symlink to `/var/roothome`.** Runs like `mkdir /root` or
   `--mount=type=tmpfs,dst=/root` can be confusing; bootc removed `/root`'s
   content by design. Mount tmpfs over `/root` only for build steps, then
   clean.
8. **dracut in a container** picks the host's `uname -r` unless `--kver` is
   given explicitly. Also set `systemdsystemunitdir=/usr/lib/systemd/system`
   and `systemdsystemconfdir=/etc/systemd/system` for Arch's usr-merged
   layout.
9. **fedora-style `bootupd` is not needed** with composefs-native +
   systemd-boot. Avoid adding it; systemd-boot is handled by `bootctl` from
   the image's `/usr/lib/systemd/boot/efi`.
10. **Mortar between bcvk and bootc**: bcvk's `to-disk` passes source as
    `containers-storage:<image name>`; the installed target image reference
    is `registry` + same name. Using a name like `10.0.2.2:5555/...`
    (QEMU slirp host gateway) lets the installed VM `bootc upgrade` pull from
    a host-side registry at `10.0.2.2:5555` with an insecure-registry
    drop-in in the test overlay. Port 5000 was already used by the host's
    frigate container, hence 5555.
11. **`bootc status --booted` hides staged/rollback** in JSON just like in
    YAML; scripts must use plain `bootc status` to see staging state.
12. **Pacman package cache** must be in `/usr/lib/sysimage` too and cleaned
    before image finalization; `/var` deletion in `bootc-rootfs.sh` removes
    any stale `/var` cache.

## 5. Recommendation for a full Arch hurunagus distro

The base layer is viable today. A realistic order of work:

1. **What we have** — boot-tested base, upgrade/rollback, sealed UKI/Secure
   Boot, all reproducible with `just`.
2. **Turn `Containerfile` into the distro image** — add the Arch-native
   Omarchy/Hyprland stack from official repos, replacing the Fedora/COS
   pieces (omedora COPR, rpm-ostree hacks, ublue scripts). Keep the base and
   the desktop image as two repos/tags so base updates (kernel, bootc, dracut)
   and desktop updates (Hyprland config, app versions) can move independently.
3. **Handle AUR + Omarchy runtime assumptions** — build AUR packages in the
   builder stage (a `makepkg` user); replace `omarchy-update`/`pacman -Syu`
   with image rebuilds; keep `bootc usroverlay` only for debugging.
4. **Kernel** — either stay on Arch `linux`/`linux-lts`/`linux-zen`, or add
   CachyOS's Arch repo and install `linux-cachyos` *instead of* `linux`;
   ensure only one `/usr/lib/modules/<kver>` remains.
5. **Flatpaks / user state** — install system Flatpak apps at first boot via
   a systemd unit (or a pre-seeded `/var` mechanism), not as image `/var`
   content that bootc treats as initial-only.
6. **Secure Boot ergonomics** — ship `sbctl` (already in base) and document
   `sbctl create-keys` + `sbctl enroll-keys` in firmware setup mode, or sign
   with an existing key. A sealed image then only needs the db cert/key at
   build time. Unsealed images can use the same signed systemd-boot + signed
   kernel if preferred; with `sbctl` you can also sign the normal
   `vmlinuz`/bootloader instead of using UKIs (sealed UKI is stronger:
   root digest pinned).
7. **Install media / bare metal** — build an ISO that boots the target
   container image and runs `bootc install to-disk` (like `bootc-image-builder`
   or the hurunagus-installer approach), or use `bootc install to-filesystem`
   with custom partitioning. Not covered by this prototype; test on real
   UEFI hardware with Secure Boot enabled.
8. **Packaging and CI** — create a `PKGBUILD`/local repo for `bootc` (or reuse
   AUR), pin Arch snapshot or accept rolling, add GitHub Actions to build and
   push to ghcr, rechunk layers (chunkah) for registry efficiency, sign with
   cosign if desired, and run `bcvk ephemeral test-basic` + `bcvk libvirt`
   tests. Our `test/upgrade-test.sh` and `test/sealed-test.sh` can be adapted
   for CI.

## 6. Open questions / things not yet checked

- Real hardware: firmware quirks, EFI variable space, `bootctl` on real ESP,
  NVMe naming, suspend/resume, TPM. Only OVMF/QEMU was tested.
- `btrfs` root and `xfs` root paths with this exact image (ext4 tested;
  fs-verity required for strict composefs, `--allow-missing-verity` for XFS).
- Sealed derived images: how to structure the build so the desktop layer is
  re-sealed cleanly (the bootc repo's `tmt/tests/Dockerfile.upgrade` and
  `contrib/packaging/seal-uki` are the reference pattern; not yet adapted
  here).
- Image-based upgrades from a previous *signed* image to a new signed image
  (we tested upgrade/rollback on the unsealed base and Secure Boot boot of a
  sealed image separately; combining both is expected to work but untested).
- aarch64: bootc build and Arch aarch64 container would need loader paths
  adjusted (`BOOTAA64.EFI`, `systemd-bootaa64.efi`) and Arch's aarch64
  support is unofficial.
- SELinux is absent on Arch; the `chcon` lint warning is expected and can be
  skipped/ignored. If SELinux support were ever desired, bootc has a feature
  flag and policy handling, but Arch does not ship a policy.
- `mkinitcpio` is not installed in the image; the `linux` package does not
  pull it in, and dracut generates the initramfs directly, so there are no
  mkinitcpio pacman hooks competing with dracut. If a derived image installs
  `mkinitcpio` (e.g. pulled in by some package), verify its hooks do not
  try to write `/boot` in the image.
