# OnePlus 8T (kebab) KernelSU-Next 内核构建

给 **一加 8T / KB2000 / ColorOS 13.1.0.186 (CN01) F.73 / Android 13** 编译内建
KernelSU-Next 的内核。

## 为什么必须编内核

| 约束 | 实测值 | 后果 |
|---|---|---|
| `CONFIG_MODULE_SIG_FORCE` | `y` | 内核强制模块签名，外来 `.ko` 一律拒绝加载 → **LKM 模式不可用** |
| `CONFIG_MODVERSIONS` | `y` | 模块 CRC 校验，内核必须与厂商模块同源编译 |
| 内核版本 | `4.19.157-perf+` | non-GKI，KernelSU 官方 v1.0 起已放弃支持 |
| `CONFIG_KSU_KPROBES_HOOK` | 要求内核 ≥ 5.10 | 本机 4.19 **必须**走 `KSU_SYSCALL_TABLE_HOOK` |

网上现成的 kebab KSU 包（lineage-20 / 22.2 / 23.2 那些）全部基于 LineageOS 内核，
刷到官方 ColorOS 13 上必然无法开机。

## 仓库结构

```
.
├── .github/workflows/build.yml      # GitHub Actions 工作流
└── ci/
    └── build-kebab-ksu.sh           # 实际构建脚本
```

## 用法

1. 建一个空仓库，把这两个文件按上面的路径放进去并提交。
2. 打开 **Actions → Build KernelSU-Next kernel for OnePlus 8T (kebab) → Run workflow**。
3. 等 40–90 分钟，下载产物 `kebab-ksu-kernel`：
   - `Image.gz-dtb` — 裸内核镜像
   - `KernelSU-Next-kebab-OOS13.1.0.186-<日期>.zip` — AnyKernel3 卡刷包

## 关键设计说明

- **源码分支** `oneplus/sm8250_t_13.1_op8`：与真机 `kona-perf_defconfig` 逐项比对，
  enabled 符号值差异为 **0**，是唯一匹配的 OnePlus 官方分支。
- **工具链** clang 10.0.7（`clang-r353983c`）：真机内核由该版本编译，
  匹配它才能让 `vermagic` 和 modversions CRC 与厂商模块对齐。
- **`CONFIG_LOCALVERSION="-perf"`**：保持 `4.19.157-perf+` 的版本串不变。
- **不重新打包 boot.img**：改用 AnyKernel3 在 recovery 里就地替换内核，
  保留原 ramdisk 与 AVB 结构，风险远低于自建 boot.img。
- **`do.modules=0`**：不碰 `/vendor/lib/modules`，避免签名/CRC 不匹配导致 WiFi、音频等异常。

## 刷入前必读

- 先备份原厂 boot：`fastboot flash boot stock_boot.img` 是唯一回滚手段。
- 设备当前的 boot 分区备份应从 **本机 payload 提取**，不能跨版本混用。
- 若刷入后卡开机，长按电源 + 音量减进 bootloader，刷回原厂 boot 即可恢复。
