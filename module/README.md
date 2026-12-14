# houji-bore tweaks v1.6.0 变更

> **⚠️ adb push 手动更新必须恢复 SELinux 标签**（v1.6.0 部署时踩过的坑：push 后 WebUI 全部标签变成
> `adb_data_file`，管理器读不了模块配置界面直接消失）。push 完必须执行：
>
> ```sh
> su -c 'chcon -R u:object_r:system_file:s0 /data/adb/modules/houji_tweaks /data/adb/houji-tweaks'
> ```
>
> 注意**不要用 `restorecon -R`**——它按 AOSP 默认规则会把本已正确的 `system_file` 反改成 `adb_data_file`，越修越坏。

> **新增可选 target_loads 升频曲线**：借鉴 Scene 的 WALT target_loads 思路（频率点已换算到本机硬件可用档），
> 独立于 freq 天花板——天花板钉死上限，曲线决定上限内的升频节奏。四组 policy 全覆盖。
> - 开关 `ENABLE_TARGET_LOADS`，**默认关**；WebUI 在「CPU 内联调频」卡片下的「升频曲线」开关。
> - 进游戏写曲线、退出/关闭还原为原厂（本机是 `0`）；内核会按当前 scaling_max 自动缩放写入值（跟随系统墙、只压不抬）。
> - 曲线值格式用下划线代替空格（`80_1708800:85_2131200:90` → 写入时还原空格），避开配置加载的 eval 引号问题。
> - 四档各有四组曲线：`FREQ_TL_{PS|BL|PF|FT}_P{0|2|5|7}`。CLI：`tweaks feature targetloads 0|1`、`tweaks freq tl game|restore`。
> - 不好用随时关掉即可，关时立刻还原，不留残留。

---

# houji-bore tweaks v1.5.2 变更

> **清理开关/功能重复**：继 v1.5.1 把 freq 改成「档位即开关」后，BORE 和 ZRAM 也同款处理。
> - BORE：删 `ENABLE_BORE`，`BORE_PROFILE` 取 `default`（系统默认，不写 sched_burst_*，把调度交还内核）或 `upstream`（上游 v7 默认参数）。旧档位名 balance/gaming/battery 本来就被 apply_bore 忽略，迁移时统一成 upstream。
> - ZRAM：删 `ENABLE_ZRAM`，`ZRAM_ALGO` 取 `default`（原厂 lzo-rle，不接管）或具体算法。WebUI 算法下拉第一项即「原厂默认」。
> - `lib/gpu.sh` 守护里清掉已删除的 `ENABLE_CPUSET`/cpuset 调用和重复的 `apply_bore`——GPU 守护只管 kgsl 频率，绑核归 freq、调度归 BORE/内核，三者不再互相下发。
>
> 这样每个功能只有一套控件：SUSFS/GPU/温控/PERF/INFO 各一个真开关，BORE/ZRAM/freq 各一个档位下拉（档位即开关）。

# houji-bore tweaks v1.5.0-freq 变更

> **新增「CPU 内联调频」**（最初内部代号 n1，v1.5 起统一改名为 freq）：
> 不依赖 Scene / FAS，直接写 cpufreq 四组 policy 的上限（8Gen3：policy0/2/5/7），
> 检测到游戏前台会自动切档并把 top-app 绑到 `2-4,7`，退出还原原厂。
> 策略是**跟随系统墙 / 只压不抬**——只把频率压到不超过档位目标，绝不顶高系统
> 温控当前压低的值，所以不会和温控打架。档位即开关：default=系统默认（不接管），
> 另有 powersave / balance / performance / fast，均衡档起步。配置键 `FREQ_*`，
> 游戏名单复用 GPU 模块的 `GPU_GAME_PKGS`（一份名单两处用）。
>
> **v1.5.1**：去掉 `ENABLE_FREQ` 独立开关，开关合并进档位——选 default 即原来的关。
> WebUI 删掉调频开关，只留档位下拉；切档时自动启停守护、退出游戏态还原原厂。
>
> 实测（Xiaomi 14 / houji，晶核）：游戏内 cpuset 切 `2-4,7`、policy5 由 1.824G 压到 1.612G，
> CPU 温度约 64.8℃；退出后正常还原。守护进程名 `tweaks __daemon freq`，
> CLI `tweaks freq status|profile|game|normal|apply|restore`。
>
> **命名**：功能标识由 n1 全面改为 freq（进程/命令/配置键/库文件 `lib/freq.sh`/JSON 字段），
> WebUI 卡片显示「CPU 内联调频」。WebUI exec 段保留的 n1/n2/n3 是 KernelSU 的 API 形态名，与本功能无关。
> 另修复 WebUI 一处自带 bug（`PROFILE_TEXT[p]` 中 p 未定义，导致页面一直报「状态数据解析失败」）。

# houji-bore tweaks v1.4.0 变更

