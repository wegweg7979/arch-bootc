#!/usr/bin/env python3
"""Patch upstream Omarchy bins + migrations for the arch-ostree bootc image.

One build-time pass, literal anchors, fail-loud (anchor not found exactly
once -> exit nonzero), idempotent (already-patched -> exit 0). Same
contract as patch-omarchy-provision-bootc.py.

What it does:

1. Prepends the arch-ostree dispatcher to omarchy-update,
   omarchy-update-available, omarchy-pkg-add, omarchy-pkg-drop,
   omarchy-pkg-present, omarchy-pkg-missing, omarchy-pkg-add-curated
   (dispatches to arch-ostree/pkg.py add) and omarchy-pkg-aur-add
   (likewise), plus omarchy-pkg-install, omarchy-pkg-remove and
   omarchy-pkg-aur-install (which dispatch to arch-ostree/pkg-tui-refuse:
   the fuzz TUIs run pacman/yay transactions that cannot run against the
   read-only /usr, so they refuse on an immutable host). The mutable
   bodies below the dispatcher are untouched. On an arch-ostree host the
   immutable siblings under arch-ostree/ (shipped from
   configs/arch-ostree/) run instead; everywhere else the dispatchers
   are no-ops.

2. Adds an early return inside omarchy-migrate's
   wait_for_pacman_transaction on arch-ostree (image package transactions
   are builds, not pacman locks). The OMARCHY_UPDATE_LOGGED sudo block
   below it is deliberately left alone (harmless: it only fires under the
   mutable update flow, which never runs on an immutable host).

3. Gates migrations whose substance cannot run on an immutable bootc host
   (direct pacman -S/-R/-U transactions, kernel swaps, snapper/limine/
   mkinitcpio boot-image rebuilds, the AUR brave swap, tensaku/owe-lockfeed
   adds that are deliberately not baked, migrations that would drop a
   baked package). Each gated file gets the sourced-safe early exit plus
   a one-line why comment:
       [[ "${OMARCHY_DISTRO:-$(omarchy-distro 2>/dev/null || echo arch)}" == arch-ostree ]] && { return 0 2>/dev/null || exit 0; }

4. Gates deferred hardware leaves whose substance cannot run on an
   immutable host (see GATED_HARDWARE below; e.g. install/hardware/razer.sh
   runs a raw pacman -S against the read-only /usr). Same gate comment,
   GATE_LINE and shebang-aware insertion as the migration gating.

5. Verifies the migrations it left alone: any remaining executed
   pacman-transaction / boot-rebuild / snapper line must be in the
   REVIEWED_SAFE table below (read individually; guard exits 0 or the
   command is unreachable on this image). An unreviewed hit fails the
   build instead of silently shipping a wedging migration.

Exit-75 audit (61 files at authoring time): waits on shipped files
(mise tools file, settings drop-ins/units) were probed present in the
published image, and hardware waits (hw helpers, lspci, sysfs predicates)
exit 0 before the wait on mismatch — those files are left ungated. The
one unconditional-by-design wait gated here is 1795943076 (sudo -n
keyring verification): on an immutable host there is no runtime pacman
keyring work to wait for, and its deferral would block every later
migration on every standalone `omarchy-migrate` run.

Seams for scratch falsification (defaults are the in-image paths):
  ARCHBOOTC_PATCH_BIN_DIR         dir holding omarchy-update etc.
  ARCHBOOTC_PATCH_MIGRATIONS_DIR  dir holding the migration .sh files
  ARCHBOOTC_PATCH_OMARCHY_DIR     Omarchy share dir (holds install/ etc.)
"""

import os
import re
import sys

BIN_DIR = os.environ.get("ARCHBOOTC_PATCH_BIN_DIR", "/usr/bin")
MIGRATIONS_DIR = os.environ.get(
    "ARCHBOOTC_PATCH_MIGRATIONS_DIR", "/usr/share/omarchy/migrations"
)
OMARCHY_DIR = os.environ.get("ARCHBOOTC_PATCH_OMARCHY_DIR", "/usr/share/omarchy")

