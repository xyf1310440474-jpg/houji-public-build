// SPDX-License-Identifier: GPL-2.0
/*
 * rawdump_log (6.1 port, houji/SM8650): keep the kernel log across a reboot or a panic by writing
 * it onto a raw partition. Ported from the 6.18 original (NikoRurQwQRuaaMeow /
 * chirunoneko_kernel_rawdump_log_debug-modules) to android14-6.1.
 *
 * 6.1 differences (every one verified against aosp-mirror/kernel_common android14-6.1):
 *
 *   - bdev_file_open_by_dev / bdev_file_open_by_path / file_bdev do not exist on 6.1. The block
 *     device is opened with filp_open("/dev/block/by-name/<part>", O_WRONLY). The returned file's
 *     f_op is def_blk_fops (block/fops.c:710, .write_iter = blkdev_write_iter), so __kernel_write +
 *     vfs_fsync work unchanged. __kernel_write is EXPORT_SYMBOL_GPL (fs/read_write.c:546),
 *     vfs_fsync is EXPORT_SYMBOL (fs/sync.c:204), I_BDEV is EXPORT_SYMBOL (block/bdev.c:48).
 *
 *   - file_bdev(file)  ->  I_BDEV(file_inode(file)).
 *   - BLK_OPEN_READ / BLK_OPEN_WRITE  ->  FMODE_* / O_* (filp_open takes O_* flags).
 *   - MODULE_IMPORT_NS("ANDROID_GKI_VFS_internal_...") does not exist on 6.1: removed. The VFS
 *     calls this module needs are plain EXPORT_SYMBOL(_GPL) on 6.1, no namespace is required.
 *
 *   - The original's find_part() / open_disk() (open the partition by dev_t before init made the
 *     by-name link, for crashes before /dev is mounted) is dropped here. On 6.1 the equivalent
 *     (blkdev_get_by_dev + raw bio writes) is a much larger change, and this port's target is the
 *     memcomp hang at memcomp_start() ~30s after boot, when /dev and the by-name link are long
 *     up. The module already retries every log_poll_ms until the node appears.
 *
 * Everything else (kmsg_dump_*, stack_trace_save_tsk, proc_ops, die notifier, panic notifier,
 * sched_set_fifo_low, get_random_u32) is byte-for-byte compatible with the 6.18 original.
 *
 * On-disk format is identical (K618LOG / K618RNG / K618END); tools/rawdump_read.py still parses it.
 */
#include <linux/blkdev.h>
#include <linux/delay.h>
#include <linux/file.h>
#include <linux/fs.h>
#include <linux/kdebug.h>
#include <linux/kernel.h>
#include <linux/kmsg_dump.h>
#include <linux/kthread.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/notifier.h>
#include <linux/panic_notifier.h>
#include <linux/proc_fs.h>
#include <linux/random.h>
#include <linux/sched.h>
#include <linux/sched/clock.h>
#include <linux/sched/debug.h>
#include <linux/sched/signal.h>
#include <linux/sched/task.h>
#include <linux/seq_file.h>
#include <linux/stacktrace.h>
#include <linux/string.h>
#include <linux/uio.h>
#include <linux/utsname.h>
#include <linux/vmalloc.h>
#include <linux/workqueue.h>
#include <net/net_namespace.h>

/* a write to a block device has to be a whole number of blocks, and 4 KB covers UFS */
#define BLK 4096
/* room kept at the front of the buffer for the copy's own header line */
#define HEAD 160

/* the partition to write to, by its name in the partition table. Empty: do nothing at all. */
/* houji built-in defaults: log_part is fixed to the device's crash-dump scratch partition. */
static char *log_part = "rawdump";
module_param(log_part, charp, 0444);
/* log_path= writes to a file instead of /dev/block/by-name/<log_part> (to try this out in QEMU) */
static char *log_path = "";
module_param(log_path, charp, 0444);

static unsigned int log_start_ms = 1500;
module_param(log_start_ms, uint, 0444);
static unsigned int log_poll_ms = 200;
module_param(log_poll_ms, uint, 0444);
static unsigned int log_every_ms = 2000;
module_param(log_every_ms, uint, 0444);
static unsigned int log_offset_kb;
module_param(log_offset_kb, uint, 0444);
static unsigned int log_slot_kb = 2048;
module_param(log_slot_kb, uint, 0444);
static unsigned int log_buf_kb = 1024;
module_param(log_buf_kb, uint, 0444);

