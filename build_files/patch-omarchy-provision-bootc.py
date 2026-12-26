#!/usr/bin/env python3
"""Patch upstream omarchy-provision-hardware for bootc images.

The first-boot hardware queue ends by regenerating the boot images
(limine-mkinitcpio or mkinitcpio -P on systemd-boot machines) whenever a
deferred step touched the initramfs inputs (e.g. fix-fkeys.sh writes
/etc/modprobe.d/omarchy-toprow.conf). A bootc image cannot do that: /usr is
read-only at runtime, the boot images belong to the image, and the base ships
a dracut initramfs with no mkinitcpio presets and no Limine ESP. Without this
patch the service fails on every boot ("Initramfs rebuild failed" /
"FAT32 EFI system partition not found"), leaving systemd degraded.

The deferred hardware steps themselves still run and persist under /etc; only
the local boot-image rebuild is skipped (rebuild the image with bootc instead).
The anchor block is matched literally and the build fails loud if upstream
changes it.
"""
import sys

path = "/usr/bin/omarchy-provision-hardware"
old = '''if [[ -e $omarchy_image_boot_rebuild || $(initramfs_inputs) != "$(<"$omarchy_image_initramfs_baseline")" ]]; then
  echo "Rebuilding the initramfs for the deferred hardware setup"
  if [[ $(omarchy-boot-backend) == none ]]; then
    mkinitcpio -P </dev/null >>"$OMARCHY_INSTALL_LOG_FILE" 2>&1
  else
    omarchy-boot-rebuild </dev/null >>"$OMARCHY_INSTALL_LOG_FILE" 2>&1
  fi || fail "Initramfs rebuild failed (see $OMARCHY_INSTALL_LOG_FILE); the next run retries it"
  # The new image must be on disk before the queue that owes it is cleared.
  sync || fail "could not flush the rebuilt initramfs to disk"
fi'''
new = '''if [[ -e $omarchy_image_boot_rebuild || $(initramfs_inputs) != "$(<"$omarchy_image_initramfs_baseline")" ]]; then
  # bootc: boot images are owned by the image and /usr is read-only at
  # runtime, so local limine/systemd-boot rebuilds cannot work here.
  echo "bootc: skipping local initramfs rebuild (bootc image owns boot images)"
fi'''

text = open(path, encoding="utf-8").read()
if new in text:
    print(f"{path}: already patched")
    sys.exit(0)
if text.count(old) != 1:
    sys.exit(f"ERROR: anchor block not found exactly once in {path}")
open(path, "w", encoding="utf-8").write(text.replace(old, new, 1))
print(f"{path}: patched to skip the local initramfs rebuild under bootc")