> v1.4.0 **移除 BORE 自定义档位（battery/gaming）**，回归上游 v7 默认参数。
> 理由：上游 BORE 只提供默认参数(offset24/scale1536/smooth1/cache75ms)，
> 自定义 gaming 档(16/2048/0) 虽更跟手但耗电上升，且 BORE 只调优先级不调频率，
> 无法解决 CPU7 满载高频的功耗问题——保留两档意义不大。
> 现在：apply_bore 统一应用上游默认；进游戏不再切 BORE 档（保持用户档位不变）；
> WebUI 移除档位选择按钮，BORE 卡片改为状态说明。cpuset/GPU自适应/zram 不受影响。

# houji-bore tweaks v1.3.9 变更

> v1.3.9 自适应地板升级为**双信号状态机**（参考 iamlooper/Android-Enhancer 思路）：
> - 信号：GPU busy + CPU 利用率(/proc/stat 差分) 融合，各做 0.6/0.4 平滑，
>   score = GPU×0.6 + CPU×0.4。不再只看单一 gpu_busy。
> - 分时防抖：升档连续1轮(快跟手)、降档连续3轮(慢防抖)，替代统一 hold。
> - 温度保护：GPU 温度 >= GPU_ADAPT_TEMPMAX(默认80C) 强制降一档，
>   防止火影这类长时游戏高温锁频。
> - 前台游戏识别、cpuset、BORE、固定地板默认值均不变。

# houji-bore tweaks v1.3.8 变更

> v1.3.8 修复 **GPU 自适应地板实测负优化**（火影 16 分钟实测）：
> 旧逻辑用「档差>=2」迟滞，在 3 档频率表里把回落卡死——busy 高时抬到
> level 0(870MHz) 后，busy 掉到个位数也因档差<2 不写，等于锁最高频，
> 温度 avg 71°C 峰值 94.7°C、费电且无帧率收益。
> 新逻辑：①滑动峰值(衰减0.8)替代单轮 busy，避免尖峰锁高频/低值误降；
> ②时间迟滞(连续 N 轮目标一致才动手，默认2轮=6秒)替代档差迟滞，不再卡死。
> GPU_ADAPT_HOLD 可调。cpuset/固定地板/BORE 均不变。

# houji-bore tweaks v1.3.7 变更

> v1.3.7 新增 **游戏 CPU 核分配（动态 cpuset）**：
> - WebUI 加开关，默认关。进游戏把 /dev/cpuset/top-app 的核掩码切到
>   大核+中核(2-6)，排除 A520 小核(0-1) 与 X4 超大核(7)；退出游戏还原原值。
> - 复用 GPU 守护的游戏生命周期（不新增守护），带掩码格式校验 + 原值备份。
> - 参考 Comet-Thread-Opt 的线程分类认知，但用动态掩码而非硬绑核，
>   与 BORE 优先级调度互补不打架。
> - 边界：top-app 是组，掩码影响所有前台进程（不只游戏），
>   但仅游戏前台时接管、退出立即还原，影响窗口很小。

# houji-bore tweaks v1.3.6 变更

> v1.3.6 新增 **GPU 自适应地板（闭环）**：
> - 地板选项新增「自适应」，把 GPU_GAME_FLOOR_MHZ 设为 adaptive 即启用。
> - 守护每轮读 gpu_busy_percentage：忙->抬档防掉帧、闲->降档省电，
>   在频率表档位间按比例映射，带迟滞（差<2档不动、每轮最多移2档）防抖。
> - 阈值可调：GPU_ADAPT_LO/HI（默认 30%/85%）、RATIO_LO/HI（25%/90%），
>   仍受温控 ceiling 约束。默认保持固定 520MHz 手感，自适应为可选。
> - 参考 GitHub iamlooper/Android-Enhancer 的 boost(strength) 比例思路 +
>   zenithblue/mkm 实测确认 gpu_busy_percentage 为可靠占用率信号。

# houji-bore tweaks v1.3.5 变更

> v1.3.5 两件事：
> 1. **新增 ZRAM 算法开关**：WebUI 加「ZRAM 算法」卡片，可切 lz4kd/zstd/lz4/lzo-rle。
>    后端 `tweaks zram status|set <算法>` + `feature zram 0|1` + apply 第6步。
>    切换走安全闸门：探测算法是否在内核支持列表 → swapoff → 改算法 → swapon →
>    失败自动回滚；默认关（ENABLE_ZRAM=0），需手动点开，不碰 backing_dev。
> 2. **修复「应用全部配置」卡死**：真机插桩定位到 perf_io 写 wbt_lat_usec 时，
>    `tr -d <节点>` 在 wbt 未启用（read 返回 EINVAL）的 toybox 上会挂起不返回，
>    apply 卡在第5步。改用 shell 内建 `read`（EINVAL 立即失败，不 fork），
>    不可读即 SKIP。CFG/调优语义不变。

# houji-bore tweaks v1.3.4 变更

> 只修一件事：WebUI 里点开关「卡得不行」。真机实测定位到根因并重做了轮询链路。

## 根因：每 6 秒一次全量状态，单次近 1.1 秒

