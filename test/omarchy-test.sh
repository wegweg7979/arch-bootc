#!/usr/bin/env bash
#
# Smoke test for the Omarchy variant:
#   boot localhost/arch-bootc-omarchy:latest ephemerally via bcvk, wait for
#   SSH, then assert the Omarchy payload, greetd splash login, the
#   bootupd GRUB payload (Anaconda --bootloader=grub path), the
#   bootc-skel-populate first-boot unit/script, and the first-boot
#   hardware queue are present inside the VM.
#
# bcvk runs the VM with no display (-display none): greetd's splash greeter
# cannot open DRM in the VM, so this asserts binaries, packages, config and
# units only - NOT a live greeter session. An ephemeral boot has no tty1
# user flow either; no user is baked into the image by design.
#
# Requirements: podman, bcvk, qemu/KVM (via bcvk).
# The Omarchy image must already be built, e.g. with `just build-omarchy`.
set -euo pipefail

cd "$(dirname "$0")/.."

OMARCHY_IMAGE="${OMARCHY_IMAGE:-localhost/arch-bootc-omarchy:latest}"
VM_NAME="arch-omarchy-test"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

cleanup() {
    # Always stop the ephemeral VM container (it also removes itself: --rm).
    podman stop "$VM_NAME" >/dev/null 2>&1 || true
    podman rm -f "$VM_NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

check() {
    local desc="$1" expected="$2" actual="$3"
    # bcvk ssh output carries CRLF; ssh_vm strips it, strip again defensively.
    actual="${actual%$'\r'}"
    if [ "$expected" != "$actual" ]; then
        fail "${desc}: expected [${expected}], got [${actual}]"
    fi
    echo "OK: ${desc} = ${actual}"
}

ssh_vm() {
    # `bcvk ephemeral ssh NAME '<remote command>'`: NAME is the podman
    # container bcvk created (SSH goes root@127.0.0.1:2222 inside it, using
    # the keypair --ssh-keygen injected). bcvk also waits for SSH readiness
    # internally on each call. Strip CRLF from ALL ssh output.
    bcvk ephemeral ssh "$VM_NAME" "$@" | tr -d '\r'
}

wait_ssh() {
    local i
    for ((i = 0; i < 120; i++)); do
        if ssh_vm true 2>/dev/null; then return 0; fi
        sleep 1
    done
    return 1
}

command -v podman >/dev/null || fail "podman not found on PATH"
command -v bcvk >/dev/null || fail "bcvk not found on PATH"

log "Booting ${OMARCHY_IMAGE} ephemerally via bcvk"
podman rm -f "$VM_NAME" >/dev/null 2>&1 || true
bcvk ephemeral run -d --rm --ssh-keygen --name "$VM_NAME" "$OMARCHY_IMAGE"

log "Waiting for SSH"
wait_ssh || fail "SSH did not come up within timeout"

log "Checking Omarchy binary"
omarchy_bin="$(ssh_vm 'command -v omarchy')" || fail "command -v omarchy failed (binary missing)"
echo "OK: omarchy at ${omarchy_bin}"

log "Checking Omarchy packages"
packages="$(ssh_vm 'pacman -Q omarchy omarchy-settings hyprland quickshell')" \
    || fail "pacman -Q failed (a required package is missing)"
echo "$packages"

log "Checking Hyprland bootstrap and skeleton Lua config"
ssh_vm 'test -f /usr/share/omarchy/default/hypr/bootstrap.lua' \
    || fail "/usr/share/omarchy/default/hypr/bootstrap.lua missing"
echo "OK: /usr/share/omarchy/default/hypr/bootstrap.lua exists"
ssh_vm 'test -f /etc/skel/.config/hypr/hyprland.lua' \
    || fail "/etc/skel/.config/hypr/hyprland.lua missing"
echo "OK: /etc/skel/.config/hypr/hyprland.lua exists"

log "Checking greetd splash login config"
greetd_conf="$(ssh_vm 'cat /etc/greetd/config.toml')" \
    || fail "cannot read /etc/greetd/config.toml"
case "$greetd_conf" in
    *splash/greeter*) echo "OK: greetd config contains splash/greeter" ;;
    *) fail "greetd config does not contain splash/greeter: ${greetd_conf}" ;;
