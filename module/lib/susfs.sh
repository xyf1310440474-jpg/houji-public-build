#!/system/bin/sh
# 子功能：SUSFS 运行时下发
# 只定义函数，由 post-fs-data.sh 在 post-fs-data 阶段调用（必须在 zygote 起来前）
#
# 背景：CONFIG_KSU_SUSFS_SPOOF_UNAME=y 只提供「能伪装」的能力，不会自动设值。
#       不主动下发，uname -r 仍然是内核真实值 -android14-11-houji-BORE-R4。

KSU_SUSFS=/data/adb/ksu/bin/ksu_susfs

susfs_find_bin() {
    for _p in \
        /data/adb/ksu/bin/ksu_susfs \
        /data/adb/ksud/bin/ksu_susfs \
        /data/adb/ap/bin/ksu_susfs \
        /system/bin/ksu_susfs
    do
        if [ -x "$_p" ]; then KSU_SUSFS=$_p; return 0; fi
    done
    return 1
}

apply_susfs() {
    if ! susfs_find_bin; then
        log susfs "ERROR 找不到 ksu_susfs，跳过。是否未安装支持 SUSFS 的管理器？"
        return 1
    fi
    log susfs "using $KSU_SUSFS ($("$KSU_SUSFS" version 2>/dev/null | head -1))"

    # 1) uname 伪装（核心）
    _rel=$(cfg SUSFS_RELEASE "")
    _ver=$(cfg SUSFS_VERSION "")
    if [ -n "$_rel" ]; then
        "$KSU_SUSFS" set_uname "$_rel" "$_ver" 2>&1
        log susfs "set_uname -> $_rel"
    else
        log susfs "WARN SUSFS_RELEASE 为空，跳过 uname 伪装"
    fi

    # 2) 隐藏 sus 挂载点（zygote_next exploit 缓解，上游建议常开）
    "$KSU_SUSFS" hide_sus_mnts_for_non_su_procs 1 2>&1
    log susfs "hide_sus_mnts_for_non_su_procs 1"

    # 3) 隐藏模块相关路径（对新进程持续生效）
    for _p in /data/adb /data/local/tmp; do
        "$KSU_SUSFS" add_sus_path_loop "$_p" 2>&1
    done
    log susfs "add_sus_path_loop /data/adb /data/local/tmp"

    # 4) 隐藏内存映射路径（容器内 /proc/self/maps 不暴露模块 so）
    "$KSU_SUSFS" add_sus_map /data/adb 2>&1
    log susfs "add_sus_map /data/adb"

    # 5) AVC 日志伪装 + 关闭 SUSFS 内核日志（不留痕）
    "$KSU_SUSFS" enable_avc_log_spoofing 1 2>&1
    "$KSU_SUSFS" enable_log 0 2>&1
    log susfs "avc_log_spoofing=1 enable_log=0"
    return 0
}

susfs_status() {
    if ! susfs_find_bin; then
        echo "SUSFS: ksu_susfs 不可用"
        return 1
    fi
    echo "SUSFS: $KSU_SUSFS"
    echo "  uname      : $(uname -r)"
    "$KSU_SUSFS" show 2>/dev/null | sed 's/^/  /' | head -40
}
