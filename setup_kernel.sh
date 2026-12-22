#!/usr/bin/env bash
# =============================================================================
# setup_kernel.sh - Ubuntu 26.04 kernel 7.0.0-14.14 + custom syscall #548
# Jalankan sebagai user biasa. Tahap: deps | fetch | patch | config | build | install
# =============================================================================
set -euo pipefail

KVER="${KVER:-7.0.0}"
UBUNTU_SRCVER="${UBUNTU_SRCVER:-7.0.0-14.14}"
LOCALVER="${LOCALVER:--timeshare}"
SYSNR="${SYSNR:-548}"
BASE_CONFIG="${BASE_CONFIG:-/boot/config-7.0.0-14-generic}"
PROJ="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${WORK:-$HOME/kernel}"
SRC="$WORK/linux-$KVER"
TAB=$'\t'

info() { printf '\n\033[1;34m[%s]\033[0m %s\n' "$1" "$2"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -ne 0 || -n "${ALLOW_ROOT:-}" ]] || die "Jangan jalankan sebagai root. Pakai user biasa (sudo dipanggil otomatis)."

# ---------------------------------------------------------------- 1. deps
stage_deps() {
  info 1/6 "Install dependensi build kernel Ubuntu $UBUNTU_SRCVER"
  sudo apt-get update
  sudo apt-get install -y build-essential dpkg-dev libncurses-dev bison flex \
    libssl-dev libelf-dev dwarves bc wget xz-utils rsync cpio kmod \
    initramfs-tools gawk python3
  sudo apt-get build-dep -y "linux=$UBUNTU_SRCVER"
  apt-cache showsrc "linux=$UBUNTU_SRCVER" >/dev/null \
    || die "Source package linux=$UBUNTU_SRCVER tidak ditemukan. Pastikan entri deb-src aktif, lalu jalankan sudo apt update."
}

# ---------------------------------------------------------------- 2. fetch
stage_fetch() {
  info 2/6 "Unduh & ekstrak source Ubuntu linux $UBUNTU_SRCVER"
  mkdir -p "$WORK"
  if [[ -z "${SKIP_CHECKS:-}" ]]; then
    local free_gb
    free_gb=$(df --output=avail -BG "$WORK" | tail -1 | tr -dc '0-9')
    (( free_gb >= 30 )) || die "Disk kosong ${free_gb}GB di $WORK; disarankan minimal 30GB."
  fi
  cd "$WORK"
  if [[ ! -f "$SRC/Kbuild" ]]; then
    [[ ! -e "$SRC" ]] || die "$SRC sudah ada tetapi tidak lengkap. Periksa/rename folder itu sebelum fetch ulang."
    apt-get source "linux=$UBUNTU_SRCVER"
  else
    echo "Source sudah tersedia: $SRC (fetch dilewati)."
  fi
  [[ -f "$SRC/Kbuild" ]] || die "Source tidak lengkap: $SRC/Kbuild tidak ditemukan. Periksa hasil apt-get source."
  [[ -f "$SRC/debian.master/changelog" || -f "$SRC/debian/changelog" ]] \
    && echo "Source Ubuntu terdeteksi." || echo "Catatan: metadata direktori debian tidak ditemukan; lanjut dengan pemeriksaan source kernel."
}