esac
case "$greetd_conf" in
    *omarchy-login*) echo "OK: greetd config contains omarchy-login" ;;
    *) fail "greetd config does not contain omarchy-login: ${greetd_conf}" ;;
esac

log "Checking greetd and seatd are enabled"
for unit in greetd seatd; do
    state="$(ssh_vm "systemctl is-enabled ${unit}")" || fail "systemctl is-enabled ${unit} failed"
    check "${unit}" "enabled" "$state"
done

log "Checking bootupd GRUB payload (Anaconda --bootloader=grub path)"
bootupctl_bin="$(ssh_vm 'command -v bootupctl')" || fail "command -v bootupctl failed (binary missing)"
echo "OK: bootupctl at ${bootupctl_bin}"
efi_json="$(ssh_vm 'cat /usr/lib/bootupd/updates/EFI.json')" \
    || fail "cannot read /usr/lib/bootupd/updates/EFI.json (bootupd payload missing)"
case "$efi_json" in
    *grub2*) echo "OK: EFI.json names the grub2 component: ${efi_json}" ;;
    *) fail "EFI.json does not contain grub2: ${efi_json}" ;;
esac
bootloader_pkgs="$(ssh_vm 'pacman -Q grub shim efibootmgr')" \
    || fail "pacman -Q grub shim efibootmgr failed (a bootupd payload package is missing)"
echo "$bootloader_pkgs"

log "Checking dual-backend markers (composefs-native + ostree prepare-root)"
ssh_vm 'test -e /usr/lib/composefs/setup-root-conf.toml' \
    || fail "/usr/lib/composefs/setup-root-conf.toml missing (composefs-native marker dropped)"
echo "OK: /usr/lib/composefs/setup-root-conf.toml exists"
ssh_vm 'test -s /usr/lib/ostree/prepare-root.conf' \
    || fail "/usr/lib/ostree/prepare-root.conf missing (Anaconda ostree-backend boot would die at switch-root)"
echo "OK: /usr/lib/ostree/prepare-root.conf exists"
ssh_vm 'kver=$(ls /usr/lib/modules | sort -V | tail -n1); lsinitrd /usr/lib/modules/$kver/initramfs.img | grep -q ostree-prepare-root.service' \
    || fail "initramfs lacks ostree-prepare-root.service (50ostree dracut module not included)"
echo "OK: initramfs carries ostree-prepare-root.service"
ssh_vm 'kver=$(ls /usr/lib/modules | sort -V | tail -n1); lsinitrd /usr/lib/modules/$kver/initramfs.img | grep -q usr/lib/ostree/ostree-prepare-root' \
    || fail "initramfs lacks usr/lib/ostree/ostree-prepare-root binary (50ostree dracut module not included)"
echo "OK: initramfs carries usr/lib/ostree/ostree-prepare-root binary"

log "Checking bootc-skel-populate unit and script"
state="$(ssh_vm 'systemctl is-enabled bootc-skel-populate.service')" \
    || fail "systemctl is-enabled bootc-skel-populate.service failed"
check "bootc-skel-populate.service" "enabled" "$state"
ssh_vm 'test -x /usr/lib/bootc/bootc-skel-populate.sh' \
    || fail "/usr/lib/bootc/bootc-skel-populate.sh missing or not executable"
echo "OK: /usr/lib/bootc/bootc-skel-populate.sh exists and is executable"

log "Checking skel population for an Anaconda-style empty home"
# The ephemeral VM has no human user (none baked in by design), so the
# unit is a no-op there. Simulate Anaconda's wart: a user whose home
# was created before any deployment (hence any /etc/skel) existed —
# and, since useradd -R ran as root against the empty sysroot, the
# home DIRECTORY itself is root-owned (the "log in but nothing
# persists" failure). bootc-skel-populate must chown the home dir
# itself, not just the files it copies.
ssh_vm 'useradd -M -d /home/testuser testuser && mkdir -p /home/testuser && chown -R root:root /home/testuser' \
    || fail "failed to create testuser with empty root-owned home"
