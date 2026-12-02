#!/bin/bash
# ============================================================
# OnePlus 8T (kebab / KB2000) KernelSU-Next kernel build
#   target : ColorOS 13.1.0.186 (CN01) F.73, Android 13
#   kernel : 4.19.157-perf+  (non-GKI, Qualcomm kona / SM8250)
#   output : AnyKernel3 zip carrying the KSU-enabled kernel image
# ============================================================
set -euo pipefail

KSU_REPO="${KSU_REPO:-https://github.com/KernelSU-Next/KernelSU-Next}"
KSU_REF="${KSU_REF:-legacy}"
KERNEL_REPO="${KERNEL_REPO:-https://github.com/OnePlusOSS/android_kernel_oneplus_sm8250}"
KERNEL_REF="${KERNEL_REF:-oneplus/sm8250_t_13.1_op8}"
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
if [ -x "$TC_DIR/bin/clang" ]; then
  echo "using pre-fetched toolchain at $TC_DIR"
else
  mkdir -p "$TC_DIR"
  ok=0
  for url in \
    "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/tags/android-10.0.0_r47/clang-r353983c.tar.gz" \
    "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/android10-release/clang-r353983c.tar.gz" ; do
    echo "trying $url"
    if curl -fsSL --retry 3 --connect-timeout 30 --max-time 900 -o /tmp/clang.tar.gz "$url"; then
      if tar -xzf /tmp/clang.tar.gz -C "$TC_DIR" 2>/dev/null; then ok=1; break; fi
    fi
  done
  [ "$ok" = "1" ] || { echo "clang download failed"; exit 1; }
fi
clang --version | head -2
which aarch64-linux-gnu-gcc || { echo "need gcc-aarch64-linux-gnu"; exit 1; }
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

# helper: make a real directory even when the path is a dangling symlink
mkdir_real() {
  _d="$1"
  if [ -L "$_d" ]; then rm -f "$_d"; fi
  if [ -f "$_d" ]; then rm -f "$_d"; fi
  mkdir -p "$_d"
}
# ---------------------------------------------------------------- KernelSU
echo "::group::integrate KernelSU-Next"
cd "$KERNEL_DIR"

# ---------------------------------------------------------------------------
# The public OnePlus drop references vendor/oplus/... sources that were never
# published. kernel/sched_assist, kernel/tuning and block/uxio_first are
# dangling symlinks into that missing tree, and core headers rely on it:
#     #ifdef OPLUS_FEATURE_SCHED_ASSIST
#     #include <linux/sched_assist/sched_assist_mutex.h>
#     #endif
# include/linux/sched_assist/*.h exist nowhere in the tree, so those features
# must be switched OFF. Every use is wrapped in #ifdef, so disabling the macro
# makes the build follow the stock Linux path.
#
# oplus_native_features.mk is -include'd by OplusKernelEnvConfig.mk and sets
# every OPLUS_FEATURE_* variable to yes; there it becomes -DOPLUS_FEATURE_*.
# We flip the unpublished ones to "no" so the macros are never defined.
echo "--- disabling unpublished OPLUS features ---"