页面原来每次轮询都跑 `tweaks json`，这个命令要探测 GPU 节点、读频率表、
getprop 设备信息、查两个守护存活、遍历 perf 备份……经 `su` 通道执行实测：

| 命令 | 耗时 |
|---|---|
| `tweaks json` | 1100 ms |
| `tweaks status` | 1600 ms |
| `tweaks fast`（新增） | **280 ms** |

关键在于 **`su` 通道下每次 fork 外部命令要 18~50 ms**（root 直接跑只要 2ms），
而 `json` 里有几十处 `$(...)` 和 `cat`/`tr`/`sed`/`awk` 调用。
6 秒一轮的轮询持续占住 WebView 的 JNI 通道，用户点开关时输入事件排在这些
exec 后面 —— 表现就是「点了半天没反应」。

## 修法

**1. 新增 `tweaks fast`（轻量状态接口）**

只读配置文件 + 几个必须实时的节点（温度、频率、占用率、守护存活），
不做 getprop、不读频率表全量、不遍历 perf 备份。280ms，约为 json 的 1/4。

**2. 页面轮询改用 fast**

首次进入和切开关后用全量 `json`，平时轮询用 `fast`。
`render()` 加了字段合并：fast 只返回会变的部分，缺的字段沿用上一次的完整数据，
页面不会因为字段缺失而空白。

**3. 后台守护定期刷新 status.txt**

新增 `info` 守护，每 60 秒在后台算一次完整状态写文件（`INFO_REFRESH_SEC` 可调）。
`tweaks status` 和出问题时的排查都直接看这个文件，不必再实时 fork。

**4. 一批「少 fork」改造（全模块生效）**

- `cfg()` 优先读 `conf_bulk` 已解析的 `C_*` 变量，不再每次 `sed | tail`
- `node_get` / `_prop` / `_dev_clean` / `gpu_avail_node` / `gpu_levels` /
  `thermal_temp_max` 全部改成写全局变量，调用方不再用 `$(...)` 包
  （`$(...)` 本身就会 fork 一个子 shell，即使函数内部全是内建命令）
- `daemon_alive` 用 `[ -d /proc/N ]` 代替 `kill -0`，用内建 read 代替 `$(cat pid)`
- `gpu_status` 的 15 处 `$(...)` 全部消除（原来 1.4 秒 → 现在 0.5 秒）
- `info_config_check` 只解压一次 config.gz，一趟遍历标记所有 CONFIG
- `gpu_levels` / `gpu_max_mhz` / `gpu_auto_floor_mhz` 共用内存缓存 `_GLV`

**5. 修一个隐藏的数据错误**

`_readf` 原来用内建 `read` 读 procfs。ash 的 `read` 是逐字节调 `read(2)` 的，
而内核 `proc_dointvec` 在 `*ppos > 0` 时直接返回 EOF —— 于是：

| 节点 | 真实值 | 原来读到 |
|---|---|---|
| `/proc/sys/vm/swappiness` | 130 | `1` |
| `/proc/sys/net/core/rmem_max` | 8388608 | `8` |
| `/proc/sys/kernel/sched_burst_penalty_scale` | 768 | `7` |

`/proc/sys/*` 下几乎所有节点都是这类整数处理器，全部改回一次读完；
sysfs 单值属性和 procfs 的 seq_file（cmdline、mm_stat）仍用内建 read 免 fork。

---

# houji-bore tweaks v1.3.3 变更

> v1.3.3 修五处「配置写了但没生效 / 生效了却是负优化」的实测缺陷。

## 一、性能调优把原厂更好的值改差（真机实测）

本机原厂 `rmem_max=16M`、`tcp_rmem` 上限 `16M`、`tcp_tw_reuse=2`，
而 v1.3.2 无脑写 `8M / 8M / 1` —— 每次开机都在**降低**网络缓冲上限、
把 TCP 复用从「强制复用」降回「安全复用」。

现在这几项改走新增的 `_perf_set_ge`（只增不减）：原厂末值已经不低于目标值
就原样保留，只在原厂更小时才提升。日志里会写「原厂 X 已不低于 Y，保持不动」。

同时 `_perf_rec` 不再记录空值备份 —— 以前 `wbt_lat_usec` 读失败会存一条空串，
`perf restore` 把空串写回节点直接 EINVAL，原厂值反而丢了。

## 二、温控 ceiling 残留把 GPU 地板永久卡在最低档

实测场景：17:02 在 68C 阈值下触发 `ceiling=2`；22:09 阈值改成 90C 后温度
再也到不了 90C，`_hot` 永远是 0，`thermal_release` 永远不执行 ——
那个 `ceiling=2` 就一直留在 state 里，把之后任何 GPU 地板 clamp 到 level 2
（520MHz），用户调高地板完全没反应，日志里一条都不提。

三处修：
- 守护启动时若 `thermal_ceiling` 存在但 `gpu_floor_lv` 不存在，直接清掉
- 循环里不再只看本进程 `_hot`，只要 state 里有 ceiling 且温度低于阈值就开始倒计时解除
- `tweaks thermal limit <C>` 改阈值时同步清旧 ceiling

