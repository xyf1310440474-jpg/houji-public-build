# 更新日志

本文件记录 houji-bore-kernel 的变更。格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)。

## [Unreleased] — 2027-01-01（模块 v1.20.0：单刷 boot + 7.3/7.4 回移 + BBRv3/ROCCET + MGLRU 开机启用）

### Added（新增）
- 内核 0028–0036：移植 DesireKiss 的 Linux 7.3/7.4 回移（MGLRU 代码页优先保护、zsmalloc 锁外释放、F2FS/futex/uclamp 修复、17 项 v7.4 稳定性）
- 内核 0035：新增 ROCCET 拥塞控制；BBRv3 换成 KABI 安全版（含 GENKSYMS 保护，KMI 零漂移）
- 内核 0037–0041：Zstd v1.6.0 回移 + 4 个性能补丁（F2FS 拥塞 6ms、min_fsync 20、clear_page 16B、RCU WQ_UNBOUND）
- 单刷 boot：内核对 zram/zsmalloc 返回 -EEXIST，vendor_boot 100% 不动；新增 GKI KMI/ABI 零漂移门禁
- 模块开机自动启用 MGLRU（HyperOS 关掉后写回 0x3），TCP 拥塞优先 bbr3

### Changed（变更）
- 打包从 boot+vendor_boot 双镜像改为仅 boot.img；模块 v1.19.0 → v1.20.0（versionCode 12000）


## [Unreleased] — 2026-12-31（模块 v1.19.0：分层压缩回归 + 前台事件防抖 + 配置迁移）

### Added（新增）
- 内核 0020：Pulse memcomp 底座补回分层压缩（直接回收 LZ4 / 后台 ZSTD）；模块 WebUI 与 CLI 恢复「分层压缩」开关（`tweaks memcomp tiered 0|1`）
- 模块开机自动迁移清理旧配置键 `MEMCOMP_SDDC` / `MEMCOMP_COMPRESSOR`

### Fixed（修复）
- `fg` 事件守护只认 `resumeTopActivity` 终态，避免瞬态事件覆盖前台包名；`freq` 守护游戏退出滞后 20 秒，消除游戏档位反复切换
- `tweaks memcomp status` 补换行，不再把压缩器与池状态粘在一起

### Changed（变更）
- 模块 v1.18.0 → v1.19.0（versionCode 11900）。

## [Unreleased] — 2026-12-31（模块 v1.18.0：memcomp 整体改用 Pulse Kernel 源码）

### Changed（变更）
- memcomp 核心与 zsmalloc 同步为 Pulse Kernel（ltcdz5，GPL-2.0-only）版本（含主动回收、锁外释放、分片压缩等）
- 删除冲突的自研定制：LZ4KD 编解码、SDDC 去重/差分、per-page codec、分层压缩；保留并重新加到 Pulse 底座上的互补项：ZSTD 等级（zstd_level）、ZMS 冷页回写策略（限额/统计）
- 开启 `CONFIG_MEMCOMP_PROACTIVE_CONTROLLER=y` 与 `CONFIG_MEMCOMP_DEBUG_STATS=y`（主动回收控制器：16%/20% 水位、PSI 45/12、冷却/退避）
- 模块：去掉压缩算法/分层压缩/SDDC 开关与 UI；新增「主动回收」开关（`tweaks memcomp proactive 0|1`）；保留「ZSTD 等级」「ZMS 冷页回写」「回写缓冲」；回写 swapfile 仍由模块创建挂载
- 模块 v1.17.0 → v1.18.0（versionCode 11800）。

## [Unreleased] — 2026-12-30（模块 v1.17.0：SDDC 停用 + ZMS swapfile 修复 + 限额补齐）

### Changed（变更）
- 停用 SDDC 去重/差分：默认配置改为 `MEMCOMP_SDDC=0`，开机套用强制写 0；WebUI 开关置灰不可点；CLI `tweaks memcomp sddc` 提示已停用
- 模块 v1.16.2 → v1.17.0（versionCode 11700）。