# ---------------------------------------------------------------- 3. patch
stage_patch() {
  info 3/6 "Pasang custom syscall ke source kernel Ubuntu"
  [[ -d "$SRC" ]] || die "Source $SRC belum ada. Jalankan tahap fetch dulu."
  [[ -f "$PROJ/kernel/sys_timeshare.c" ]] || die "File $PROJ/kernel/sys_timeshare.c tidak ditemukan."
  [[ -f "$PROJ/kernel/Makefile" ]] || die "File $PROJ/kernel/Makefile tidak ditemukan."
  cd "$SRC"

  local f
  for f in Kbuild include/linux/syscalls.h arch/x86/entry/syscalls/syscall_64.tbl \
           drivers/firmware/efi/libstub/Makefile arch/x86/boot/compressed/Makefile; do
    [[ -f "$f" ]] || die "File source yang diperlukan tidak ditemukan: $f"
    [[ -f "$f.orig" ]] || cp -p "$f" "$f.orig"
  done

  # GCC 15 default-nya GNU C23. Tambahkan GNU11 hanya pada sub-build yang
  # belum menetapkan standar C sendiri. Jika source Ubuntu sudah memperbaiki
  # flag tersebut, tidak ada perubahan tambahan.
  local efi_mk=drivers/firmware/efi/libstub/Makefile
  local boot_mk=arch/x86/boot/compressed/Makefile
  if ! grep -q -- '-std=gnu11' "$efi_mk"; then
    if grep -q 'cflags-$(CONFIG_X86).* -m$(BITS) -D__KERNEL__' "$efi_mk"; then
      sed -i '/cflags-$(CONFIG_X86).* -m$(BITS) -D__KERNEL__/s/-D__KERNEL__/-D__KERNEL__ -std=gnu11/' "$efi_mk"
    else
      echo "PERHATIAN: pola flag EFI tidak dikenali; periksa kompatibilitas GCC 15 secara manual."
    fi
  fi
  if ! grep -q -- '-std=gnu11' "$boot_mk"; then
    if grep -q '^KBUILD_CFLAGS[[:space:]]*[:+]?=' "$boot_mk"; then
      sed -i '/^KBUILD_CFLAGS[[:space:]]*:=/a KBUILD_CFLAGS += -std=gnu11' "$boot_mk"
    else
      echo "PERHATIAN: pola KBUILD_CFLAGS compressed boot tidak dikenali; periksa kompatibilitas GCC 15 secara manual."
    fi
  fi

  mkdir -p timeshare_sys
  install -m 644 "$PROJ/kernel/sys_timeshare.c" timeshare_sys/sys_timeshare.c
  install -m 644 "$PROJ/kernel/Makefile" timeshare_sys/Makefile

  if ! grep -qE '^obj-y[[:space:]]*\+=[[:space:]]*timeshare_sys/' Kbuild; then
    printf '\nobj-y += timeshare_sys/\n' >> Kbuild
  fi
  grep -qE '^obj-y[[:space:]]*\+=[[:space:]]*timeshare_sys/' Kbuild || die "Pendaftaran timeshare_sys ke Kbuild gagal."

  # Tambahkan prototipe sebelum #endif terakhir (header guard), apa pun komentar penutupnya.
  if ! grep -q 'sys_timeshare_dispatch' include/linux/syscalls.h; then
    python3 - <<'PY'
from pathlib import Path
import re
p = Path('include/linux/syscalls.h')
lines = p.read_text().splitlines(keepends=True)
indices = [i for i, line in enumerate(lines) if re.match(r'^\s*#endif\b', line)]
if not indices:
    raise SystemExit('Tidak menemukan #endif penutup di include/linux/syscalls.h')
i = indices[-1]
block = ('\n/* custom: time-sharing dispatcher (lihat timeshare_sys/sys_timeshare.c) */\n'
         'struct ts_result;\n'
         'asmlinkage long sys_timeshare_dispatch(int proc_id, pid_t target_pid,\n'
         '\t\t\t\t       int quantum_sec,\n'
         '\t\t\t\t       struct ts_result __user *user_res);\n')
lines.insert(i, block)
p.write_text(''.join(lines))
PY
  fi
  grep -q 'sys_timeshare_dispatch' include/linux/syscalls.h || die "Prototipe syscall gagal ditambahkan."

  # Pastikan nomor benar-benar kosong untuk semua ABI, lalu sisipkan terurut.
  local tbl=arch/x86/entry/syscalls/syscall_64.tbl
  if ! grep -qE "^${SYSNR}[[:space:]]+common[[:space:]]+timeshare_dispatch([[:space:]]|$)" "$tbl"; then
    if grep -qE "^${SYSNR}[[:space:]]" "$tbl"; then
      die "Nomor syscall $SYSNR sudah dipakai entri lain pada syscall_64.tbl."
    fi
    python3 - "$tbl" "$SYSNR" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1]); nr = int(sys.argv[2])
lines = p.read_text().splitlines(keepends=True)
entry = f'{nr}\tcommon\ttimeshare_dispatch\tsys_timeshare_dispatch\n'
for i, line in enumerate(lines):
    fields = line.split()
    if fields and fields[0].isdigit() and int(fields[0]) > nr:
        lines.insert(i, entry)
        break
else:
    lines.append(entry)