static struct file *log_file;
static unsigned int log_seq;
static char *log_text;

static pid_t log_worker;
static unsigned int log_phase;
static unsigned long log_done_at;

static void log_name(char *path, size_t size)
{
	if (*log_path)
		strscpy(path, log_path, size);
	else
		snprintf(path, size, "/dev/block/by-name/%s", log_part);
}

/* 6.1: file_bdev(file) -> I_BDEV(file_inode(file)) */
static inline struct block_device *f_bdev(struct file *f)
{
	return I_BDEV(file_inode(f));
}

/* the partition table's own name for a partition ("" for a whole disk) */
static const char *part_name(struct block_device *bdev)
{
	return bdev->bd_meta_info ? (const char *)bdev->bd_meta_info->volname : "";
}

static struct file *open_log_dev(void)
{
	static unsigned int tries;
	struct block_device *bdev;
	const char *name;
	char path[80];
	struct file *f;

	log_name(path, sizeof(path));
	if (*log_path) {
		f = filp_open(path, O_WRONLY | O_CREAT | O_LARGEFILE, 0600);
		if (IS_ERR(f))
			return NULL;
		if (!file_inode(f)->i_sb->s_bdev) {
			pr_emerg("rawdump_log: %s is not on a disk yet (%s)\n", path,
				 file_inode(f)->i_sb->s_type->name);
			filp_close(f, NULL);
			return NULL;
		}
		pr_emerg("rawdump_log: writing the log to %s on %s\n", path,
			 file_inode(f)->i_sb->s_id);
		return f;
	}
	f = filp_open(path, O_WRONLY | O_LARGEFILE, 0);
	if (IS_ERR(f)) {
		if (tries++ < 3)
			pr_emerg("rawdump_log: no '%s' yet (%s: %ld)\n", log_part, path, PTR_ERR(f));
		return NULL;
	}
	bdev = f_bdev(f);
	name = part_name(bdev);
	if (!*log_part || strcmp(name, log_part)) {
		pr_emerg("rawdump_log: %s is '%s', not the partition '%s'\n", path, name, log_part);
		filp_close(f, NULL);
		return NULL;
	}
	pr_emerg("rawdump_log: writing the log to %s (%s)\n", path, name);
	return f;
}

/* one whole copy of the log (K618LOG ... K618END), zero-padded to 4 KB */
static size_t log_fill(char *text, unsigned int seq, size_t *len)
{
	struct kmsg_dump_iter iter;
	int n;

	*len = 0;
	n = snprintf(text, HEAD, "K618LOG seq %u %s at %llu ms\n", seq, init_utsname()->release,
		     div_u64(local_clock(), NSEC_PER_MSEC));
	kmsg_dump_rewind(&iter);
	kmsg_dump_get_buffer(&iter, true, text + n, (size_t)log_buf_kb * 1024 - n - 8 - BLK, len);
	memcpy(text + n + *len, "K618END\n", 8);
	memset(text + n + *len + 8, 0, ALIGN(n + *len + 8, BLK) - (n + *len + 8));
	return ALIGN(n + *len + 8, BLK);
}

static void write_log(void)
{
	size_t len, total;
	loff_t pos;
	ssize_t w;

	if (!log_file)
		log_file = open_log_dev();
	if (!log_file || !log_text)
		return;
	WRITE_ONCE(log_worker, task_pid_nr(current));
	WRITE_ONCE(log_phase, 1);
	log_seq++;
	pos = ((loff_t)log_offset_kb + (loff_t)(log_seq & 1) * log_slot_kb) * 1024;
	total = log_fill(log_text, log_seq, &len);
	WRITE_ONCE(log_phase, 2);
	w = __kernel_write(log_file, log_text, total, &pos);
	if (w != (ssize_t)total) {
		pr_emerg("rawdump_log: log seq %u FAILED: wrote %zd of %zu\n", log_seq, w, total);
		goto out;
	}
	WRITE_ONCE(log_phase, 3);
	vfs_fsync(log_file, 1);
	WRITE_ONCE(log_done_at, jiffies);
out:
	WRITE_ONCE(log_phase, 0);
	pr_emerg("rawdump_log: log seq %u: %zu bytes of log, to %llu\n", log_seq, len, pos);
}

