#!/system/bin/sh
# 阶段二：late_start service（系统起来之后）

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

# 开机清一次 fg 缓存：state/fg 是持久文件，重启后残留上次关机前的包名，
# 而 fg_pkg_get 在 fg 守护活着时无条件信任它（不看时间戳）——若关机前在
# 玩游戏，开机瞬间 freq/smart 会误进游戏档（压频+全系统绑核扫描），
# 正好撞上开机最忙的时段，表现为「开机卡一会什么都动不了」。
# 清掉后，fg 守护收到第一个 resumeTopActivity（桌面启动）才写入新包名，
# 空窗期 freq_is_game=false / aether 不绑核，不干预。
rm -f "$STATE/fg" 2>/dev/null
logmain "已清空 fg 缓存（防重启残留误进游戏档）"

# 性能调优是一次性写节点，不需要守护进程，service 阶段跑一遍就够
if [ "$(cfg ENABLE_PERF 0)" = 1 ]; then
    . "$MODDIR/lib/perf.sh"
    run_feature perf apply_perf
else
    logmain "perf feature disabled"
fi

# 再兜底一次：HyperOS 性能服务若在 perf 之后又把 lru_gen 归零，这里补回
if [ "$(cfg ENABLE_MGLRU 1)" = 1 ] && [ -w /sys/kernel/mm/lru_gen/enabled ]; then
    _cur2=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)
    case "$_cur2" in
        0x0000|0|0x0|"") echo 0x3 > /sys/kernel/mm/lru_gen/enabled 2>/dev/null && logmain "MGLRU 二次兜底已启用" ;;
    esac
fi

# memcomp 新开关（tiered / zstd_level / zms）按 config.conf 套用
. "$MODDIR/lib/zram.sh"
memcomp_apply_conf && logmain "memcomp 开关已按配置套用"
memcomp_zms_swap_up && logmain "memcomp: zms swapfile 就绪"

# 前台切换事件守护（logcat events → state/fg，替代 dumpsys 轮询）
daemon_start fg sh "$MODDIR/bin/tweaks" __daemon fg || logmain "fg 事件守护启动失败"

# poll 调度守护：freq（CPU 内联调频）+ smart（线程绑核）+ info（状态快照）
# 三个轮询功能合并成单进程，按各自间隔调度（tweaks __daemon poll 内部加载 lib）
if [ "$(cfg FREQ_PROFILE default)" != default ] || [ "$(cfg ENABLE_SMART 0)" = 1 ] || [ "$(cfg ENABLE_INFO 1)" = 1 ]; then
    daemon_start poll sh "$MODDIR/bin/tweaks" __daemon poll || logmain "poll daemon 启动失败"
else
    daemon_stop poll
    logmain "poll 无启用功能（freq=default & smart=0 & info=0）"
fi

# 守护看门狗：开机早期拉起的 poll/fg 守护可能被系统 cgroup/oom 清理，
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