GATE_MARKER = "arch-bootc: gated on arch-ostree"
GATE_LINE = (
    '[[ "${OMARCHY_DISTRO:-$(omarchy-distro 2>/dev/null || echo arch)}"'
    " == arch-ostree ]] && { return 0 2>/dev/null || exit 0; }"
)

# filename -> one-line reason (printed in the inserted comment).
GATED_MIGRATIONS = {
    # --- decisions from the boss spec (B/C) ---
    "1784510887.sh": "AUR brave-origin swap; no AUR on an immutable image (brave-origin stable ships baked)",
    "1791077437.sh": "kernel swap to linux-omarchy-n1x + limine/mkinitcpio conf writes; kernels are image-owned",
    "1796300946.sh": "linux-omarchy-xpadneo/xpadneo add is the whole substance; kernel-coupled package not baked",
    "1794844505.sh": "systemd-stub-omarchy add + limine-mkinitcpio rebuild; boot images are image-owned",
    "1781286586.sh": "tensaku add + satty drop; keep satty, tensaku deliberately not baked (omedora precedent)",
    "1789764927.sh": "owe-lockfeed add; lockfeed plugin not built/baked (omedora skip-mapped owe)",
    "1791345484.sh": "drops baked dua-cli (and disktree-bin is already baked); package-set changes are image decisions",
    "1794774234.sh": "drops baked mpv-mpris (and omaview is already baked); package-set changes are image decisions",
    # --- direct pacman -S/-R/-U transactions (read individually) ---
    "1784672586.sh": "direct `sudo pacman -S quickshell-git` swap cannot run on read-only /usr",
    "1785351479.sh": "direct `pacman -Rns` kvantum removal; removals are image decisions",
    "1786952219.sh": "direct `pacman -S mise-bin` swap; mise-bin is already baked, swap is done",
    "1787399318.sh": "direct `pacman -S quickshell` swap-back; package swaps are image builds",
    "1788009111.sh": "cups-browsed removal via pacman/pkg-drop; removals are image decisions",
    "1791554699.sh": "direct `pacman -S omarchy-power-profiles-daemon` swap; already baked",
    "1792274968.sh": "direct `pacman -S pipewire-jack` swap (aarch64-only migration)",
    "1793685083.sh": "direct `pacman -S linux-omarchy-nvidia-open` kernel-module swap; kernels are image-owned",
    "1794330979.sh": "direct `pacman -Rn` Nautilus removal + -Sw download; file-manager swap is an image decision",
    "1794397144.sh": "direct `pacman -Rn yaru-icon-theme` removal; icon-theme removal is an image decision",
    "1794859637.sh": "direct `pacman -S` T2 reinstall + pacman.conf repo rewrite; /etc config is image-owned here",
    "1791403252.sh": "repo-priority reorder already matches the image's /etc/pacman.conf and its trailing omarchy-update-system-pkgs runs pacman -Syu (image updates are bootc)",
    "1795792977.sh": "sources install/hardware/razer.sh, which pacman-installs kernel modules at runtime",
    "1795818722.sh": "direct `pacman -S linux-omarchy-v4l2loopback` kernel-module swap; kernels are image-owned",
    "1796165559.sh": "direct `pacman -S linux-omarchy-nvidia-580xx` + boot rebuild; kernels are image-owned",
    "1796232342.sh": "direct `pacman -S linux-omarchy-ipu7` kernel-module swap; kernels are image-owned",
    "1796247972.sh": "direct `pacman -S` NVIDIA prebuilt swap + boot rebuild; kernels are image-owned",
    "1796287624.sh": "direct `pacman -S linux-omarchy-xpadneo` kernel-module swap; kernels are image-owned",
    "1796291601.sh": "omarchy-update-pacman -S voxtype/picker swap (aarch64-apple-only migration)",
    # --- exit-75 unconditional wait (see docstring) ---
    "1795943076.sh": "waits on `sudo -n` to verify pacman keyrings; keyring work is build-time only on an immutable image and the wait would defer the whole queue",
    # --- snapper / limine / mkinitcpio / boot-rebuild substance ---
    "1781984677.sh": "snapper repair: runs snapper.sh to re-enable snapper-cleanup/limine-snapper-sync; snapper state is image-owned (sync service is disabled in this image)",
    "1784476564.sh": "edits mkinitcpio hooks conf and rebuilds the boot image (omarchy-boot-rebuild)",
    "1784809452.sh": "deletes snapper timeline snapshots; snapper cannot manage this image's rootfs",
    "1784917531.sh": "appends to limine defaults and runs limine-mkinitcpio; boot images are image-owned",
    "1785273276.sh": "runs limine-update to rebuild the boot image (T2)",
    "1785944594.sh": "edits limine conf and runs limine-mkinitcpio (T2)",
    "1786482992.sh": "runs limine-mkinitcpio when the booted cmdline lacks limine defaults params",
    "1786605598.sh": "runs limine-mkinitcpio to rebuild the initramfs without nouveau firmware",
    "1789325478.sh": "installs linux-omarchy and runs limine-mkinitcpio; kernels/boot entries are image-owned",
    "1790517230.sh": "writes limine conf and runs limine-mkinitcpio (DGX Spark)",
    "1790917773.sh": "edits limine console conf and runs limine-mkinitcpio (N1x)",
    "1790950659.sh": "writes limine/mkinitcpio confs and runs limine-mkinitcpio (N1x)",
    "1790953795.sh": "writes limine drop-in and runs limine-mkinitcpio (ProArt P14)",
    "1790984400.sh": "writes limine drop-in and runs limine-mkinitcpio (N1x GPU memory)",
    "1790984600.sh": "writes limine drop-in and runs limine-mkinitcpio (N1x USB4)",
    "1790984700.sh": "writes limine drop-in and runs limine-mkinitcpio (N1x GPU memory)",
    "1791408113.sh": "writes modprobe conf and runs limine-mkinitcpio (ProArt P14 fkeys)",
    "1791581004.sh": "runs limine-mkinitcpio to rebuild the boot image with the console param",
    "1791621765.sh": "runs omarchy-boot-rebuild / mkinitcpio -P for the vconsole hooks fix",
    "1791784278.sh": "writes limine drop-in and runs limine-mkinitcpio (N1x)",
    "1791898365.sh": "edits the limine menu on the ESP via sudo; this image has no limine ESP",
    "1793143637.sh": "writes boot drop-ins and runs omarchy-boot-rebuild (N1x USB4)",
    "1793364921.sh": "sources qualcomm/asus boot setup and runs limine-mkinitcpio (Zenbook A16)",
    "1793464570.sh": "rebuilds the boot image with limine-mkinitcpio (T2)",
    "1793545066.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1793620666.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1793650506.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1793663784.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1793854933.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1793989240.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794228778.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794380120.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794416700.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794481999.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794526429.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794593943.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794594909.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794673542.sh": "writes limine boot-order conf and runs limine-mkinitcpio (N1x)",
    "1794695964.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794718518.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794765111.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794767451.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1794778430.sh": "writes limine drop-in and runs limine-mkinitcpio (Galaxy Book4 Edge)",
    "1794784953.sh": "sources lenovo boot setup and runs limine-mkinitcpio",
    "1794855305.sh": "runs omarchy-apply-gpu-memory + omarchy-boot-rebuild (AMD GPU memory cap)",
    "1794909082.sh": "writes limine drop-in and runs limine-mkinitcpio (Galaxy Book4 Edge)",
    "1794929085.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1795011237.sh": "rebuilds the boot image with limine-mkinitcpio",
    "1795081508.sh": "runs limine-mkinitcpio (GB10)",
    "1795274792.sh": "sources qualcomm display setup and runs omarchy-boot-rebuild",
    "1795285870.sh": "sources hp display fix and runs omarchy-boot-rebuild (ZBook Ultra G3a)",
    "1795348551.sh": "sources hp display fix and runs omarchy-boot-rebuild (ZBook Ultra G3a)",
    "1795354093.sh": "runs omarchy-apply-gpu-memory + omarchy-boot-rebuild (Intel GPU memory cap)",
    "1795725833.sh": "sources asus boot fix and runs omarchy-boot-rebuild (Zenbook A16 PSR)",
    "1795789868.sh": "sources anduril boot fix and runs omarchy-boot-rebuild (BlueChip PSR)",
    "1795809357.sh": "sources microsoft boot fix and runs omarchy-boot-rebuild (Surface Pro 11 PSR)",
    "1795834060.sh": "runs omarchy-update-boot-splash to rebuild the boot splash into the initramfs",
    "1795986613.sh": "sources apple gpu-order fix and runs omarchy-boot-rebuild (MacBookPro16,1)",
    "1796207640.sh": "runs omarchy-update-boot-splash to rebuild the boot splash into the initramfs",
    "1796559010.sh": "unsets the gpu-memory cmdline and runs omarchy-boot-rebuild",
    "1796567651.sh": "sources hp boot fix and runs omarchy-boot-rebuild (OmniBook 3)",
    "1796583325.sh": "pins the LCD device tree and runs omarchy-boot-rebuild (Vivobook S14)",
    "1796950673.sh": "sets a boot cmdline drop-in and runs omarchy-boot-rebuild (Zenbook 14 CX)",
    "1797807424.sh": "sources asus boot fix and runs omarchy-boot-rebuild (Zenbook A14 PSR)",
}