static void rawdump_log_work(struct work_struct *w);
static DECLARE_DELAYED_WORK(rawdump_log_dw, rawdump_log_work);

static void rawdump_log_work(struct work_struct *w)
{
	write_log();
	if (!log_file)
		queue_delayed_work(system_unbound_wq, &rawdump_log_dw, msecs_to_jiffies(log_poll_ms));
	else if (log_every_ms)
		queue_delayed_work(system_unbound_wq, &rawdump_log_dw, msecs_to_jiffies(log_every_ms));
}

/* the stall watch */
static unsigned int log_stall_ms = 1500;
module_param(log_stall_ms, uint, 0444);
static const char * const log_phase_name[] = { "idle", "reading the log", "writing", "flushing" };
static struct task_struct *log_wd;
static char *log_text2;

static void log_make_direct(struct file *f)
{
	f->f_flags |= O_DIRECT | O_DSYNC;
	f->f_iocb_flags = iocb_flags(f);
}

static bool get_task_struct_safe(struct task_struct *t)
{
	return refcount_inc_not_zero(&t->usage);
}

static void log_stall_stacks(pid_t writer)
{
	struct task_struct *g, *t, *task[16];
	unsigned long ents[24];
	unsigned int n = 0, i, j, nr, st;

	rcu_read_lock();
	for_each_process_thread(g, t) {
		if (n >= ARRAY_SIZE(task))
			goto taken;
		st = READ_ONCE(t->__state);
		if (task_pid_nr(t) != writer &&
		    (!(st & TASK_UNINTERRUPTIBLE) || (st & TASK_NOLOAD)))
			continue;
		if (!get_task_struct_safe(t))
			continue;
		task[n++] = t;
	}
taken:
	rcu_read_unlock();
	for (j = 0; j < n; j++) {
		t = task[j];
		nr = stack_trace_save_tsk(t, ents, ARRAY_SIZE(ents), 0);
		pr_emerg("rawdump_stall: %s[%d]%s state %u, %u frames\n", t->comm, task_pid_nr(t),
			 task_pid_nr(t) == writer ? " (the writer)" : "", READ_ONCE(t->__state), nr);
		for (i = 0; i < nr; i++)
			pr_emerg("rawdump_stall:   %pS\n", (void *)ents[i]);
		put_task_struct(t);
	}
}

static void log_stall_copy(void)
{
	size_t len, total;
	struct file *f;
	char path[80];
	loff_t pos;
	ssize_t w;

	if (!log_text2 || !log_file)
		return;
	if (*log_path) {
		f = get_file(log_file);
	} else {
		snprintf(path, sizeof(path), "/dev/block/by-name/%s", log_part);
		f = filp_open(path, O_WRONLY | O_LARGEFILE, 0);
		if (IS_ERR(f)) {
			pr_emerg("rawdump_stall: no second handle: %ld\n", PTR_ERR(f));
			return;
		}
		log_make_direct(f);
	}
	total = log_fill(log_text2, log_seq + 1, &len);
	pos = ((loff_t)log_offset_kb + 2 * (loff_t)log_slot_kb) * 1024;
	w = __kernel_write(f, log_text2, total, &pos);
	pr_emerg("rawdump_stall: copy into the third slot: wrote %zd of %zu\n", w, total);
	filp_close(f, NULL);
}

static int log_wd_fn(void *unused)
{
	bool told = false;

	sched_set_fifo_low(current);
	while (!kthread_should_stop()) {
		unsigned long done;
		unsigned int ms;

		schedule_timeout_idle(msecs_to_jiffies(500));
		done = READ_ONCE(log_done_at);
		if (!log_file || !done)
			continue;
		ms = jiffies_to_msecs(jiffies - done);
		if (ms < log_stall_ms) {
			told = false;
			continue;
		}
		if (told)
			continue;
		told = true;
		pr_emerg("rawdump_stall: no copy for %u ms; the writer is %s (seq %u, pid %d)\n", ms,
			 log_phase_name[READ_ONCE(log_phase) & 3], log_seq, READ_ONCE(log_worker));
		log_stall_stacks(READ_ONCE(log_worker));
		log_stall_copy();
	}
	return 0;
}

