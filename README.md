# arch-bootc

A working, minimal **Arch Linux** image-based OS built with
[`bootc`](https://github.com/bootc-dev/bootc), using the composefs-native
backend and `systemd-boot`.

This is an exploration/prototype base image: it is bootable, installable,
upgradeable and rollback-capable, and it can be built as a sealed UKI image
that boots with Secure Boot enabled. It is meant to be the base layer for a
real Arch desktop distro (e.g. a hurunagus/Omarchy image), not a finished
desktop itself.

Status: **verified working locally on QEMU/KVM**
(Fedora 45 host, rootless podman 6.2.1, bcvk 0.22.0, QEMU 11.1.4).

## What was verified

| Test | Result |
| --- | --- |
| `podman build` (rootless, bootc v1.17.5 built from source) | passes, image ~1.5 GiB |
| `bootc container lint --no-truncate` | 13 checks pass, 1 skipped, 1 warning (`chcon` missing; SELinux not used on Arch) |
| Ephemeral boot (`bcvk ephemeral test-basic`) | `running`, 0 failed units |
| Install to disk (`bcvk to-disk`, UEFI/GPT, ext4 + fs-verity, systemd-boot, composefs-native) | boots, SSH/network/DNS work, root is read-only overlay with `verity=require` |
| `bootc upgrade` v1 -> v2 via local registry | stages and boots v2; `/usr` updated; `/etc` new defaults applied, local modifications preserved; `/var` persists; `/usr` overlay discarded |
| `bootc rollback` v2 -> v1 | boots v1 again; `/etc` local edits and `/var` state preserved |
| Sealed image + Secure Boot (`Containerfile.sealed`, OVMF with custom PK/KEK/db) | `Secure Boot: enabled (user)`, `bootType: Uki`, `verity` enforced, `/etc` writable, 0 failed units |

Test scripts:

- `./test/upgrade-test.sh` — installs a test overlay, boots it, publishes v2
  to a local registry, upgrades, verifies `/usr`/`/etc`/`/var` semantics,
  rolls back, verifies again.
- `./test/sealed-test.sh` — builds a sealed image from a test overlay, installs
  it, enrolls test PK/KEK/db into OVMF vars, boots under Secure Boot and
  checks the UKI boot.

## Quick start

Prerequisites on the host: `podman` (rootless is fine), `bcvk`
(`cargo install --locked --git https://github.com/bootc-dev/bcvk bcvk` or a
release binary), `qemu-system-x86_64` with KVM, OVMF
(`/usr/share/edk2/ovmf/OVMF_CODE*.fd`), `just`, `ssh`.

```bash
just build          # build localhost/arch-bootc:latest
just lint           # bootc container lint
just test-boot      # ephemeral boot smoke test via bcvk
just test-upgrade   # full install/upgrade/rollback test (local registry on :5555)
```

Manual install to a disk image and boot:

```bash
mkdir -p test/tmp
bcvk to-disk --format qcow2 --disk-size 12G \
    localhost/arch-bootc:latest test/tmp/arch-bootc.qcow2
```

The image defaults to `ext4` root and discoverable partitions
(`/usr/lib/bootc/install/00-arch.toml`); override with
`bcvk to-disk --filesystem btrfs ...` if desired. `systemd-boot` is selected
automatically for the composefs backend.

### Tests

`test/upgrade-test.sh` needs nothing beyond the base prerequisites. It starts
a registry on `127.0.0.1:5555` (port `5555` is used because the host's `5000`
was taken), generates `test/.keys/id_ed25519`, builds test overlay images
from `test/Containerfile.dev`, and creates all VMs/disks under `test/tmp/`.

`test/sealed-test.sh` additionally needs `openssl`, `uuidgen`,
`virt-fw-vars` (Python package `virt-firmware`, e.g.
`uv tool install virt-firmware` or `pip install virt-firmware`) and generates
test keys under `secrets/` if not present.

## Image design

The image starts from the official `docker.io/archlinux:latest` container and
does the following:

- **bootc from source** — Arch has no official `bootc` package (AUR only).
  `Containerfile` builds upstream `bootc` at pinned `BOOTC_VERSION`
  (currently `v1.17.5`) in a builder stage with
  `--no-default-features --features install-to-disk`, because Arch has no
  SELinux. Only the installed files are copied into the final image.
- **pacman state in `/usr/lib/sysimage`** — `DBPath`, `CacheDir` and `LogFile`
  move from `/var` to `/usr/lib/sysimage` (`build_files/relocate-pacman.sh`),
  so the package database always matches the booted image. `DownloadUser` is
  removed. At runtime the root is read-only; use `bootc usroverlay` for
  temporary changes or derive a new image.
- **Minimal package set** — `base`, `linux`, `linux-firmware`, `dracut`,
  `ostree`, `podman`, `skopeo`, `openssh`, `dbus`, `shadow`, filesystem tools,
  `bubblewrap`, `sbctl`. No desktop.
- **composefs-native** — ships `/usr/lib/composefs/setup-root-conf.toml`
  (`[etc] mount = "bind"`, `[var] mount = "bind"`). It also ships ostree's
  `/usr/lib/ostree/prepare-root.conf` (Fedora-identical, see "Bootloader
  (bootupd)" below): a dual-backend image for both install paths.
- **`rw` kernel argument in `/usr/lib/bootc/kargs.d/10-rootfs-rw.toml`** — BLS
  installs add `rw` themselves, but a UKI carries its own command line built
  from `kargs.d`; without it the root partition and `/etc`/`/var` binds are
  read-only (see `docs/RESEARCH.md`).
- **initramfs** — dracut with `add_dracutmodules+=" bootc ostree "` (modules
  `51bootc`, which mounts composefs and `/etc`/`/var` state, and `50ostree`,
  which carries `ostree-prepare-root` + `prepare-root.conf`) and
  `systemdsystemunitdir=/usr/lib/systemd/system` for the usr-merged Arch
  layout. Built into `/usr/lib/modules/$kver/initramfs.img`.
- **filesystem layout** — `/boot` empty, `/var` empty in the image,
  `/home`, `/root`, `/srv`, `/opt`, `/mnt` are symlinks into `/var`,
  `/usr/local` stays a real directory (bootc guidance for derivable base
  images). `/usr/lib/tmpfiles.d/bootc-base-dirs.conf` creates the `/var`
  directories at boot.
- **services** — `systemd-networkd` (DHCP on all ethernet), `systemd-resolved`,
  `systemd-timesyncd`, `sshd` enabled; `bootc-fetch-apply-updates.timer`
  enabled so boxes stage new `:latest` deployments on their own (bootc's timer:
  1h after boot, then every 8h with a 2h random delay), with a drop-in that
  overrides the unit's `bootc upgrade --apply` (which reboots as soon as an
  update lands) to plain `bootc upgrade --quiet` — updates stage and become
  active on the next reboot or shutdown, never an unscheduled reboot;
  `bootc rollback` reverts a staged deployment. `systemd-firstboot` masked.
  Machine-id is `uninitialized`, timezone UTC. Hostname is left transient
  (`archlinux`).
- **sudo** — Arch's `sudo` package ships `/etc/sudoers` with
  `%wheel ALL=(ALL:ALL) ALL` commented out, and the Omarchy payload's
  `sudoers.d` entries are command-specific NOPASSWD helpers only, so the
  image ships `configs/sudoers/10-wheel` as `/etc/sudoers.d/10-wheel`
  (0440) — `%wheel ALL=(ALL:ALL) ALL`, which is what lets the human user run
  `sudo bootc upgrade`. `sudo` and `polkit` are explicit in the base package
  list. `bootc-skel-populate.sh` also adds each human user to `wheel` if the
  installer dropped the membership (own `<user>.wheel.done` marker).
- **install config** — `/usr/lib/bootc/install/00-arch.toml` sets default
  `ext4` root and discoverable partitions.

### Sealed image / Secure Boot

`Containerfile.sealed` builds on the base image and:

1. installs `systemd-ukify` and `sbsigntools` in a tools stage,
2. signs `systemd-bootx64.efi` with the Secure Boot `db` key and replaces the
   unsigned loader **in the sealed rootfs** (before computing the digest),
3. splits the kernel and initramfs out of a copy of that rootfs into
   `/kernel`,
4. computes the composefs digest of the resulting rootfs and builds a UKI
   with the digest in its command line, signed with `db`,
5. ships the split rootfs (no raw kernel/initramfs) plus the UKI at
   `/boot/EFI/Linux/<kver>.efi`.

Usage:

```bash
mkdir -p secrets
# secrets/db.key + secrets/db.crt = Secure Boot db key and certificate
# (the certificate must be enrolled in firmware db, e.g. with sbctl or
#  virt-fw-vars in a VM; no shim is shipped)
just build-sealed
```

Then install as usual (`bcvk to-disk ... localhost/arch-bootc-sealed:latest`).
The sealed image uses `systemd-boot` and a Type 2 BLS entry with `uki ...`.
It boots with Secure Boot disabled too (unsigned trust chain, but the digest
is still used); with Secure Boot enabled the firmware verifies the signed
systemd-boot and UKI, and the UKI's embedded digest + fs-verity verifies the
root filesystem.

**Important:** the root digest is embedded in the UKI. Any derived image that
changes `/usr` (installing packages, config, etc.) must be **re-sealed**: use
the pattern from `bootc`'s own build (see
`contrib/packaging/seal-uki` + `Dockerfile.upgrade` in the bootc repo):
split the kernel out of the old UKI/image, apply changes, compute a new
digest and build a new UKI, then place it in `/boot/EFI/Linux/`. The sealed
image here is for a self-contained base; deriving from it without re-sealing
will fail the digest verification.

