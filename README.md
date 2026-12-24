# Simulasi Time-Sharing dengan System Call #548

AOL Case Study, Operating Systems (COMP6697001)

Kelompok 4 
- Agnes Gonxha Febriane Sukma - 2802539766
- Andreas Calvin Hartono - 2802550075
- Bioline Alexandri Hendra Santosa - 2802540212
- Kenny Wijaya - 28025385630

Program ini menjalankan Round-Robin di Linux. Giliran proses diatur di user space, tetapi setiap time slice dieksekusi oleh kernel lewat system call buatan sendiri, `timeshare_dispatch` (nomor 548). Di dalamnya, sebuah `hrtimer` menghitung quantum, lalu `SIGCONT` dan `SIGSTOP` menjalankan dan menghentikan proses.

Dibuat untuk kernel **7.0.0** di x86-64. Di kernel tanpa syscall ini, program langsung berhenti dengan pesan `ENOSYS`.

## Isi folder

| File | Fungsi |
|---|---|
| `timeshare_sim.c` | Scheduler di user space: `fork`, urutan Round-Robin, Gantt chart, statistik |
| `kernel_changes.patch` | Semua perubahan kernel. Versi syscall di sinilah yang di-build |
| `sys_timeshare.c` | Salinan sumber syscall supaya gampang dibaca |
| `Makefile` | Makefile untuk folder `timeshare_sys/` di source kernel (bukan untuk simulator) |
| `run_tests.sh` | Skenario uji, log disimpan di `test_logs/` |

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

## Build kernel

Jalankan di VM, dan ambil snapshot dulu. Dari folder source kernel 7.0.0:

```bash
patch -p1 < /path/ke/kernel_changes.patch
cp /boot/config-$(uname -r) .config
scripts/config --set-str LOCALVERSION "-timeshare"
scripts/config --disable SYSTEM_TRUSTED_KEYS --disable SYSTEM_REVOCATION_KEYS
make olddefconfig
make -j$(nproc)
sudo make modules_install
sudo make install
sudo reboot
```

Setelah reboot, cek versinya:

```bash
uname -r    # 7.0.0-timeshare
```

## Menjalankan simulator

```bash
gcc -Wall -Wextra -O2 -o timeshare_sim timeshare_sim.c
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
gcc -Wall -Wextra -O2 -o timeshare_sim timeshare_sim.c
./run_tests.sh
```

| Skenario | Quantum | Burst | Context switch yang diharapkan |
|---|---|---|---|
| Burst lebih besar dari quantum | 2 | 3 | 2 |
| Burst lebih kecil dari quantum | 3 | 1 | 1 |
| Tiga proses (demo utama) | 2 | 5, 3, 7 | 9 |
| Burst kelipatan quantum | 2 | 4 | 2 |
| Dua proses, quantum 1 | 1 | 2, 3 | 5 |

Script juga mencocokkan jumlah `DISPATCH` di `dmesg` dengan jumlah context switch. Kalau `dmesg` tidak bisa dibaca, pengecekan ini dilewati dan output menampilkan `dmesg dispatch=-1`.