## 三、短路径 `/data/adb/houji-tweaks/tweaks` 重启后变断链

`customize.sh` 里 `ln -sf "$MODPATH/bin/tweaks"` 的 `$MODPATH` 在安装期是
`/data/adb/modules_update/houji_tweaks`，重启后模块搬到 `/data/adb/modules/`，
`modules_update` 被清空 —— 软链指向不存在的路径，`tweaks status` 直接报错。
现在软链固定写最终路径 `/data/adb/modules/houji_tweaks/bin/tweaks`。

## 四、读节点只读到第一位数字（全模块最隐蔽的 bug）

`_readf` 原来用 shell 内建 `read -r x < "$节点"`。在本机 busybox ash（Android 17）下，
`read` 是**逐字节**调 `read(2)` 的，而内核 `proc_dointvec` 在 `*ppos > 0` 时
直接返回 0（EOF）—— 于是：

| 节点 | 真实值 | read 读到 |
|---|---|---|
| `/proc/sys/vm/swappiness` | 130 | `1` |
| `/proc/sys/vm/watermark_scale_factor` | 200 | `2` |
| `/proc/sys/net/core/rmem_max` | 8388608 | `8` |
| `/proc/sys/vm/dirty_ratio` | 20 | `2` |

影响面：原值备份、`perf status` 显示、`_perf_set_ge` 的比较判断全基于错值。
症状极隐蔽 —— 数字看着正常，只是少了几位，不会报错。
`tweaks perf status` 里 `swappiness = 1` 就是这个 bug 的直接表现（真实值 130）。

改成 `tr -d '\n' < "$节点"`（一次 read 系统调用读完），并保留内部空格
（`tcp_rmem` 这类三值节点需要原样）。sysfs 节点（kgsl / thermal / queue）不受影响，
但也一并走新实现，行为一致。

## 五、日志噪音：本该 SKIP 的项记成 FAIL

- `wbt_lat_usec` 在 wbt 未启用时 open 成功但 read EINVAL，以前刷 FAIL，现在记 SKIP
- `nr_requests` 在 `scheduler=none` 时由 blk-mq 统一管理、写不进去（本机实测 63 改不动），
  以前刷 FAIL，现在按调度器类型判断，none 直接 SKIP

---

# houji-bore tweaks v1.3.2 变更

> v1.3.1 只修一件事：WebUI 开关\/保存卡顿甚至卡死。
> 根因：`tweaks json` 状态采集在拼装 JSON 时用了 100+ 次 `$(...)`
> 命令替换（每个 `printf`\/`getprop` 都是一次 fork），打游戏占 CPU 时
> 单次采集 1.3~3 秒，4 秒轮询叠加后 WebView 的 JNI 通道被占满 → 整页卡死。
> 修复：加入无 fork 的 `_jq`\/`_jn`（结果写全局变量 `JV`），
> 一次性预取设备信息，最后一次 `printf` 拼完 JSON。
> 实测单次采集 1.3s → 0.5s，JSON 语义与旧版逐字段一致。
> 本版本不改任何调优参数、不改 WebUI 页面、不覆盖已有配置。
>
> v1.3.2 继续修开关/保存卡死（上一版只改了 json，没解决）：
> 真凶是 `feature thermal 1` 等开关命令里的 `daemon_kill_all` —— 对 1000+
> 个 `/proc/<pid>/cmdline` 逐个 fork `tr`+`grep`（2000+ fork），单次 11.6 秒。
> 改用 shell 内建 `read` 读 cmdline + case 匹配，扫描 76ms、开关 0.78 秒。
> 实测 `feature thermal 1`：11.6s → 0.78s。守护识别、配置、调优逻辑不变。


> v1.3 基于真机节点探测（非猜测）加入 P1 项，全部探测式：节点不存在/只读自动跳过。

| 项 | 节点 | 本机实测 | v1.3 处理 |
|---|---|---|---|
| GPU idle_timer | kgsl/idle_timer | 80 可写 | 游戏内抬到 `GPU_IDLE_TIMER_MS`(默认120)，退出恢复原值 |
| adrenoboost | devfreq/adrenoboost | 不存在 | 探测跳过，记日志 |
| force_bus_on/clk_on | kgsl/* | 只读 | 探测跳过，记日志 |
| wbt_lat_usec | queue/ | 读值为空(wbt未启用) | `_perf_set` 探测跳过 |
| MGLRU min_ttl | lru_gen/min_ttl_ms | MGLRU 关闭(enabled=0) | 仅在 MGLRU 真开时设，**绝不主动开启** |
| f2fs 紧急 GC | f2fs/*/gc_urgent | dm-49 存在 | 新命令 `tweaks f2fs-gc`：写1→30s→恢复0 |

新增命令：`tweaks f2fs-gc`（建议息屏时手动执行）。新增配置：`GPU_IDLE_TIMER_MS`。