## Making a real Arch desktop distro on top

Example derived image:

```dockerfile
FROM localhost/arch-bootc:latest
RUN pacman -S --needed --noconfirm \
        hyprland waybar foot networkmanager \
        pipewire pipewire-pulse wireplumber \
        flatpak \
    && rm -rf /usr/lib/sysimage/cache/pacman/pkg/*
RUN systemctl enable NetworkManager
RUN bootc container lint --no-truncate
```

Notes and caveats for the full hurunagus/Omarchy port:

- **Only one kernel** is allowed in `/usr/lib/modules` (`bootc container lint`
  fatal check). Installing `linux-cachyos`/`linux-zen` must replace `linux`;
  remove the old kernel dir. CachyOS has Arch repos (`cachyos` /
  `cachyos-v3`) that can be added in a build stage; only the chosen kernel's
  modules may remain.
- **AUR packages**: build them in a builder stage (e.g. with a `makepkg`
  user) and `pacman -U` the result in the image layer. `paru`/`yay` at runtime
  won't work against a read-only root.
- **Omarchy runtime scripts** assume a mutable Arch (`pacman -Syu`,
  `omarchy-pkg-install`, `omarchy-update`). On bootc these must be replaced by
  image builds + `bootc upgrade`; `bootc usroverlay` is only for temporary,
  discarded changes. Flatpak works, but it writes under `/var` (machine state)
  — preinstall flatpaks with a first-boot systemd unit or a `/var`-initialising
  mechanism rather than baking `/var` content.
