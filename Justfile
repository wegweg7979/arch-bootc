# Arch Linux bootc base image

base_image := "localhost/arch-bootc:latest"
sealed_image := "localhost/arch-bootc-sealed:latest"
bootc_version := "v1.17.5"
disk_size := "12G"

default: build

# Print the image name the GHCR publish workflow pushes.
[group('Utility')]
image_name:
    @echo arch-bootc-omarchy

# Check Justfile formatting (run by CI before any build).
[group('Utility')]
check:
    just --unstable --fmt --check -f Justfile

# Build the base image (composefs-native, bootc built from source).
[group('build')]
build:
    podman build \
        --build-arg BOOTC_VERSION={{ bootc_version }} \
        -t {{ base_image }} .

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
    podman build --build-arg BASE={{ base_image }} -f Containerfile.sealed -t {{ sealed_image }} .

# Print the image size.
[group('build')]
inspect:
    podman image inspect {{ base_image }} --format '{{{{.Size}}}} bytes'

# Run bootc's static image lints (expected: only the chcon warning).
[group('check')]
lint:
    podman run --rm {{ base_image }} bootc container lint --no-truncate

# Boot the image ephemerally under QEMU (rootless, via bcvk) and check systemd.
[group('check')]
test-boot: build
    bcvk ephemeral test-basic {{ base_image }}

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
# --composefs-backend: the image is dual-backend (ships prepare-root.conf
# for the Anaconda ostree path); bcvk self-installs would otherwise
# default to ostree. See README "Dual backend".
[group('disk')]
disk:
    mkdir -p test/tmp
    bcvk to-disk --composefs-backend --format qcow2 --disk-size {{ disk_size }} {{ base_image }} test/tmp/arch-bootc.qcow2

# Remove generated test artifacts (does NOT touch secrets/).
[group('clean')]
clean:
    rm -rf test/tmp test/.keys

# Desktop variant (Shape A) ---------------------------------------------------

desktop_image := "localhost/arch-bootc-desktop:latest"

# Build the desktop image (derived from the base image).
[group('build')]
build-desktop: build
    podman build --build-arg BASE={{ base_image }} -f Containerfile.desktop -t {{ desktop_image }} .

# Run bootc's static image lints on the desktop image.
[group('check')]
lint-desktop:
    podman run --rm {{ desktop_image }} bootc container lint --no-truncate

# Boot the desktop image ephemerally (bcvk) and assert Hyprland/greetd.
[group('check')]
test-desktop-boot: build-desktop
    ./test/desktop-test.sh

# Install the desktop image to a qcow2 disk (kept for manual boot/testing).
# --composefs-backend: see `disk` above (dual-backend image).
[group('disk')]
disk-desktop:
    mkdir -p test/tmp
    bcvk to-disk --composefs-backend --format qcow2 --disk-size {{ disk_size }} {{ desktop_image }} test/tmp/arch-bootc-desktop.qcow2

# Omarchy variant (full) -------------------------------------------------------

omarchy_image := "localhost/arch-bootc-omarchy:latest"

# Build the Omarchy image (derived from the base image; full 4.6.3 payload).
[group('build')]
build-omarchy: build
    podman build --build-arg BASE={{ base_image }} -f Containerfile.omarchy -t {{ omarchy_image }} .

# Run bootc's static image lints on the Omarchy image.
[group('check')]
lint-omarchy:
    podman run --rm {{ omarchy_image }} bootc container lint --no-truncate

# Boot the Omarchy image ephemerally (bcvk) and assert payload/greetd/queue.
[group('check')]
test-omarchy-boot: build-omarchy
    ./test/omarchy-test.sh

# Publish Omarchy image to GHCR ------------------------------------------------

omarchy_remote := "ghcr.io/wegweg7979/arch-bootc-omarchy:latest"

# Tag the Omarchy image as the GHCR ref and push it (base/desktop/sealed stay local-only).
[group('build')]
publish-omarchy:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! podman login --get-login ghcr.io >/dev/null 2>&1; then
        echo "error: not logged in to ghcr.io - run: just publish-omarchy-login" >&2
        exit 1
    fi
    podman tag {{ omarchy_image }} {{ omarchy_remote }}
    podman push {{ omarchy_remote }}
    echo "Pushed {{ omarchy_remote }}"

# Log in to GHCR (interactive; run it yourself in a terminal).
# Needs a classic PAT from github.com/settings/tokens with write:packages and read:packages.
[group('build')]
publish-omarchy-login:
    podman login ghcr.io