### Fixed（修复）
- ZMS swapfile 创建失败：旧 swapfile 若带 `swapfile_t` SELinux 标签，`dd` 覆盖写不进去（留 0 字节文件 → swapon 失败）；改为先 `rm -f` 再重建
- ZMS 日志错打 `$_f`（被 `log()` 覆盖）改为 `$_zmsf`
- 内核：`memcomp_zms_limit_entries()` 也挂到 drain 写回配额上（原先只在 reclaim 预算入口生效）；`storage.h`/`swapoff.h` 的 codec 上限从 `MC16_CODEC_DELTA` 放宽到 `MC16_CODEC_LZ4KD`
### 功耗优化（r4：守护降开销）
- 前台应用改为共享缓存 `state/fg`（TTL 3s，灭屏 30s）：`freq`/`smart` 不再各自每 2~3 秒 `dumpsys activity`，改为读缓存
- 守护灭屏降频：freq 30s、smart 30s、gpu 30s、thermal 15s；亮屏恢复原轮询
- 亮屏判断改为读 `/sys/class/drm/card0-DSI-1/dpms`（零 fork）
- 新增 `fg` 事件守护：常驻 `logcat -b events -s wm_set_resumed_activity`，切应用时实时更新 `state/fg`（零轮询，替代 dumpsys）；守护掉线由 watchdog 自动拉起
- WebUI「ZMS 回写缓冲」上限从 2048 MB 扩展到 4096 / 8192 / 16384 MB

## [Unreleased] — 2026-12-30（模块 v1.16.2：ZMS 回写 swapfile 由模块托管）

### Added（新增）
- `MEMCOMP_ZMS_SWAP_MB`（默认 512，0=不建）：模块开机自动创建 swapfile + `mkswap` + `swapon`（路径 `/data/adb/houji-tweaks/swapfile`）
- WebUI 新增「ZMS 回写缓冲」下拉（不建 / 256 / 512 / 1024 / 2048 MB）；CLI `tweaks memcomp zms_swap <MB>`
- `tweaks json` 的 memcomp 增加 `zms_swap_mb`

### Fixed（修复）
- 新增的 swapfile 函数误用 `_f`（被 `log()` 覆盖成 "perf"）导致 swapfile 建到当前目录；改用 `_zmsf`

### Changed（变更）
- 模块 v1.16.1 → v1.16.2（versionCode 11602）。

## [Unreleased] — 2026-12-30（模块 v1.16.1：memcomp 开关进模块并持久化 + SDDC 开关）

### Added（新增）
- WebUI 新增「SDDC 去重/差分」开关；CLI 新增 `tweaks memcomp sddc 0|1`
- 配置项 `MEMCOMP_TIERED` / `MEMCOMP_ZSTD_LEVEL` / `MEMCOMP_SDDC` / `MEMCOMP_ZMS`：WebUI/CLI 切换会写入 config.conf
- 开机（service.sh）和「应用全部配置」时自动按配置套用这四项，重启不再丢

### Changed（变更）
- 模块 v1.16.0 → v1.16.1（versionCode 11601）。

## [Unreleased] — 2026-12-30（模块 v1.16.0：memcomp 新特性 + ADIOS 选项）

### Added（新增）
- WebUI「系统调优」新增：分层压缩开关（tiered）、ZSTD 等级选择（1~3）、ZMS 冷页回写开关；一行摘要显示分算法压缩率（codec_stats）与 SDDC 去重/差分计数、ZMS 已写量
- `tweaks memcomp tiered 0|1`、`tweaks memcomp zstd_level 1|2|3`、`tweaks memcomp zms 0|1` 三个子命令
- `tweaks json` 的 `memcomp` 对象新增 `tiered`、`zstd_level`、`codec_stats`、`sddc`、`zms` 字段（旧内核无节点时优雅为 null/空）
- 性能调优 IO 调度器新增 `adios` 选项（需内核 CONFIG_MQ_IOSCHED_ADIOS）

### Changed（变更）
- 模块 v1.15.3 → v1.16.0（versionCode 11600）。

## [Unreleased] — 2026-12-28（模块 v1.15.3：smart 守护不再刷 /proc 读失败日志）

### Fixed（修复）
- smart 守护绑核时 `/proc/<pid>/task/<tid>/comm` 刚好消失会刷 `can't open ... No such file or directory` 日志（单文件攒到 7.3MB / 9.5 万行）；改用 `{ read ...; } 2>/dev/null || continue` 包一层，把 shell 自己的重定向报错也压掉。

### Changed（变更）
- 模块 v1.15.2 → v1.15.3（versionCode 11503）。

## [Unreleased] — 2026-12-27（模块 v1.15.2：GPU 守护感知系统 thermal_pwrlevel）

