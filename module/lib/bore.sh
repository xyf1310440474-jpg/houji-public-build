#!/system/bin/sh
# 子功能：BORE 调度器场景预设
# 参数语义取自本仓库 patches/bore/bore-v7.0.0.patch：
#   penalty_offset : 突发容忍阈值(0-63, 默认24)，越高越宽容/省电
#   penalty_scale  : 惩罚强度(0-4095, 默认1536)，越高 UI 越跟手，0=关闭
#   smoothness     : 平滑度(0-3, 默认1)，越高越平缓，0=最激进
#   cache_lifetime : 突发记忆(ns, 默认75000000)
#   inherit_type   : fork 继承(0-2, 默认2)

BORE_SYS=${HOUJI_BORE:-/proc/sys/kernel}

bore_available() {
    [ -d "$BORE_SYS" ] && ls "$BORE_SYS" 2>/dev/null | grep -q '^sched_burst_'
}

apply_bore() {  # apply_bore [balance] （统一应用上游 v7 默认参数，忽略传入值）
    if ! bore_available; then
        log bore "未检测到 sched_burst_* 节点（内核未编 CONFIG_SCHED_BORE）"
        return 1
    fi
    _p=$1
    case "$_p" in
        *)       set -- 24 1536 1 75000000   2; _p=balance ;;
    esac
    node_set "$BORE_SYS/sched_burst_penalty_offset"  "$1"
    node_set "$BORE_SYS/sched_burst_penalty_scale"   "$2"
    node_set "$BORE_SYS/sched_burst_smoothness"      "$3"
    node_set "$BORE_SYS/sched_burst_cache_lifetime"  "$4"
    node_set "$BORE_SYS/sched_burst_inherit_type"    "$5"
    log bore "applied=upstream-default offset=$1 scale=$2 smooth=$3 cache=$4 inherit=$5"
    return 0
}

bore_status() {
    if ! bore_available; then
        echo "BORE: 未编译（无 sched_burst_* 节点）"
        return 1
    fi
    echo "BORE:"
    for _k in sched_bore sched_burst_penalty_offset sched_burst_penalty_scale \
              sched_burst_smoothness sched_burst_cache_lifetime sched_burst_inherit_type; do
        node_get "$BORE_SYS/$_k"
        printf '  %-30s = %s\n' "$_k" "$_NG"
    done
}

# 兼容旧调用（旧脚本可能传档位名，现统一按上游默认处理）
bore_to() {
    _p=$1
    apply_bore "$_p" || return 1
    echo "$_p" > "$STATE/bore_current" 2>/dev/null
}
