#!/usr/bin/env python3
"""
Immutable (bootc) package helper for the Arch Omarchy image.

The mutable upstream helpers (bin/omarchy-pkg-add et al.) shell out to
pacman, which cannot persist into the read-only /usr of a baked bootc
image. On an immutable host the pacman set is fixed at image build time;
only Flatpak (per-user / /var/lib/flatpak) is a live, persistent install
target.

Presence means the same read-only queries upstream uses, plus Flatpak:
  - pacman -Q <pkg>
  - flatpak list --app --columns=application (exact app-id match)

Subcommands (same contract as the fedora-ostree sibling pkg.py so the
dispatcher wrappers agree):
  present/missing/installed  Read-only queries.
  add <pkg> [...]            Already present -> OK. Anything else cannot
                             be installed into the image at runtime ->
                             tell the user to bake it and rebase; exit 1.
  drop <pkg> [...]           Flatpak apps uninstall; baked pacman packages
                             cannot be removed at runtime -> message +
                             exit 1; absent packages are OK.
  installable <pkg> [...]    Exit 0 iff every named package's `add` would
                             succeed here (present as pacman or flatpak).
  installable-list <pkg> []  Print the installable subset (menu guard).

Seam (mirrors the fedora sibling): OMARCHY_PKG_DRY_RUN suppresses any
mutation (the flatpak uninstall in `drop`).

OMARCHY_IMAGE_DEFERRED_HARDWARE=1: deferred hardware leaves add hardware
packages at first boot (OMARCHY_PKG_DEFER=1 omarchy-pkg-add <pkgs>); an
unbaked name must not wedge the queue — `add` warns (on stderr) and
continues without failing, so later steps still run. Bake the package
into the image build and rebase to actually get it.
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys

DRY_RUN = bool(os.environ.get("OMARCHY_PKG_DRY_RUN"))
DEFERRED_HARDWARE = os.environ.get("OMARCHY_IMAGE_DEFERRED_HARDWARE") == "1"


def flatpak_apps() -> set[str]:
    """Installed flatpak app ids (empty when flatpak is absent/fails)."""
    if shutil.which("flatpak") is None:
        return set()
    try:
        proc = subprocess.run(
            ["flatpak", "list", "--app", "--columns=application"],
            capture_output=True,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired):
        return set()
    if proc.returncode != 0:
        return set()
    return {line.strip() for line in proc.stdout.splitlines() if line.strip()}


def pacman_present(pkg: str) -> bool:
    return subprocess.call(
        ["pacman", "-Q", "--", pkg],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ) == 0


def is_present(pkg: str, apps: set[str]) -> bool:
    return pacman_present(pkg) or pkg in apps


def cmd_present(args: argparse.Namespace) -> int:
    apps = flatpak_apps()
    return 0 if all(is_present(pkg, apps) for pkg in args.pkgs) else 1


def cmd_missing(args: argparse.Namespace) -> int:
    # Upstream omarchy-pkg-missing: true (0) if ANY package is missing.
    apps = flatpak_apps()
    return 0 if any(not is_present(pkg, apps) for pkg in args.pkgs) else 1


def cmd_installed(args: argparse.Namespace) -> int:
    apps = flatpak_apps()
    for pkg in args.pkgs:
        if is_present(pkg, apps):
            print(pkg)
    return 0


def cmd_add(args: argparse.Namespace) -> int:
    apps = flatpak_apps()
    failed = False
    for pkg in args.pkgs:
        if is_present(pkg, apps):
            print(f"'{pkg}' is already baked into the image (or installed as a flatpak).")
            continue
        if DEFERRED_HARDWARE:
            print(
                f"'{pkg}' is not baked into the image; skipping it during deferred hardware provisioning (bake it into the image build and rebase)",
                file=sys.stderr,
            )
            continue
        print(
            f"'{pkg}' is not baked into the image; bake it into the image "
            f"build (Containerfile) and rebase — pacman cannot install into "
            f"the read-only /usr of an immutable bootc host.",
            file=sys.stderr,
        )
        failed = True
    return 1 if failed else 0


def cmd_drop(args: argparse.Namespace) -> int:
    apps = flatpak_apps()
    failed = False
    for pkg in args.pkgs:
        if pkg in apps:
            print(f"Removing (flatpak): {pkg}")
            if not DRY_RUN and subprocess.call(["flatpak", "uninstall", "-y", pkg]) != 0:
                failed = True
            continue
        if pacman_present(pkg):
            print(
                f"'{pkg}' is baked into the image and cannot be removed at "
                f"runtime; take it out of the build (Containerfile) and rebase.",
                file=sys.stderr,
            )
            failed = True
        else:
            print(f"'{pkg}' is not installed.")
    return 1 if failed else 0


def _installable_names(pkgs: list[str]) -> list[str]:
    """Subset of `pkgs` whose `add` would succeed here (present or flatpak)."""
    apps = flatpak_apps()
    return [pkg for pkg in pkgs if is_present(pkg, apps)]


def cmd_installable(args: argparse.Namespace) -> int:
    """Exit 0 iff EVERY named package is installable here, 1 otherwise."""
    if not args.pkgs:
        return 0
    return 0 if len(set(_installable_names(args.pkgs))) == len(set(args.pkgs)) else 1


def cmd_installable_list(args: argparse.Namespace) -> int:
    """Print the installable subset, once per name, in order (the menu's batch)."""
    seen: set[str] = set()
    for pkg in _installable_names(args.pkgs):
        if pkg not in seen:
            print(pkg)
            seen.add(pkg)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(prog="arch-ostree-pkg")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("present", "missing", "installed", "add", "drop", "installable", "installable-list"):
        p = sub.add_parser(name)
        p.add_argument("pkgs", nargs="*")
    args = ap.parse_args()
    fn = {
        "present": cmd_present,
        "missing": cmd_missing,
        "installed": cmd_installed,
        "add": cmd_add,
        "drop": cmd_drop,
        "installable": cmd_installable,
        "installable-list": cmd_installable_list,
    }[args.cmd]
    return fn(args)


if __name__ == "__main__":
    sys.exit(main())