/* the ring */
/* houji built-in: 128 MB ring = the original's recommended layout (3*slot + ring ≈ 140 MB). */
static unsigned int log_ring_kb = 131072;
module_param(log_ring_kb, uint, 0444);
static unsigned int log_ring_ms = 20;
module_param(log_ring_ms, uint, 0444);
static unsigned int log_ring_batch = 24;
module_param(log_ring_batch, uint, 0444);
static unsigned int log_ring_keep_kb = 32768;
module_param(log_ring_keep_kb, uint, 0444);
static char *log_ring_skip = "";
module_param(log_ring_skip, charp, 0444);
static unsigned int log_panic_blocks = 4096;
module_param(log_panic_blocks, uint, 0444);

#define RING_HEAD 96
#define SKIP_MAX 8
static struct task_struct *log_ring_task;
static char *log_ring_buf;
static struct file *log_ring_file;
static struct kmsg_dump_iter log_ring_iter;
static struct kmsg_dump_iter log_ring_done;
static unsigned int log_ring_idx, log_ring_blocks, log_ring_keep, log_ring_err;
static u32 log_ring_run;
static char skip_pat[SKIP_MAX][40];
static unsigned int skip_n, skip_count[SKIP_MAX];

static loff_t log_ring_pos(unsigned int idx)
{
	unsigned int at = idx;

	if (idx >= log_ring_keep)
		at = log_ring_keep + (idx - log_ring_keep) % (log_ring_blocks - log_ring_keep);
	return ((loff_t)log_offset_kb + 3 * (loff_t)log_slot_kb) * 1024 + (loff_t)at * BLK;
}

static void log_skip_parse(void)
{
	const char *p = log_ring_skip;

	while (*p && skip_n < SKIP_MAX) {
		size_t l = strcspn(p, ",");

		if (l && l < sizeof(skip_pat[0]))
			memcpy(skip_pat[skip_n++], p, l);
		p += l;
		if (*p == ',')
			p++;
	}
}

static bool log_skip(const char *line, size_t len)
{
	unsigned int i;

	for (i = 0; i < skip_n; i++) {
		if (strnstr(line, skip_pat[i], len)) {
			skip_count[i]++;
			return true;
		}
	}
	return false;
}

static void log_skip_report(void)
{
	static unsigned long next;
	static unsigned int told;
	unsigned int i, total = 0;
	char line[320];
	int n = 0;

	for (i = 0; i < skip_n; i++)
		total += skip_count[i];
	if (total == told || (next && time_before(jiffies, next)))
		return;
	told = total;
	next = jiffies + 60 * HZ;
	for (i = 0; i < skip_n; i++)
		n += scnprintf(line + n, sizeof(line) - n, "%s %u '%s'", i ? "," : "", skip_count[i],
			       skip_pat[i]);
	pr_info("rawdump_log: left out of the ring so far:%s\n", line);
}

static struct file *log_view_file;

static void log_ring_open(void)
{
	struct file *f, *v;
	char path[80];

	if (log_ring_file || !log_file || !log_ring_buf)
		return;
	if (*log_path)
		f = get_file(log_file);
	else {
		snprintf(path, sizeof(path), "/dev/block/by-name/%s", log_part);
		f = filp_open(path, O_WRONLY | O_LARGEFILE, 0);
	}
	if (IS_ERR(f)) {
		pr_emerg("rawdump_log: log ring has no handle: %ld\n", PTR_ERR(f));
		log_ring_err++;
		return;
	}
	log_make_direct(f);
	log_ring_blocks = max(1u, (unsigned int)(log_ring_kb * 1024 / BLK));
	log_ring_keep = min(log_ring_keep_kb * 1024 / BLK, log_ring_blocks / 2);
	log_skip_parse();
	log_ring_run = get_random_u32();
	kmsg_dump_rewind(&log_ring_iter);
	log_ring_done = log_ring_iter;
	log_ring_file = f;
	if (*log_path) {
		log_name(path, sizeof(path));
		v = filp_open(path, O_RDONLY | O_LARGEFILE, 0);
	} else {
		snprintf(path, sizeof(path), "/dev/block/by-name/%s", log_part);
		v = filp_open(path, O_RDONLY | O_LARGEFILE, 0);
		if (!IS_ERR(v))
			log_make_direct(v);
	}
	if (!IS_ERR(v))
		WRITE_ONCE(log_view_file, v);
	pr_emerg("rawdump_log: log ring on: %u blocks at +%u KB (the first %u kept), every %u ms, %u a tick, run %08x; %u texts left out; read-back %s\n",
		 log_ring_blocks, log_offset_kb + 3 * log_slot_kb, log_ring_keep, log_ring_ms,
		 log_ring_batch, log_ring_run, skip_n, IS_ERR(v) ? "none" : "on");
}