### Fixed（修复）
- GPU 守护/状态把系统 kgsl `thermal_pwrlevel` 纳入 ceiling：系统热控压档时守护不再误以为高频地板生效（此前 3 档降压表下系统封顶 520MHz，守护日志仍报 700MHz）；`gpu.ceiling`、`tweaks status` 温控段和 WebUI 温控提示同步显示该上限。

### Changed（变更）
- 模块 v1.15.1 → v1.15.2（versionCode 11502）。

## [Unreleased] — 2026-12-27（模块 v1.15.1：memcomp 压缩比/压缩算法显示 + 隐藏失效 zram 项）

### Added（新增）
- WebUI「系统状态」在 memcomp 内核下显示 `memcomp 压缩比`（stat 前两列 原页/压缩后 比值），原先固定显示 `zram 压缩比 --`。
- 「系统调优」的 `ZRAM 算法` 行在 memcomp 下改读 `/sys/kernel/mm/memcomp/compressor`（显示 zstd 等），标签随内核显示为 `压缩算法`。
- `tweaks status` 增补 memcomp 压缩池状态与压缩器一行。

### Changed（变更）
- 后端 `tweaks json` 的 `memcomp` 对象新增 `ratio` 字段。
- memcomp 内核下隐藏「ZRAM 自动回写」开关行（zram 不存在时该守护本来就不会启动，开关是空转的）；「系统调优」说明文案的「zram 换页策略」改为「内存换页策略」。
- `tweaks apply` 的 [6/8] 在 memcomp 内核下改报 memcomp 压缩器（原显示 ZRAM 算法：未知）。
- 模块 v1.14.0 → v1.15.1（versionCode 11501）。

## [Unreleased] — 2026-12-14（模块 v1.12.0：R4 + ZRAM LZ4KD 设置）

### Added（新增）
- 附加模块新增 ZRAM 算法设置：支持原厂默认、lz4kd、zstd、lz4、lzo-rle；开机完成后按配置切换，带回读校验与失败回退。
- WebUI 系统调优页新增 ZRAM 算法下拉框，切换前提示会临时关闭 zram。

### Changed（变更）
- 内核构建链保留 LZ4 官方 CRC 还原，修复 LZ4KD 补丁栈导致 HyperOS 厂商模块拒载卡第一屏的问题。
- 模块 v1.11.0 → v1.12.0（versionCode 11200）。

## [Unreleased] — 2026-12-03（模块 v1.11.0：清理 memcomp UI + f2fs GC + SUSFS 对齐）

### Added（新增）
- **`tweaks f2fs-gc` 实际实现**：此前只在帮助文本里存在、代码未实现。现对
  `/sys/fs/f2fs/*/gc_urgent` 写 1 触发紧急 GC，30 秒后自动恢复 0（后台子进程
  定时恢复，命令立即返回）。建议息屏时使用。

### Removed（移除）
- **memcomp 内存压缩 WebUI 卡片**：干净路线内核无 `CONFIG_MEMCOMP`，该卡片永远
  显示「未启用」，属废件。整卡 + 相关 JS（下拉框、渲染、事件绑定、demo 分支）一并删除。

### Changed（变更）
- **SUSFS uname 伪装对齐官方 157 内核**：`SUSFS_RELEASE` / `SUSFS_VERSION` 从
  6.1.138（g0c3d559bcd85-ab14529422）更新为 6.1.157
  （g14047afecd8b-ab16012876，`#1 SMP PREEMPT Tue Aug  4 11:44:32 UTC 2026`）。
- 模块 v1.10.0 → v1.11.0（versionCode 11100）。

## [Unreleased] — 2026-12-03（模块 v1.10.0：memcomp 新特性）

### Added（新增）
- **memcomp 内存压缩卡片**（需 memcomp 版内核）：显示当前压缩器与压缩池状态，
  支持在线热切 lz4/zstd（写 `/sys/kernel/mm/memcomp/compressor`，新压入页走新
  算法、已压页保留原解码器，重启恢复内核默认）。内核未启用 memcomp 时显示
  「未启用」并保留 zram 只读信息。

### Removed（移除）
- **zram 压缩算法切换**：OS4/Android 17 上动 zram comp_algorithm 会无限重启
  （4c 实锤），该功能彻底移除；zram 状态改为只读展示。