# The -D macros do NOT come from oplus_native_features.mk variables: they are
# hard-coded members of ALLOWED_MCROS inside OplusKernelEnvConfig.mk, which is
# unconditionally expanded into -D$(feature) for every entry. The only way to
# drop a macro is to remove the name from that list.
ENVCFG="OplusKernelEnvConfig.mk"
if [ -f "$ENVCFG" ]; then
  cp "$ENVCFG" "${ENVCFG}.orig"
  # Remove the feature names from the ALLOWED_MCROS continuation list. Each
  # entry looks like:  OPLUS_FEATURE_SCHED_ASSIST  \
  for feat in \
      OPLUS_FEATURE_SCHED_ASSIST \
      OPLUS_FEATURE_INPUT_BOOST_V4 \
      OPLUS_FEATURE_HEALTHINFO \
      OPLUS_FEATURE_UXIO_FIRST \
      OPLUS_FEATURE_TASK_CPUSTATS \
      OPLUS_FEATURE_CPU_JANKINFO \
      OPLUS_FEATURE_IOMONITOR \
      OPLUS_FEATURE_SPECIALOPT \
      OPLUS_FEATURE_VIRTUAL_RESERVE_MEMORY \
      OPLUS_FEATURE_MEMLEAK_DETECT \
      OPLUS_FEATURE_PROCESS_RECLAIM \
      OPLUS_FEATURE_MULTI_KSWAPD \
      OPLUS_FEATURE_PHOENIX \
      OPLUS_FEATURE_SECURE_GUARD \
      OPLUS_FEATURE_SECURE_EXECGUARD \
      OPLUS_FEATURE_SECURE_ROOTGUARD \
      OPLUS_FEATURE_SECURE_MOUNTGUARD \
      OPLUS_FEATURE_SECURE_KEYINTERFACESGUARD \
      OPLUS_FEATURE_MULTI_FREEAREA \
      OPLUS_FEATURE_ORMS \
      OPLUS_FEATURE_OITHMB_INTEGRATION \
      OPLUS_FEATURE_PLATFORM \
      OPLUS_FEATURE_ATLAS \
      OPLUS_FEATURE_MEMORY_ISOLATE \
      OPLUS_FEATURE_SELINUX_CONTROL_LOG \
      OPLUS_FEATURE_SELINUX_CONTEXTS \
      OPLUS_FEATURE_SELINUX_DEBUG_BUILD
  do
    before=$(grep -c "$feat" "$ENVCFG" 2>/dev/null || echo 0)
    # delete whole lines whose only content is the feature name plus optional
    # trailing backslash / spaces -- never partial inline replacements
    sed -i -E "/^[[:space:]]*${feat}[[:space:]]*\\\\?[[:space:]]*$/d" "$ENVCFG"
    after=$(grep -c "$feat" "$ENVCFG" 2>/dev/null || echo 0)
    if [ "$before" != "$after" ]; then
      echo "  removed $feat from ALLOWED_MCROS ($before -> $after)"
    fi
  done
  echo "--- remaining feature macro refs ---"
  grep -c 'OPLUS_FEATURE_' "$ENVCFG" || true
else
  echo "::warning::$ENVCFG not present"
fi

# Keep the variables at "no" too, so any ifeq($(VAR),yes) block also stays off.
FEATURES_MK="oplus_native_features.mk"
if [ -f "$FEATURES_MK" ]; then
  cp "$FEATURES_MK" "${FEATURES_MK}.orig"
  # Single source of truth: any feature whose vendor code is not published is
  # set to "no" here, which satisfies both the ALLOWED_MCROS expansion and the
  # direct `ifeq ($(OPLUS_FEATURE_X), yes)` checks inside subsystem Makefiles.
  for feat in \
      OPLUS_FEATURE_SCHED_ASSIST \
      OPLUS_FEATURE_INPUT_BOOST_V4 \
      OPLUS_FEATURE_HEALTHINFO \
      OPLUS_FEATURE_UXIO_FIRST \
      OPLUS_FEATURE_TASK_CPUSTATS \
      OPLUS_FEATURE_CPU_JANKINFO \
      OPLUS_FEATURE_IOMONITOR \
      OPLUS_FEATURE_SPECIALOPT \
      OPLUS_FEATURE_VIRTUAL_RESERVE_MEMORY \
      OPLUS_FEATURE_MEMLEAK_DETECT \
      OPLUS_FEATURE_PROCESS_RECLAIM \
      OPLUS_FEATURE_PROCESS_RECLAIM_ENHANCE \
      OPLUS_FEATURE_MULTI_KSWAPD \
      OPLUS_FEATURE_MULTI_FREEAREA \
      OPLUS_FEATURE_PHOENIX \
      OPLUS_FEATURE_SECURE_GUARD \
      OPLUS_FEATURE_SECURE_EXECGUARD \
      OPLUS_FEATURE_SECURE_ROOTGUARD \
      OPLUS_FEATURE_SECURE_MOUNTGUARD \
      OPLUS_FEATURE_SECURE_KEYINTERFACESGUARD \
      OPLUS_FEATURE_ORMS \
      OPLUS_FEATURE_OITHMB_INTEGRATION \
      OPLUS_FEATURE_PLATFORM \
      OPLUS_FEATURE_ATLAS \
      OPLUS_FEATURE_MEMORY_ISOLATE \
      OPLUS_FEATURE_SELINUX_CONTROL_LOG \
      OPLUS_FEATURE_SELINUX_CONTEXTS \
      OPLUS_FEATURE_SELINUX_DEBUG_BUILD
  do
    if grep -qE "^${feat}=" "$FEATURES_MK"; then
      sed -i "s|^${feat}=.*|${feat}:=no|" "$FEATURES_MK"
    fi
  done
  echo "--- features set to no ---"
  grep -E "^OPLUS_FEATURE_(SCHED_ASSIST|PROCESS_RECLAIM|MULTI_FREEAREA|SECURE_GUARD)=" "$FEATURES_MK" || true