static unsigned int log_ring_drain(unsigned int max)
{
	unsigned int done = 0;
	loff_t pos;

	if (!log_ring_file)
		return 0;
	while (done < max) {
		struct kmsg_dump_iter from = log_ring_iter;
		size_t room = BLK - RING_HEAD - 8, used = 0, len;
		char *text = log_ring_buf + RING_HEAD;
		int n;

		while (room - used >= 256 &&
		       kmsg_dump_get_line(&log_ring_iter, true, text + used, room - used, &len)) {
			if (!log_skip(text + used, len))
				used += len;
		}
		if (!used)
			break;
		n = snprintf(log_ring_buf, RING_HEAD, "K618RNG %u at %llu ms, %zu bytes, run %08x\n",
			     log_ring_idx, div_u64(local_clock(), NSEC_PER_MSEC), used, log_ring_run);
		n = min(n, RING_HEAD - 1);
		memset(log_ring_buf + n, '\n', RING_HEAD - n);
		memcpy(text + used, "K618END\n", 8);
		memset(text + used + 8, 0, room - used);
		pos = log_ring_pos(log_ring_idx);
		if (__kernel_write(log_ring_file, log_ring_buf, BLK, &pos) != BLK) {
			log_ring_iter = from;
			log_ring_err++;
			break;
		}
		log_ring_done = log_ring_iter;
		log_ring_idx++;
		done++;
	}
	return done;
}

static int log_ring_fn(void *unused)
{
	sched_set_fifo_low(current);
	while (!kthread_should_stop()) {
		schedule_timeout_idle(msecs_to_jiffies(log_ring_ms));
		log_ring_open();
		log_ring_drain(log_ring_batch);
		log_skip_report();
	}
	return 0;
}

struct log_view {
	char *blk;
	unsigned int end;
	unsigned int kept;
	unsigned int lo;
	unsigned int at;
};

static unsigned int log_view_records(const struct log_view *v)
{
	return 1 + v->kept + (v->lo > v->kept) + (v->end - v->lo);
}

static ssize_t log_view_read(char *blk, unsigned int idx)
{
	struct kvec iov = { .iov_base = blk, .iov_len = BLK };
	struct file *f = READ_ONCE(log_view_file);
	struct iov_iter iter;
	struct kiocb kiocb;

	if (!f)
		return -ENODEV;
	init_sync_kiocb(&kiocb, f);
	kiocb.ki_pos = log_ring_pos(idx);
	iov_iter_kvec(&iter, ITER_DEST, &iov, 1, BLK);
	return f->f_op->read_iter(&kiocb, &iter);
}

static int log_view_show(struct seq_file *m, void *p)
{
	struct log_view *v = p;
	unsigned int r = v->at, idx, got, run;
	unsigned long long ms;
	size_t len;
	ssize_t n;

	if (!r) {
		seq_printf(m, "rawdump_log: run %08x, %u blocks written: %u kept from the start, %u overwritten, %u after them; %u write errors\n",
			   log_ring_run, v->end, v->kept, v->lo - v->kept, v->end - v->lo, log_ring_err);
		return 0;
	}
	r--;
	if (r < v->kept) {
		idx = r;
	} else if (v->lo > v->kept && r == v->kept) {
		seq_printf(m, "\n[rawdump_log: blocks %u..%u were overwritten]\n\n", v->kept, v->lo - 1);
		return 0;
	} else {
		idx = v->lo + (r - v->kept - (v->lo > v->kept));
	}
	n = log_view_read(v->blk, idx);
	if (n != BLK) {
		seq_printf(m, "\n[rawdump_log: block %u could not be read: %zd]\n", idx, n);
		return 0;
	}
	if (sscanf(v->blk, "K618RNG %u at %llu ms, %zu bytes, run %x", &got, &ms, &len, &run) != 4 ||
	    got != idx || run != log_ring_run || len > BLK - RING_HEAD - 8) {
		seq_printf(m, "\n[rawdump_log: block %u was rewritten during this read]\n", idx);
		return 0;
	}
	seq_write(m, v->blk + RING_HEAD, len);
	return 0;
}

