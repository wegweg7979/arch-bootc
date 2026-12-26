# Arch Linux bootc base image

base_image := "localhost/arch-bootc:latest"
sealed_image := "localhost/arch-bootc-sealed:latest"
bootc_version := "v1.17.5"
disk_size := "12G"

default: build

# Build the base image (composefs-native, bootc built from source).
[group('build')]
build:
    podman build \
        --build-arg BOOTC_VERSION={{bootc_version}} \
        -t {{base_image}} .

# Build the sealed (signed UKI + signed systemd-boot) image.
# Requires secrets/db.key and secrets/db.crt (Secure Boot db key + cert).
[group('build')]
build-sealed: build
    #!/usr/bin/env bash
    set -euo pipefail
    if [ ! -f secrets/db.key ] || [ ! -f secrets/db.crt ]; then
        echo "error: provide secrets/db.key and secrets/db.crt (Secure Boot db key/cert)" >&2
        exit 1
    fi
    podman build --build-arg BASE={{base_image}} -f Containerfile.sealed -t {{sealed_image}} .

# Print the image size.
[group('build')]
inspect:
    podman image inspect {{base_image}} --format '{{.Size}} bytes'

# Run bootc's static image lints (expected: only the chcon warning).
[group('check')]
lint:
    podman run --rm {{base_image}} bootc container lint --no-truncate

# Boot the image ephemerally under QEMU (rootless, via bcvk) and check systemd.
[group('check')]
test-boot: build
    bcvk ephemeral test-basic {{base_image}}

# End-to-end test: install to disk, boot, upgrade, verify, rollback, verify.
# Needs podman registry image + qemu/KVM + OVMF. Takes a few minutes.
[group('check')]
test-upgrade: build
    ./test/upgrade-test.sh

# End-to-end sealed + Secure Boot test using test keys and OVMF.
# Needs virt-fw-vars (python `virt-firmware`), openssl, qemu/KVM, OVMF.
[group('check')]
test-sealed: build
    ./test/sealed-test.sh

# Install the base image to a qcow2 disk (kept for manual boot/testing).
[group('disk')]
disk:
    mkdir -p test/tmp
    bcvk to-disk --format qcow2 --disk-size {{disk_size}} {{base_image}} test/tmp/arch-bootc.qcow2

# Remove generated test artifacts (does NOT touch secrets/).
[group('clean')]
clean:
    rm -rf test/tmp test/.keys