# Deferred hardware leaves (relative to OMARCHY_DIR) gated the same way.
GATED_HARDWARE = {"install/hardware/razer.sh": "raw `pacman -S linux-omarchy-openrazer openrazer-driver` cannot run against the read-only /usr; use omarchy-pkg-add in the image build"}

# Files the verification scan may still find executed pacman-transaction /
# boot-rebuild / snapper lines in, each read individually at authoring
# time. Values are the reason the hit is safe on this image.
REVIEWED_SAFE = {
    "1782049344.sh": "limine-snapper-notify autostart removal is user-level state only; no rebuild runs",
    "1789928586.sh": "pacman -D guarded by aarch64 + limine-conf existence; exits 0 on this x86 image",
    "1791152480.sh": "limine-entry-tool --remove-uki guarded by rescue-hook file absence and `|| true`",
    "1791769486.sh": "limine-mkinitcpio step guarded by absent drop-in/pending/default-limine files; usbguard branch guarded by omarchy-pkg-present (usbguard not baked)",
    "1792965062.sh": "hibernation resume setup guarded by resume.conf + omarchy_resume.conf absence; exits 0 before any rebuild",
    "1794060269.sh": "mkinitcpio token is inside a grep guard; qualcomm predicate exits 0 first; writes hook conf only, no rebuild",
    "1794401477.sh": "pacman -D --asexplicit guarded by `pacman -Qqd`; ghostscript is explicit in the image (probed), so it never fires",
    "1794472964.sh": "pacman -D --asexplicit guarded by `pacman -Qqd`; papers/xdg-user-dirs are explicit in the image (probed), so it never fires",
    "1794674229.sh": "n1x predicate exits 0 on x86; writes an mkinitcpio conf drop-in only (no rebuild in this migration)",
    "1795797352.sh": "pacman -Rs is a --print query only; the pkg-drop is guarded by omarchy-pkg-present (absent dotnet-runtime-9.0 in image)",
    "1796067194.sh": "omarchy-boot-rebuild unreachable: needs_rebuild requires the absent 1795944906-boot marker or cpuidle.governor=teo in /proc/cmdline (verified: migration exits 0 in the published image; defaults conf also lacks teo, so the exit-75 branch is unreachable too)",
    "1796274360.sh": "mkinitcpio token is inside a grep guard on a qualcomm conf file only",
    "1796346000.sh": "limine tokens are unit names in a disable loop behind the aarch64-apple predicate; exits 0 on x86",
    "1797109732.sh": "guarded by omarchy_resume.conf absence (exits 0); hibernate-swap unit ships in the image (probed)",
    # `pacman -Si` queries behind hardware predicates that exit 0 on
    # mismatch (boss audit C2: verified by reading; the exit-75 waits
    # behind them are unreachable on non-matching hardware).
    "1792977340.sh": "`pacman -Si asus-proart-p16-audio` query + exit-75 wait sit behind omarchy-hw-aarch64-n1x/H7607BA predicates that exit 0 first on this x86 image",
    "1795604021.sh": "`pacman -Si dell-xps-touchpad-haptics` query + exit-75 wait sit behind omarchy-hw-dell-xps-haptic-touchpad, which exits 0 first on mismatch",
    "1795860829.sh": "`pacman -Si asus-zenbook-14-ux3480qa-audio` queries + exit-75 waits sit behind omarchy-hw-aarch64-qualcomm/UX3480QA predicates that exit 0 first",
    "1796092766.sh": "`pacman -Si asus-zenbook-a14-ux3407na-support` query + exit-75 wait sit behind omarchy-hw-aarch64-qualcomm/device-tree predicates that exit 0 first",
    "1796257650.sh": "`pacman -Si hp-omnibook-ultra-14-support` query + exit-75 waits sit behind omarchy-hw-aarch64-qualcomm/device-tree predicates that exit 0 first",
}

