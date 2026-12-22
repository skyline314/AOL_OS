/*
 * timeshare_sim.c - Simulasi Time-Sharing (Round-Robin) dengan
 *                   custom system call #548 (timeshare_dispatch).
 *
 * Pembagian tugas:
 *   USER SPACE  (file ini)  : membuat proses (fork), menentukan giliran
 *                             Round-Robin, mencatat statistik.
 *   KERNEL SPACE (sys_timeshare.c): menjalankan satu time slice ->
 *                             hrtimer (timer) + SIGCONT/SIGSTOP (signal).
 *
 * Build : gcc -Wall -Wextra -O2 -o timeshare_sim timeshare_sim.c
 * Jalan : ./timeshare_sim      (wajib di kernel yang sudah punya syscall 548)
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <signal.h>
#include <time.h>
#include <sys/wait.h>
#include <sys/syscall.h>

#define MAX_PROCESSES 10
#define MAX_BURST     60
#define MAX_SLICES    1024
#define SYS_TIMESHARE_DISPATCH 548

#define TS_FINISHED  1
#define TS_PREEMPTED 2

struct ts_result {
    int  status;      /* TS_FINISHED atau TS_PREEMPTED */
    long elapsed_ms;  /* lama slice menurut kernel (ms) */
};

typedef struct {
    int    id;
    pid_t  pid;
    int    burst_time;      
    int    finished;
    double first_run;       
    double turnaround;      
    int    slices;          
} Process;

typedef struct {
    int    proc_id;
    double start, end;
    int    finished;
    long   kernel_ms;
} Slice;

static Process procs[MAX_PROCESSES];
static Slice   slices[MAX_SLICES];
static int     num_procs = 0;
static int     num_slices = 0;