---

# houji-bore tweaks

`houji-bore-kernel` 的附加模块：SUSFS / BORE / GPU / 温控 / 系统调优，一个模块、一份配置。

原本分散的 `susfs-init`、`bore-profiles`，以及后来的 GPU 场景、温控守门、状态面板都收在这里。
以后加功能不再新建模块，只往 `lib/` 里加一个文件。

## 为什么合并

原来的两个模块各自独立，装两个就要管两份配置、两份日志、两次升级。
合并后：

- **一份配置**：`/data/adb/houji-tweaks/config.conf`，升级模块不覆盖
- **一份日志目录**：按子功能分文件，`main.log` 只记每条的开始/结果
- **一个入口**：`tweaks status / bore / gpu / thermal / set / log / restore`
- **失败隔离**：任何一个子功能挂掉，只记一条 `FAIL`，不影响其它功能，也不会卡住开机

## 目录结构

```
tweaks/
├── module.prop           模块标识
├── default.conf          配置模板（首次开机复制到 /data/adb/houji-tweaks/config.conf）
├── customize.sh          安装钩子：权限 + 建短路径入口
├── post-fs-data.sh       阶段一：SUSFS 下发、BORE 预设（必须早）
├── service.sh            阶段二：拉起 GPU / 温控守护，写状态快照
├── uninstall.sh          卸载钩子：停守护 + 恢复 GPU/BORE 默认值
├── bin/tweaks            统一 CLI，同时是守护进程入口
├── webroot/
│   └── index.html        内置 WebUI，管理器的模块卡片点「打开」
└── lib/
    ├── common.sh         路径 / 日志 / 配置 / 节点读写 / 子功能包装 / 守护进程
    ├── freq.sh           CPU 内联调频（直写 cpufreq 上限 + 游戏 cpuset，跟随系统墙）
    ├── susfs.sh          SUSFS 运行时下发
    ├── bore.sh           BORE 场景预设
    ├── gpu.sh            kgsl sysfs 接管（游戏地板 + 上限护栏 + 退出恢复）
    ├── thermal.sh        温控守门（只写 ceiling 文件，不抢 kgsl 节点）
    ├── perf.sh           系统调优（UFS I/O + 内存/zram + TCP），可逐条还原
    └── info.sh           状态面板（含 /proc/config.gz 特性自证）
```

## 合并时必须做对的三件事

### 1. 阶段不能混

| 功能 | 阶段 | 原因 |
|---|---|---|
| SUSFS 下发 | `post-fs-data` | 必须在 zygote 起来前设好，晚了已启动的进程看不到伪装 |
| BORE 预设 | `post-fs-data` | 调度参数越早越稳定 |
| GPU 场景 | `service`（boot_completed + 5s） | 要等 miperf / GameTurbo 初始化完，否则写进去立刻被覆盖 |
| 温控守门 | `service` | 依赖 GPU 地板状态 |
| 系统调优 | `service`（一次性写入） | 纯参数，不需要守护进程，写一次就长期有效 |
| 状态快照 | `service` 末尾 | 需要系统起来才能读全 |

### 2. 子功能必须失败隔离

`run_feature` 用子 shell 执行，把 stdout/stderr 收进该功能的日志，返回码只记一笔：

```
begin susfs
ok    susfs (0s)
begin bore
FAIL  bore rc=1 (0s)
```

`post-fs-data` 里任何一个功能抛错都不 `exit`，否则可能开不了机。

### 3. 配置必须放在模块目录之外

模块升级会整个替换模块目录。配置和日志如果在 `$MODDIR` 里，升级一次全丢。
所以统一放 `/data/adb/houji-tweaks/`。

## 图形界面：开关就在模块里，不用另装 APK

KernelSU / APatch 的模块卡片上会多出一个「打开」按钮，点进去就是完整控制面板。
**Magisk 没有内置 WebUI**，Magisk 用户只能用下面的命令行。

界面上能做的事：

- 五个子功能各一个开关（SUSFS / BORE / GPU / 温控 / 系统调优），拨动即生效
- BORE 三档分段切换（省电 / 均衡 / 游戏），底下带当前档位说明
- GPU 频率地板从**本机真实频率表**里选，不是写死的数字
- 游戏包名可以「从已安装应用选择」，带搜索，不用手敲
- 温控阈值滑块 + 实时温度条（超阈值变黄、到限变红）
- 实时显示当前频率、地板、占用率、zram 压缩比、io 调度器、TCP 拥塞控制、两个守护的运行状态
- 日志抽屉，按 main / susfs / bore / gpu / thermal 分栏

### GPU 频率全部来自本机，没有任何写死的数字

频率表读 kgsl 的 `available_frequencies`，自动探测四个常见路径，再用 devfreq 目录兜底。
读到之后**按频率降序重新编号**：档位 0 = 最高频，和 kgsl 的 `pwrlevel` 语义一致。

