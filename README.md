# Time-Sharing Simulator dengan Custom System Call (COMP6697001 - AOL)

Round-Robin time-sharing: **user-space** (fork + penjadwal) memanggil **syscall #548**
`timeshare_dispatch`; **kernel** menjalankan satu time slice dengan **hrtimer** (timer)
dan **SIGCONT/SIGSTOP** (signal).

## Isi folder
| File | Fungsi |
|---|---|
| `kernel/sys_timeshare.c` | implementasi syscall (kernel space) |
| `kernel/Makefile` | `obj-y := sys_timeshare.o` |
| `kernel/kernel_changes.patch` | diff ke source kernel 6.8.12 (Kbuild, syscalls.h, syscall_64.tbl) |
| `timeshare_sim.c` | program user-space (penjadwal Round-Robin) |
| `setup_kernel.sh` | otomatis: download, patch, config, build, install kernel |
| `run_tests.sh` | 4 skenario uji + bukti dmesg, log di `test_logs/` |
| `Makefile` | `make` (compile), `make test`, `make package` (zip) |

## Langkah
1. **VM**: disk >= 40 GB, RAM >= 4 GB. Ambil *snapshot* VirtualBox dulu.
2. Salin folder ini ke VM (mis. `~/os_project`), lalu:
   ```bash
   cd ~/os_project
   chmod +x *.sh
   ./setup_kernel.sh        # 30-90 menit. Kalau terputus, jalankan lagi (aman diulang)
   sudo reboot
   ```
3. Setelah reboot: `uname -r` harus `6.8.12-timeshare` (rekam ini untuk video).
4. ```bash
   cd ~/os_project && make && ./run_tests.sh      # semua harus [PASS]
   ```
5. Demo manual (video): terminal 1 `sudo dmesg -w | grep KERNEL-TS`,
   terminal 2 `./timeshare_sim` -> input `3 2 5 3 7` (jumlah, quantum, burst P1..P3).
6. `sudo apt install zip && make package` -> `TimeShare_Submission.zip`; tambahkan video / link OneDrive.
7. Kalau kernel baru gagal boot: pilih kernel lama di GRUB (Advanced options).

## Susunan video (5-10 menit)
| Menit | Isi | Rubrik |
|---|---|---|
| 0:00-1:00 | `uname -r`, `cat /etc/os-release`, `gcc --version` | Install OS (30%) |
| 1:00-2:30 | tunjukkan 5 perubahan di source kernel (`grep -n timeshare Kbuild ...tbl ...syscalls.h`) | Integrasi syscall |
| 2:30-5:30 | walk-through `sys_timeshare.c` (alur di bawah) | Penjelasan (30%) |
| 5:30-7:00 | walk-through `timeshare_sim.c`: fork+SIGSTOP, loop RR, `waitpid` | Penjelasan |
| 7:00-9:30 | demo `3 2 5 3 7` + `dmesg -w`, lalu `./run_tests.sh` | Program (40%) |

## Alur yang harus bisa dijelaskan
`syscall(548, ...)` -> nomor 548 di `syscall_64.tbl` -> `SYSCALL_DEFINE4` (4 argumen) ->
`pid_task` di bawah `rcu_read_lock` + `get_task_struct` -> cek child/`CAP_KILL` ->
`hrtimer_start` + `SIGCONT` -> tidur di wait queue (`wait_event_interruptible_timeout`) ->
callback hrtimer (hardirq: hanya set flag + wake) -> `SIGSTOP` dikirim dari process context ->
`copy_to_user` mengembalikan `struct ts_result`.

Pertanyaan yang mungkin muncul:
- Kenapa callback tidak langsung `send_sig`? Callback jalan di hardirq context; kerja berat/berpotensi blocking dihindari, cukup tandai + bangunkan.
- Kenapa polling 5 ms? Exit-nya proses target tidak membangunkan wait queue kita.
- Kenapa `copy_to_user`? Pointer `__user` tidak boleh diakses langsung (bisa invalid/tidak dipetakan).
- Kenapa cek `real_parent`? Tanpa itu user biasa bisa men-SIGSTOP proses siapa pun.
- Kenapa status diambil dari `waitpid`? Itu sumber kebenaran status proses; kernel bisa kalah balapan di batas quantum.
- Kasus burst = kelipatan quantum: timer menang tipis, jadi ada slice terakhir ~0 ms. Itu perilaku Round-Robin yang wajar.