- **`/etc` semantics** on composefs-native: `/etc` is a bind mount from the
  deployment state directory seeded from the image at install; the upgrade
  test confirmed new/changed default files from the new image appear and
  local modifications are preserved.
- **Re-sealing** is required for sealed images on every derived build.
- **Secure Boot** requires enrolling your own key (`sbctl enroll-keys` in
  firmware setup mode, or signing with a key already enrolled). Arch has no
  Microsoft-signed shim path; the image replaces `systemd-boot` itself with a
  signed copy for sealed images (unsealed images ship the unsigned loader and
  need Secure Boot off or your own signed loader).
- **Not tested here**: bare-metal UEFI installs (including real firmware
  quirks), btrfs root (should work: `--filesystem btrfs`; fs-verity is
  supported), xfs (`--allow-missing-verity`), LUKS/TPM (`--block-setup
  tpm2-luks` is experimental/not recommended upstream), aarch64 (only x86_64
  is tested; the sealed build hardcodes x64 loader paths), image signing with
  cosign, rechunking/CI publishing, or the desktop stack itself.
- **bootc is not in the pacman database** (built from source). That is
  deliberate for this prototype; a real distro can package it as a local
  Arch package (`bootc` exists on AUR, currently 1.17.7).
- **Image layers**: the base image has ~22 layers. For registry distribution,
  rechunk (e.g. coreos/chunkah) or rebuild from a single `FROM scratch`
  squash to keep registry layer limits and pull sizes sane.