ssh_vm '/usr/lib/bootc/bootc-skel-populate.sh' \
    || fail "bootc-skel-populate.sh failed on empty home"
ssh_vm 'test -f /home/testuser/.bashrc' \
    || fail "/home/testuser/.bashrc missing after skel population"
owner="$(ssh_vm 'stat -c %U /home/testuser/.bashrc')" \
    || fail "stat /home/testuser/.bashrc failed"
check "testuser .bashrc owner" "testuser" "$owner"
home_owner="$(ssh_vm 'stat -c %U /home/testuser')" \
    || fail "stat /home/testuser failed"
check "testuser home dir owner" "testuser" "$home_owner"
# The user can write to their own home (~/.cache is not in skel, so
# creating it as the user is itself part of the writability proof).
ssh_vm 'su - testuser -c "mkdir -p ~/.cache && touch ~/.cache/.probe"' \
    || fail "testuser cannot create ~/.cache/.probe in own home after population"
echo "OK: testuser can create ~/.cache/.probe"
ssh_vm 'test -f /home/testuser/.local/state/omarchy/migrations/1778623107.sh' \
    || fail "testuser home lacks skel migration markers (fresh user would replay all 457 migrations)"
echo "OK: testuser home has skel migration markers"
ssh_vm 'test -f /var/lib/bootc-skel-populate/testuser.done' \
    || fail "marker /var/lib/bootc-skel-populate/testuser.done missing"
echo "OK: marker /var/lib/bootc-skel-populate/testuser.done written"

log "Checking wheel sudo rule and membership repair"
ssh_vm 'test -f /etc/sudoers.d/10-wheel' \
    || fail "/etc/sudoers.d/10-wheel missing from image"
ssh_vm 'visudo -cf /etc/sudoers.d/10-wheel >/dev/null' \
    || fail "/etc/sudoers.d/10-wheel fails visudo -c"
groups="$(ssh_vm 'id -nG testuser')" || fail "id -nG testuser failed"
case " ${groups} " in
    *" wheel "*) echo "OK: bootc-skel-populate added testuser to wheel" ;;
    *) fail "testuser not in wheel after bootc-skel-populate: ${groups}" ;;
esac
ssh_vm 'test -f /var/lib/bootc-skel-populate/testuser.wheel.done' \
    || fail "marker /var/lib/bootc-skel-populate/testuser.wheel.done missing"
sudo_rules="$(ssh_vm 'sudo -l -U testuser 2>&1')" || true
case "$sudo_rules" in
    *"(ALL : ALL) ALL"*) echo "OK: sudo -l -U testuser grants ALL (wheel rule active)" ;;
    *) fail "sudo -l -U testuser does not grant ALL: ${sudo_rules}" ;;
esac

ssh_vm '/usr/lib/bootc/bootc-skel-populate.sh' \
    || fail "bootc-skel-populate.sh failed on idempotent rerun"
ssh_vm 'test -f /home/testuser/.bashrc' \
    || fail "/home/testuser/.bashrc missing after idempotent rerun"
echo "OK: skel population is idempotent (second run ok)"

log "Checking /ostree symlink and ostree admin"
# Dual-backend images boot via the ostree backend too (Anaconda path);
# ostree tooling expects the repo at /ostree -> sysroot/ostree.
ssh_vm 'test -L /ostree' \
    || fail "/ostree is not a symlink (ostree-backend tooling would die ENOENT)"
link_target="$(ssh_vm 'readlink /ostree')" \
    || fail "readlink /ostree failed"
check "/ostree symlink target" "sysroot/ostree" "$link_target"
# `ostree admin status` exits 0 only where an ostree repo exists at the
# sysroot (ostree-backend deployment). On this composefs-native
# ephemeral boot there may be none — accept the repo-absent failure
# there, require success when the repo is present.
if ssh_vm 'test -d /sysroot/ostree/repo'; then
    ssh_vm 'ostree admin status >/dev/null' \
        || fail "ostree admin status failed despite /sysroot/ostree/repo present"
    echo "OK: ostree admin status exits 0 (ostree repo present)"
else
    echo "OK: no /sysroot/ostree/repo on this composefs-native boot; ostree admin status not required to succeed (symlink itself verified)"
