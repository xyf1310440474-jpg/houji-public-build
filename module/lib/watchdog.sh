#!/system/bin/sh
# 守护看门狗：开机早期（late_start）拉起的 gpu / thermal 后台守护，可能在
# 系统完全起来前被 cgroup / oom 清理掉，表现为「每次开机都要手动开守护」。
# 本循环低频自愈：每隔 30s 检查一次，发现对应守护掉线且该功能开关是开的，
# 就自动重新拉起，用户无需手动干预。
#
# 注意：本文件必须是独立脚本。若把循环体直接塞进 sh -c '...' 的大字符串，
# 该进程 cmdline 会含 "__daemon gpu/thermal" 字面量，反被自己的
# daemon_kill_all 误杀。独立文件下 cmdline 只有 "sh .../watchdog.sh"，安全。
#
# 开关：cfg ENABLE_WATCHDOG（默认 1）。设 0 可彻底关闭自愈。

MODDIR=${MODDIR:-${0%/*}/..}
export MODDIR
. "$MODDIR/lib/common.sh"
load_conf

# 自适应间隔：开机后前 20 个周期（约 10 分钟）是守护被系统清理的高风险
# 窗口，用 30s 短间隔保证快速自愈；之后守护已稳定，放宽到 300s，
# 每次检查均为零 fork（read pidfile + kill -0），长期开销可忽略。
_TICKS=0
logmain "watchdog start (fast=30s x20, then 300s)"

while :; do
    if [ "$_TICKS" -lt 20 ]; then
        _TICKS=$((_TICKS + 1))
        INTERVAL=30
    else
        INTERVAL=300
    fi
    sleep "$INTERVAL"
    if [ "$(cfg ENABLE_GPU 0)" = 1 ] && ! daemon_alive gpu; then
        logmain "watchdog: gpu 守护掉线，自动拉起"
        daemon_start gpu sh "$MODDIR/bin/tweaks" __daemon gpu
    fi
    if [ "$(cfg ENABLE_THERMAL 1)" = 1 ] && ! daemon_alive thermal; then
        logmain "watchdog: thermal 守护掉线，自动拉起"
        daemon_start thermal sh "$MODDIR/bin/tweaks" __daemon thermal
    fi
    if ! daemon_alive fg; then
        logmain "watchdog: fg 事件守护掉线，自动拉起"
        daemon_start fg sh "$MODDIR/bin/tweaks" __daemon fg
    fi
done
