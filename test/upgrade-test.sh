#!/usr/bin/env bash
#
# End-to-end test for the Arch bootc base image:
#   install v1 to disk -> boot -> mutate state -> publish v2 -> bootc upgrade
#   -> reboot -> verify -> bootc rollback -> reboot -> verify
#
# Requirements: podman, bcvk, qemu-system-x86_64 (+ KVM), OVMF, ssh.
# The base image (localhost/arch-bootc:latest) must already be built,
# e.g. with `just build`.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
TMP="$ROOT/test/tmp"
KEYS="$ROOT/test/.keys"
mkdir -p "$TMP" "$KEYS"

BASE_IMAGE="${BASE_IMAGE:-localhost/arch-bootc:latest}"
REGISTRY_PORT="${REGISTRY_PORT:-5555}"
HOST_REGISTRY="127.0.0.1:${REGISTRY_PORT}"
PUSH_REGISTRY="localhost:${REGISTRY_PORT}"
VM_REGISTRY="10.0.2.2:${REGISTRY_PORT}"
VM_PORT="${VM_PORT:-2223}"
DISK_SIZE="${DISK_SIZE:-12G}"
OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/ovmf/OVMF_CODE.fd}"
OVMF_VARS="${OVMF_VARS:-/usr/share/edk2/ovmf/OVMF_VARS.fd}"
DISK="$TMP/dev.qcow2"
PIDFILE="$TMP/vm.pid"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

cleanup() {
    local rc=$?
    if [ -f "$PIDFILE" ]; then
        kill "$(cat "$PIDFILE")" 2>/dev/null || true
        rm -f "$PIDFILE"
    fi
    podman rm -f arch-bootc-registry >/dev/null 2>&1 || true
    if [ "${rc}" -ne 0 ]; then
        echo "Test failed (logs kept in $TMP)" >&2
    fi
}
trap cleanup EXIT

if [ ! -f "$KEYS/id_ed25519" ]; then
    log "Generating test SSH key"
    ssh-keygen -t ed25519 -N '' -C arch-bootc-test -f "$KEYS/id_ed25519" >/dev/null
fi

log "Starting local registry on ${HOST_REGISTRY}"
podman rm -f arch-bootc-registry >/dev/null 2>&1 || true
podman run -d --name arch-bootc-registry -p "127.0.0.1:${REGISTRY_PORT}:5000" \
    docker.io/library/registry:2 >/dev/null
for _ in $(seq 1 30); do
    curl -fsS "http://${HOST_REGISTRY}/v2/" >/dev/null 2>&1 && break
    sleep 0.5
done

build_dev() {
    local version="$1"
    podman build -f test/Containerfile.dev \
        --build-arg "BASE=${BASE_IMAGE}" \
        --build-arg "TEST_VERSION=${version}" \
        --build-arg "TEST_REGISTRY=${VM_REGISTRY}" \
        -t "localhost/arch-bootc-dev:${version}" . >/dev/null
    podman tag "localhost/arch-bootc-dev:${version}" "${PUSH_REGISTRY}/arch-bootc-dev:latest"
    podman tag "localhost/arch-bootc-dev:${version}" "${VM_REGISTRY}/arch-bootc-dev:latest"
    podman push --tls-verify=false "${PUSH_REGISTRY}/arch-bootc-dev:latest" >/dev/null
}

ssh_vm() {
    ssh -i "$KEYS/id_ed25519" -p "$VM_PORT" \
        -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=3 root@127.0.0.1 "$@"
}

wait_ssh() {
    local i
    for i in $(seq 1 120); do
        if ssh_vm true 2>/dev/null; then return 0; fi
        sleep 1
    done
    return 1
}

start_vm() {
    rm -f "$TMP/vm.log" "$PIDFILE"
    cp "$OVMF_VARS" "$TMP/efivars.fd"
    qemu-system-x86_64 \
        -machine q35,accel=kvm -cpu host -m 2048 -smp 2 \
        -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}" \
        -drive "if=pflash,format=raw,file=$TMP/efivars.fd" \
        -drive "file=${DISK},if=virtio,format=qcow2" \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${VM_PORT}-:22" \
        -device virtio-net-pci,netdev=n0 \
        -display none -serial "file:$TMP/vm.log" \
        -pidfile "$PIDFILE" -daemonize
    wait_ssh || { strings "$TMP/vm.log" | tail -30; fail "VM did not come up"; }
    # Wait for systemd to settle.
    ssh_vm 'systemctl is-system-running --wait' >/dev/null || true
}

reboot_vm() {
    local old new i
    old="$(ssh_vm 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)"
    [ -n "$old" ] || fail "VM not reachable before reboot"
    ssh_vm 'systemctl reboot --no-block' >/dev/null 2>&1 || true
    for i in $(seq 1 120); do
        sleep 1
        new="$(ssh_vm 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)"
        if [ -n "$new" ] && [ "$new" != "$old" ]; then
            ssh_vm 'systemctl is-system-running --wait' >/dev/null || true
            return 0
        fi
    done
    fail "timeout waiting for reboot"
}

check() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" != "$actual" ]; then
        fail "${desc}: expected [${expected}], got [${actual}]"
    fi
    echo "OK: ${desc} = ${actual}"
}

check_healthy() {
    local state failed
    state="$(ssh_vm 'systemctl is-system-running' || true)"
    failed="$(ssh_vm 'systemctl --failed --no-legend --no-pager' || true)"
    check "system state" "running" "$state"
    [ -z "$failed" ] || fail "failed units: $failed"
}

get_status_json() { ssh_vm 'bootc status --format json'; }
get_booted_digest() { get_status_json | python3 -c 'import sys,json; print(json.load(sys.stdin)["status"]["booted"]["image"]["imageDigest"])'; }
get_rollback_digest() { get_status_json | python3 -c 'import sys,json; d=json.load(sys.stdin)["status"]; print(d["rollback"]["image"]["imageDigest"] if d.get("rollback") else "")'; }

# ---------------------------------------------------------------------------
log "Building and publishing v1"
build_dev v1

log "Installing v1 to disk via bcvk to-disk"
rm -f "$DISK"
bcvk to-disk --format qcow2 --disk-size "$DISK_SIZE" \
    "${VM_REGISTRY}/arch-bootc-dev:latest" "$DISK" >"$TMP/to-disk-v1.log" 2>&1 \
    || { tail -30 "$TMP/to-disk-v1.log"; fail "bcvk to-disk failed"; }

log "Booting v1"
start_vm
check_healthy
check "v1 version file" "v1" "$(ssh_vm 'cat /usr/share/arch-bootc-test-version')"
check "v1 default etc" "default from v1" "$(ssh_vm 'cat /etc/arch-bootc-test-pkg.conf')"
bootloader="$(get_status_json | python3 -c 'import sys,json; print(json.load(sys.stdin)["status"]["booted"]["composefs"]["bootloader"])')"
check "composefs bootloader" "systemd" "$bootloader"
v1_digest="$(get_booted_digest)"
echo "v1 digest: ${v1_digest}"

log "Applying local /etc changes, /var state, and a temporary /usr overlay"
ssh_vm 'set -e
echo "modified locally" > /etc/arch-bootc-test-local.conf
echo "local-only" > /etc/arch-bootc-test-local-only.conf
mkdir -p /var/lib/arch-bootc-test
echo "persisted" > /var/lib/arch-bootc-test/state
bootc usroverlay >/dev/null
echo "temp" > /usr/share/arch-bootc-overlay-test'

# ---------------------------------------------------------------------------
log "Building and publishing v2"
build_dev v2

log "Running bootc upgrade (v1 -> v2)"
ssh_vm 'bootc upgrade'
staged="$(get_status_json | python3 -c 'import sys,json; d=json.load(sys.stdin)["status"]; print(d["staged"]["image"]["imageDigest"] if d.get("staged") else "")')"
[ -n "$staged" ] || fail "no staged deployment after bootc upgrade"
echo "staged digest: ${staged}"

reboot_vm
check_healthy
check "v2 version file" "v2" "$(ssh_vm 'cat /usr/share/arch-bootc-test-version')"
check "v2 updated default etc" "default from v2" "$(ssh_vm 'cat /etc/arch-bootc-test-pkg.conf')"
check "local etc modification preserved" "modified locally" "$(ssh_vm 'cat /etc/arch-bootc-test-local.conf')"
check "local-only etc file preserved" "local-only" "$(ssh_vm 'cat /etc/arch-bootc-test-local-only.conf')"
check "var state preserved" "persisted" "$(ssh_vm 'cat /var/lib/arch-bootc-test/state')"
check "usroverlay discarded" "absent" "$(ssh_vm 'test -e /usr/share/arch-bootc-overlay-test && echo present || echo absent')"
v2_digest="$(get_booted_digest)"
check "booted v2 digest" "$staged" "$v2_digest"
check "rollback is v1" "$v1_digest" "$(get_rollback_digest)"

# ---------------------------------------------------------------------------
log "Running bootc rollback (v2 -> v1)"
ssh_vm 'bootc rollback'
reboot_vm
check_healthy
check "rolled back to v1 digest" "$v1_digest" "$(get_booted_digest)"
check "v1 version file after rollback" "v1" "$(ssh_vm 'cat /usr/share/arch-bootc-test-version')"
check "v1 default etc after rollback" "default from v1" "$(ssh_vm 'cat /etc/arch-bootc-test-pkg.conf')"
check "local etc modification survived rollback" "modified locally" "$(ssh_vm 'cat /etc/arch-bootc-test-local.conf')"
check "var state survived rollback" "persisted" "$(ssh_vm 'cat /var/lib/arch-bootc-test/state')"

log "All upgrade/rollback checks passed"