# Dispatcher insertions: filename -> (anchor_old, anchor_new).
# The sibling path is built from the invoked script's own directory, so
# both entry points resolve it: /usr/share/omarchy/bin/arch-ostree/ (real
# files) and /usr/bin/arch-ostree/ (symlink to the same dir; /usr/sbin is a
# symlink to /usr/bin on this image, probed).
DISPATCH_HEADER = (
    "# arch-bootc: on an arch-ostree (immutable bootc) host the immutable\n"
    "# sibling below runs instead of the mutable body; elsewhere unchanged.\n"
)


def dispatcher(exec_target: str) -> str:
    # exec_target is everything after `exec ` up to the closing `;;`, e.g.
    # '"$(dirname -- "${BASH_SOURCE[0]}")/arch-ostree/pkg.py" add "$@"'
    return (
        DISPATCH_HEADER
        + 'case "${OMARCHY_DISTRO:-$(omarchy-distro 2>/dev/null || echo arch)}" in\n'
        + f"  arch-ostree) exec {exec_target} ;;\n"
        + "esac\n"
    )


def sibling(*tail: str) -> str:
    quoted = '"$(dirname -- "${BASH_SOURCE[0]}")/arch-ostree/' + tail[0] + '"'
    rest = " ".join(tail[1:])
    return f"{quoted} {rest} \"$@\"" if rest else f"{quoted} \"$@\""


