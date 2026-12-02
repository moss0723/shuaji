#!/usr/bin/env python3
"""Sanitize an incomplete OnePlus OSS kernel tree before kconfig runs.

The public OnePlus kernel drop is not self-contained:
  * many paths are dangling symlinks into `vendor/oplus/...` which is never
    published (e.g. kernel/sched_assist, block/uxio_first, ...)
  * kconfig then aborts with:  <file>:<line>: can't open file "<path>/Kconfig"

This script walks the tree, repairs every broken symlink, and then repeatedly
parses all Kconfig `source "..."` directives, creating a minimal stub Kconfig
for any target that does not exist. It iterates until a full pass adds nothing,
so nested references are covered too.
"""
import os
import re
import sys

SRC_RE = re.compile(r'^\s*source\s+"([^"]+)"', re.IGNORECASE)
STUB = "# placeholder: OnePlus OSS omits this Kconfig from the public drop\n"
MAKEFILE_STUB = "# placeholder\n"

report = {"symlinks": [], "stubs": [], "iterations": 0}


def log(msg):
    print(msg, flush=True)


def repair_broken_symlinks(root):
    """Remove dangling symlinks and recreate them as real directories."""
    fixed = 0
    for dirpath, dirnames, filenames in os.walk(root, topdown=True):
        # never touch .git
        if ".git" in dirnames:
            dirnames.remove(".git")

        for name in list(dirnames):
            p = os.path.join(dirpath, name)
            if os.path.islink(p) and not os.path.exists(p):
                target = os.readlink(p)
                os.unlink(p)
                os.makedirs(p, exist_ok=True)
                report["symlinks"].append((os.path.relpath(p, root), target))
                log(f"[symlink] {os.path.relpath(p, root)} -> {target} (removed, dir created)")
                fixed += 1

        for name in filenames:
            p = os.path.join(dirpath, name)
            if os.path.islink(p) and not os.path.exists(p):
                target = os.readlink(p)
                os.unlink(p)
                report["symlinks"].append((os.path.relpath(p, root), target))
                log(f"[symlink] {os.path.relpath(p, root)} -> {target} (removed)")
                fixed += 1
    return fixed


def ensure_stub(root, rel_target):
    """Create <rel_target> as a directory with stub Kconfig/Makefile."""
    full = os.path.join(root, rel_target)
    # rel_target like "block/uxio_first/Kconfig"
    d = os.path.dirname(full)
    os.makedirs(d, exist_ok=True)
    if not os.path.isfile(full):
        with open(full, "w", encoding="utf-8") as fh:
            fh.write(STUB)
        report["stubs"].append(rel_target)
        log(f"[stub] created {rel_target}")
    mf = os.path.join(d, "Makefile")
    if not os.path.isfile(mf):
        with open(mf, "w", encoding="utf-8") as fh:
            fh.write(MAKEFILE_STUB)


def scan_kconfig_refs(root):
    """Yield (kconfig_file, referenced_path) for every source directive."""
    for dirpath, dirnames, filenames in os.walk(root, topdown=True):
        if ".git" in dirnames:
            dirnames.remove(".git")
        for name in filenames:
            if not (name == "Kconfig" or name.startswith("Kconfig.")):
                continue
            path = os.path.join(dirpath, name)
            rel_dir = os.path.relpath(dirpath, root)
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    for lineno, line in enumerate(fh, 1):
                        m = SRC_RE.match(line)
                        if not m:
                            continue
                        ref = m.group(1).strip()
                        if ref.startswith("/"):
                            continue
                        target = os.path.normpath(os.path.join(rel_dir, ref))
                        yield path, lineno, ref, target
            except OSError:
                continue


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
    root = os.path.abspath(root)
    log(f"sanitizing kernel tree at {root}")

    n = repair_broken_symlinks(root)
    log(f"broken symlinks repaired: {n}")

    for iteration in range(1, 12):
        report["iterations"] = iteration
        added = 0
        missing = []
        for kfile, lineno, ref, target in scan_kconfig_refs(root):
            full = os.path.join(root, target)
            if not os.path.exists(full):
                missing.append((kfile, lineno, ref, target))
        if not missing:
            log(f"iteration {iteration}: no missing Kconfig references")
            break
        for kfile, lineno, ref, target in missing:
            log(f"[missing] {os.path.relpath(kfile, root)}:{lineno} -> {ref}")
            ensure_stub(root, target)
            added += 1
        log(f"iteration {iteration}: stubbed {added} reference(s)")
        if added == 0:
            break

    log("--- summary ---")
    log(f"symlinks repaired : {len(report['symlinks'])}")
    log(f"Kconfig stubs     : {len(report['stubs'])}")
    for s in report["stubs"]:
        log(f"  stub: {s}")

    # final verification: every source directive must resolve
    bad = []
    for kfile, lineno, ref, target in scan_kconfig_refs(root):
        if not os.path.exists(os.path.join(root, target)):
            bad.append(f"{os.path.relpath(kfile, root)}:{lineno} -> {ref}")
    if bad:
        log("UNRESOLVED references remain:")
        for b in bad:
            log(f"  {b}")
        return 1
    log("all Kconfig source references resolve")
    return 0


if __name__ == "__main__":
    sys.exit(main())