- **`bootc container lint`** still warns about missing `chcon` (Arch `coreutils`
  has no SELinux support) and `systemctl mask systemd-firstboot`; both are
  benign for Arch.

## Repository layout

```
Containerfile             base image build
Containerfile.sealed      sealed UKI variant (signed UKI + signed systemd-boot)
Justfile                  build / lint / boot / upgrade / sealed test targets
.github/workflows/
  build-omarchy.yml       GHCR publish: PR build+lint, push/schedule/dispatch publish
  retention.yml           weekly prune of old GHCR versions (keeps latest + 5)
  lint.yml                ShellCheck (warning+) over build/test scripts
build_files/
  relocate-pacman.sh      move pacman state to /usr/lib/sysimage
  initramfs.sh            dracut for the single kernel
  bootc-rootfs.sh         bootc filesystem layout mutation
configs/
  composefs/setup-root-conf.toml   composefs-native marker + defaults
  ostree/prepare-root.conf         ostree-backend marker (Anaconda path)
  bootc/install/00-arch.toml       default fs + discoverable partitions
  bootc/kargs.d/10-rootfs-rw.toml  `rw` karg needed for UKI cmdline
  dracut/*.conf                    enable bootc module, fix Arch paths
  systemd/20-wired.network         DHCP on ethernet
  sudoers/10-wheel                 %wheel ALL=(ALL:ALL) ALL (Arch ships it commented out)
test/
  Containerfile.dev       test overlay (SSH key, local registry, markers)
  upgrade-test.sh         install -> upgrade -> rollback verification
  sealed-test.sh          sealed build + OVMF Secure Boot verification
docs/
  RESEARCH.md             ecosystem notes, findings, gotchas, next steps
secrets/                  (gitignored) Secure Boot keys
test/tmp/, test/.keys/    (gitignored) test artifacts
```

## Credits / references