DISPATCHERS = {
    "omarchy-update": (
        "# omarchy:requires-sudo=true\n\nset -e\n",
        "# omarchy:requires-sudo=true\n\n" + dispatcher(sibling("update")) + "\nset -e\n",
    ),
    "omarchy-update-available": (
        "# omarchy:summary=Check whether Omarchy updates are available.\n\nset -euo pipefail\n",
        "# omarchy:summary=Check whether Omarchy updates are available.\n\n"
        + dispatcher(sibling("update-available"))
        + "\nset -euo pipefail\n",
    ),
    "omarchy-pkg-add": (
        '# omarchy:requires-sudo=true\n\nif [[ ${OMARCHY_PKG_DEFER:-} == "1"',
        '# omarchy:requires-sudo=true\n\n'
        + dispatcher(sibling("pkg.py", "add"))
        + '\nif [[ ${OMARCHY_PKG_DEFER:-} == "1"',
    ),
    "omarchy-pkg-drop": (
        "# omarchy:requires-sudo=true\n\ninstalled=()\n",
        "# omarchy:requires-sudo=true\n\n" + dispatcher(sibling("pkg.py", "drop")) + "\ninstalled=()\n",
    ),
    "omarchy-pkg-present": (
        '# omarchy:args=<packages...>\n\nfor pkg in "$@"; do\n',
        '# omarchy:args=<packages...>\n\n'
        + dispatcher(sibling("pkg.py", "present"))
        + '\nfor pkg in "$@"; do\n',
    ),
    "omarchy-pkg-missing": (
        '# omarchy:args=<packages...>\n\nfor pkg in "$@"; do\n',
        '# omarchy:args=<packages...>\n\n'
        + dispatcher(sibling("pkg.py", "missing"))
        + '\nfor pkg in "$@"; do\n',
    ),
    "omarchy-pkg-add-curated": (
        "policy=/usr/share/polkit-1/actions/org.omarchy.pkg-add-curated.policy\n",
        dispatcher(sibling("pkg.py", "add")) + "\npolicy=/usr/share/polkit-1/actions/org.omarchy.pkg-add-curated.policy\n",
    ),
    "omarchy-pkg-aur-add": (
        '# omarchy:args=<packages...>\n\nif omarchy-pkg-missing "$@"; then\n',
        '# omarchy:args=<packages...>\n\n'
        + dispatcher(sibling("pkg.py", "add"))
        + '\nif omarchy-pkg-missing "$@"; then\n',
    ),
    "omarchy-pkg-install": (
        "# omarchy:requires-sudo=true\n\nfzf_args=(\n",
        "# omarchy:requires-sudo=true\n\n"
        + dispatcher(sibling("pkg-tui-refuse"))
        + "\nfzf_args=(\n",
    ),
    "omarchy-pkg-remove": (
        "# omarchy:requires-sudo=true\n\nfzf_args=(\n",
        "# omarchy:requires-sudo=true\n\n"
        + dispatcher(sibling("pkg-tui-refuse"))
        + "\nfzf_args=(\n",
    ),
    "omarchy-pkg-aur-install": (
        "# omarchy:requires-sudo=true\n\nfzf_args=(\n",
        "# omarchy:requires-sudo=true\n\n"
        + dispatcher(sibling("pkg-tui-refuse"))
        + "\nfzf_args=(\n",
    ),
    "omarchy-update-system-pkgs": (
        "# omarchy:requires-sudo=true\n\nset -e\n",
        "# omarchy:requires-sudo=true\n\n" + dispatcher(sibling("update")) + "\nset -e\n",
    ),
}

