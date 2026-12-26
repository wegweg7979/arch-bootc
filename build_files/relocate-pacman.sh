#!/usr/bin/env bash
# Relocate pacman's mutable-looking state into /usr/lib/sysimage so that the
# package database always matches the immutable image being booted.
set -euo pipefail

install -d /usr/lib/sysimage/lib /usr/lib/sysimage/cache /usr/lib/sysimage/log

if [ -d /var/lib/pacman ]; then
    rm -rf /usr/lib/sysimage/lib/pacman
    mv /var/lib/pacman /usr/lib/sysimage/lib/pacman
fi

if [ -d /var/cache/pacman ]; then
    rm -rf /usr/lib/sysimage/cache/pacman
    mv /var/cache/pacman /usr/lib/sysimage/cache/pacman
fi

if [ -e /var/log/pacman.log ]; then
    mv /var/log/pacman.log /usr/lib/sysimage/log/pacman.log
fi

sed -i \
    -e 's|^#\?DBPath.*|DBPath = /usr/lib/sysimage/lib/pacman/|' \
    -e 's|^#\?CacheDir.*|CacheDir = /usr/lib/sysimage/cache/pacman/pkg/|' \
    -e 's|^#\?LogFile.*|LogFile = /usr/lib/sysimage/log/pacman.log|' \
    -e '/^DownloadUser/d' \
    /etc/pacman.conf

grep -E '^(DBPath|CacheDir|LogFile)' /etc/pacman.conf