- [bootc](https://github.com/bootc-dev/bootc) — boot and upgrade via container
  images; composefs-native backend, sealed images, install config docs.
- [bootcrew/mono](https://github.com/bootcrew/mono) (`arch/Containerfile`,
  Apache-2.0) — the current Arch bootc reference this layout was derived from.
- [Shandoo94/bootc-arch-base](https://github.com/Shandoo94/bootc-arch-base) —
  earlier Arch bootc base layout (pacman state relocation, tmpfiles, dracut).
- [bootc issue #865](https://github.com/bootc-dev/bootc/issues/865) — early
  Arch/Debian bootc experiments and bootupd limitations.
- AUR `bootc` PKGBUILD — reference for Arch build dependencies.

Licensed under Apache-2.0 (see `LICENSE`).

## Desktop variant (Shape A)

`Containerfile.desktop` derives a desktop image from the base:

```bash
just build-desktop   # localhost/arch-bootc-desktop:latest (depends on `build`)
just lint-desktop    # bootc container lint
just test-desktop-boot  # ephemeral bcvk boot + binary/unit asserts
just disk-desktop    # bcvk to-disk qcow2 (test/tmp/arch-bootc-desktop.qcow2)
```

It installs only core/extra packages (no AUR): Hyprland with
xdg-desktop-portal-hyprland/gtk, greetd + greetd-tuigreet, uwsm, seatd,
pipewire/wireplumber, foot/kitty, waybar, wofi, mako, thunar, NetworkManager,
blueman (bluez via its dependency), VAAPI drivers (`intel-media-driver` for
Gen8+ iGPUs and `libva-intel-driver`, the Arch name for the i965 driver —
there is no `intel-vaapi-driver` package on Arch), fonts, and supporting
tools. `power-profiles-daemon` is intentionally not included (`upower` only).
Skeleton configs under `configs/desktop/` are copied into `/etc/skel` for new
users; greetd's config lives in `/etc/greetd/config.toml`. The base image's
initramfs is reused unchanged.

Login is greetd/tuigreet, which launches Hyprland after login; there is also
a `/usr/share/wayland-sessions/hyprland.desktop` session entry for other DMs.
The Omarchy payload is intentionally **not** included yet — this is the
minimal Hyprland session skeleton that a future Omarchy-shaped image would
build on.

No human user is baked into the image. After installing, create one
(`useradd -m dan`, plus any groups/session setup), or provision the user via
first-boot before logging in.

## Omarchy variant (full)

`Containerfile.omarchy` derives the **full** Omarchy image from the **base**
image (`localhost/arch-bootc:latest`, not the desktop variant):

```bash
just build-omarchy     # localhost/arch-bootc-omarchy:latest (depends on `build`)
just lint-omarchy      # bootc container lint
just test-omarchy-boot # ephemeral bcvk boot + payload/greetd/first-boot asserts
```

It installs the full Omarchy 4.6.3 package list (181 upstream base names from
`install/omarchy-base.packages`, vendored in-repo as
`build_files/omarchy-packages.txt`, plus `omarchy` and `omarchy-settings`;
nothing is pruned) from the `[omarchy]` stable repo
(`https://pkgs.omarchy.org/stable/$arch`, listed first in pacman.conf), then
runs the upstream payload setup
(`omarchy-apply-system --defer-provisioning --first-install`) under an image
manifest at `/var/lib/omarchy/image/target`. The image's pacman is the
Omarchy-channel pacman with the bootc sysimage relocation re-applied
(`DBPath`/`CacheDir`/`LogFile` in `/usr/lib/sysimage`, no `DownloadUser`).
`google-chrome`/`superwhisper-bin` ship `/opt`, so the base image's
`/opt`→`/var/opt` symlink is replaced with a real directory in this variant.
Expect a 6–9 GB image and a long build (~1000 packages).

First-boot flow: hardware setup is **deferred** — the build queues every
hardware leaf in `/var/lib/omarchy/image/deferred-steps` and arms
`omarchy-provision-hardware.service`, which runs the queue on the machine it
actually boots on. The pacman keyring used to verify packages at build time
is **not** shipped (no shared master key): `/etc/pacman.d/gnupg` is removed
from the image and a keyring request file is left behind, so first boot
creates this machine's own keyring before any deferred step. Login is
upstream **greetd** with the splash greeter (`default_session` =
`splash/greeter`, PAM service `omarchy-login`, written by
`omarchy-system-login --reset` during the build); there is no SDDM. A
`/usr/share/wayland-sessions/omarchy.desktop` entry is also installed for
other DMs.

No human user is baked in, and no first-boot owner provisioning is seeded.
After installing, create one (`useradd -m dan`, plus any groups/session
setup) — the same post-install step as the other variants. In the ephemeral
bcvk test the splash greeter gets no DRM device; that failure is expected
and the test asserts config/units/packages only.

Three bootc adaptations are baked into this variant (found booting the image
under bcvk and probing its payload):

- **Firewall rules pre-baked, UFW left disabled.**
  `omarchy-apply-system` runs with `OMARCHY_FIREWALL_RULES_ONLY=1` (the
  upstream image-build contract in `install/config/firewall.sh`): the UFW
  rules are written (default deny incoming, LocalSend 53317, docker DNS) but
  `/etc/ufw/ufw.conf` stays `ENABLED=no` and `ufw.service` is not enabled.
  Without that flag the build enables UFW, whose default-deny rules allow no
  SSH — so on boot UFW drops the VM's forwarded port 22 and `bcvk ephemeral
  ssh` never connects. Enable it later with `ufw --force enable` (and
  `ufw allow 22/tcp` first if you need SSH).
- **First-boot hardware queue skips the local initramfs rebuild.**
  The deferred hardware steps do run on first boot and persist under `/etc`,
  and the machine's own pacman keyring is created, but upstream's closing
  `mkinitcpio -P` / `limine-mkinitcpio` step cannot work on bootc: `/usr` is
  read-only, the boot images belong to the image (dracut initramfs, no
  mkinitcpio presets, no Limine ESP). `build_files/patch-omarchy-provision-bootc.py`
  patches `/usr/bin/omarchy-provision-hardware` to log
  `bootc: skipping local initramfs rebuild` and finish cleanly instead of
  failing every boot; initramfs-level hardware changes belong in a bootc
  image build, not a runtime rebuild.
- **Deferred hardware queue runs against baked hardware packages.**
  The hardware packages the first-boot queue and hardware migrations need
  (Vulkan/VAAPI/SOF/thermald/lpmd) are baked into the image, so the
  hardware leaves find them present instead of calling `omarchy-pkg-add`
  for unbaked packages. The one leaf that adds a Razer-only package with
  raw `pacman -S openrazer-driver`
  (`install/hardware/razer.sh`) is gated on `arch-ostree`. If a
  model-specific hardware leaf still asks for an unbaked package,
  `pkg.py add` in deferred-hardware mode
  (`OMARCHY_IMAGE_DEFERRED_HARDWARE=1`) warns and lets the queue
  continue.

### Bootloader (bootupd)

Anaconda always passes `--bootloader=grub` to `bootc install` (its kickstart
`--bootloader` option is parsed but never plumbed upstream), so this image
ships bootupd built from source (pinned commit `de4244616eda9744d3ea6d27863a61ac73ad3f7a`,
post-`v0.4.1` main; Arch has no bootupd package) plus a GRUB/shim payload
staged in the Fedora `/usr/lib/efi/<component>/<evr>/EFI/archlinux/` layout,
with `EFI.json` generated at build (`bootupctl backend generate-update-metadata`).
The shim is Arch extra's unsigned `shim` package — bootupd refuses to install
without exactly one `shimx64.efi` — so Secure Boot installs still need the
sealed variant or enrolled keys; Anaconda installs boot the unsigned
shim→GRUB chain. The `bcvk to-disk` path is unchanged (systemd-boot); only
the Anaconda path boots GRUB. Proper fix is upstream (Anaconda should honor
kickstart `--bootloader`; see [bootc#1778](https://github.com/bootc-dev/bootc/issues/1778)) —
if that lands, this image could drop bootupd.

**Dual backend:** Anaconda's installer-side fake `prepare-root.conf` forces
bootc 1.17.5 backend detection to the ostree backend (its ks `--composefs`
is unplumbed upstream; see [bootc#1400](https://github.com/bootc-dev/bootc/issues/1400)/[#1410](https://github.com/bootc-dev/bootc/issues/1410)
context), so the base image ships both markers:
`setup-root-conf.toml` (composefs-native, bcvk path) and Fedora-identical
`prepare-root.conf` (`[composefs] enabled=yes`, `[sysroot] readonly=true`),
which 50ostree also copies into the initramfs — without it the ostree
deployment dies at initrd-switch-root. Backend detection reads the *running*
installer root, so an external `--source-imgref` install is unaffected by
the image copy; bcvk self-installs run from the image itself, so pass
`bcvk to-disk --composefs-backend` there to keep the composefs-native default.

**Immutable adaptations:** upstream Omarchy assumes a mutable Arch
(`pacman -Syu` updates, runtime package installs, snapper/limine boot
rebuilds). On this bootc image `/usr` is read-only and the package set is
fixed at build time, so `build_files/patch-omarchy-migrations-bootc.py`
(literal anchors, fail-loud, idempotent — same contract as the provision
patch) adapts the payload at build time, and new siblings under
`configs/arch-ostree/` (shipped to `/usr/share/omarchy/bin/arch-ostree/`,
symlinked from `/usr/bin/`) provide the immutable code paths:

- **`/ostree` → `sysroot/ostree` symlink** (base image,
  `build_files/bootc-rootfs.sh`): the ostree-backend (Anaconda) boot
  expects the sysroot repo there; without it `ostree admin`/`bootc` die
  with ENOENT.
- **`omarchy-distro`** (new, `/usr/bin/omarchy-distro`): emits `arch`
  normally and `arch-ostree` when booted from a deployment
  (`/run/ostree-booted`), keeping the `OMARCHY_DISTRO` /
  `OMARCHY_OSTREE_MARKER` / `OMARCHY_OS_RELEASE_PATH` seams.
- **Dispatchers** prepended to `omarchy-update`,
  `omarchy-update-available`, `omarchy-pkg-{add,drop,present,missing}`,
  `omarchy-pkg-add-curated` and `omarchy-pkg-aur-add`: on `arch-ostree`
  they exec the sibling (`update`, `update-available`, `pkg.py`); the
  mutable bodies are untouched. `omarchy-pkg-add-curated` and
  `omarchy-pkg-aur-add` exec `arch-ostree/pkg.py add`, and the Install
  menus route through `omarchy-pkg-add-curated` (`omarchy-install-app`,
  `omarchy-install-and-launch`, `omarchy-install-ai-cli`).
  `omarchy-pkg-install`, `omarchy-pkg-remove` and
  `omarchy-pkg-aur-install` exec `arch-ostree/pkg-tui-refuse` on
  `arch-ostree`: an immutable refusal on stderr and exit 1.
- **`arch-ostree/update`**: `bootc upgrade` stages the new image (sudo —
  bootc has no polkit path — with a background sudo keepalive across the
  image pull, so migrations whose sudo would otherwise re-prompt do not),
  then `omarchy-migrate` + post-update hook (against the *old* image; the
  staged deployment's migrations run on the next update/login after
  reboot), then mise and Flatpak updates, then a reboot prompt.
  `-y`/`--yes` or `OMARCHY_UPDATE_UNATTENDED=1` skips that confirmation
  and prints the reboot-later instruction instead. `omarchy-migrate` /
  post-update hook failures are reported (red message on stderr) and make
  the command exit 1, while the image stays staged (rebooting still
  applies it).
- **`arch-ostree/update-available`**: reports `.status.staged != null`
  from `bootc status --format json` (ostree-status fallback: a non-booted
  deployment newer than the booted one counts as staged), implementing
  only the 4.6.3 exit-code contract — 0 staged (stdout
  `arch-bootc-image`), 1 up to date (stdout `Omarchy is up to date`), 2
  check failed (message on stderr) — with no state files, since
  `Service.qml` reads only the exit code. The `ARCHBOOTC_BOOTC_JSON`
  fixture seam points it at a `bootc status --format json` fixture instead
  of consulting bootc/ostree.
- **`arch-ostree/pkg.py`**: presence is `pacman -Q` or an installed
  Flatpak app. `add` of anything not baked fails with a
  bake-it-and-rebase message (never a doomed runtime pacman); with
  `OMARCHY_IMAGE_DEFERRED_HARDWARE=1` (exported by
  `omarchy-provision-hardware` for the first-boot hardware leaves) `add`
  of an unbaked package instead warns on stderr and exits 0 so the
  deferred queue advances instead of wedging (warn-and-continue), while a
  normal `add` still exits 1 with the bake message.
  `drop` uninstalled/absent is fine, dropping a baked package fails
  loud. Migrations that would wedge on this — direct pacman swaps,
  kernel swaps, snapper/limine/mkinitcpio rebuilds, the AUR brave swap,
  tensaku/owe-lockfeed adds, drops of baked packages — are **gated** in
  place by the patcher (sourced-safe early exit + why comment), plus
  `install/hardware/razer.sh` (the one deferred hardware leaf with a raw
  `pacman -S openrazer-driver`); a few unconditional adds are instead
  **baked** (`dua-cli`, `mpv-mpris`, `udiskie`, `lsp-plugins-lv2`,
  `libfprint`), as are the eight hardware packages the first-boot
  hardware queue and migrations 1784401744 / 1796196139 call
  `omarchy-pkg-add` for — `vulkan-intel`, `vulkan-radeon`,
  `sof-firmware`, `intel-media-driver`, `libva-intel-driver`,
  `vpl-gpu-rt`, `thermald`, `intel-lpmd` — so VAAPI, Vulkan, SOF audio,
  thermald and lpmd work on real hardware. `omarchy-migrate` no
  longer waits on the pacman lock.
- **Skel markers kept**: the `omarchy` package itself ships an empty
  done-marker in `/etc/skel/.local/state/omarchy/migrations/<name>.sh`
  for every migration script, and the image keeps them (the build guard
  asserts marker count == migration count). A fresh user's skel copy
  therefore tells `omarchy-migrate` all historical migrations are done
  (upstream fresh-install behaviour; first-run work lives in
  `install/user/first-run/*`). Stripping them (an earlier version did)
  made every new home replay 457 upgrade migrations and abort at
  1784401744 on unbaked hardware adds.

**First-boot skel population:** Anaconda creates the human user
(`useradd -R <sysroot> -m`) before the ostree deployment exists at that
sysroot, so `useradd` finds no `/etc/skel` and creates an empty home —
no Omarchy dotfiles, no `.bashrc`. `bootc-skel-populate.service` (base
image, inherited by all variants) fixes this on first boot: for each
human user without a `/var/lib/bootc-skel-populate/<user>.done` marker
it copies `/etc/skel` into the home (`cp -an`, never overwriting),
chowns only the copied files, replaces an autogenerated Hyprland
`hyprland.lua` with skel's, writes the marker, and is a cheap no-op
on later boots.

### Publishing

`.github/workflows/build-omarchy.yml` follows the Fedora image's workflow
(`hurunagus-hyprland/.github/workflows/build.yml`): pull requests build and
lint without publishing, pushes to main plus a weekly Monday 04:23 UTC cron
publish, and `workflow_dispatch` rebuilds on demand. It runs
`just check` → `sudo -E just build-omarchy` → `sudo -E just lint-omarchy`
(rootful podman, `-E` keeps the GHCR login), then pushes
`ghcr.io/wegweg7979/arch-bootc-omarchy` as `:latest` plus a dated
`:YYYYMMDD-<sha>` tag for pinning/rollback. Every run is a clean build on the
ephemeral runner (fresh `archlinux:latest`, no layer cache). Divergences from
the Fedora workflow, kept deliberate: no kernel-pin job (Arch is rolling),
no cosign signing (no `sigstoreSigned` policy or `SIGNING_SECRET` on the Arch
box), and no bcvk boot test (`test/omarchy-test.sh` needs KVM, which hosted
runners lack — `bootc container lint` is the gate).
`.github/workflows/lint.yml` runs ShellCheck (warning+) over the shell scripts
on PRs and pushes.

The base image enables `bootc-fetch-apply-updates.timer` (with the
`10-stage-only.conf` drop-in so the unit runs `bootc upgrade --quiet` — stage
only, never a mid-session reboot), so an installed box checks every 8h (2h
random delay; 1h after boot) and stages a new `:latest` deployment, which
becomes active on the next reboot or shutdown; `bootc rollback` reverts a bad
week. Boxes installed before the timer was enabled need one manual
`bootc upgrade` to pick it up. `.github/workflows/retention.yml` runs after the
weekly build and keeps the newest 6 GHCR versions (current + five weeks of
dated tags), never deleting the version tagged `latest`. GitHub disables
scheduled workflows after 60 days without repository activity — if the repo
goes quiet for two months, re-enable the workflow or dispatch it once.

`just publish-omarchy` (local, needs a PAT with `write:packages`) tags
`localhost/arch-bootc-omarchy:latest` and pushes
it to `ghcr.io/wegweg7979/arch-bootc-omarchy:latest` (run
`just publish-omarchy-login` first — a classic PAT with `write:packages` and
`read:packages`). The GHCR package must be set **PUBLIC** for anonymous
pulls: the [hurunagus-installer](https://github.com/wegweg7979/hurunagus-installer)
CI gate (`variants.conf`) pulls it anonymously.

One-time GHCR setup: the package was created by the local PAT push above, so
it is a user-namespace package not linked to this repository, and
`GITHUB_TOKEN` in Actions is refused with `denied: permission_denied:
write_package` until it is granted access — package settings → **Manage
Actions access** → *Add repository* → `wegweg7979/arch-bootc`, role
**Admin** (Write suffices for the publish push; Admin also lets
`retention.yml` delete old versions).
