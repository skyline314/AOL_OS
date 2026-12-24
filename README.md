# Simulasi Time-Sharing dengan System Call #548

AOL Case Study, Operating Systems (COMP6697001)

Link Video : https://drive.google.com/file/d/1z7n6nX8x-iHexS2sgZgbDqP3WIfC8nrn/view?usp=sharing

Kelompok 4 
- Agnes Gonxha Febriane Sukma - 2802539766
- Andreas Calvin Hartono - 2802550075
- Bioline Alexandri Hendra Santosa - 2802540212
- Kenny Wijaya - 2802538630

Program ini menjalankan Round-Robin di Linux. Giliran proses diatur di user space, tetapi setiap time slice dieksekusi oleh kernel lewat system call buatan sendiri, `timeshare_dispatch` (nomor 548). Di dalamnya, sebuah `hrtimer` menghitung quantum, lalu `SIGCONT` dan `SIGSTOP` menjalankan dan menghentikan proses.

Dibuat untuk kernel **7.0.0** di x86-64. Di kernel tanpa syscall ini, program langsung berhenti dengan pesan `ENOSYS`.

## Isi folder

| File | Fungsi |
|---|---|
| `timeshare_sim.c` | Scheduler di user space: `fork`, urutan Round-Robin, Gantt chart, statistik |
| `Makefile` | Build simulator (`make`), tes (`make test`), dan zip pengumpulan (`make package`) |
| `run_tests.sh` | Skenario uji, log disimpan di `test_logs/` |
| `setup_kernel.sh` | Mengunduh, menambal, mengonfigurasi, build, dan memasang kernel |
| `kernel/sys_timeshare.c` | Sumber system call. File inilah yang disalin ke source kernel |
| `kernel/Makefile` | Makefile untuk folder `timeshare_sys/` di source kernel |
| `kernel/kernel_changes.patch` | Rekaman semua perubahan pada source kernel |
| `config/` | Config kernel Ubuntu 7.0.0 |

## Cara kerja satu time slice

1. Scheduler memilih proses berikutnya yang belum selesai.
2. Ia memanggil syscall 548 dengan PID dan quantum.
3. Kernel memastikan PID itu child si pemanggil (atau pemanggil punya `CAP_KILL`).
4. Kernel menyalakan `hrtimer` dan mengirim `SIGCONT`.
5. Kernel tidur, dan tiap 5 ms mengecek apakah proses sudah exit.
6. Kalau quantum habis duluan, proses dikirimi `SIGSTOP`.
7. Scheduler memastikan status proses dengan `waitpid`, lalu mencatat slice.

### Flowchart

```mermaid
flowchart TD
    subgraph US["User space: timeshare_sim.c"]
        A["Baca input, fork N child<br/>(tiap child SIGSTOP)"] --> B{"Semua proses selesai?"}
        B -- "Ya" --> Z["Cetak Gantt chart dan statistik"]
        B -- "Tidak" --> C["Pilih proses berikutnya (Round-Robin)"]
        C --> D{"Sisa burst <= quantum?"}
        D -- "Ya" --> E["q = quantum + 1"]
        D -- "Tidak" --> F["q = quantum"]
        E --> G["syscall 548 (proc_id, pid, q, &res)"]
        F --> G
        W["waitpid: cek status proses"] --> X["Catat slice,<br/>tandai selesai jika exit"]
        X --> B
    end
    subgraph KS["Kernel: sys_timeshare"]
        H["Validasi argumen dan PID"] --> I["Nyalakan hrtimer, kirim SIGCONT"]
        I --> J["Tidur, cek tiap 5 ms<br/>sampai timer habis atau child exit"]
        J --> K{"Child sudah exit?"}
        K -- "Ya" --> L["status = FINISHED"]
        K -- "Tidak" --> M["Kirim SIGSTOP<br/>status = PREEMPTED"]
        L --> N["copy_to_user"]
        M --> N
    end
    G --> H
    N --> W
```

Jika syscall gagal (argumen salah, PID tidak ditemukan, tidak berizin, atau terputus signal), program berhenti dan membunuh child yang tersisa.

### Kenapa slice terakhir dapat tambahan 1 detik

Child bekerja berdasarkan *CPU time*, sedangkan quantum diukur dalam *wall time*. Selalu ada beberapa milidetik yang hilang untuk dispatch. Tanpa toleransi, proses dengan burst 4 detik dan quantum 2 detik belum selesai setelah dua giliran dan butuh giliran ketiga yang isinya hanya beberapa milidetik.

Karena itu, kalau sisa burst sudah muat dalam satu quantum, scheduler meminta `quantum + 1`. Proses tetap exit begitu pekerjaannya selesai, dan syscall langsung kembali. Di `dmesg`, slice terakhir akan tertulis dengan quantum yang lebih besar 1 detik.

> **Catatan video demo:** video direkam sebelum perbaikan slice terakhir (`quantum + 1`), sehingga semua baris `dmesg` di video menunjukkan `quantum 2s`. Pada kode yang dikumpulkan, slice terakhir tiap proses tertulis `quantum 3s`. Perbaikan ini mencegah slice tambahan ketika burst kelipatan quantum. Demo dengan burst 5, 3, dan 7 tetap menghasilkan 9 context switch pada kedua versi.

## Build kernel

Jalankan di VM Ubuntu 26.04 sebagai user biasa, dan ambil snapshot dulu. Siapkan ruang disk kosong minimal 30 GB dan aktifkan entri `deb-src`.

```bash
./setup_kernel.sh
sudo reboot
```

Tahapnya bisa dijalankan satu per satu: `deps`, `fetch`, `patch`, `config`, `build`, `install` (contoh: `./setup_kernel.sh build`).

Setelah reboot, cek versinya:

```bash
uname -r    # 7.0.0-timeshare
```

Kalau gagal boot, pilih `7.0.0-14-generic` lewat *Advanced options for Ubuntu* di GRUB.

## Menjalankan simulator

```bash
make
./timeshare_sim
```

Program meminta jumlah proses (1-10), time quantum dalam detik, lalu burst time tiap proses (1-60 detik). Tidak perlu `sudo`.

Contoh input untuk demo: 3 proses, quantum 2, burst 5, 3, dan 7. Hasilnya 9 context switch.

Untuk melihat jejak di kernel:

```bash
sudo dmesg | grep KERNEL-TS
```

## Menguji

Compile ulang dulu, baru jalankan tesnya:

```bash
make clean && make
./run_tests.sh
```

| Skenario | Quantum | Burst | Context switch yang diharapkan |
|---|---|---|---|
| Burst lebih besar dari quantum | 2 | 3 | 2 |
| Burst lebih kecil dari quantum | 3 | 1 | 1 |
| Tiga proses (demo utama) | 2 | 5, 3, 7 | 9 |
| Burst kelipatan quantum | 2 | 4 | 2 |

Script juga mencocokkan jumlah `DISPATCH` di `dmesg` dengan jumlah context switch. Kalau `dmesg` tidak bisa dibaca, pengecekan ini dilewati dan output menampilkan `dmesg dispatch=-1`.