static void *log_view_start(struct seq_file *m, loff_t *pos)
{
	struct log_view *v = m->private;

	if (*pos >= log_view_records(v))
		return NULL;
	v->at = *pos;
	return v;
}

static void *log_view_next(struct seq_file *m, void *p, loff_t *pos)
{
	++*pos;
	return log_view_start(m, pos);
}

static void log_view_stop(struct seq_file *m, void *p)
{
}

static const struct seq_operations log_view_seq = {
	.start = log_view_start,
	.next = log_view_next,
	.stop = log_view_stop,
	.show = log_view_show,
};

static int log_view_open(struct inode *inode, struct file *file)
{
	struct log_view *v = __seq_open_private(file, &log_view_seq, sizeof(*v));
	unsigned int wrap;

	if (!v)
		return -ENOMEM;
	v->blk = (char *)__get_free_page(GFP_KERNEL);
	if (!v->blk) {
		seq_release_private(inode, file);
		return -ENOMEM;
	}
	v->end = READ_ONCE(log_ring_idx);
	wrap = log_ring_blocks - log_ring_keep;
	v->kept = min(v->end, log_ring_keep);
	v->lo = v->end - v->kept > wrap ? v->end - wrap : v->kept;
	return 0;
}

static int log_view_release(struct inode *inode, struct file *file)
{
	struct log_view *v = ((struct seq_file *)file->private_data)->private;

	free_page((unsigned long)v->blk);
	return seq_release_private(inode, file);
}

static const struct proc_ops log_view_ops = {
	.proc_open = log_view_open,
	.proc_read_iter = seq_read_iter,
	.proc_lseek = seq_lseek,
	.proc_release = log_view_release,
};
static bool log_view_on;

static atomic_t log_panic_busy = ATOMIC_INIT(0);
static unsigned int log_panic_runs;

static void log_panic_drain(const char *why, struct pt_regs *regs)
{
	unsigned long flags;
	unsigned int n, i, from;

	if (!log_ring_file || log_panic_runs >= 3 || atomic_cmpxchg(&log_panic_busy, 0, 1))
		return;
	log_panic_runs++;
	if (in_interrupt()) {
		pr_emerg("rawdump_log: %s in interrupt context: the ring's thread writes it\n", why);
		if (regs)
			show_regs(regs);
		from = READ_ONCE(log_ring_idx);
		if (log_ring_task)
			wake_up_process(log_ring_task);
		for (i = 0; i < 300; i++) {
			mdelay(1);
			if (i >= 60 && READ_ONCE(log_ring_idx) > from + 1)
				break;
		}
		atomic_set(&log_panic_busy, 0);
		return;
	}
	pr_emerg("rawdump_log: %s: writing the rest of the log (%u blocks so far, %u errors)\n", why,
		 log_ring_idx, log_ring_err);
	log_ring_iter = log_ring_done;
	local_irq_save(flags);
	local_irq_enable();
	n = log_ring_drain(log_panic_blocks);
	local_irq_restore(flags);
	pr_emerg("rawdump_log: %s: %u blocks written\n", why, n);
	atomic_set(&log_panic_busy, 0);
}

static int rawdump_panic_event(struct notifier_block *nb, unsigned long ev, void *p)
{
	log_panic_drain("panic", NULL);
	return NOTIFY_DONE;
}

static int rawdump_die_event(struct notifier_block *nb, unsigned long ev, void *p)
{
	struct die_args *args = p;

	if (ev != DIE_OOPS)
		return NOTIFY_DONE;
	if (in_interrupt()) {
		log_panic_drain("oops", args ? args->regs : NULL);
		return NOTIFY_DONE;
	}
	pr_emerg("rawdump_log: oops in task context: the ring's thread writes it\n");
	if (log_ring_task)
		wake_up_process(log_ring_task);
	return NOTIFY_DONE;
}

