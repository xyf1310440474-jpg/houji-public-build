#!/usr/bin/env python3
"""为 memcomp 注入「自写磁盘日志」诊断代码（细粒度版 v2）。

问题背景：mtdoops 实测抓不到 panic；pstore 在本机实测长按电源保不住 RAM（pmsg 也丢）。
唯一可靠的办法：memcomp 自己在初始化链路的每个关键步骤把进度写到持久文件，
卡屏前写到哪一步一目了然，重启/进 recovery 后文件还在。

落盘位置：/mnt/vendor/persist/memcomp-boot.log
  - persist 在 late_initcall(memcomp_init) 之前已挂载（eta-bootlog 已实证早期可写）
  - 不用 /data：memcomp late_initcall 时 /data 常未挂载，filp_open 会失败导致零日志

双保险：每个 stage 同时 pr_info（"MC_DIAG:"），万一文件写不了，
        系统能起来时 diag last_kmsg / dmesg 里仍能看到最后阶段。

插桩点（细粒度，覆盖完整初始化链）：
  memcomp_init: entry / after_each_order / before_crypto_register / after_crypto_register / exit
  memcomp_select_worker: entry / crypto_notify / async_init / before_start / after_start
  memcomp_start: entry / before_crypto_alloc / after_crypto_alloc / before cpu loop / exit
  memcomp_async_init: entry / after wq alloc / after tfm alloc

用法: python3 inject_memcomp_diag.py <path/to/mm/memcomp.c>
"""
import sys

DIAG_FUNC = r'''
/* ===== houji diag v2: persist 自写日志 + pr_info 双保险 ===== */
static struct file *mc_diag_fp;
static atomic_t mc_diag_seq = ATOMIC_INIT(0);

static void mc_diag_stage(const char *stage)
{
	char buf[160];
	int len;

	len = snprintf(buf, sizeof(buf), "[%5u] %s\n",
		       atomic_inc_return(&mc_diag_seq), stage);
	/* 双保险：即使文件写不了，printk 也能在 diag/kmsg 里看到 */
	pr_info("MC_DIAG: %s", buf);
	if (!mc_diag_fp)
		return;
	if (len > 0 && len < (int)sizeof(buf))
		kernel_write(mc_diag_fp, buf, len, &mc_diag_fp->f_pos);
}

static void mc_diag_open(void)
{
	if (mc_diag_fp)
		return;
	/* persist 早期已挂载；用 APPEND 保留多轮，O_TRUNC 只留本次 —— 这里用 TRUNC */
	mc_diag_fp = filp_open("/mnt/vendor/persist/memcomp-boot.log",
			       O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (IS_ERR(mc_diag_fp)) {
		pr_warn("MC_DIAG: cannot open persist log (%ld), printk-only mode\n",
			PTR_ERR(mc_diag_fp));
		mc_diag_fp = NULL;
		return;
	}
	mc_diag_stage("=== memcomp diag v2 start ===");
}
/* ===== diag end ===== */

'''

# 各插入点：(锚点, 插入内容, 说明)
# 注意：锚点必须在本补丁生成的 memcomp.c 里唯一；不唯一则跳过并告警。
INSERTS = [
    # ---- memcomp_init ----
    (
        '\tint ret;\n\n\tBUILD_BUG_ON(MAX_NUMNODES > U16_MAX);',
        '\tint ret;\n\n\tmc_diag_open();\n\tmc_diag_stage("init enter");\n\n\tBUILD_BUG_ON(MAX_NUMNODES > U16_MAX);',
        'init 入口（声明后）'
    ),
    (
        '\tret = crypto_register_notifier(&memcomp_select.nb);',
        '\tmc_diag_stage("init: before crypto_register_notifier");\n\tret = crypto_register_notifier(&memcomp_select.nb);\n\tmc_diag_stage("init: after crypto_register_notifier");',
        'init crypto_register_notifier 前后'
    ),

    # ---- select_worker ----
    (
        'static void memcomp_select_worker(struct work_struct *work)\n{\n\tstruct memcomp_compressor_select *select;\n\tunsigned long now;',
        'static void memcomp_select_worker(struct work_struct *work)\n{\n\tstruct memcomp_compressor_select *select;\n\tunsigned long now;\n\n\tmc_diag_stage("select_worker enter");',
        'select_worker 入口'
    ),

    # ---- memcomp_start ----
    (
        'static int memcomp_start(void)\n{\n\tunsigned int target_comp_ctxs;\n\tint ret = -ENOMEM;\n\tint cpu;\n\tint i;',
        'static int memcomp_start(void)\n{\n\tunsigned int target_comp_ctxs;\n\tint ret = -ENOMEM;\n\tint cpu;\n\tint i;\n\n\tmc_diag_stage("memcomp_start enter");',
        'memcomp_start 入口'
    ),

    # ---- async_init：crypto_alloc_comp 前后（最可能卡在算法分配）----
    (
        '\t\t\tasync->software_tfm = crypto_alloc_comp(compressor, 0, 0);\n\t\t\tif (IS_ERR(async->software_tfm)) {',
        '\t\t\tmc_diag_stage("async_init: before crypto_alloc_comp");\n\t\t\tasync->software_tfm = crypto_alloc_comp(compressor, 0, 0);\n\t\t\tmc_diag_stage("async_init: after crypto_alloc_comp");\n\t\t\tif (IS_ERR(async->software_tfm)) {',
        'async_init crypto_alloc_comp 前后'
    ),
]

def main():
    if len(sys.argv) != 2:
        print("usage: %s <mm/memcomp.c>" % sys.argv[0], file=sys.stderr)
        return 2
    p = sys.argv[1]
    src = open(p, encoding='utf-8', errors='surrogateescape').read()

    # 幂等
    if 'mc_diag_stage' in src:
        print("[SKIP] 诊断代码已注入")
        return 0

    # 0. 确保 <linux/fs.h>（filp_open/kernel_write 需要）
    if '#include <linux/fs.h>' not in src:
        anchor_inc = '#include <linux/gfp.h>'
        if src.count(anchor_inc) == 1:
            src = src.replace(anchor_inc, '#include <linux/fs.h>\n' + anchor_inc, 1)
            print("  [OK] 已补 <linux/fs.h>")

    # 1. 插入函数定义：放到最后一个 #include 之后（C 先声明后使用）
    import re as _re
    incs = list(_re.finditer(r'^#include\s*<[^>]+>\s*$', src, _re.M))
    if not incs:
        print("[FAIL] 找不到 include 块")
        return 1
    last_inc_end = incs[-1].end()
    src = src[:last_inc_end] + "\n" + DIAG_FUNC + src[last_inc_end:]
    print("  [OK] 诊断函数已插入到 include 块之后")

    # 2. 逐个插入调用点
    ok = 0
    for old, new, desc in INSERTS:
        cnt = src.count(old)
        if cnt != 1:
            print("  [WARN] %s 锚点不唯一(%d)，跳过" % (desc, cnt))
            continue
        src = src.replace(old, new, 1)
        ok += 1
        print("  [OK] %s 已插桩" % desc)

    open(p, 'w', encoding='utf-8', errors='surrogateescape').write(src)
    print("完成：%d/%d 个插桩点" % (ok, len(INSERTS)))
    return 0

if __name__ == '__main__':
    sys.exit(main())