MIGRATE_OLD = """wait_for_pacman_transaction() {
  local lock_file=/var/lib/pacman/db.lck
"""
MIGRATE_NEW = """wait_for_pacman_transaction() {
  # arch-bootc: on an immutable host package transactions are image builds,
  # not pacman locks — never wait on /var/lib/pacman/db.lck.
  case "${OMARCHY_DISTRO:-$(omarchy-distro 2>/dev/null || echo arch)}" in
    arch-ostree) return 0 ;;
  esac

  local lock_file=/var/lib/pacman/db.lck
"""


def patch_file(path: str, old: str, new: str, what: str) -> None:
    text = open(path, encoding="utf-8").read()
    if new in text:
        print(f"{path}: already patched ({what})")
        return
    if text.count(old) != 1:
        sys.exit(f"ERROR: anchor block not found exactly once in {path} ({what})")
    open(path, "w", encoding="utf-8").write(text.replace(old, new, 1))
    print(f"{path}: patched ({what})")


# Executed-transaction patterns for the post-patch verification scan.
# Comment lines are skipped; `pacman -Rs --print` style queries are not
# transactions (no --print lines).
SCAN_PATTERNS = [
    re.compile(r"\bpacman\s+-[A-Za-z]*[SRUD][A-Za-z]*\b"),
    re.compile(r"\bomarchy-update-pacman\b"),
    re.compile(r"\bomarchy-update-system-pkgs\b"),
    re.compile(r"\b(?:limine-mkinitcpio|limine-update|omarchy-boot-rebuild|omarchy-update-boot-splash)\b"),
    re.compile(r"\bmkinitcpio\s+-P\b"),
    re.compile(r"\blimine-entry-tool\s+--"),
    re.compile(r"\bsnapper\s+-c\b"),
    re.compile(r"snapper\.sh"),
]


