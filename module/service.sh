#!/system/bin/sh
# 阶段二：late_start service（系统起来之后）
# GPU / 温控要等 miperf、GameTurbo 这些系统服务初始化完再接管，
# 否则我们写进去的值会被它们覆盖，看起来像「模块无效」。

MODDIR=${0%/*}
export MODDIR   # 供 watchdog.sh 子进程继承
. "$MODDIR/lib/common.sh"
conf_migrate

load_conf

# 等开机完成（最多 180s），再多等 5s 让厂商性能服务就位
_i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != 1 ]; do
    _i=$((_i + 1))
    [ "$_i" -ge 180 ] && { logmain "boot_completed 超时，继续执行"; break; }
    sleep 1
done
sleep 5


# MGLRU：HyperOS 开机脚本会把 /sys/kernel/mm/lru_gen/enabled 写成 0x0000，
# 而 memcomp 的后台写回 / 主动回收（proactive）都依赖 lru_gen_enabled()；
# 这里在系统起来后重新启用 0x3（=0x1 | 0x2），并把结果写日志。
if [ "$(cfg ENABLE_MGLRU 1)" = 1 ]; then
    _lru="/sys/kernel/mm/lru_gen/enabled"
    if [ -w "$_lru" ]; then
        _cur=$(cat "$_lru" 2>/dev/null)
        case "$_cur" in
            0x0000|0|0x0|"")
                echo 0x3 > "$_lru" 2>/dev/null || true
                logmain "MGLRU 已启用: ${_cur:-?} -> $(cat "$_lru" 2>/dev/null)"
                ;;
            *)
                logmain "MGLRU 已是开启状态: $_cur"
                ;;
        esac
    else
        logmain "MGLRU 节点不可写或不存在，跳过"
    fi
else
    logmain "MGLRU 启用已关闭（ENABLE_MGLRU=0）"
fi

logmain "==== service start v${MODULE_VER:-?} ===="

if [ "$(cfg ENABLE_GPU 0)" = 1 ]; then
    daemon_start gpu sh "$MODDIR/bin/tweaks" __daemon gpu || logmain "gpu daemon 启动失败"
else
    daemon_stop gpu
    logmain "gpu feature disabled"
fi

if [ "$(cfg ENABLE_THERMAL 1)" = 1 ]; then
    daemon_start thermal sh "$MODDIR/bin/tweaks" __daemon thermal || logmain "thermal daemon 启动失败"
else
    daemon_stop thermal
    logmain "thermal feature disabled"
fi

# 性能调优是一次性写节点，不需要守护进程，service 阶段跑一遍就够
if [ "$(cfg ENABLE_PERF 0)" = 1 ]; then
    . "$MODDIR/lib/perf.sh"
    run_feature perf apply_perf
else
    logmain "perf feature disabled"
fi

# 再兜底一次：HyperOS 性能服务/温控若在 perf 之后又把 lru_gen 归零，这里补回
if [ "$(cfg ENABLE_MGLRU 1)" = 1 ] && [ -w /sys/kernel/mm/lru_gen/enabled ]; then
    _cur2=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)
    case "$_cur2" in
        0x0000|0|0x0|"") echo 0x3 > /sys/kernel/mm/lru_gen/enabled 2>/dev/null && logmain "MGLRU 二次兜底已启用" ;;
    esac
fi

# CPU 内联调频守护（不依赖 Scene/FAS，直写 cpufreq 上限 + 游戏 cpuset）
# 档位即开关：default=系统默认，停守护并还原原厂；其余档拉起守护
if [ "$(cfg FREQ_PROFILE default)" != default ]; then
    . "$MODDIR/lib/freq.sh"
    freq_backup
    daemon_start freq sh "$MODDIR/bin/tweaks" __daemon freq || logmain "freq daemon 启动失败"
else
    daemon_stop freq
    logmain "freq profile=default（系统默认，不接管）"
fi

# memcomp 新开关（tiered / zstd_level / sddc / zms）按 config.conf 套用
. "$MODDIR/lib/zram.sh"
memcomp_apply_conf && logmain "memcomp 开关已按配置套用"
memcomp_zms_swap_up && logmain "memcomp: zms swapfile 就绪"
# 前台切换事件守护（logcat events → state/fg，替代 dumpsys 轮询）
daemon_start fg sh "$MODDIR/bin/tweaks" __daemon fg || logmain "fg 事件守护启动失败"

# 智能调度增强守护（独立叠加层：线程绑核/甜点/日用分档/场景分类）
# 默认关（ENABLE_SMART=0），需在 WebUI 或 tweaks feature smart 1 打开。
# 独立于 freq 守护，不碰已验证的频率基线。
if [ "$(cfg ENABLE_SMART 0)" = 1 ]; then
    daemon_start smart sh "$MODDIR/bin/tweaks" __daemon smart || logmain "smart daemon 启动失败"
else
    daemon_stop smart
    logmain "smart 增强未开（默认关）"
fi

# ZRAM 自动回写守护（熄屏+低内存+日限额，参考 AOSP 安全策略）
if [ "$(cfg ENABLE_ZRAM_WB 1)" = 1 ] && [ -e /sys/block/zram0/idle ]; then
    daemon_start zramwb sh "$MODDIR/bin/tweaks" __daemon zramwb || logmain "zramwb daemon 启动失败"
else
    daemon_stop zramwb
    logmain "zramwb 未启用或内核不支持"
fi

# 状态快照：出问题直接看 /data/adb/houji-tweaks/status.txt
# 同时拉一个后台守护每分钟刷新它 —— WebUI 的「状态」卡片优先读这个文件，
# 不再每轮轮询都 fork 一整个 shell 跑 tweaks status（su 下 1.8 秒）。
if [ "$(cfg ENABLE_INFO 1)" = 1 ]; then
    . "$MODDIR/lib/bore.sh"
    . "$MODDIR/lib/gpu.sh"
    . "$MODDIR/lib/thermal.sh"
    . "$MODDIR/lib/perf.sh"
    . "$MODDIR/lib/info.sh"
    run_feature info info_write
    daemon_start info sh "$MODDIR/bin/tweaks" __daemon info || logmain "info daemon 启动失败"
else
    daemon_stop info
    logmain "info feature disabled"
fi

# 守护看门狗：开机早期拉起的 gpu/thermal 守护可能被系统 cgroup/oom 清理，
# 导致「每次开机都要手动开」。低频自愈（30s），掉线自动拉起。
if [ "$(cfg ENABLE_WATCHDOG 1)" = 1 ]; then
    if have setsid; then
        setsid sh "$MODDIR/lib/watchdog.sh" </dev/null >>"$LOG_DIR/watchdog.log" 2>&1 &
    else
        sh "$MODDIR/lib/watchdog.sh" </dev/null >>"$LOG_DIR/watchdog.log" 2>&1 &
    fi
    logmain "守护看门狗已启动"
else
    logmain "守护看门狗未启用（ENABLE_WATCHDOG=0）"
fi

logmain "==== service done ===="
exit 0
