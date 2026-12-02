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

# kconfig accepts `source`, `osource` and `rsource`, quoted or unquoted.
#   source  / osource : path is relative to the tree root
#   rsource           : path is relative to the including file's directory
# OnePlus uses the unquoted form in several files, e.g.
#   fs/proc/Kconfig:115: source fs/proc/healthinfo/Kconfig
SRC_RE = re.compile(r'^\s*(o|r)?source\s+"?([^"\s]+)"?\s*$', re.IGNORECASE)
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


# Paths that are known to be dangling vendor links in the public OnePlus drop.
# Handled explicitly because os.walk lists a broken dir symlink under dirnames
# only when it survives into the listing; belt-and-braces for the ones that
# actually break the build.
FORCE_DIRS = [
    "kernel/sched_assist",
    "kernel/tuning",
    "block/uxio_first",
]

# Some vendor symlinks point at FILES, not directories, and git materialised
# them as tiny text files containing just the target path, e.g.
#   arch/arm64/mm/arch_mmap.h  ->  "../../../../../vendor/oplus/.../arch_mmap.h"
# A file whose entire content is a bare relative path is such a link.
PATHLIKE_MAX = 200


def looks_like_vendor_linkfile(path):
    try:
        if os.path.getsize(path) > PATHLIKE_MAX:
            return None
        with open(path, "r", encoding="utf-8", errors="strict") as fh:
            body = fh.read().strip()
    except (OSError, UnicodeDecodeError):
        return None
    if not body or "\n" in body or " " in body:
        return None
    if "vendor/" not in body and "oplus" not in body:
        return None
    if not (body.endswith(".h") or body.endswith("/") or body.endswith(".c")):
        return None
    return body


def stub_vendor_linkfiles(root):
    """Replace vendor link-files with an empty guarded header."""
    fixed = 0
    for dirpath, dirnames, filenames in os.walk(root, topdown=True):
        if ".git" in dirnames:
            dirnames.remove(".git")
        for name in filenames:
            p = os.path.join(dirpath, name)
            if os.path.islink(p):
                continue
            target = looks_like_vendor_linkfile(p)
            if target is None:
                continue
            rel = os.path.relpath(p, root)
            os.unlink(p)
            with open(p, "w", encoding="utf-8") as fh:
                if target.endswith(".c"):
                    # an empty translation unit still yields a valid .o, which
                    # satisfies `obj-y += name.o` without any symbols
                    fh.write("/* shim: replaced dangling vendor link\n"
                             f" * original target: {target}\n"
                             " * the vendor tree is not published by OnePlus,\n"
                             " * so this translation unit is intentionally empty.\n"
                             " */\n")
                else:
                    guard = "_OPLUS_SHIM_" + "".join(
                        ch if ch.isalnum() else "_" for ch in rel).upper()
                    fh.write("/* shim: replaced dangling vendor link\n"
                             f" * original target: {target}\n"
                             " * the vendor tree is not published by OnePlus\n"
                             " */\n")
                    fh.write(f"#ifndef {guard}\n#define {guard}\n#endif\n")
            report["symlinks"].append((rel, target))
            log(f"[linkfile] {rel} -> {target} (replaced with empty header)")
            fixed += 1
    return fixed


def force_repair_known_dirs(root):
    fixed = 0
    for rel in FORCE_DIRS:
        p = os.path.join(root, rel)
        if os.path.islink(p):
            target = os.readlink(p)
            os.unlink(p)
            report["symlinks"].append((rel, target))
            log(f"[force] removed symlink {rel} -> {target}")
            fixed += 1
        elif os.path.isfile(p):
            os.unlink(p)
            log(f"[force] removed stray file {rel}")
            fixed += 1
        if not os.path.isdir(p):
            os.makedirs(p, exist_ok=True)
            log(f"[force] created directory {rel}")
        kc = os.path.join(p, "Kconfig")
        if not os.path.isfile(kc):
            with open(kc, "w", encoding="utf-8") as fh:
                fh.write(STUB)
            report["stubs"].append(f"{rel}/Kconfig")
            log(f"[force] stubbed {rel}/Kconfig")
        mf = os.path.join(p, "Makefile")
        if not os.path.isfile(mf):
            with open(mf, "w", encoding="utf-8") as fh:
                fh.write(MAKEFILE_STUB)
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
    """Yield (kconfig_file, lineno, referenced_path, abs_target) for every source directive.

    IMPORTANT: in Linux kconfig, `source "path/Kconfig"` paths are ALWAYS
    relative to the tree root, never to the directory of the including file.
    """
    for dirpath, dirnames, filenames in os.walk(root, topdown=True):
        if ".git" in dirnames:
            dirnames.remove(".git")
        for name in filenames:
            if not (name == "Kconfig" or name.startswith("Kconfig.")):
                continue
            path = os.path.join(dirpath, name)
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    for lineno, line in enumerate(fh, 1):
                        m = SRC_RE.match(line)
                        if not m:
                            continue
                        kind = (m.group(1) or "").lower()
                        ref = m.group(2).strip()
                        if ref.startswith("/"):
                            target = os.path.normpath(ref.lstrip("/"))
                        elif kind == "r":
                            # rsource: relative to the including file's directory
                            target = os.path.normpath(
                                os.path.join(os.path.relpath(dirpath, root), ref))
                        else:
                            # source / osource: relative to the TREE ROOT
                            target = os.path.normpath(ref)
                        yield path, lineno, ref, target
            except OSError:
                continue


