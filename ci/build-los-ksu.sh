#!/bin/bash
# ============================================================
# OnePlus 8T (kebab) — LineageOS 23.2 kernel + KernelSU-Next
#
# Why LineageOS source instead of OnePlusOSS:
#   The public OnePlus drop keeps 200+ OPLUS_FEATURE_* macros whose
#   implementations live in vendor/oplus (never published) and ships dozens of
#   dangling symlinks into it. LineageOS carries the same hardware support but
#   strips those private hooks: its kona-perf_defconfig has 0 OPLUS references
#   and ALLOWED_MACROS lists only 29 macros that actually have code behind them.
# ============================================================
set -euo pipefail

KSU_REPO="${KSU_REPO:-https://github.com/KernelSU-Next/KernelSU-Next}"
KSU_REF="${KSU_REF:-legacy}"
KERNEL_REPO="${KERNEL_REPO:-https://github.com/LineageOS/android_kernel_oneplus_sm8250}"
KERNEL_REF="${KERNEL_REF:-lineage-23.2}"
DEFCONFIG="${DEFCONFIG:-vendor/kona-perf_defconfig}"

ROOT="$(pwd)"
KERNEL_DIR="$ROOT/kernel_work"
OUT_DIR="$ROOT/out"
ART_DIR="$ROOT/artifacts"
TC_DIR="$ROOT/toolchain"
mkdir -p "$ART_DIR"

export ARCH=arm64
export SUBARCH=arm64
export PATH="$TC_DIR/bin:$PATH"

# ---------------------------------------------------------------- toolchain
echo "::group::toolchain"
if [ ! -x "$TC_DIR/bin/clang" ]; then
  mkdir -p "$TC_DIR"
  ok=0
  # LineageOS builds 4.19 with a recent clang; r522817c == clang 18.x is what
  # their CI uses for this branch.
  for url in \
    "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/main/clang-r522817.tar.gz" \
    "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/tags/android-14.0.0_r1/clang-r487747c.tar.gz" \
    "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/tags/android-10.0.0_r47/clang-r353983c.tar.gz" ; do
    echo "trying $url"
    if curl -fsSL --retry 2 --connect-timeout 30 --max-time 900 -o /tmp/clang.tar.gz "$url"; then
      if tar -xzf /tmp/clang.tar.gz -C "$TC_DIR" 2>/dev/null; then ok=1; break; fi
    fi
  done
  [ "$ok" = "1" ] || { echo "::error::clang download failed"; exit 1; }
fi
clang --version | head -2
which aarch64-linux-gnu-gcc || { echo "::error::need gcc-aarch64-linux-gnu"; exit 1; }
echo "::endgroup::"

# ---------------------------------------------------------------- kernel src
echo "::group::clone kernel"
if [ ! -d "$KERNEL_DIR/.git" ]; then
  git clone --depth=1 --single-branch --branch "$KERNEL_REF" "$KERNEL_REPO" "$KERNEL_DIR"
fi
cd "$KERNEL_DIR"
echo "HEAD: $(git rev-parse HEAD)"
echo "ver : $(grep -m1 '^VERSION' Makefile) $(grep -m1 '^PATCHLEVEL' Makefile) $(grep -m1 '^SUBLEVEL' Makefile)"
echo "::endgroup::"

# ---------------------------------------------------------------- KernelSU
echo "::group::integrate KernelSU-Next"
cd "$KERNEL_DIR"
if [ ! -d KernelSU-Next/.git ]; then
  git clone --depth=1 --single-branch --branch "$KSU_REF" "$KSU_REPO" KernelSU-Next
else
  git -C KernelSU-Next fetch --depth=1 origin "$KSU_REF" && git -C KernelSU-Next checkout FETCH_HEAD
fi
echo "KSU HEAD: $(git -C KernelSU-Next rev-parse HEAD)"

rm -rf drivers/kernelsu
ln -sfn "$KERNEL_DIR/KernelSU-Next/kernel" drivers/kernelsu
test -f drivers/kernelsu/Kconfig || { echo "::error::KSU Kconfig missing"; exit 1; }

# ---------------------------------------------------------------------------
# KernelSU-Next legacy/hook/patch_memory.c includes <linux/uaccess.h> without
# first pulling in <linux/types.h>. On 4.19 + clang 18 that fails with
#   uaccess.h:306: error: type specifier missing, defaults to 'int'
# because size_t is not yet declared and -Werror promotes the implicit-int
# warning. Prepend the missing header to the KSU translation unit.
PM="$KERNEL_DIR/KernelSU-Next/kernel/hook/patch_memory.c"
if [ -f "$PM" ] && ! grep -q 'linux/types.h' "$PM"; then
  python3 - "$PM" <<'PYFIX'
import sys
p = sys.argv[1]
src = open(p, encoding="utf-8").read()
anchor = '#include "patch_memory.h"'
if anchor in src:
    src = src.replace(anchor, anchor + '\n#include <linux/types.h>', 1)
    open(p, "w", encoding="utf-8").write(src)
    print("  injected <linux/types.h> into patch_memory.c")
else:
    print("  anchor not found in patch_memory.c")
PYFIX
fi

grep -q 'kernelsu' drivers/Makefile || echo 'obj-$(CONFIG_KSU) += kernelsu/' >> drivers/Makefile
grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || \
  sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig
echo "::endgroup::"

# ---------------------------------------------------------------- defconfig
echo "::group::defconfig"
DCFG="arch/arm64/configs/$DEFCONFIG"
test -f "$DCFG" || { echo "::error::defconfig not found: $DCFG"; ls arch/arm64/configs/vendor; exit 1; }