static struct notifier_block rawdump_panic_nb = {
	.notifier_call = rawdump_panic_event,
	.priority = 100,
};
static struct notifier_block rawdump_die_nb = {
	.notifier_call = rawdump_die_event,
	.priority = 100,
};
static bool panic_nb_on, die_nb_on;

static unsigned long delay_until(unsigned int ms)
{
	u64 now = div_u64(local_clock(), NSEC_PER_MSEC);

	return msecs_to_jiffies(ms > now ? ms - now : 0);
}

static int __init rawdump_log_init(void)
{
	if (!*log_part && !*log_path) {
		pr_info("rawdump_log: no log_part or log_path given: doing nothing\n");
		return 0;
	}
	if (log_buf_kb < 8 || log_buf_kb > log_slot_kb) {
		pr_err("rawdump_log: log_buf_kb %u must be at least 8 and at most log_slot_kb %u\n",
		       log_buf_kb, log_slot_kb);
		return -EINVAL;
	}
	pr_info("rawdump_log: log '%s%s' from %u ms every %u ms (poll %u), %u KB slots at +%u KB\n",
		log_part, log_path, log_start_ms, log_every_ms, log_poll_ms, log_slot_kb,
		log_offset_kb);
	log_text = vmalloc((size_t)log_buf_kb * 1024);
	if (!log_text)
		return -ENOMEM;
	queue_delayed_work(system_unbound_wq, &rawdump_log_dw, delay_until(log_start_ms));
	if (log_ring_kb && log_ring_ms) {
		log_ring_buf = (char *)__get_free_page(GFP_KERNEL);
		log_ring_task = log_ring_buf ? kthread_run(log_ring_fn, NULL, "rawdump_ring") : NULL;
		if (IS_ERR(log_ring_task))
			log_ring_task = NULL;
		if (log_ring_task) {
			panic_nb_on = !atomic_notifier_chain_register(&panic_notifier_list,
								     &rawdump_panic_nb);
			die_nb_on = !register_die_notifier(&rawdump_die_nb);
			log_view_on = !!proc_create("rawdump_log", 0444, init_net.proc_net,
						    &log_view_ops);
		}
		pr_emerg("rawdump_log: log ring %s (%u KB), panic dump %s, oops dump %s, /proc/net/rawdump_log %s\n",
			 log_ring_task ? "asked for" : "NOT on", log_ring_kb,
			 panic_nb_on ? "on" : "NOT on", die_nb_on ? "on" : "NOT on",
			 log_view_on ? "on" : "NOT on");
	}
	if (log_stall_ms && log_every_ms) {
		log_text2 = vmalloc((size_t)log_buf_kb * 1024);
		log_wd = log_text2 ? kthread_run(log_wd_fn, NULL, "rawdump_wd") : NULL;
		if (IS_ERR(log_wd))
			log_wd = NULL;
		pr_emerg("rawdump_log: stall watch %s (%u ms)\n", log_wd ? "on" : "NOT on",
			 log_stall_ms);
	}
	return 0;
}
module_init(rawdump_log_init);

static void __exit rawdump_log_exit(void)
{
	if (panic_nb_on)
		atomic_notifier_chain_unregister(&panic_notifier_list, &rawdump_panic_nb);
	if (die_nb_on)
		unregister_die_notifier(&rawdump_die_nb);
	if (log_view_on)
		remove_proc_entry("rawdump_log", init_net.proc_net);
	if (log_ring_task)
		kthread_stop(log_ring_task);
	if (log_view_file)
		filp_close(log_view_file, NULL);
	if (log_ring_file)
		filp_close(log_ring_file, NULL);
	if (log_ring_buf)
		free_page((unsigned long)log_ring_buf);
	if (log_wd)
		kthread_stop(log_wd);
	cancel_delayed_work_sync(&rawdump_log_dw);
	if (log_file)
		filp_close(log_file, NULL);
	vfree(log_text);
	vfree(log_text2);
}
module_exit(rawdump_log_exit);

MODULE_DESCRIPTION("Kernel log recorder onto a raw partition (6.1 port)");
MODULE_AUTHOR("Jiaqi (k618_probe)");
MODULE_AUTHOR("NikoRurQwQRuaaMeow <nikorur666mc@gmail.com> (log-only extraction)");
MODULE_LICENSE("GPL");