fi

log "Checking skel migration markers are kept"
# The omarchy package ships an empty done-marker in
# /etc/skel/.local/state/omarchy/migrations/<name>.sh for every migration
# script, and the image keeps them (build guard asserts count equality).
# A fresh skel-populated home therefore already has every marker and
# omarchy-migrate --pending reports nothing (upstream fresh-install
# behaviour); stripping them made fresh users replay every upgrade
# migration and abort on unbaked hardware packages.
migration_count="$(ssh_vm 'find /usr/share/omarchy/migrations -maxdepth 1 -type f -name "*.sh" | wc -l')" \
    || fail "counting migration scripts failed"
marker_count="$(ssh_vm 'find /etc/skel/.local/state/omarchy/migrations -maxdepth 1 -type f -name "*.sh" 2>/dev/null | wc -l')" \
    || fail "counting skel migration markers failed"
migration_count="$(printf '%s' "$migration_count" | tr -d '[:space:]')"
marker_count="$(printf '%s' "$marker_count" | tr -d '[:space:]')"
if [ "$marker_count" = "0" ]; then
    fail "no skel migration markers in /etc/skel (fresh user would replay all upgrade migrations)"
fi
check "skel migration marker count equals migration count" "$migration_count" "$marker_count"

log "Checking omarchy-distro dispatch token"
distro_token="$(ssh_vm 'command -v omarchy-distro >/dev/null && OMARCHY_OSTREE_MARKER=/nonexistent-archfix-marker omarchy-distro')" \
    || fail "omarchy-distro (mutable path) failed"
check "omarchy-distro without marker" "arch" "$distro_token"
if ssh_vm 'test -e /run/ostree-booted'; then
    preexisting_marker=true
else
    preexisting_marker=false
    ssh_vm 'touch /run/ostree-booted' \
        || fail "cannot touch /run/ostree-booted for distro test"
fi
distro_token="$(ssh_vm 'omarchy-distro')" \
    || fail "omarchy-distro (ostree path) failed"
check "omarchy-distro with marker" "arch-ostree" "$distro_token"
if [ "$preexisting_marker" != "true" ]; then
    ssh_vm 'rm -f /run/ostree-booted' \
        || fail "cannot remove test /run/ostree-booted marker"
fi

log "Checking arch-ostree package helper"
# dua-cli is baked by the image build (migration 1780739888); a
# definitely-not-baked name must fail with the bake-and-rebase message.
ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-add dua-cli >/dev/null' \
    || fail "omarchy-pkg-add dua-cli (baked) should exit 0 on arch-ostree"
echo "OK: omarchy-pkg-add dua-cli exits 0 (baked)"
ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-add definitely-not-baked-archfix-pkg >/dev/null 2>/tmp/pkg-add.err; rc=$?; test "$rc" = 1 && grep -qi bake /tmp/pkg-add.err' \
    || fail "omarchy-pkg-add <missing> should exit 1 with a bake message on arch-ostree"
echo "OK: omarchy-pkg-add <missing> exits 1 with bake message"
ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-present dua-cli' \
    || fail "omarchy-pkg-present dua-cli should exit 0"
ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-present definitely-not-baked-archfix-pkg' \
    && fail "omarchy-pkg-present <missing> should exit 1" || true
echo "OK: present agrees (baked=0, missing=1)"
ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-missing dua-cli' \
    && fail "omarchy-pkg-missing dua-cli should exit 1 (nothing missing)" || true
ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-missing definitely-not-baked-archfix-pkg' \
    || fail "omarchy-pkg-missing <missing> should exit 0"
echo "OK: missing agrees (baked=1, missing=0)"

log "Checking omarchy-update-available exit-code contract"
ssh_vm 'printf "%s\n" "{\"status\":{\"staged\":null}}" >/tmp/bootc-null.json; printf "%s\n" "{\"status\":{\"staged\":{\"image\":\"x\"}}}" >/tmp/bootc-staged.json' \
    || fail "could not write bootc status fixtures"