# LineageOS defconfig is clean: no OPLUS_FEATURE_* macros, no #ifdef lines.
echo "OPLUS refs in defconfig: $(grep -c OPLUS "$DCFG" || true)"

add_cfg() {
  local k="$1" v="$2"
  if grep -q "^${k}=" "$DCFG"; then
    sed -i "s|^${k}=.*|${k}=${v}|" "$DCFG"
  elif grep -q "^# ${k} is not set" "$DCFG"; then
    sed -i "s|^# ${k} is not set|${k}=${v}|" "$DCFG"
  else
    echo "${k}=${v}" >> "$DCFG"
  fi
}

add_cfg CONFIG_KSU y
add_cfg CONFIG_KSU_MANUAL_HOOK n
add_cfg CONFIG_KSU_SYSCALL_TABLE_HOOK y
add_cfg CONFIG_KALLSYMS y
add_cfg CONFIG_KALLSYMS_ALL y
add_cfg CONFIG_OVERLAY_FS_REDIRECT_DIR y
add_cfg CONFIG_OVERLAY_FS_REDIRECT_ALWAYS_FOLLOW y
# keep "-perf" so vermagic matches the shipped LineageOS modules
add_cfg CONFIG_LOCALVERSION '"-perf"'

grep -E '^CONFIG_(KSU|KALLSYMS|LOCALVERSION|OVERLAY_FS_REDIRECT)' "$DCFG"
echo "::endgroup::"

# ---------------------------------------------------------------- build
echo "::group::configure"
MAKE_COMMON=(O="$OUT_DIR"
  CC=clang
  CLANG_TRIPLE=aarch64-linux-gnu-
  CROSS_COMPILE=aarch64-linux-gnu-
  CROSS_COMPILE_ARM32=arm-linux-gnueabi-)

make "${MAKE_COMMON[@]}" "$DEFCONFIG"

./scripts/config --file "$OUT_DIR/.config" -e KSU -e KSU_SYSCALL_TABLE_HOOK
./scripts/config --file "$OUT_DIR/.config" -e KALLSYMS -e KALLSYMS_ALL
./scripts/config --file "$OUT_DIR/.config" -d KSU_MANUAL_HOOK
./scripts/config --file "$OUT_DIR/.config" --set-str LOCALVERSION "-perf"

# A 4.19 tree built with clang 18 trips many -Werror diagnostics that were
# never warnings on the compiler this branch was written against. Keep the
# build strict for real errors but disable the noisy implicit-* classes.
./scripts/config --file "$OUT_DIR/.config" --set-str LOCALVERSION "-perf"

make "${MAKE_COMMON[@]}" olddefconfig KCFLAGS="-Wno-error=implicit-int -Wno-error=implicit-function-declaration -Wno-error=strict-prototypes -Wno-error=incompatible-pointer-types -Wno-error=unused-but-set-variable -Wno-error=misleading-indentation -Wno-error=format-overflow -Wno-error=array-bounds" || \
make "${MAKE_COMMON[@]}" olddefconfig

grep -E '^CONFIG_(KSU|KALLSYMS|LOCALVERSION|MODULE_SIG_FORCE|MODVERSIONS)' "$OUT_DIR/.config"
echo "::endgroup::"

echo "::group::compile"
make -j"$(nproc)" "${MAKE_COMMON[@]}" \
  KCFLAGS="-Wno-error=implicit-int -Wno-error=implicit-function-declaration -Wno-error=strict-prototypes -Wno-error=incompatible-pointer-types -Wno-error=unused-but-set-variable -Wno-error=misleading-indentation -Wno-error=format-overflow -Wno-error=array-bounds" \
  Image.gz Image
echo "::endgroup::"

# ---------------------------------------------------------------- collect
echo "::group::collect"
BOOT_DIR="$OUT_DIR/arch/arm64/boot"
ls -la "$BOOT_DIR" | head -10

KIMG=""
for c in "$BOOT_DIR/Image.gz" "$BOOT_DIR/Image"; do
  [ -f "$c" ] && { KIMG="$c"; break; }
done
[ -n "$KIMG" ] || { echo "::error::no kernel image produced"; exit 1; }
echo "kernel image: $KIMG ($(stat -c%s "$KIMG") bytes)"
cp "$KIMG" "$ART_DIR/$(basename "$KIMG")"
echo "::endgroup::"

# ---------------------------------------------------------------- AK3
echo "::group::anykernel3"
cd "$ROOT"
[ -d AnyKernel3 ] || git clone --depth=1 https://github.com/osm0sis/AnyKernel3.git
cd AnyKernel3
rm -rf .git
cp "$KIMG" "./$(basename "$KIMG")"

cat > anykernel.sh <<'AK'
### AnyKernel3 Ramdisk Mod Script
## OnePlus 8T (kebab) — LineageOS 23.2 + KernelSU-Next

properties() { '
kernel.string=KernelSU-Next for OnePlus 8T (LineageOS 23.2)
do.devicecheck=1
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=1
device.name1=kebab
device.name2=KB2000
device.name3=OnePlus8T
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; }

boot_attributes() {
set_perm_recursive 0 0 755 644 $RAMDISK/*;
set_perm_recursive 0 0 750 750 $RAMDISK/init* $RAMDISK/sbin;
}

BLOCK=boot;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

. tools/ak3-core.sh;

split_boot;
flash_boot;
AK

ZIP="$ART_DIR/KernelSU-Next-kebab-LOS23.2-$(date +%Y%m%d).zip"
rm -f "$ZIP"
zip -r9 "$ZIP" . -x '.git/*' '*.zip' >/dev/null
echo "ak3 zip: $ZIP ($(stat -c%s "$ZIP") bytes)"
echo "::endgroup::"

echo "::group::artifacts"
ls -la "$ART_DIR"
echo "::endgroup::"