不能直接照抄文件行号——部分内核的 `available_frequencies` 是**升序**的，
照抄会让「地板」整体写反成最低频。界面上会显示频率表读自哪个节点、共几档、最高多少 MHz，便于核对。

地板默认 `GPU_GAME_FLOOR_MHZ=0`（自动）：取本机最高档的 70%，再落到最接近的真实档位。
换机型、换内核都不用改配置。也可以指定具体 MHz，会落到本机表里最接近的一档。

**读不到频率表时拒绝设置地板**（返回失败并记日志），绝不退回档位 0——
档位 0 是最高频，误设等于把 GPU 锁死在高频上。

### 页面和脚本之间只有两个接口

故意做窄，避免 UI 和 CLI 各自演化后对不上：

| 接口 | 用途 |
|---|---|
| `tweaks json` | 机器可读全量状态。**UI 不解析任何中文文案**——`status` 的文案一改，靠 grep 的 UI 就崩 |
| `tweaks feature <名> <0\|1>` | 一个开关一次调用，改配置并**只应用这一个功能**，不重跑全部 |

### WebUI 的四个实现约束（都是踩过的坑）

1. **`ksu.exec` 的回调必须是「全局函数名字符串」**，不能传函数对象；`options` 也必须是 JSON 字符串，不能传 JS 对象。传错会在 JNI 层抛 `Java exception was raised during method invocation`，异常被 JS 的 try/catch 吞掉后表现成**界面不崩但所有值为空**——比崩溃更难查。真实签名：
   ```kotlin
   exec(cmd: String): String                                   // 单参，同步返回纯 stdout，无 errno
   exec(cmd: String, callbackFunc: String)                     // 回调名是字符串
   exec(cmd: String, options: String?, callbackFunc: String)   // options 是 JSON 字符串
   ```
   正确写法是先 `window[name] = fn`，再 `ksu.exec(cmd, '{}', name)`。单参形态没有 errno，代码里用 `; echo "__HOUJI_RC__$?"` 把退出码拼进输出再剥出来。
2. **不能用 `prompt()`**。KernelSU 的 WebView 没实现 `onJsPrompt`，`prompt()` 会静默返回 `null`，点了像没反应。所有输入走自绘抽屉。
3. **`ksu.exec` 必须自己加超时兜底**。部分管理器版本既不返回 Promise 也不回调，不加兜底界面会永久转圈。
4. **配置仍然不放模块目录**。UI 是模块内的，但配置和日志依旧在 `/data/adb/houji-tweaks/`，升级模块不会连配置一起替换掉。

### v1.2.0：为什么原来「打开模块就变卡」

上一版有两个性能事故，都是自己造成的，不是内核的问题：

| 元凶 | 原来干了什么 | 代价 | 现在 |
|---|---|---|---|
| GPU 守护判断前台 | 每 3 秒跑一次 `dumpsys activity activities` | 单次 200ms~2s，几 MB 文本，要 system_server 序列化全部 ActivityRecord | `pidof` + 读 `/proc/<pid>/cgroup` 看是否在 `top-app`，两个小文件 |
| 游戏外也按游戏内的频率轮询 | 没在游戏里也 3 秒一次 | 一直在烧 CPU、吵醒系统服务 | 游戏外 `GPU_IDLE_POLL_SEC`（默认 10s），这时没有任何东西要维持 |
| 状态接口 | 一次 `tweaks json` 里 20 多次 `cfg`，每次一个 `sed` 子进程 | 单次 40~60 次 fork，UI 每 4 秒吃一次 | 一次 `conf_bulk` 解析到变量，节点用 shell 内建 `read`，fork 降到个位数 |
| 页面底栏 | `backdrop-filter: blur(14px)` | Android WebView 每帧离屏模糊合成，滚动必掉帧 | 改成不透明底 + 细边框，视觉差别很小 |
| 页面刷新 | `innerHTML=''` 重建 + 4 秒轮询且无并发保护 | 慢查询会叠加成并发 exec，JNI 通道被占满 | 原地 diff 只改变化的文字；单飞保护；6 秒轮询；切回前台补一次 |

另外 `thermal_temp_max` 原来每轮把所有 thermal_zone 的 `type` 读一遍（几十次 `cat`），
现在 zone 列表探测一次就缓存；`thermal_apply` 只在 ceiling 真的变化时才写盘记日志——
原来每 5 秒无条件写一条，一天几万行，既费 flash 又把真正有用的日志冲掉了。

### v1.2.0：为什么开关会「开了自己关掉」

两个原因叠在一起：

1. **配置没写进去。** `conf_set` 原来用 `sed -i`，而 Android 各版本 toybox/busybox 的
   `sed -i` 支持不一致，失败又被 `2>/dev/null` 吞掉。于是提示「已生效」、实际配置没变，
   刷新一下就弹回去。现在改成纯 shell 重写到临时文件再原子 `mv`，写失败会记日志。
