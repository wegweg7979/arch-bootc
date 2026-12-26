#!/usr/bin/env bash
#
# End-to-end sealed + Secure Boot test:
#   build a signed UKI image from a test overlay, install it to disk with bcvk,
#   enroll our own PK/KEK/db into a copy of OVMF_VARS, boot with OVMF secure
#   boot + SMM and verify the image booted as a sealed UKI.
#
# Requirements: podman, bcvk, qemu-system-x86_64 (KVM), OVMF, openssl, ssh,
#               virt-fw-vars (from python package `virt-firmware`).
# The base image (localhost/arch-bootc:latest) must already be built.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
TMP="$ROOT/test/tmp"
KEYS="$ROOT/test/.keys"
SECRETS="$ROOT/secrets"
mkdir -p "$TMP" "$KEYS" "$SECRETS"

BASE_IMAGE="${BASE_IMAGE:-localhost/arch-bootc:latest}"
BOOT_IMAGE="${BOOT_IMAGE:-localhost/arch-bootc-dev-sealed:test}"
VM_PORT="${VM_PORT:-2226}"
DISK_SIZE="${DISK_SIZE:-12G}"
DISK="$TMP/sealed-test.qcow2"
PIDFILE="$TMP/sealed-test.pid"

OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/ovmf/OVMF_CODE.secboot.fd}"
OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-/usr/share/edk2/ovmf/OVMF_VARS.fd}"
VIRT_FW_VARS="${VIRT_FW_VARS:-virt-fw-vars}"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

cleanup() {
    if [ -f "$PIDFILE" ]; then
        kill "$(cat "$PIDFILE")" 2>/dev/null || true
        rm -f "$PIDFILE"
    fi
}
trap cleanup EXIT

for tool in podman bcvk qemu-system-x86_64 openssl ssh ssh-keygen "$VIRT_FW_VARS"; do
    command -v "$tool" >/dev/null || fail "missing required tool: $tool"
done
[ -f "$OVMF_CODE" ] || fail "missing $OVMF_CODE"
[ -f "$OVMF_VARS_TEMPLATE" ] || fail "missing $OVMF_VARS_TEMPLATE"

if [ ! -f "$KEYS/id_ed25519" ]; then
    log "Generating test SSH key"
    ssh-keygen -t ed25519 -N '' -C arch-bootc-test -f "$KEYS/id_ed25519" >/dev/null
fi

log "Generating test Secure Boot keys (if missing)"
if [ ! -f "$SECRETS/db.key" ]; then
    openssl req -newkey rsa:4096 -nodes -keyout "$SECRETS/db.key" -new -x509 \
        -sha256 -days 3650 -subj '/CN=Arch bootc test db/' -out "$SECRETS/db.crt" 2>/dev/null
fi
if [ ! -f "$SECRETS/PK.crt" ]; then
    openssl req -newkey rsa:4096 -nodes -keyout "$SECRETS/PK.key" -new -x509 \
        -sha256 -days 3650 -subj '/CN=Arch bootc test PK/' -out "$SECRETS/PK.crt" 2>/dev/null
fi
if [ ! -f "$SECRETS/KEK.crt" ]; then
    openssl req -newkey rsa:4096 -nodes -keyout "$SECRETS/KEK.key" -new -x509 \
        -sha256 -days 3650 -subj '/CN=Arch bootc test KEK/' -out "$SECRETS/KEK.crt" 2>/dev/null
fi
[ -f "$SECRETS/GUID.txt" ] || uuidgen > "$SECRETS/GUID.txt"
GUID="$(cat "$SECRETS/GUID.txt")"

log "Building test overlay and sealed image"
podman build -f test/Containerfile.dev \
    --build-arg "BASE=${BASE_IMAGE}" --build-arg TEST_VERSION=sealedtest \
    -t localhost/arch-bootc-dev:sealedtest . >/dev/null
