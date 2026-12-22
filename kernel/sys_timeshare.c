// SPDX-License-Identifier: GPL-2.0
/*
 * sys_timeshare.c - custom system call #548: timeshare_dispatch
 *
 * Satu "time slice" Round-Robin dijalankan sepenuhnya oleh kernel:
 *   1. cari task target (harus child dari pemanggil)
 *   2. nyalakan hrtimer sebesar quantum
 *   3. kirim SIGCONT  -> proses target mulai berjalan
 *   4. tidur sampai (timer berbunyi) ATAU (proses target selesai)
 *   5. kalau timer berbunyi dan proses belum selesai -> kirim SIGSTOP (preempt)
 *   6. laporkan hasil (selesai / preempted + durasi) ke user-space
 */
#include <linux/kernel.h>
#include <linux/syscalls.h>
#include <linux/sched.h>
#include <linux/sched/signal.h>
#include <linux/pid.h>
#include <linux/hrtimer.h>
#include <linux/ktime.h>
#include <linux/jiffies.h>
#include <linux/wait.h>
#include <linux/atomic.h>
#include <linux/capability.h>
#include <linux/uaccess.h>
#include <linux/rcupdate.h>

#define TS_FINISHED   1   /* proses target sudah exit            */
#define TS_PREEMPTED  2   /* quantum habis, proses di-SIGSTOP    */
#define TS_MAX_QUANTUM_SEC 3600
#define TS_POLL_MS    5   /* interval cek "apakah target sudah exit" */

/* Struktur ini HARUS identik dengan yang ada di timeshare_sim.c */
struct ts_result {
	int  status;      /* TS_FINISHED atau TS_PREEMPTED          */
	long elapsed_ms;  /* lama slice yang diukur kernel (ms)     */
};

struct ts_timer_ctx {
	struct hrtimer   timer;
	wait_queue_head_t wq;
	atomic_t         expired;  /* 1 = quantum habis */
};

/*
 * Callback hrtimer: jalan di hardirq context, jadi HANYA boleh
 * non-blocking. Ia cuma menandai "quantum habis" lalu membangunkan
 * syscall yang sedang tidur. SIGSTOP dikirim dari process context
 * (di dalam syscall), bukan di sini.
 */
static enum hrtimer_restart ts_hrtimer_callback(struct hrtimer *t)
{
	struct ts_timer_ctx *ctx = container_of(t, struct ts_timer_ctx, timer);

	atomic_set(&ctx->expired, 1);
	wake_up_interruptible(&ctx->wq);
	return HRTIMER_NORESTART;
}

SYSCALL_DEFINE4(timeshare_dispatch,
		int, proc_id,
		pid_t, target_pid,
		int, quantum_sec,
		struct ts_result __user *, user_res)
{
	struct ts_timer_ctx ctx;
	struct task_struct *task;
	struct ts_result res;
	ktime_t start_time;
	bool is_child = false;
	bool interrupted = false;

	if (!user_res || quantum_sec <= 0 || quantum_sec > TS_MAX_QUANTUM_SEC)
		return -EINVAL;

	/* 1. cari task target. pid_task() wajib di dalam rcu_read_lock(),
	 *    dan get_task_struct() menahan task agar tidak di-free. */
	rcu_read_lock();
	task = pid_task(find_vpid(target_pid), PIDTYPE_PID);
	if (task) {
		is_child = (rcu_dereference(task->real_parent) == current);
		get_task_struct(task);
	}
	rcu_read_unlock();

	if (!task)
		return -ESRCH;

	/* Keamanan: tanpa ini, user biasa bisa SIGSTOP/SIGCONT proses
	 * siapa pun. Hanya child sendiri (atau CAP_KILL) yang diizinkan. */
	if (!is_child && !capable(CAP_KILL)) {
		put_task_struct(task);
		return -EPERM;
	}

	/* 2. siapkan wait queue + hrtimer sebesar quantum */
	init_waitqueue_head(&ctx.wq);
	atomic_set(&ctx.expired, 0);
	hrtimer_setup(&ctx.timer, ts_hrtimer_callback,
              CLOCK_MONOTONIC, HRTIMER_MODE_REL);

	pr_info("[KERNEL-TS] DISPATCH P%d (PID %d) | quantum %ds\n",
		proc_id, target_pid, quantum_sec);

	start_time = ktime_get();
	hrtimer_start(&ctx.timer, ktime_set(quantum_sec, 0), HRTIMER_MODE_REL);

	/* 3. lanjutkan proses target */
	send_sig(SIGCONT, task, 1);

	/* 4. tidur. Exit-nya proses target tidak membangunkan wait queue
	 *    kita, jadi bangun tiap TS_POLL_MS untuk mengecek exit_state. */
	for (;;) {
		long rem = wait_event_interruptible_timeout(ctx.wq,
				atomic_read(&ctx.expired),
				msecs_to_jiffies(TS_POLL_MS));

		if (rem < 0) {                      /* terputus signal (Ctrl+C) */
			interrupted = true;
			break;
		}
		if (atomic_read(&ctx.expired))      /* quantum habis */
			break;
		if (READ_ONCE(task->exit_state))    /* target sudah exit */
			break;
	}

	/* hrtimer_cancel() menunggu callback yang sedang jalan selesai,
	 * jadi aman: ctx (di stack) tidak dipakai lagi setelah ini. */
	hrtimer_cancel(&ctx.timer);

	if (interrupted) {
		put_task_struct(task);
		return -EINTR;
	}

	/* 5. tentukan hasil. Kalau target sudah exit -> SELESAI (menang
	 *    atas timer jika keduanya terjadi bersamaan). */
	if (READ_ONCE(task->exit_state)) {
		res.status = TS_FINISHED;
		pr_info("[KERNEL-TS] COMPLETE P%d (PID %d) selesai sebelum/saat quantum habis\n",
			proc_id, target_pid);
	} else {
		res.status = TS_PREEMPTED;
		send_sig(SIGSTOP, task, 1);
		pr_info("[KERNEL-TS] PREEMPT  P%d (PID %d) quantum habis -> SIGSTOP\n",
			proc_id, target_pid);
	}

	res.elapsed_ms = ktime_to_ms(ktime_sub(ktime_get(), start_time));
	put_task_struct(task);

	/* 6. kembalikan hasil ke user-space (pointer __user tidak boleh
	 *    diakses langsung, wajib lewat copy_to_user) */
	if (copy_to_user(user_res, &res, sizeof(res)))
		return -EFAULT;

	return 0;
}