2. **配置和 UI 打架。** `feature susfs 1` 原来先写配置再试应用，应用失败 `return 1`——
   配置停在 1，UI 收到非 0 就把开关拨回去，下一轮轮询又按配置 1 拨回来，来回跳。
   现在**失败会连同配置一起回滚**，并且 UI 不再本地猜状态，一律以 `tweaks json`
   返回的 `cfg` 为准；用户刚点的开关在等服务端结果期间不会被旧数据改写。

顺带修了两个同类问题：

- `daemon_start` 原来记 `$!`，但 `setsid` 在部分场景会 fork 后自身退出，pid 文件指向一个
  已死的进程，`daemon_alive` 永远为假。现在守护进程自己把 `$$` 写进 pid 文件，并用
  `/proc/<pid>/cmdline` 校验，避免 PID 复用误判。
- 「重启守护」原来无视配置无条件拉起两个守护，导致开关显示「关」但进程在跑。现在按配置来。

### 出问题时先看哪里

页面顶部会出现红色诊断条，分四种情况给出可读原因：拿不到 root、exec 调用不上（附各形态失败轨迹）、命令没输出（附 rc 和 stderr）、状态解析失败（附原始输出前 160 字符）。

诊断条上有「导出诊断」按钮，会把 exec 形态、失败轨迹、`tweaks json` 原始输出写到 `/sdcard/Download/houji-diag.txt`。页面自己都显示不出来的时候，可以直接用电脑取：

```sh
adb pull /sdcard/Download/houji-diag.txt
```

## 设备名是怎么来的

界面和设备行显示的是 `市场名 · 代号`（如 `Xiaomi 14 · houji`）。取值顺序是：

`ro.product.marketname`（含 vendor/odm/product/system 变体）→ `ro.product.model` → `ro.product.device`

第二步有个过滤：小米 ROM 的 `ro.product.model` 在部分版本里是**型号代码**（`23127PN0CC` 这种以数字开头的串），直接显示用户根本认不出自己手机，所以这类值会被跳过，改用代号。代号取不到才显示「未知设备」。

> 实测数据（Xiaomi 14 / houji）：`ro.product.model=23127PN0CC`、`ro.product.marketname=Xiaomi 14`、`ro.product.device=houji`。只读 model 会显示成一串编号。

`tweaks json` 里 `device.model` 和 `device.code` 是分开给的两个字段，UI 自己决定怎么拼。

## 系统调优（8 Gen 3 起手，不绑机型）

以 SM8650（Xiaomi 14 / houji，Adreno 750 + UFS 4.0）为基准选的参数，但**全部按节点探测**：
节点不存在就跳过并记一条日志，换机型、换内核都不会报错。

| 类别 | 节点 | 值 | 为什么 |
|---|---|---|---|
| UFS | `queue/scheduler` | 按本机可选列表优先 `none` | UFS 上无调度开销、延迟最低；没有 `none` 才退 `mq-deadline` |
| UFS | `queue/read_ahead_kb` | 512 | 原始 128K 太保守，UFS 4.0 顺序读收益明显 |
| UFS | `queue/nr_requests` | 128 | 加大队列深度，减少高并发排队 |
| UFS | `queue/iostats` | 0 | 每次 IO 都要累加 8 个计数器，纯开销 |
| UFS | `queue/rq_affinity` | 2 | 完成中断回到发起 CPU，缓存命中更好 |
| 内存 | `vm/swappiness` | 130 | zram 场景让匿名页更早压缩，减少读回 UFS |
| 内存 | `vm/page-cluster` | 0 | zram 是随机读，一次读 2^n 页纯浪费 |
| 内存 | `vm/vfs_cache_pressure` | 80 | 保住 dentry/inode 缓存，应用启动大量 stat |
| 内存 | `vm/watermark_scale_factor` | 200 | 提前回收，避免「内存见底 → 同步回收 → 整机卡住」 |
| 内存 | `vm/dirty_background_ratio` / `dirty_ratio` | 5 / 20 | 回写更早更平滑，帧率不被一次性刷盘打断 |
| 内存 | `vm/stat_interval` | 15 | `/proc/vmstat` 更新频率减半，省点 CPU |
| 网络 | `tcp_congestion_control` | bbr（内核编了才切） | 移动网络丢包场景吞吐明显好于 cubic |
| 网络 | `tcp_slow_start_after_idle` | 0 | **关键项**：切后台/息屏回来不再重新慢启动 |
| 网络 | `tcp_fastopen` | 3 | 握手带数据，首包省一个 RTT |
| 网络 | `tcp_mtu_probing` | 1 | 弱网/热点场景自动探测路径 MTU |
| 网络 | `rmem_max` / `wmem_max` / `tcp_rmem` / `tcp_wmem` | 8M 上限 | 高 BDP 场景吞吐 |
| 网络 | `tcp_tw_reuse` | 1 | 复用 TIME_WAIT，减少频繁建连 |

**刻意不做的**（做了只会更差）：

- 改 CPU governor / 锁频 —— 和 miperf、小米调度器抢控制权，必然打架
- 改 `vm/min_free_kbytes` —— 会把 LMKD 的判断搞乱，后台应用被杀得更凶
- 关 SELinux、改 thermal trip point —— 安全和散热的底线