fi

# Last line of defence: if the macros still leak through, provide the missing
# headers as shims so the build can proceed. They are only reached when
# OPLUS_FEATURE_SCHED_ASSIST is defined, which we are avoiding -- BUT
# include/linux/percpu-rwsem.h calls record_locking_info() under a *different*
# guard, CONFIG_LOCKING_PROTECT (which IS enabled in kona-perf_defconfig), and
# that prototype lives in the unpublished sched_assist_locking.h. So the shim
# needs a real (no-op) definition, not just an empty guard.
SHIM_DIR="include/linux/sched_assist"
if [ -L "$SHIM_DIR" ]; then rm -f "$SHIM_DIR"; fi
mkdir_real "$SHIM_DIR"

for hdr in sched_assist_mutex sched_assist_fork sched_assist_status; do
  f="$SHIM_DIR/${hdr}.h"
  if [ ! -f "$f" ]; then
    guard="$(echo "$hdr" | tr 'a-z' 'A-Z')"
    {
      echo "/* shim: vendor header not published by OnePlus */"
      echo "#ifndef _OPLUS_${guard}_H"
      echo "#define _OPLUS_${guard}_H"
      echo "#endif"
    } > "$f"
  fi
done

# sched_assist_common.h carries the OPLUS scheduler helpers that fair.c calls
# under CONFIG_LOCKING_PROTECT / CONFIG_OPLUS_FEATURE_ABNORMAL_FLAG /
# CONFIG_OPLUS_SCHED. Those configs are enabled on kebab while the vendor
# implementation is not published, so every helper must exist as an inline
# no-op or a neutral value. Disabling OPLUS_FEATURE_SCHED_ASSIST only removes
# the #include; the call sites sit behind the CONFIG_ switches above.
f="$SHIM_DIR/sched_assist_common.h"
if [ ! -f "$f" ]; then
  cat > "$f" <<'COMMONHDR'
/* shim: vendor header not published by OnePlus
 * All helper definitions live in sched_assist_locking.h because that header is
 * included under CONFIG_LOCKING_PROTECT, which kona-perf_defconfig enables.
 */
#ifndef _OPLUS_SCHED_ASSIST_COMMON_H
#define _OPLUS_SCHED_ASSIST_COMMON_H

#include <linux/sched_assist/sched_assist_locking.h>

#endif /* _OPLUS_SCHED_ASSIST_COMMON_H */
COMMONHDR
fi
/* shim: vendor header not published by OnePlus
 *
 * kernel/sched/fair.c calls these helpers behind CONFIG_LOCKING_PROTECT,
 * CONFIG_OPLUS_FEATURE_ABNORMAL_FLAG and CONFIG_OPLUS_SCHED -- all enabled in
 * kona-perf_defconfig -- while the implementation lives in vendor/oplus.
 * Provide neutral no-ops so scheduling behaves like stock Linux.
 */
#ifndef _OPLUS_SCHED_ASSIST_COMMON_H
#define _OPLUS_SCHED_ASSIST_COMMON_H

#include <linux/types.h>
#include <linux/compiler.h>

struct task_struct;
struct cfs_rq;
struct sched_entity;
struct rq;