ssh_vm 'OMARCHY_DISTRO=arch-ostree ARCHBOOTC_BOOTC_JSON=/tmp/bootc-null.json omarchy-update-available >/tmp/ua-none.out 2>/tmp/ua-none.err; rc=$?; test "$rc" = 1 && grep -q "up to date" /tmp/ua-none.out' \
    || fail "update-available with no staged deployment should exit 1 and say up to date"
ssh_vm 'OMARCHY_DISTRO=arch-ostree ARCHBOOTC_BOOTC_JSON=/tmp/bootc-staged.json omarchy-update-available >/tmp/ua-staged.out; rc=$?; test "$rc" = 0 && grep -q arch-bootc-image /tmp/ua-staged.out' \
    || fail "update-available with a staged deployment should exit 0 and list arch-bootc-image"
ssh_vm 'OMARCHY_DISTRO=arch-ostree ARCHBOOTC_BOOTC_JSON=/nonexistent-archfix-fixture omarchy-update-available >/dev/null 2>/tmp/ua-err.err; rc=$?; test "$rc" = 2 && test -s /tmp/ua-err.err' \
    || fail "update-available with a missing fixture should exit 2 with an error message"
echo "OK: update-available exit codes (0 staged, 1 up to date, 2 error)"

log "Checking arch-ostree update seams (no bootc transaction)"
ssh_vm 'su - testuser -c "OMARCHY_DISTRO=arch-ostree ARCHBOOTC_UPDATE_DRIVER=true ARCHBOOTC_UPDATE_MISE=0 ARCHBOOTC_UPDATE_FLATPAK=0 OMARCHY_UPDATE_UNATTENDED=1 omarchy-update >/tmp/update-seam.out 2>&1"; rc=$?; test "$rc" = 0 && grep -q "staged" /tmp/update-seam.out' \
    || fail "omarchy-update arch-ostree seam (driver=true, unattended) should exit 0 and say staged"
ssh_vm 'su - testuser -c "OMARCHY_DISTRO=arch-ostree ARCHBOOTC_UPDATE_DRIVER=false ARCHBOOTC_UPDATE_MISE=0 ARCHBOOTC_UPDATE_FLATPAK=0 omarchy-update >/tmp/update-fail.out 2>&1"; rc=$?; test "$rc" = 1 && grep -q "image update failed" /tmp/update-fail.out' \
    || fail "omarchy-update should exit 1 and report a failed image update"
echo "OK: arch-ostree update seams (staged exit 0, failed stage exit 1)"

log "Checking baked hardware packages (deferred-hardware queue / VAAPI / Vulkan / SOF)"
hw_pkgs="$(ssh_vm 'pacman -Q vulkan-intel vulkan-radeon sof-firmware intel-media-driver libva-intel-driver vpl-gpu-rt thermald intel-lpmd')" \
    || fail "a baked hardware package is missing from the image"
echo "$hw_pkgs"

ssh_vm 'OMARCHY_DISTRO=arch-ostree OMARCHY_IMAGE_DEFERRED_HARDWARE=1 omarchy-pkg-add definitely-not-baked-archfix-pkg 2>/tmp/pkg-add-defer.err; rc=$?; test "$rc" = 0 && grep -qi skipping /tmp/pkg-add-defer.err' \
    || fail "deferred-hardware omarchy-pkg-add of an unbaked package must warn and exit 0"
echo "OK: deferred-hardware pkg-add warns and exits 0"

ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-add-curated dua-cli >/dev/null' \
    || fail "omarchy-pkg-add-curated <baked> should exit 0 on arch-ostree"
ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-add-curated definitely-not-baked-archfix-pkg >/dev/null 2>/tmp/pkg-curated.err; rc=$?; test "$rc" = 1 && grep -qi bake /tmp/pkg-curated.err' \
    || fail "omarchy-pkg-add-curated <missing> should exit 1 with bake message"
ssh_vm 'OMARCHY_DISTRO=arch-ostree omarchy-pkg-aur-add dua-cli >/dev/null' \
    || fail "omarchy-pkg-aur-add <baked> should exit 0 on arch-ostree"
echo "OK: add-curated and aur-add dispatch to pkg.py on arch-ostree"