**还原**：每个节点写之前先备份原值到 `state/perf_orig.conf`，
`tweaks perf restore` 或关掉开关逐条写回；卸载时 `uninstall.sh` 也会自动还原。

实测（切开关前后对比）：

```sh
su -c /data/adb/houji-tweaks/tweaks perf status
```

## 命令行用法

```sh
su -c /data/adb/houji-tweaks/tweaks status
su -c /data/adb/houji-tweaks/tweaks bore default    # BORE 档位即开关：default=交还内核调度 / upstream=上游默认
su -c /data/adb/houji-tweaks/tweaks gpu on
su -c /data/adb/houji-tweaks/tweaks gpu floor auto   # 按本机最高档 70% 自动取
su -c /data/adb/houji-tweaks/tweaks gpu floor 700    # 指定值，落到本机最接近的一档
su -c /data/adb/houji-tweaks/tweaks thermal limit 78
su -c /data/adb/houji-tweaks/tweaks perf status        # UFS / 内存 / TCP 现状
su -c /data/adb/houji-tweaks/tweaks perf restore       # 逐条写回原厂值
su -c /data/adb/houji-tweaks/tweaks feature perf 0     # 关掉系统调优并还原
su -c /data/adb/houji-tweaks/tweaks feature susfs 0    # 单功能开关
su -c /data/adb/houji-tweaks/tweaks freq status        # CPU 内联调频状态
su -c /data/adb/houji-tweaks/tweaks freq profile balance  # 切档 default|powersave|balance|performance|fast
su -c /data/adb/houji-tweaks/tweaks freq profile default  # 系统默认=不接管（原来的关）
su -c /data/adb/houji-tweaks/tweaks feature targetloads 1 # 开 target_loads 升频曲线（默认关）
su -c /data/adb/houji-tweaks/tweaks freq tl game          # 手动写曲线测试（退出用 freq tl restore）
su -c /data/adb/houji-tweaks/tweaks json               # 机器可读状态
su -c /data/adb/houji-tweaks/tweaks log gpu
su -c /data/adb/houji-tweaks/tweaks restore
```

### GPU 场景默认是关的

`ENABLE_GPU=0`。因为要填游戏包名才有意义，乱开只会白耗电：

```sh
su -c /data/adb/houji-tweaks/tweaks set GPU_GAME_PKGS "com.miHoYo.Yuanshen,com.tencent.tmgp.sgame"
su -c /data/adb/houji-tweaks/tweaks gpu on
```

包名可以这样查：打开游戏后执行 `dumpsys window | grep mCurrentFocus`。

## 以后加新功能怎么做

三步，不需要碰其它文件：

1. 新建 `lib/xxx.sh`，里面只定义函数，**末尾不要执行任何东西**
2. 在 `lib/common.sh` 的 `trim_log` 里加上 `xxx`（可选，只要日志轮转）
3. 在对应阶段脚本里加一行：

```sh
# post-fs-data.sh（需要早执行）
[ "$(cfg ENABLE_XXX 1)" = 1 ] && run_feature xxx apply_xxx

# 或 service.sh（需要系统起来后）
[ "$(cfg ENABLE_XXX 1)" = 1 ] && daemon_start xxx sh "$MODDIR/bin/tweaks" __daemon xxx
```

同时在 `default.conf` 加 `ENABLE_XXX=0/1`，在 `bin/tweaks` 里加一条子命令。
新功能的变量前缀建议用功能名（如 `GPU_*`、`THERMAL_*`），避免和别的功能撞键。

### 让新功能也出现在 WebUI 上（4 处小改，不用动页面框架）

1. `bin/tweaks` 的 `cmd_feature` 加一个 `xxx:1` / `xxx:0` 分支
2. `bin/tweaks` 的 `cmd_json` 里加需要展示的字段
3. `webroot/index.html` 里加一张卡片，开关写成 `<input type="checkbox" data-feature="xxx">`
   —— 开关的事件、失败回滚、状态回填都是统一绑定的，只要 `data-feature` 对上就自动生效
4. `render()` 里同步一下该卡片的显示状态

不需要写新的 JS 交互逻辑，也不需要在页面里再拼一次命令。

## 与旧模块的关系

`scripts/houji/susfs-init/` 与 `scripts/houji/bore-profiles/` 已由本模块取代，
内容全部迁移进 `lib/susfs.sh`、`lib/bore.sh`（BORE 参数值原样保留）。
装新模块前请先在管理器里卸载那两个旧模块，避免两套脚本重复下发。

## 卸载

模块管理器里卸载即可，`uninstall.sh` 会自动：
停守护、把 `min_pwrlevel / max_pwrlevel / idle_timer / governor` 恢复成开机快照、BORE 回 stock。

配置和日志会保留（重装可继续用）。要彻底清干净：

```sh
rm -rf /data/adb/houji-tweaks
```