/* "is this a UX/foreground task" -- we report false, i.e. no special casing */
static __always_inline __maybe_unused bool test_task_ux(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool is_heavy_ux_task(struct task_struct *p)
{
	(void)p;
	return false;
}

/* lock-protection scheduling hooks */
static __always_inline __maybe_unused void
enqueue_locking_entity(struct cfs_rq *cfs_rq, struct sched_entity *se)
{
	(void)cfs_rq;
	(void)se;
}

static __always_inline __maybe_unused void
dequeue_locking_entity(struct cfs_rq *cfs_rq, struct sched_entity *se)
{
	(void)cfs_rq;
	(void)se;
}

static __always_inline __maybe_unused void
check_locking_protect_tick(struct task_struct *p)
{
	(void)p;
}

static __always_inline __maybe_unused void
check_locking_protect_wakeup(struct task_struct *p, struct task_struct *q)
{
	(void)p;
	(void)q;
}

/* tracing hook with the same arity as the real one in fair.c */
static __always_inline __maybe_unused void
trace_sched_cpu_sel(struct task_struct *p, unsigned long task_boost,
		    int task_skip_min, int boosted, int task_boost_policy,
		    unsigned long task_util, unsigned long cpu_util,
		    bool is_ux, bool fits)
{
	(void)p; (void)task_boost; (void)task_skip_min; (void)boosted;
	(void)task_boost_policy; (void)task_util; (void)cpu_util;
	(void)is_ux; (void)fits;
}

static __always_inline __maybe_unused bool
prefer_silver_check_task_util(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool
check_abnormal_task_util(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool
check_abnormal_freq(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool
check_abnormal_cpu_util(void)
{
	return false;
}

/* sysctls referenced by the OPLUS scheduling path. The vendor object that
 * defines them is not published, so provide weak fallbacks here. Weak symbols
 * avoid duplicate-definition errors and keep the OPLUS branches inert (0).
 */
__attribute__((weak)) int sysctl_prefer_silver;
__attribute__((weak)) int sysctl_sched_assist_enabled;
__attribute__((weak)) unsigned int sysctl_boost_task_threshold;

/* ---------------------------------------------------------------------------
 * kernel/sched/fair.c reaches these helpers through this header, because the
 * sched_assist_common.h include sits behind OPLUS_FEATURE_SCHED_ASSIST (which
 * we disable) while the call sites sit behind CONFIG_LOCKING_PROTECT (enabled)
 * and CONFIG_OPLUS_FEATURE_ABNORMAL_FLAG (enabled). Defining them here makes
 * the symbols visible on the path that kbuild actually compiles.
 */
static __always_inline __maybe_unused void
enqueue_locking_entity(struct cfs_rq *cfs_rq, struct sched_entity *se)
{
	(void)cfs_rq;
	(void)se;
}

static __always_inline __maybe_unused void
dequeue_locking_entity(struct cfs_rq *cfs_rq, struct sched_entity *se)
{
	(void)cfs_rq;
	(void)se;
}

static __always_inline __maybe_unused void
check_locking_protect_tick(struct task_struct *p)
{
	(void)p;
}

static __always_inline __maybe_unused void
check_locking_protect_wakeup(struct task_struct *p, struct task_struct *q)
{
	(void)p;
	(void)q;
}

static __always_inline __maybe_unused struct task_struct *
pick_locking_thread(struct rq *rq)
{
	(void)rq;
	return NULL;
}

static __always_inline __maybe_unused bool
test_task_ux(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool
is_heavy_ux_task(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool
prefer_silver_check_task_util(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool
check_abnormal_task_util(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool
check_abnormal_freq(struct task_struct *p)
{
	(void)p;
	return false;
}

static __always_inline __maybe_unused bool
check_abnormal_cpu_util(void)
{
	return false;
}

static __always_inline __maybe_unused void
trace_sched_cpu_sel(struct task_struct *p, unsigned long task_boost,
		    int task_skip_min, int boosted, int task_boost_policy,
		    unsigned long task_util, unsigned long cpu_util,
		    bool is_ux, bool fits)
{
	(void)p; (void)task_boost; (void)task_skip_min; (void)boosted;
	(void)task_boost_policy; (void)task_util; (void)cpu_util;
	(void)is_ux; (void)fits;
}

#endif /* _OPLUS_SCHED_ASSIST_LOCKING_H */
COMMONHDR
  echo "  wrote sched_assist_common.h shim with fair.c helpers"
fi

# sched_assist_locking.h must provide record_locking_info() because
# CONFIG_LOCKING_PROTECT=y makes percpu-rwsem.h call it unconditionally.
f="$SHIM_DIR/sched_assist_locking.h"
if [ ! -f "$f" ]; then
  cat > "$f" <<'LOCKHDR'
/* shim: vendor header not published by OnePlus
 *
 * Several core files call into OPLUS locking telemetry guarded by
 * CONFIG_LOCKING_PROTECT (enabled in kona-perf_defconfig):
 *   include/linux/percpu-rwsem.h : record_locking_info(current, jiffies)
 *   kernel/locking/mutex.c       : update_locking_time(jiffies, false)
 * The real implementations live in vendor/oplus/... which OnePlus never
 * published. No-op inlines keep the kernel building and behaving normally;
 * the only loss is OPLUS lock-contention statistics.
 */
#ifndef _OPLUS_SCHED_ASSIST_LOCKING_H
#define _OPLUS_SCHED_ASSIST_LOCKING_H

#include <linux/types.h>
#include <linux/jiffies.h>
#include <linux/compiler.h>

/* forward declarations: this header is pulled in very early by fair.c */
struct task_struct;
struct cfs_rq;
struct sched_entity;
struct rq;

static __always_inline __maybe_unused void
record_locking_info(struct task_struct *tsk, unsigned long stamp)
{
	(void)tsk;
	(void)stamp;
}

static __always_inline __maybe_unused void
update_locking_time(unsigned long stamp, bool is_lock)
{
	(void)stamp;
	(void)is_lock;
}

/* kernel/sched/core.c calls these under CONFIG_LOCKING_PROTECT as well.
 * Signatures must match the call sites exactly:
 *   locking_state_systrace_c(cpu_of(rq), next);   // int, struct task_struct *
 *   locking_init_rq_data(rq);                     // struct rq *
 * This header is included before kernel/sched/sched.h defines struct rq, so
 * take it as an incomplete type pointer -- enough for a no-op body.
 */
struct rq;
struct task_struct;

static __always_inline __maybe_unused void
locking_state_systrace_c(int cpu, struct task_struct *next)
{
	(void)cpu;
	(void)next;
}

static __always_inline __maybe_unused void
locking_init_rq_data(struct rq *rq)
{
	(void)rq;
}

#endif /* _OPLUS_SCHED_ASSIST_LOCKING_H */
LOCKHDR
  echo "  wrote locking shim (record_locking_info, update_locking_time)"
fi
# fs/Makefile builds both osdcardfs/ and sdcardfs/ when CONFIG_SDCARD_FS=y.
# fs/osdcardfs is a dangling link to ../../../vendor/oplus/kernel_4.19/sdcardfs
# (never published); the real, complete implementation is fs/sdcardfs.
# Drop only the osdcardfs line so /sdcard keeps working via sdcardfs.
if [ -f fs/Makefile ]; then
  sed -i -E 's|^[[:space:]]*obj-\$\(CONFIG_SDCARD_FS\)[[:space:]]*\+=[[:space:]]*osdcardfs/[[:space:]]*$||' fs/Makefile
  # collapse any blank lines left behind
  sed -i '/^[[:space:]]*$/d' fs/Makefile
  echo "--- fs/Makefile sdcardfs refs ---"
  grep -n 'sdcardfs' fs/Makefile || true
fi
if [ -L fs/osdcardfs ] || [ -f fs/osdcardfs ]; then rm -f fs/osdcardfs; fi
mkdir_real fs/osdcardfs
[ -f fs/osdcardfs/Makefile ] || printf '# placeholder: real implementation lives in fs/sdcardfs\n' > fs/osdcardfs/Makefile

echo "--- sched_assist shims in place ---"
ls -l "$SHIM_DIR" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Batch of vendor headers/paths that the public drop references but does not
# ship. Each entry: <path> :: <kind>.  "hdr" gets an include-guarded empty
# header, "c" gets an empty translation unit.
create_shim() {
  p="$1"; kind="$2"
  if [ -L "$p" ] || [ -f "$p" ]; then rm -f "$p"; fi
  mkdir_real "$(dirname "$p")"
  if [ "$kind" = "c" ]; then
    cat > "$p" <<'EMPTYTU'
/* shim: empty translation unit
 * OnePlus does not publish the vendor implementation of this file.
 * An empty TU still produces a valid .o for `obj-y += name.o` rules.
 */
EMPTYTU
  else
    guard="_OPLUS_SHIM_$(echo "$p" | tr 'a-z./-' 'A-Z___')"
    {
      echo "/* shim: vendor header not published by OnePlus */"
      echo "#ifndef $guard"
      echo "#define $guard"
      echo "#endif"
    } > "$p"
  fi
  echo "  shim $p"
}

# headers pulled in unconditionally by core subsystems
create_shim "include/soc/oplus/system/proc.h"      hdr

# kernel/printk/printk.c uses get_boot_mode() and MSM_BOOT_MODE__* under
# OPLUS_BUG_STABILITY. Report a normal boot so logging behaves as on retail.
mkdir_real "include/soc/oplus/system"
if [ ! -f include/soc/oplus/system/boot_mode.h ]; then
  cat > include/soc/oplus/system/boot_mode.h <<'BOOTMODE'
/* shim: vendor header not published by OnePlus
 * kernel/printk/printk.c queries the boot mode under OPLUS_BUG_STABILITY.
 * Report NORMAL so printk keeps stock behaviour.
 */
#ifndef _OPLUS_BOOT_MODE_SHIM_H
#define _OPLUS_BOOT_MODE_SHIM_H

enum {
	MSM_BOOT_MODE__NORMAL = 0,
	MSM_BOOT_MODE__FASTBOOT = 1,
	MSM_BOOT_MODE__RECOVERY = 2,
	MSM_BOOT_MODE__FACTORY = 3,
	MSM_BOOT_MODE__RF = 4,
	MSM_BOOT_MODE__WLAN = 5,
	MSM_BOOT_MODE__CHARGING = 6,
};

static inline int get_boot_mode(void)
{
	return MSM_BOOT_MODE__NORMAL;
}

#endif /* _OPLUS_BOOT_MODE_SHIM_H */
BOOTMODE
  echo "  shim include/soc/oplus/system/boot_mode.h"
fi

# fs/proc/meminfo.c includes <linux/healthinfo/ion.h> unconditionally and, when
# CONFIG_ION=y (it is), reads global_zone_page_state(NR_IONCACHE_PAGES).
# The enum entry lives in include/linux/mmzone.h behind OPLUS_FEATURE_HEALTHINFO,
# which we disabled -- but meminfo.c's *use* is guarded only by CONFIG_ION, so
# the enumerator must exist unconditionally. Drop the guard in mmzone.h.
if [ -f include/linux/mmzone.h ] && ! grep -q 'NR_IONCACHE_PAGES[^_]' include/linux/mmzone.h; then
  if grep -q 'NR_IONCACHE_PAGES' include/linux/mmzone.h; then
    # entry exists but is inside an #ifdef block; unwrap that specific block
    python3 - <<'PYEOF'
import re, io
p = "include/linux/mmzone.h"
src = open(p, encoding="utf-8", errors="replace").read()
# turn  #ifdef OPLUS_FEATURE_HEALTHINFO\n<ws>NR_IONCACHE_PAGES,\n#endif
# into a bare  NR_IONCACHE_PAGES,
pat = re.compile(
    r'#ifdef\s+OPLUS_FEATURE_HEALTHINFO\s*\n(\s*NR_IONCACHE_PAGES,\s*\n)#endif[^\n]*\n')
new, n = pat.subn(r'\1', src)
if n:
    open(p, "w", encoding="utf-8").write(new)
    print(f"  unwrapped NR_IONCACHE_PAGES guard in mmzone.h ({n} site)")
else:
    print("  pattern not matched; leaving mmzone.h untouched")
PYEOF
  else
    echo "  NR_IONCACHE_PAGES absent from mmzone.h -- adding explicitly"
    sed -i 's|^\tNR_VM_ZONE_STAT_ITEMS };|\tNR_IONCACHE_PAGES,\n\tNR_VM_ZONE_STAT_ITEMS };|' include/linux/mmzone.h
  fi
fi
grep -n 'NR_IONCACHE_PAGES' include/linux/mmzone.h || true

mkdir_real "include/linux/healthinfo"
if [ ! -f include/linux/healthinfo/ion.h ]; then
  cat > include/linux/healthinfo/ion.h <<'IONHDR'
/* shim: vendor header not published by OnePlus
 * fs/proc/meminfo.c includes this for the "IonTotalCache" counter.
 */
#ifndef _OPLUS_HEALTHINFO_ION_SHIM_H
#define _OPLUS_HEALTHINFO_ION_SHIM_H

#include <linux/vmstat.h>
#include <linux/mm.h>

#endif /* _OPLUS_HEALTHINFO_ION_SHIM_H */
IONHDR
  echo "  shim include/linux/healthinfo/ion.h"
fi
if [ ! -f include/linux/healthinfo/healthinfo.h ]; then
  printf '/* shim: vendor header not published by OnePlus */\n#ifndef _OPLUS_HEALTHINFO_SHIM_H\n#define _OPLUS_HEALTHINFO_SHIM_H\n#endif\n' \
    > include/linux/healthinfo/healthinfo.h
fi

# mm/process_mm_reclaim_weak.o is built in BOTH branches of an if/else in
# mm/Makefile, so the source must exist regardless of the feature switch.
create_shim "mm/process_mm_reclaim_weak.c" c

# Every .c below is a dangling vendor link inside mm/, yet the corresponding
# config is enabled on kebab so kbuild insists on building the object.
# An empty translation unit satisfies the rule without exporting symbols.
create_shim "mm/reserve_area.c" c
create_shim "mm/process_mm_reclaim.c" c
create_shim "mm/multi_freearea.c" c

# ---------------------------------------------------------------------------
# kernel/irq/cpuhotplug.c includes <soc/oplus/system/oplus_project.h>
# unconditionally and calls get_eng_version() / oplus_daily_build().
# That header ships only in the private vendor tree. Provide a shim that makes
# the logic take the "normal user build" branch.
PROJ_HDR_DIR="include/soc/oplus/system"
mkdir_real "$PROJ_HDR_DIR"
if [ ! -f "$PROJ_HDR_DIR/oplus_project.h" ]; then
  cat > "$PROJ_HDR_DIR/oplus_project.h" <<'PROJHDR'
/* shim: vendor header not published by OnePlus
 *
 * kernel/irq/cpuhotplug.c includes this unconditionally and asks whether the
 * device is an engineering/aging build. The real header lives in the private
 * vendor tree; we report a normal user build so the driver keeps standard
 * behaviour.
 */
#ifndef _OPLUS_PROJECT_SHIM_H
#define _OPLUS_PROJECT_SHIM_H

enum oplus_eng_version {
	AGING = 0,
	NORMAL = 1,
	UNKNOWN_VERSION = 2,
};

static inline enum oplus_eng_version get_eng_version(void)
{
	return NORMAL;
}

static inline bool oplus_daily_build(void)
{
	return false;
}

#endif /* _OPLUS_PROJECT_SHIM_H */
PROJHDR
  echo "  wrote oplus_project.h shim"
fi

# mm/vmscan.c calls proc_create() but never includes <linux/proc_fs.h>
# (upstream relied on a transitive include that the vendor patch removed).
if ! grep -q 'linux/proc_fs.h' mm/vmscan.c 2>/dev/null; then
  if grep -q 'proc_create' mm/vmscan.c 2>/dev/null; then
    sed -i '0,/#include <linux\/mm.h>/s||#include <linux/mm.h>\n#include <linux/proc_fs.h>|' mm/vmscan.c
    echo "  added <linux/proc_fs.h> to mm/vmscan.c"
  fi
fi

# Belt and braces: override the same variables from the command line so they
# stay "no" even if the mk file is regenerated.
KSU_FEATURE_OVERRIDES=(
  OPLUS_FEATURE_SCHED_ASSIST=no
  OPLUS_FEATURE_INPUT_BOOST_V4=no
  OPLUS_FEATURE_HEALTHINFO=no
  OPLUS_FEATURE_UXIO_FIRST=no
  OPLUS_FEATURE_TASK_CPUSTATS=no
  OPLUS_FEATURE_CPU_JANKINFO=no
)

# Replace the dangling symlinks with empty real dirs: init/Kconfig and
# block/Kconfig still `source` them even with the features off.
for d in kernel/sched_assist kernel/tuning block/uxio_first; do
  if [ -L "$d" ] || [ -f "$d" ]; then rm -f "$d"; fi
  mkdir_real "$d"
  [ -f "$d/Kconfig" ]  || printf '# placeholder: feature disabled\n' > "$d/Kconfig"
  [ -f "$d/Makefile" ] || printf '# placeholder\n' > "$d/Makefile"
done

# Repair any remaining dangling vendor links and stub whatever Kconfig files
# the tree still references but does not ship.
echo "--- sanitizing OPlus kernel tree ---"
python3 "$ROOT/ci/sanitize_oplus_tree.py" "$KERNEL_DIR" || {
  echo "::error::kernel tree sanitizer failed"
  exit 1
}
echo "--- sanitizer done ---"

if [ ! -d KernelSU-Next/.git ]; then
  git clone --depth=1 --single-branch --branch "$KSU_REF" "$KSU_REPO" KernelSU-Next
else
  git -C KernelSU-Next fetch --depth=1 origin "$KSU_REF" && git -C KernelSU-Next checkout FETCH_HEAD
fi
echo "KSU HEAD: $(git -C KernelSU-Next rev-parse HEAD)"

rm -rf drivers/kernelsu
# absolute symlink: survives any cwd, no realpath dependency
ln -sfn "$KERNEL_DIR/KernelSU-Next/kernel" drivers/kernelsu
ls -ld drivers/kernelsu
test -f drivers/kernelsu/Kconfig || { echo "KSU Kconfig missing"; exit 1; }

grep -q 'kernelsu' drivers/Makefile || echo 'obj-$(CONFIG_KSU) += kernelsu/' >> drivers/Makefile
grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || \
  sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig
tail -2 drivers/Makefile
echo "::endgroup::"

# ---------------------------------------------------------------- defconfig
echo "::group::defconfig"
DCFG="arch/arm64/configs/$DEFCONFIG"
test -f "$DCFG" || { echo "defconfig not found: $DCFG"; ls arch/arm64/configs/vendor; exit 1; }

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

# 4.19 is non-GKI. KSU_KPROBES_HOOK refuses kernels below 5.10, so the
# syscall-table hook is the correct path for kona.
add_cfg CONFIG_KSU y
add_cfg CONFIG_KSU_MANUAL_HOOK n
add_cfg CONFIG_KSU_SYSCALL_TABLE_HOOK y
add_cfg CONFIG_KALLSYMS y
add_cfg CONFIG_KALLSYMS_ALL y
# keep "4.19.157-perf+" so vendor module vermagic still matches
add_cfg CONFIG_LOCALVERSION '"-perf"'

# KernelSU overlayfs mounting needs redirect_dir on 4.x; the stock defconfig
# leaves it off. Harmless for the rest of the system.
add_cfg CONFIG_OVERLAY_FS_REDIRECT_DIR y
add_cfg CONFIG_OVERLAY_FS_REDIRECT_ALWAYS_FOLLOW y

grep -E '^CONFIG_(KSU|KALLSYMS|LOCALVERSION|OVERLAY)' "$DCFG"
echo "::endgroup::"

# ---------------------------------------------------------------- build
echo "::group::configure"
MAKE_COMMON=(O="$OUT_DIR"
  CC=clang
  CLANG_TRIPLE=aarch64-linux-gnu-
  CROSS_COMPILE=aarch64-linux-gnu-
  CROSS_COMPILE_ARM32=arm-linux-gnueabi-
  "${KSU_FEATURE_OVERRIDES[@]}")

make "${MAKE_COMMON[@]}" "$DEFCONFIG"

# enforce after defconfig merge
./scripts/config --file "$OUT_DIR/.config" -e KSU -e KSU_SYSCALL_TABLE_HOOK
./scripts/config --file "$OUT_DIR/.config" -e KALLSYMS -e KALLSYMS_ALL
./scripts/config --file "$OUT_DIR/.config" -d KSU_MANUAL_HOOK
./scripts/config --file "$OUT_DIR/.config" --set-str LOCALVERSION "-perf"

make "${MAKE_COMMON[@]}" olddefconfig

grep -E '^CONFIG_(KSU|KALLSYMS|LOCALVERSION|MODULE_SIG_FORCE|MODVERSIONS)' "$OUT_DIR/.config"
echo "::endgroup::"

echo "::group::compile"
make -j"$(nproc)" "${MAKE_COMMON[@]}" Image.gz Image
echo "::endgroup::"

# ---------------------------------------------------------------- pick image
echo "::group::collect"
BOOT_DIR="$OUT_DIR/arch/arm64/boot"
ls -la "$BOOT_DIR" | head -20

KIMG=""
# CONFIG_BUILD_ARM64_APPENDED_DTB_IMAGE is not set on kebab: the DTB lives in
# the dtbo partition, not appended to the kernel. So Image.gz is the target.
for c in "$BOOT_DIR/Image.gz-dtb" "$BOOT_DIR/Image.gz" "$BOOT_DIR/Image"; do
  [ -f "$c" ] && { KIMG="$c"; break; }
done
[ -n "$KIMG" ] || { echo "no kernel image produced"; exit 1; }
echo "kernel image: $KIMG ($(stat -c%s "$KIMG") bytes)"
cp "$KIMG" "$ART_DIR/$(basename "$KIMG")"
echo "::endgroup::"

# ---------------------------------------------------------------- AK3 zip
echo "::group::anykernel3"
cd "$ROOT"
[ -d AnyKernel3 ] || git clone --depth=1 https://github.com/osm0sis/AnyKernel3.git
cd AnyKernel3
rm -rf .git
cp "$KIMG" "./$(basename "$KIMG")"

cat > anykernel.sh <<'AK'
### AnyKernel3 Ramdisk Mod Script
## OnePlus 8T (kebab) — ColorOS 13.1.0.186 / Android 13

properties() { '
kernel.string=KernelSU-Next for OnePlus 8T (ColorOS 13.1.0.186)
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

# A/B device: boot only
BLOCK=/dev/block/bootdevice/by-name/boot;
IS_SLOT_DEVICE=1;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

. tools/ak3-core.sh;

split_boot;
flash_boot;
AK

ZIP="$ART_DIR/KernelSU-Next-kebab-OOS13.1.0.186-$(date +%Y%m%d).zip"
rm -f "$ZIP"
zip -r9 "$ZIP" . -x '.git/*' '*.zip' >/dev/null
echo "ak3 zip: $ZIP ($(stat -c%s "$ZIP") bytes)"
echo "::endgroup::"

echo "::group::artifacts"
ls -la "$ART_DIR"
echo "::endgroup::"