p.write_text(''.join(lines))
PY
  fi
  grep -qE "^${SYSNR}[[:space:]]+common[[:space:]]+timeshare_dispatch[[:space:]]+sys_timeshare_dispatch" "$tbl" \
    || die "Pendaftaran syscall $SYSNR gagal."

  mkdir -p "$PROJ/kernel"
  {
    for f in Kbuild include/linux/syscalls.h arch/x86/entry/syscalls/syscall_64.tbl "$efi_mk" "$boot_mk"; do
      diff -u --label "a/$f" --label "b/$f" "$f.orig" "$f" || true
    done
    diff -u --label /dev/null --label b/timeshare_sys/sys_timeshare.c /dev/null timeshare_sys/sys_timeshare.c || true
    diff -u --label /dev/null --label b/timeshare_sys/Makefile /dev/null timeshare_sys/Makefile || true
  } > "$PROJ/kernel/kernel_changes.patch"

  echo "Verifikasi patch:"
  grep -n 'timeshare' Kbuild "$tbl" include/linux/syscalls.h | sed 's/^/  /'
  grep -n -- '-std=gnu11' "$efi_mk" "$boot_mk" || true
  echo "Patch tersimpan: $PROJ/kernel/kernel_changes.patch"
}

# ---------------------------------------------------------------- 4. config
stage_config() {
  info 4/6 "Konfigurasi berdasarkan kernel Ubuntu 7.0.0-14-generic"
  cd "$SRC"
  [[ -f "$BASE_CONFIG" ]] || die "Config dasar tidak ditemukan: $BASE_CONFIG"
  if [[ -f .config.timeshare ]]; then
    echo "Config custom sudah dibuat. Jika ingin membuat ulang, hapus $SRC/.config.timeshare dan $SRC/.config terlebih dahulu."
    return
  fi
  cp "$BASE_CONFIG" .config
  make olddefconfig
  scripts/config --set-str LOCALVERSION "$LOCALVER" \
    --disable LOCALVERSION_AUTO \
    --set-str SYSTEM_TRUSTED_KEYS "" \
    --set-str SYSTEM_REVOCATION_KEYS "" \
    --disable DEBUG_INFO_BTF --disable DEBUG_INFO_BTF_MODULES
  make olddefconfig
  touch .config.timeshare
  echo "Config selesai: basis $BASE_CONFIG, LOCALVERSION=$LOCALVER."
  echo "Catatan: localmodconfig sengaja tidak dijalankan agar konfigurasi generic Ubuntu tidak dipangkas."
}

# ---------------------------------------------------------------- 5. build
stage_build() {
  info 5/6 "Compile kernel Ubuntu $KVER (bisa 30-90 menit atau lebih di VM)"
  cd "$SRC"
  [[ -f .config ]] || die "File .config tidak ada. Jalankan tahap config dulu."
  local cpus mem_gb jobs
  cpus=$(nproc)
  mem_gb=$(free -g | awk '/^Mem:/{print $2}')
  jobs=$(( mem_gb / 2 )); (( jobs < 1 )) && jobs=1; (( jobs > cpus )) && jobs=$cpus
  echo "Memakai -j$jobs (CPU=$cpus, RAM=${mem_gb}GB)"
  rm -f timeshare_sys/sys_timeshare.o timeshare_sys/.sys_timeshare.o.cmd \
    timeshare_sys/built-in.a timeshare_sys/.built-in.a.cmd
  make -j"$jobs"
  grep -q ' __x64_sys_timeshare_dispatch$' System.map \
    || die "Syscall tidak ditemukan di System.map. Periksa tahap patch dan source syscall."
  echo "OK: syscall timeshare_dispatch ditemukan di System.map."
}

# ---------------------------------------------------------------- 6. install
stage_install() {
  info 6/6 "Install kernel custom"
  cd "$SRC"
  local krel="${KVER}${LOCALVER}"
  sudo make modules_install INSTALL_MOD_STRIP=1
  sudo make install
  [[ -f "/boot/vmlinuz-${krel}" ]] || die "/boot/vmlinuz-${krel} tidak ditemukan setelah make install."
  if [[ ! -f "/boot/initrd.img-${krel}" ]]; then
    sudo update-initramfs -c -k "$krel"
  fi
  sudo update-grub
  echo
  echo "Kernel terpasang. Periksa dengan:"
  echo "  ls /boot | grep timeshare"
  echo "  ls /boot/vmlinuz-${krel} /boot/initrd.img-${krel}"
  echo "Setelah reboot, verifikasi: uname -r (target: ${krel})"
  echo "Jika gagal boot, pilih 7.0.0-14-generic melalui Advanced options for Ubuntu di GRUB."
}

case "${1:-all}" in
  deps)    stage_deps ;;
  fetch)   stage_fetch ;;
  patch)   stage_patch ;;
  config)  stage_config ;;
  build)   stage_build ;;
  install) stage_install ;;
  all)     stage_deps; stage_fetch; stage_patch; stage_config; stage_build; stage_install ;;
  *)       die "Tahap tidak dikenal: $1 (deps|fetch|patch|config|build|install|all)" ;;
esac
