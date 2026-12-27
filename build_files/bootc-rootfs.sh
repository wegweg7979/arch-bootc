#!/usr/bin/env bash
# Turn an ordinary Arch rootfs into a bootc/composefs-native rootfs.
#
# After this script:
#   /usr   immutable OS content (including pacman's DB in /usr/lib/sysimage)
#   /var   machine-local persistent state, empty in the image, created by tmpfiles
#   /etc   machine-local persistent configuration (bind-mounted from state)
#   /home, /root, /srv, /opt, /mnt -> symlinks into /var
#   /boot  empty (bootc fills it on install/upgrade)
#   /usr/local stays a real directory (bootc guidance for derivable base images)
set -euo pipefail

# shellcheck disable=SC2114 # intentional: converting a rootfs into bootc layout
rm -rf /boot /home /root /srv /opt /mnt /var \
       /usr/lib/sysimage/log /usr/lib/sysimage/cache/pacman/pkg

mkdir -p /sysroot /boot /var /usr/lib/tmpfiles.d /usr/lib/composefs

ln -sT var/roothome /root
ln -sT var/srv /srv
ln -sT var/opt /opt
ln -sT var/mnt /mnt
ln -sT var/home /home

cat > /usr/lib/tmpfiles.d/bootc-base-dirs.conf <<'EOF'
d /var/opt 0755 root root -
d /var/home 0755 root root -
d /var/srv 0755 root root -
d /var/mnt 0755 root root -
d /var/roothome 0700 root root -
d /run/media 0755 root root -
EOF

# Presence of this file selects the composefs-native backend.
# Actual defaults are in configs/composefs/setup-root-conf.toml.
test -f /usr/lib/composefs/setup-root-conf.toml