podman build -f Containerfile.sealed \
    --build-arg "BASE=localhost/arch-bootc-dev:sealedtest" \
    -t "$BOOT_IMAGE" . >"$TMP/sealed-test-build.log" 2>&1 \
    || { tail -30 "$TMP/sealed-test-build.log"; fail "sealed image build failed"; }

log "Installing sealed image to disk"
rm -f "$DISK"
bcvk to-disk --format qcow2 --disk-size "$DISK_SIZE" "$BOOT_IMAGE" "$DISK" \
    >"$TMP/sealed-test-to-disk.log" 2>&1 \
    || { tail -30 "$TMP/sealed-test-to-disk.log"; fail "bcvk to-disk failed"; }

log "Enrolling PK/KEK/db into OVMF vars"
VARS="$TMP/sealed-test-vars.fd"
rm -f "$VARS"
"$VIRT_FW_VARS" --input "$OVMF_VARS_TEMPLATE" --output "$VARS" --secure-boot \
    --set-pk "$GUID" "$SECRETS/PK.crt" \
    --add-kek "$GUID" "$SECRETS/KEK.crt" \
    --add-db "$GUID" "$SECRETS/db.crt" >"$TMP/sealed-test-vars.log" 2>&1 \
    || { cat "$TMP/sealed-test-vars.log"; fail "virt-fw-vars failed"; }

log "Booting sealed image with OVMF Secure Boot enabled"
rm -f "$TMP/sealed-test.log" "$PIDFILE"
qemu-system-x86_64 \
    -machine q35,smm=on,accel=kvm -cpu host -m 2048 -smp 2 \
    -global driver=cfi.pflash01,property=secure,value=on \
    -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}" \
    -drive "if=pflash,format=raw,file=${VARS}" \
    -drive "file=${DISK},if=virtio,format=qcow2" \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${VM_PORT}-:22" \
    -device virtio-net-pci,netdev=n0 \
    -display none -serial "file:$TMP/sealed-test.log" \
    -pidfile "$PIDFILE" -daemonize

ssh_vm() {
    ssh -i "$KEYS/id_ed25519" -p "$VM_PORT" \
        -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=3 root@127.0.0.1 "$@"
}

for _ in $(seq 1 90); do
    if ssh_vm true 2>/dev/null; then break; fi
    sleep 1
done
ssh_vm true 2>/dev/null || { strings "$TMP/sealed-test.log" | tail -30; fail "VM did not boot"; }
ssh_vm 'systemctl is-system-running --wait' >/dev/null || true

secure="$(ssh_vm 'bootctl status' | sed -n 's/.*Secure Boot: //p' | head -n1)"
case "$secure" in
    *enabled*) echo "OK: Secure Boot: $secure" ;;
    *) fail "Secure Boot not enabled: $secure" ;;
esac

boot_type="$(ssh_vm 'bootc status --format json' | python3 -c 'import sys,json; print(json.load(sys.stdin)["status"]["booted"]["composefs"]["bootType"])')"
[ "$boot_type" = "Uki" ] || fail "expected bootType Uki, got $boot_type"
echo "OK: bootType = $boot_type"

state="$(ssh_vm 'systemctl is-system-running' || true)"
[ "$state" = "running" ] || fail "system state is $state"
failed="$(ssh_vm 'systemctl --failed --no-legend --no-pager' || true)"
[ -z "$failed" ] || fail "failed units: $failed"
echo "OK: system running with 0 failed units"

raw_check="$(ssh_vm 'ls /usr/lib/modules/*/ | grep -E "^(vmlinuz|initramfs\.img)$" || true')"
[ -z "$raw_check" ] || fail "raw kernel/initramfs still present: $raw_check"
echo "OK: kernel/initramfs are only inside the signed UKI"

ssh_vm 'touch /etc/arch-bootc-sealed-rw-test' || fail "/etc is not writable"
echo "OK: /etc writable"

log "Sealed + Secure Boot test passed"