### Changed（变更）
- 内核名 `-houji-BORE-R3` → `-houji-BORE-R4`（memcomp 版批次）。
- 配置项 `ZRAM_ALGO` → `MEMCOMP_COMPRESSOR`；CLI `tweaks zram set` →
  `tweaks memcomp set lz4|zstd`；模块 v1.9.1 → v1.10.0（versionCode 11000）。

## [Unreleased] — 2026-12-02（模块 v1.9.1 / 内核 R3：禁用 zram 压缩算法改动）

> 4c 实锤：OS4 / Android 17 上只要动 zram 压缩算法就必然无限重启。
> 成品内核（BakaSU 35258 / 6.1.157，官方 -mi）默认 lzo-rle 不动算法可正常开机。

### Fixed（修复）
- 移除内核构建链的 ZRAM LZ4 补丁栈与算法/后端 defconfig 注入，保持内核官方默认。
- 模块 zram 切换加硬门禁，一律拒绝写 comp_algorithm/reset，保持系统默认 lzo-rle；
  只读状态显示保留，WebUI 不报错。

### Changed（变更）
- 内核名 `-houji-BORE-R2` → `-houji-BORE-R3`，模块 v1.9.0 → v1.9.1。

## [Unreleased] — 2026-11-30（模块 v1.9.0：守护自愈 + 温度显示健壮化）

### Added（新增）
- **守护看门狗自愈**：`lib/watchdog.sh` 每 30s 检查 gpu/thermal 守护，掉线且
  功能开关开启时自动拉起。此前守护被系统清理后最长 4.5 小时无人恢复，
  用户需手动重启守护；现在开机后无需手动干预。
- 看门狗自适应间隔：开机后前 10 分钟（被清理高风险窗口）30s 短间隔，
  之后放宽到 300s，每次检查零 fork，长期开销可忽略。
- 新增配置项 `ENABLE_WATCHDOG`（默认 1），设 0 可彻底关闭自愈。

### Changed（变更）
- 内核名 revision：`-houji-BORE-R1` → `-houji-BORE-R2`（刷入后 `uname -r`
  以 R2 结尾，用于区分本轮 swap 修复 + 模块 v1.9.0 的刷机包）。

### Fixed（修复）
- **WebUI GPU 温度偶发显示 `7704578°C`**：某 thermal_zone 偶发吐原始垃圾
  读数。后端在毫度换算前丢弃 >200000 的非法读数；前端仅在 5~150°C 区间
  采信，异常值显示 `--` 且不再污染温度进度条。
- service.sh 导出 `MODDIR`，看门狗子进程可正确继承模块路径。

## [Unreleased] — 2026-11-28（内置 tweaks 模块 + 跟随 BakaSU 最新）

> 重新构建即自动带上 BakaSU main 分支 11-28 的最新内核修复（构建链从
> `Baka-SU/BakaSU/main` 的 setup.sh 拉取，无锁版本）。上游最新 release 仍是
> v4.2.0-rc3（9-22），rc3 之后有 33 个内核提交、32 个管理器提交尚未发版。

### Added（新增）
- **tweaks 模块内置进内核刷机包**：`module/` 目录随仓库版本控制，构建时注入
  AnyKernel3 的 `tweaks-module/`，并在 `anykernel.sh` 末尾追加安装调用。刷内核
  即同时安装 houji-bore tweaks 模块，无需再单独刷一次模块 zip。
- 安装脚本 `scripts/tweaks_embed/install_tweaks.sh`：写入
  `/data/adb/modules/houji_tweaks/`（同时写 `modules_update/` 供管理器接管），
  设置权限、生成短路径软链、清理安装钩子。

### 行为约定
- **已有配置保留**：`/data/adb/houji-tweaks/config.conf` 存在时不覆盖，只在缺失时
  用 `default.conf` 生成默认配置。
- **可被单独刷模块覆盖**：内置安装与单独刷模块 zip 使用同一模块 id
  (`houji_tweaks`)，后者仍可正常覆盖内置版本。

## [Unreleased] — 2026-11-22（ZRAM 优化栈启用，本地未推送）

> 真机（小米 14 / houji，6.1.138）实测发现：仓库早有 LZ4KD + NEON 优化栈，但入口开关
> `use_zram` 默认 false，从未编译进内核（`/proc/crypto` 无 lz4k/lz4kd、写回 not set）。

### Changed（变更）
- **`use_zram` 默认 `false → true`**（`kernel-custom.yml`）：根因开关，之前 build.yml 收到的
  一直是 false，LZ4KD/NEON 补丁栈从未启用。现在默认构建即带上优化栈；描述同步更新。

