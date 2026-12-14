#!/system/bin/sh
# 卸载钩子：必须把动过的运行时状态还原，否则卸载后 GPU 会卡在游戏地板档
MODDIR=${0%/*}
. "$MODDIR/lib/common.sh"
. "$MODDIR/lib/bore.sh"
. "$MODDIR/lib/gpu.sh"
. "$MODDIR/lib/perf.sh"
. "$MODDIR/lib/freq.sh"

load_conf 2>/dev/null

daemon_stop gpu
daemon_stop thermal
daemon_stop freq
gpu_restore 2>/dev/null
apply_bore stock 2>/dev/null
# 系统调优动的是 sysctl / 阻塞队列参数，卸载必须逐条写回原厂值
perf_restore >/dev/null 2>&1
# freq 动过的 cpufreq / cpuset 逐条还原
freq_restore 2>/dev/null

logmain "uninstall: 已停守护、恢复 GPU / BORE / 调优参数 / freq 频率"
# 配置文件与日志保留在 /data/adb/houji-tweaks，重装可继续使用
# 要彻底清理：rm -rf /data/adb/houji-tweaks
exit 0
