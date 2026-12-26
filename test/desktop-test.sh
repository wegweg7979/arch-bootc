#!/usr/bin/env bash
#
# Smoke test for the desktop variant (Shape A):
#   boot localhost/arch-bootc-desktop:latest ephemerally via bcvk, wait for
#   SSH, then assert the Hyprland/greetd stack is present inside the VM.
#
# bcvk runs the VM with no display (-display none): Hyprland cannot open a
# DRM device in the VM, so this asserts binaries, packages and units only -
# NOT a live compositor session. greetd/tuigreet still runs as the greeter;
# its Hyprland child failing in the VM is expected and is not a failure here.
#
# Requirements: podman, bcvk, qemu/KVM (via bcvk).
# The desktop image must already be built, e.g. with `just build-desktop`.
set -euo pipefail

cd "$(dirname "$0")/.."

DESKTOP_IMAGE="${DESKTOP_IMAGE:-localhost/arch-bootc-desktop:latest}"
VM_NAME="arch-desktop-test"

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
    # bcvk ssh output carries CRLF; strip it before comparing.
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
    # internally on each call.
    bcvk ephemeral ssh "$VM_NAME" "$@"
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

log "Booting ${DESKTOP_IMAGE} ephemerally via bcvk"
podman rm -f "$VM_NAME" >/dev/null 2>&1 || true
bcvk ephemeral run -d --rm --ssh-keygen --name "$VM_NAME" "$DESKTOP_IMAGE"

log "Waiting for SSH"
wait_ssh || fail "SSH did not come up within timeout"

log "Checking Hyprland binary"
hyprland_bin="$(ssh_vm 'command -v Hyprland')" || fail "command -v Hyprland failed (binary missing)"
echo "OK: Hyprland at ${hyprland_bin}"

log "Checking desktop packages"
packages="$(ssh_vm 'pacman -Q hyprland xdg-desktop-portal-hyprland pipewire wireplumber greetd-tuigreet foot')" \
    || fail "pacman -Q failed (a required package is missing)"
echo "$packages"

log "Checking greetd is enabled"
greetd_state="$(ssh_vm 'systemctl is-enabled greetd')" || fail "systemctl is-enabled greetd failed"
check "greetd" "enabled" "$greetd_state"

log "Checking skeleton Hyprland config"
ssh_vm 'test -f /etc/skel/.config/hypr/hyprland.conf' \
    || fail "/etc/skel/.config/hypr/hyprland.conf missing"
echo "OK: /etc/skel/.config/hypr/hyprland.conf exists"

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

log "All desktop checks passed"
