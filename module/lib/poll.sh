# houji-tweaks 合并轮询调度器
# 把 freq / smart / info 这 3 个独立 shell 循环守护，合并成单进程 poll_daemon：
# 每秒醒一次，按各功能的下次运行时间戳调度。
# fg（logcat 事件阻塞读）和 zramwb（10 分钟长周期）因特性不同，保持独立进程。
#
# 各 tick 函数的约定：
#   xxx_daemon_init() 读配置 + 初始化状态（全局变量），返回 0 可用 / 非 0 不可用
#   xxx_tick()        执行一次循环体，并设置 _XXX_NEXT（下次运行的秒级时间戳）
#
# 状态全部用带前缀的全局变量（_FRQ_ / _SM_ / _INFO_），
# 避免在同一进程内互相覆盖（这是多守护合并最容易踩的坑）。

_poll_now() { date +%s; }

poll_daemon() {
    _P_FRQ=0; _P_SM=0; _P_INFO=0
    _FRQ_NEXT=0; _SM_NEXT=0; _INFO_NEXT=0

    # 各功能按配置决定是否启用；init 失败则跳过该功能，
    # 不拖垮其它功能（等价于原来独立守护各自退出）。
    if [ "$(cfg FREQ_PROFILE default)" != default ]; then
        freq_daemon_init && _P_FRQ=1 || logmain "poll: freq init 失败，本功能跳过"
    fi
    if [ "$(cfg ENABLE_SMART 0)" = 1 ]; then
        aether_daemon_init && _P_SM=1 || logmain "poll: smart init 失败，本功能跳过"
    fi
    if [ "$(cfg ENABLE_INFO 1)" = 1 ]; then
        info_daemon_init && _P_INFO=1 || logmain "poll: info init 失败，本功能跳过"
    fi

    # 一个功能都没启用就直接退出，不空转（service.sh 会按返回码记日志）
    [ "$((_P_FRQ + _P_SM + _P_INFO))" -gt 0 ] || {
        logmain "poll: 无启用的轮询功能，退出"
        return 1
    }

    _now=$(_poll_now)
    _FRQ_NEXT=$_now; _SM_NEXT=$_now; _INFO_NEXT=$_now
    logmain "poll daemon start: freq=$_P_FRQ smart=$_P_SM info=$_P_INFO"

    while :; do
        _now=$(_poll_now)
        [ "$_P_FRQ" = 1 ] && [ "$_now" -ge "$_FRQ_NEXT" ] && freq_tick
        [ "$_P_SM" = 1 ] && [ "$_now" -ge "$_SM_NEXT" ] && aether_tick
        [ "$_P_INFO" = 1 ] && [ "$_now" -ge "$_INFO_NEXT" ] && info_tick
        sleep 1
    done
}