SUBDIR_RE = re.compile(r'^\s*obj-(?:\$\([^)]*\)|\S+)\s*\+?=\s*(.+)$')
# `obj-y += dir/` is expanded regardless of any surrounding #ifdef, because
# kbuild does not evaluate preprocessor conditionals inside Makefiles.
SUBDIR_PLAIN_RE = re.compile(r'^\s*obj-y\s*\+?=\s*(.+)$')


def stub_missing_subdir_makefiles(root):
    """Create empty Makefiles for subdirectories that a parent Makefile builds.

    OnePlus ships rules like `obj-$(CONFIG_X) += rootguard/` or `obj-y +=
    special_opt/` while the directory contains no Makefile, so kbuild aborts
    with "No rule to make target '.../Makefile'".
    """
    fixed = 0
    for dirpath, dirnames, filenames in os.walk(root, topdown=True):
        if ".git" in dirnames:
            dirnames.remove(".git")
        mk = None
        for cand in ("Makefile", "Kbuild"):
            p = os.path.join(dirpath, cand)
            if os.path.isfile(p):
                mk = p
                break
        if not mk:
            continue
        try:
            with open(mk, "r", encoding="utf-8", errors="replace") as fh:
                raw_lines = fh.readlines()
        except OSError:
            continue

        # join backslash-continued lines so a rule split over two lines is seen
        lines = []
        buf = ""
        for ln in raw_lines:
            s = ln.rstrip("\n")
            if s.rstrip().endswith("\\"):
                buf += s.rstrip()[:-1] + " "
                continue
            lines.append(buf + s)
            buf = ""
        if buf:
            lines.append(buf)

        for line in lines:
            m = SUBDIR_RE.match(line)
            if not m:
                continue
            for tok in m.group(1).split():
                # stop at inline comments
                if tok.startswith("#"):
                    break
                if not tok.endswith("/"):
                    continue
                raw = tok.rstrip("/")
                # skip make-function calls, variables and escaping paths
                if "$" in raw or "(" in raw or ")" in raw or ".." in raw:
                    continue
                if not re.match(r'^[A-Za-z0-9_./+-]+$', raw):
                    continue
                sub = os.path.join(dirpath, raw)
                if os.path.isdir(sub) and (
                        os.path.isfile(os.path.join(sub, "Makefile")) or
                        os.path.isfile(os.path.join(sub, "Kbuild"))):
                    continue
                # `obj-y += dir/` is expanded even inside a false #ifdef, so
                # kbuild demands dir/Makefile regardless of the guard
                plain = SUBDIR_PLAIN_RE.match(line) is not None
                if not os.path.isdir(sub):
                    if not plain:
                        continue
                    os.makedirs(sub, exist_ok=True)
                    log(f"[mkfile] created missing dir {os.path.relpath(sub, root)}")
                with open(os.path.join(sub, "Makefile"), "w", encoding="utf-8") as fh:
                    fh.write("# placeholder: OnePlus OSS omits this Makefile\n")
                report["stubs"].append(
                    os.path.relpath(os.path.join(sub, "Makefile"), root))
                log(f"[mkfile] stubbed {os.path.relpath(sub, root)}/Makefile")
                fixed += 1
    return fixed


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
    root = os.path.abspath(root)
    log(f"sanitizing kernel tree at {root}")

    n = repair_broken_symlinks(root)
    log(f"broken symlinks repaired: {n}")

    n3 = stub_vendor_linkfiles(root)
    log(f"vendor link-files stubbed: {n3}")

    n4 = stub_missing_subdir_makefiles(root)
    log(f"missing subdir Makefiles stubbed: {n4}")

    n2 = force_repair_known_dirs(root)
    log(f"known dirs force-repaired: {n2}")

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