static double now_sec(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static double cpu_sec(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* ---------------------------------------------------------------
 * Proses anak: "pekerjaan" yang dijadwalkan.
 * Langsung men-SIGSTOP dirinya (status READY) dan baru berjalan
 * saat kernel mengirim SIGCONT. Waktu dihitung dengan CPU time,
 * jadi detik saat proses sedang di-stop tidak ikut terhitung.
 * --------------------------------------------------------------- */
static void worker_task(int proc_id, int burst_time)
{
    signal(SIGINT,  SIG_DFL);
    signal(SIGTERM, SIG_DFL);
    raise(SIGSTOP);

    double t0 = cpu_sec();
    for (int sec = 1; sec <= burst_time; sec++) {
        while (cpu_sec() - t0 < sec)
            ;                                   /* busy loop = "bekerja" */
        printf("   [P%d | PID %d] unit kerja %d/%d selesai\n",
               proc_id, getpid(), sec, burst_time);
        fflush(stdout);
    }
    printf("   [P%d | PID %d] >>> SELESAI <<<\n", proc_id, getpid());
    fflush(stdout);
    _exit(0);       /* _exit: jangan jalankan atexit milik parent */
}

/* ---------------------------------------------------------------
 * Pembersihan: kalau parent berhenti (error / Ctrl+C), anak-anak
 * yang masih ter-stop harus dibunuh agar tidak jadi proses yatim.
 * --------------------------------------------------------------- */
static void kill_children(void)
{
    for (int i = 0; i < num_procs; i++) {
        if (procs[i].pid > 0 && !procs[i].finished) {
            kill(procs[i].pid, SIGKILL);
            waitpid(procs[i].pid, NULL, 0);
            procs[i].finished = 1;
        }
    }
}

static void on_signal(int sig)
{
    for (int i = 0; i < num_procs; i++)
        if (procs[i].pid > 0 && !procs[i].finished) {
            kill(procs[i].pid, SIGKILL);
            waitpid(procs[i].pid, NULL, 0);     /* async-signal-safe */
        }
    _exit(128 + sig);
}

/* Cek apakah kernel yang sedang jalan punya syscall 548 */
static int kernel_supports_syscall(void)
{
    errno = 0;
    long r = syscall(SYS_TIMESHARE_DISPATCH, 0, 0, 1, NULL);
    return !(r < 0 && errno == ENOSYS);
}

static void print_gantt(double quantum)
{
    printf("\n---------------- GANTT CHART (quantum = %.0fs) ----------------\n", quantum);
    printf("%-4s %-8s %-8s %-6s %-12s %s\n", "No", "Mulai", "Selesai", "Proses", "Hasil", "Kernel(ms)");
    for (int i = 0; i < num_slices; i++)
        printf("%-4d %-8.2f %-8.2f P%-5d %-12s %ld\n", i + 1,
               slices[i].start, slices[i].end, slices[i].proc_id,
               slices[i].finished ? "SELESAI" : "PREEMPTED", slices[i].kernel_ms);

    printf("\n");
    for (int i = 0; i < num_slices; i++)
        printf("|P%d(%.1fs)", slices[i].proc_id, slices[i].end - slices[i].start);
    printf("|\n");
}

int main(void)
{
    int quantum;

    setvbuf(stdout, NULL, _IOLBF, 0);

    printf("====================================================\n");
    printf("   SIMULASI TIME-SHARING OS (KERNEL SYSCALL #%d)\n", SYS_TIMESHARE_DISPATCH);
    printf("====================================================\n");

    if (!kernel_supports_syscall()) {
        fprintf(stderr,
            "ERROR: kernel ini belum punya syscall %d (ENOSYS).\n"
            "Boot ke kernel hasil build (cek: uname -r  -> 6.8.12-timeshare).\n",
            SYS_TIMESHARE_DISPATCH);
        return 1;
    }

    printf("Jumlah proses (1-%d): ", MAX_PROCESSES);
    fflush(stdout);
    if (scanf("%d", &num_procs) != 1 || num_procs < 1 || num_procs > MAX_PROCESSES) {
        fprintf(stderr, "Jumlah proses tidak valid.\n");
        return 1;
    }
    printf("Time quantum (detik, >= 1): ");
    fflush(stdout);
    if (scanf("%d", &quantum) != 1 || quantum < 1) {
        fprintf(stderr, "Time quantum tidak valid.\n");
        return 1;
    }
    for (int i = 0; i < num_procs; i++) {
        procs[i].id = i + 1;
        printf("Burst time P%d (detik, 1-%d): ", i + 1, MAX_BURST);
        fflush(stdout);
        if (scanf("%d", &procs[i].burst_time) != 1 ||
            procs[i].burst_time < 1 || procs[i].burst_time > MAX_BURST) {
            fprintf(stderr, "Burst time tidak valid.\n");
            return 1;
        }
    }

    atexit(kill_children);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigaction(SIGINT,  &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    /* --- Tahap 1: buat proses, semuanya READY (stopped) --- */
    printf("\n[SCHEDULER] Membuat %d proses...\n", num_procs);
    for (int i = 0; i < num_procs; i++) {
        fflush(stdout);                 /* cegah buffer ter-duplikasi ke child */
        pid_t pid = fork();
        if (pid < 0) {
            perror("fork");
            return 1;
        }
        if (pid == 0)
            worker_task(procs[i].id, procs[i].burst_time);

        procs[i].pid = pid;
        waitpid(pid, NULL, WUNTRACED);  /* tunggu sampai child benar-benar stopped */
        printf("[SCHEDULER] P%d dibuat (PID %d, burst %ds) -> READY\n",
               procs[i].id, pid, procs[i].burst_time);
    }

    /* --- Tahap 2: Round-Robin, tiap slice dijalankan oleh kernel --- */
    printf("\n[SCHEDULER] Mulai Round-Robin (quantum = %ds)\n\n", quantum);
    double sim_start = now_sec();
    int completed = 0, context_switches = 0, cur = -1;

    while (completed < num_procs) {
        do { cur = (cur + 1) % num_procs; } while (procs[cur].finished);
        Process *p = &procs[cur];

        context_switches++;
        double t_start = now_sec() - sim_start;
        if (p->slices == 0)
            p->first_run = t_start;
        p->slices++;
        printf("[SCHEDULER | t=%5.2fs] Context switch #%d -> P%d (PID %d) diserahkan ke kernel\n",
               t_start, context_switches, p->id, p->pid);

        struct ts_result res = {0, 0};
        
        /* p->slices sudah di-increment di atas, jadi dikurangi 1 */
        int remaining = p->burst_time - (p->slices - 1) * quantum;
        /* slice terakhir: +1 detik supaya child sempat exit */
        int q = (remaining <= quantum) ? quantum + 1 : quantum;
        long ret = syscall(SYS_TIMESHARE_DISPATCH, p->id, p->pid, q, &res);
        if (ret < 0) {
            perror("syscall timeshare_dispatch");
            return 1;                   /* atexit -> kill_children() */
        }

        /* Sumber kebenaran status proses = OS (waitpid), bukan tebakan. */
        int st = 0;
        waitpid(p->pid, &st, WUNTRACED);
        double t_end = now_sec() - sim_start;
        int done = WIFEXITED(st) || WIFSIGNALED(st);

        if (num_slices < MAX_SLICES) {
            slices[num_slices].proc_id   = p->id;
            slices[num_slices].start     = t_start;
            slices[num_slices].end       = t_end;
            slices[num_slices].finished  = done;
            slices[num_slices].kernel_ms = res.elapsed_ms;
            num_slices++;
        }

        if (done) {
            p->finished   = 1;
            p->turnaround = t_end;
            completed++;
            printf("[SCHEDULER | t=%5.2fs] Kernel: P%d SELESAI (slice %ld ms, turnaround %.2fs)\n\n",
                   t_end, p->id, res.elapsed_ms, p->turnaround);
        } else {
            printf("[SCHEDULER | t=%5.2fs] Kernel: quantum habis, P%d PREEMPTED (slice %ld ms)\n\n",
                   t_end, p->id, res.elapsed_ms);
        }
    }

    print_gantt(quantum);

    double sum_tat = 0, sum_wait = 0, sum_resp = 0;
    printf("\n================= RINGKASAN EKSEKUSI ================\n");
    printf("%-6s %-7s %-9s %-7s %-9s %-9s %-10s\n",
           "Proses", "PID", "Burst(s)", "Slice", "Response", "Waiting", "Turnaround");
    for (int i = 0; i < num_procs; i++) {
        double wait = procs[i].turnaround - procs[i].burst_time;
        printf("P%-5d %-7d %-9d %-7d %-9.2f %-9.2f %-10.2f\n",
               procs[i].id, procs[i].pid, procs[i].burst_time, procs[i].slices,
               procs[i].first_run, wait, procs[i].turnaround);
        sum_tat  += procs[i].turnaround;
        sum_wait += wait;
        sum_resp += procs[i].first_run;
    }
    printf("-----------------------------------------------------\n");
    printf("Total context switch   : %d\n", context_switches);
    printf("Average turnaround time: %.2f detik\n", sum_tat  / num_procs);
    printf("Average waiting time   : %.2f detik\n", sum_wait / num_procs);
    printf("Average response time  : %.2f detik\n", sum_resp / num_procs);
    printf("=====================================================\n");
    return 0;
}
