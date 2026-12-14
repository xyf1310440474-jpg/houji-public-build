#!/system/bin/sh
# 阶段一：post-fs-data（最早，zygote 起来之前）
# 这里只放「必须早执行」的功能：SUSFS 下发、BORE 预设。
# 任何子功能失败只记日志，不能抛错阻塞开机。

MODDIR=${0%/*}
. "$MODDIR/lib/common.sh"
. "$MODDIR/lib/susfs.sh"
. "$MODDIR/lib/bore.sh"
. "$MODDIR/lib/freq.sh"

load_conf
trim_log
logmain "==== post-fs-data start v${MODULE_VER:-?} ===="

[ "$(cfg ENABLE_SUSFS 1)" = 1 ] && run_feature susfs apply_susfs
# BORE 档位即开关：default=不覆盖内核调度；upstream=写上游 v7 默认参数（越早越稳）
[ "$(cfg BORE_PROFILE default)" != default ] && run_feature bore apply_bore "$(cfg BORE_PROFILE default)"
# freq 需要在最早阶段备份原厂频率（厂商服务起来前），守护在 service 阶段拉起
# 档位即开关：default=系统默认，不备份不接管
if [ "$(cfg FREQ_PROFILE default)" != default ]; then
    freq_backup
    logmain "freq orig freq backup done (profile=$(cfg FREQ_PROFILE default))"
fi

logmain "==== post-fs-data done ===="
exit 0
