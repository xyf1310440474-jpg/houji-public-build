// SPDX-License-Identifier: GPL-2.0
/*
 * kernel-event-log.c - 通用内核崩溃日志落盘（houji buildchain 固定组件）
 *
 * 用途：任意内核 bug（panic/oops/die/hang）发生时，把整个 printk ring buffer
 *       （含开机早期日志）写到持久分区，重启/recovery 后仍可读。
 *
 * 为什么写文件而不是 pstore/ramoops：
 *   houji 实测长按电源保不住 RAM（pstore 全空，pmsg 也丢），
 *   persist 分区早期可写且跨重启保留。
 *
 * 实现要点：
 *   - 注册 kmsg_dump（panic 时内核自动调 dump 回调，atomic 上下文）
 *   - 惰性打开 persist 文件：persist 挂载好后固定 file *，panic 时只 write
 *   - 挂起（hang）由 softlockup_panic=1 转 panic 后落入同一路径
 *
 * 用法：obj-y 内建进 GKI 内核；读日志：
 *   cat /mnt/vendor/persist/kernel-event.log
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/fs.h>
#include <linux/kmsg_dump.h>
#include <linux/printk.h>
#include <linux/init.h>
#include <linux/delay.h>
#include <linux/workqueue.h>
#include <linux/timekeeping.h>

#define KEL_LOG_PATH	"/mnt/vendor/persist/kernel-event.log"
#define KEL_OPEN_RETRY	(2 * HZ)

static struct file *kel_fp;
static struct kmsg_dumper kel_dumper;
static atomic_t kel_armed = ATOMIC_INIT(0);
static struct delayed_work kel_open_dwork;

static void kel_write(const char *buf, size_t len)
{
	if (!kel_fp || !len)
		return;
	kernel_write(kel_fp, buf, len, &kel_fp->f_pos);
}

/* panic/oops 回调：atomic 上下文，不能 filp_open/睡眠，只写已打开的 fp */
static void kel_dump(struct kmsg_dumper *dumper, enum kmsg_dump_reason reason)
{
	struct kmsg_dump_iter iter;
	char line[1024];
	char head[192];
	size_t len;
	int n;

	if (!atomic_read(&kel_armed) || !kel_fp)
		return;

	n = snprintf(head, sizeof(head),
		     "\n===== KERNEL EVENT reason=%s jiffies=%lu ====\n",
		     kmsg_dump_reason_str(reason),
		     jiffies);
	kel_write(head, n);

	kmsg_dump_rewind(&iter);
	while (kmsg_dump_get_line(&iter, true, line, sizeof(line), &len))
		kel_write(line, len);

	/* 强制落盘：崩溃后可能立即断电 */
	if (kel_fp)
		vfs_fsync(kel_fp, 0);
}

/* 惰性打开：persist 可能晚于模块初始化，挂载好后自动固定 fp */
static void kel_open_work_fn(struct work_struct *work)
{
	if (!kel_fp) {
		kel_fp = filp_open(KEL_LOG_PATH,
				   O_WRONLY | O_CREAT | O_APPEND, 0644);
		if (IS_ERR(kel_fp)) {
			kel_fp = NULL;
			schedule_delayed_work(&kel_open_dwork,
					      KEL_OPEN_RETRY);
			return;
		}
		atomic_set(&kel_armed, 1);
		pr_info("kernel-event-log: armed at %s\n", KEL_LOG_PATH);
	}
}

static int __init kel_init(void)
{
	kel_dumper.dump = kel_dump;
	kel_dumper.max_reason = KMSG_DUMP_EMERG;
	kmsg_dump_register(&kel_dumper);

	INIT_DELAYED_WORK(&kel_open_dwork, kel_open_work_fn);
	schedule_delayed_work(&kel_open_dwork, HZ * 8);
	pr_info("kernel-event-log: registered (reason=EMERG+)\n");
	return 0;
}
late_initcall(kel_init);