### Added（新增）
- **冷页写回能力**（`config/zram.config`）：新增 `CONFIG_ZRAM_WRITEBACK=y`，编译期打开
  zram 写回能力（运行时是否指定 `backing_dev` 由用户决定，默认不配置、零风险）。
- **ZRAM 优化方案文档**：[`docs/zram-optimization.md`](docs/zram-optimization.md)——真机证据、
  改动说明、与 v1.4 运行时模块的算法分工、CI 构建与刷机步骤、验证清单、风险回退。

### 未改（刻意）
- zram 默认算法仍为 lzo-rle（不动 `CONFIG_ZRAM_DEF_COMP_*`，规避 Kconfig choice 与厂商
  defconfig 冲突）；算法切换交给 houji-bore-tweaks 模块在运行时做（有安全闸门 + 失败回滚）。

## [Unreleased] — 2026-11-21（本地优化，尚未推送上游）

> 这一节是 2026-11-21 的代码审查优化，均以独立 commit 提交，见 git log。
> 每条都做了可核验的验证（语法检查 / YAML 解析 / 逻辑模拟）。

### Fixed（修复）
- **SUSFS uname 伪装已验证生效**（P0-1 核实结论）：实机确认 BakaSU 内置 SUSFS 管理器
  提供运行时下发（持久化配置 `ksu_susfs config uname add`），重启后 `uname -r` 与官方
  boot.img 值逐字一致（`g0c3d559bcd85-ab14529422`）。故**无需**额外 susfs-init 模块，
  避免重复下发冲突。README 的 SUSFS 章节记录了完整配置与验证方法。
- **README 自相矛盾的 uname 说法**：原 BORE 章节写 `...houji-BORE-R1`、SUSFS 章节写官方伪装值，
  未说明两者关系。现已明确：真实值 vs 伪装值的区别、伪装需装模块才生效、验证内核身份的可靠方法。

### Added（新增）
- **CI 自动发布 Release + SHA256**（P0-2）：`kernel-custom.yml` 新增 `publish-release` job，
  构建成功后自动下载产物、计算 SHA256（生成 `SHA256SUMS.txt`）、用 softprops/action-gh-release 发版。
  此前 Release 正文写了 SHA 但 assets 为空，产物只在 Actions artifact 里。新增 `publish_release` 输入开关（默认开）。
- **BORE 场景预设**（P1-3）：[`scripts/houji/bore-profiles/`](scripts/houji/bore-profiles/) 提供
  省电 / 均衡 / 游戏三套参数 + KSU 开机模块，参数值取自 BORE 补丁实现语义，可通过
  `/data/adb/bore_profile` 持久化选择。
- **CHANGELOG**（本文件）：建立版本追溯。

### Changed（变更）
- README 刷机章节补充 `sha256sum -c SHA256SUMS.txt` 校验步骤，以及 SUSFS 伪装模块的安装指引。

---

## [1.0] — 项目初始基线

> 上游基线快照，来源于 `xyf1310440474-jpg/houji-bore-kernel` main 分支 2026-11-21 状态
> （本地基线 commit `b004410`）。以下为此前已存在的功能，非本次优化新增。

### 内核基线
- Linux 6.1.138 GKI，KMI `android14-11`（小米 14 / houji / SM8650 / 骁龙 8 Gen 3）
- 基于 LingLuo17/AnyKernel3 构建链，clang LTO
- 其它：MGLRU、UCLAMP、FQ qdisc

### 调度器
- BORE v7.0.0（CFS KABI-safe，Masahito Suzuki；android14-6.1 backport 由 dikafarabian/workbench 提供）
- 设计原则：只改 CFS 调度算法本身，不抢高通 WALT、HyperOS miperf2/perf2-hal/powerkeeper 的 sysfs 控制权

### Root / 隐藏
- BakaSU（KernelSU 变体）
- SUSFS v2.4.0（GKI），内核内置 + 管理器内置 SUSFS 管理界面

### 安全
- CVE-2026-43499 补丁（多内核版本，见 `security_patch/`）

### 构建系统
- GitHub Actions 多版本 workflow（android12~17 / 5.10~6.18）
- 入口 `kernel-custom.yml`，`build.yml` / `get-manager.yml` 可复用
- zram LZ4 NEON、bbg、net 增强等可选组件
