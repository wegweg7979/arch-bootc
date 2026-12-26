#!/usr/bin/env bash
# Build a generic initramfs for the single kernel in the image.
#
# 51bootc comes from the bootc install (make install puts it in
# /usr/lib/dracut/modules.d/51bootc) and is enabled by 10-arch-bootc.conf.
set -euo pipefail

kver="$(basename "$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n1)")"
test -n "${kver}"
test -f "/usr/lib/modules/${kver}/vmlinuz"

dracut --force --kver "${kver}" "/usr/lib/modules/${kver}/initramfs.img"
ls -lh "/usr/lib/modules/${kver}/initramfs.img"