log "Checking immutable refusal of the package TUIs"
for tui in omarchy-pkg-install omarchy-pkg-remove omarchy-pkg-aur-install; do
    ssh_vm "OMARCHY_DISTRO=arch-ostree $tui >/dev/null 2>/tmp/$tui.err; rc=\$?; test \"\$rc\" = 1 && grep -qi immutable /tmp/$tui.err" \
        || fail "$tui should refuse (exit 1, immutable message) on arch-ostree"
done
echo "OK: pkg-install / pkg-remove / pkg-aur-install refuse on arch-ostree"

ssh_vm 'grep -q "arch-bootc: gated on arch-ostree" /usr/share/omarchy/install/hardware/razer.sh' \
    || fail "install/hardware/razer.sh is not gated on arch-ostree"
echo "OK: razer hardware leaf is gated on arch-ostree"

log "Checking gated migration and pending listing as testuser"
# 1784672586 (direct pacman -S quickshell-git swap) is gated on
# arch-ostree: running it directly must be a clean no-op, not a pacman
# attempt against the read-only /usr.
ssh_vm 'su - testuser -c "OMARCHY_DISTRO=arch-ostree bash /usr/share/omarchy/migrations/1784672586.sh"' \
    || fail "gated migration 1784672586 did not exit 0 as testuser"
echo "OK: gated migration 1784672586 exits 0 as testuser"
ssh_vm 'su - testuser -c "omarchy-migrate --pending" >/tmp/mig-pending.out 2>/tmp/mig-pending.err; rc=$?; { [ "$rc" = 0 ] || [ "$rc" = 1 ]; } && test ! -s /tmp/mig-pending.err' \
    || fail "omarchy-migrate --pending as testuser should exit 0/1 with no error output"
echo "OK: omarchy-migrate --pending exits 0/1 with no error text"
ssh_vm 'su - testuser -c "omarchy-migrate --pending >/tmp/mig-pending.testuser 2>/tmp/mig-pending.testuser.err"; rc=$?; test "$rc" = 1 && test ! -s /tmp/mig-pending.testuser && test ! -s /tmp/mig-pending.testuser.err' \
    || fail "fresh testuser home should have no pending migrations (markers from skel)"
echo "OK: fresh testuser home has no pending migrations"

ssh_vm 'userdel testuser; rm -rf /home/testuser /var/lib/bootc-skel-populate/testuser.done /var/lib/bootc-skel-populate/testuser.wheel.done' || true

log "Checking first-boot hardware queue is armed"
# The queue file is consumed by omarchy-provision-hardware on first boot, so
# it may already be gone (or the unit may have retired the manifest) by the
# time SSH is up. Accept either: queue still armed, OR the provision unit
# already ran (target.booted present / wants symlink gone).
armed=false
if ssh_vm 'test -s /var/lib/omarchy/image/deferred-steps'; then
    echo "OK: /var/lib/omarchy/image/deferred-steps is non-empty"
    armed=true
elif ssh_vm 'test -e /var/lib/omarchy/image/target.booted || ! test -L /etc/systemd/system/multi-user.target.wants/omarchy-provision-hardware.service'; then
    echo "OK: first-boot queue already consumed (provision unit ran)"
    armed=true
fi
if [ "$armed" != "true" ]; then
    fail "first-boot queue not armed and provision unit did not run (no deferred-steps, no target.booted, wants symlink still present)"
fi

log "Waiting for systemd to reach running"
state=""
for ((i = 0; i < 120; i++)); do
    state="$(ssh_vm 'systemctl is-system-running' || true)"
    state="${state%$'\r'}"
    case "$state" in
        running) break ;;
    esac
    sleep 1
done
if [ "$state" != "running" ]; then
    echo "system state: ${state}" >&2
    echo "failed units:" >&2
    ssh_vm 'systemctl --failed --no-legend --no-pager' >&2 || true
    fail "expected system state [running], got [${state}]"
fi
echo "OK: system state = running"

log "Checking zero failed units"
failed="$(ssh_vm 'systemctl --failed --no-legend --no-pager')" \
    || fail "systemctl --failed failed"
if [ -n "$failed" ]; then
    echo "failed units:" >&2
    echo "$failed" >&2
    fail "expected zero failed units"
fi
echo "OK: zero failed units"

log "All Omarchy checks passed"