def scan_hit(line: str) -> bool:
    stripped = line.strip()
    if stripped.startswith("#"):
        return False
    if "--print" in line and re.search(r"\bpacman\s+-", line):
        return False
    return any(pat.search(line) for pat in SCAN_PATTERNS)


def main() -> int:
    # 1. Bin dispatchers + omarchy-migrate early return.
    for name, (old, new) in DISPATCHERS.items():
        patch_file(os.path.join(BIN_DIR, name), old, new, f"{name} arch-ostree dispatcher")
    patch_file(
        os.path.join(BIN_DIR, "omarchy-migrate"),
        MIGRATE_OLD,
        MIGRATE_NEW,
        "omarchy-migrate wait_for_pacman_transaction early return",
    )
    print(
        "omarchy-migrate: OMARCHY_UPDATE_LOGGED sudo block left unchanged "
        "(harmless; only fires under the mutable update flow)"
    )

    # 2. Gate migrations.
    if not os.path.isdir(MIGRATIONS_DIR):
        sys.exit(f"ERROR: migrations dir not found: {MIGRATIONS_DIR}")
    gated = 0
    for filename, reason in sorted(GATED_MIGRATIONS.items()):
        path = os.path.join(MIGRATIONS_DIR, filename)
        if not os.path.isfile(path):
            sys.exit(f"ERROR: gated migration missing: {path}")
        text = open(path, encoding="utf-8").read()
        if GATE_MARKER in text:
            print(f"{path}: already gated")
            continue
        if not text.strip():
            sys.exit(f"ERROR: gated migration is empty: {path}")
        gate = f"# {GATE_MARKER} — {reason}\n{GATE_LINE}\n"
        if text.startswith("#!"):
            first, _, rest = text.partition("\n")
            new_text = f"{first}\n{gate}{rest}"
        else:
            new_text = gate + text
        open(path, "w", encoding="utf-8").write(new_text)
        gated += 1
        print(f"{path}: gated — {reason}")
    print(f"gated {gated} migrations ({len(GATED_MIGRATIONS)} listed)")

    # 2b. Gate deferred hardware leaves.
    for relpath, reason in sorted(GATED_HARDWARE.items()):
        path = os.path.join(OMARCHY_DIR, relpath)
        if not os.path.isfile(path):
            sys.exit(f"ERROR: gated hardware leaf missing: {path}")
        text = open(path, encoding="utf-8").read()
        if GATE_MARKER in text:
            print(f"{path}: already gated")
            continue
        if not text.strip():
            sys.exit(f"ERROR: gated hardware leaf is empty: {path}")
        gate = f"# {GATE_MARKER} — {reason}\n{GATE_LINE}\n"
        if text.startswith("#!"):
            first, _, rest = text.partition("\n")
            new_text = f"{first}\n{gate}{rest}"
        else:
            new_text = gate + text
        open(path, "w", encoding="utf-8").write(new_text)
        print(f"{path}: gated — {reason}")

    # 3. Verification scan: no unreviewed executed transaction may remain
    #    in an ungated migration.
    unreviewed = []
    reviewed_hits = 0
    for entry in sorted(os.listdir(MIGRATIONS_DIR)):
        if not entry.endswith(".sh"):
            continue
        if entry in GATED_MIGRATIONS:
            continue
        path = os.path.join(MIGRATIONS_DIR, entry)
        text = open(path, encoding="utf-8").read()
        if any(scan_hit(line) for line in text.splitlines()):
            if entry in REVIEWED_SAFE:
                reviewed_hits += 1
                print(f"{path}: reviewed-safe, left ungated — {REVIEWED_SAFE[entry]}")
            else:
                unreviewed.append(path)
    if unreviewed:
        for path in unreviewed:
            print(f"ERROR: unreviewed executed pacman/boot transaction remains in {path}", file=sys.stderr)
        return 1
    print(f"verification scan clean ({reviewed_hits} reviewed-safe files with hits, all listed)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
