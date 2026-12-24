#!/usr/bin/env bash
# run_tests.sh - jalankan skenario uji & simpan log ke test_logs/
# Bukti "kernel yang bekerja": jumlah baris '[KERNEL-TS] DISPATCH' di dmesg
# harus sama dengan jumlah context switch yang dilaporkan program.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
[[ -x ./timeshare_sim ]] || make -s || exit 1
mkdir -p test_logs
PASS=0; FAIL=0

echo "Kernel   : $(uname -r)"
[[ "$(uname -r)" == *timeshare* ]] || echo "PERINGATAN: bukan kernel '-timeshare'. Syscall 548 mungkin tidak ada."
sudo -v 2>/dev/null || true       # minta password sekali (untuk dmesg)

dmesg_count() {   # -1 kalau dmesg tidak bisa dibaca (atau TS_NO_DMESG=1)
  [[ -n "${TS_NO_DMESG:-}" ]] && { echo -1; return; }
  local out
  out=$(sudo -n dmesg 2>/dev/null || dmesg 2>/dev/null) || { echo -1; return; }
  grep -c '\[KERNEL-TS\] DISPATCH' <<<"$out" || true
}

# run_case <nama> <input...>   (input: jumlah, quantum, burst1, burst2, ...)
run_case() {
  local name="$1" expect="$2"; shift 2
  local log="test_logs/${name}.log"
  echo; echo "=== $name  (input: $*) ==="
  local before after sw rc
  before=$(dmesg_count)
  printf '%s\n' "$@" | ./timeshare_sim > "$log" 2>&1; rc=$?
  after=$(dmesg_count)
  sw=$(grep -o 'Total context switch   : [0-9]*' "$log" | grep -o '[0-9]*$' || true)
  grep -E 'Context switch|Kernel:|SELESAI \(|^Average|Total context' "$log" | sed 's/^/   /' | tail -n 14

  local ok=1
  (( rc == 0 ))                          || { echo "   [FAIL] exit code $rc"; ok=0; }
  [[ -n "$sw" ]]                         || { echo "   [FAIL] ringkasan tidak ditemukan"; ok=0; }
  if [[ "$expect" != any && -n "$sw" ]] && (( sw != expect )); then
      echo "   [FAIL] context switch = $sw, diharapkan $expect"; ok=0
  fi
  if (( before >= 0 && after >= 0 )) && [[ -n "$sw" ]] && (( after - before != sw )); then
      echo "   [FAIL] dmesg mencatat $((after-before)) dispatch, program melapor $sw"; ok=0
  fi
  if (( ok )); then echo "   [PASS] $name  (context switch=$sw, dmesg dispatch=$(( after>=0 ? after-before : -1 )))"; PASS=$((PASS+1)); else FAIL=$((FAIL+1)); fi
}

#            nama                    switch  input
run_case 1_burst_lebih_besar_dari_q   2  1 2 3          # 3s, q=2: PREEMPT lalu COMPLETE
run_case 2_burst_lebih_kecil_dari_q   1  1 3 1          # 1s, q=3: COMPLETE di slice pertama
run_case 3_tiga_proses_demo_utama     9  3 2 5 3 7      # P1=5 P2=3 P3=7, q=2
run_case 4_batas_kelipatan_quantum    2  1 2 4          # burst 4, q=2: kasus tepi

echo; echo "HASIL: $PASS lulus, $FAIL gagal"
echo "--- 15 baris terakhir log kernel ---"; (sudo -n dmesg 2>/dev/null || dmesg 2>/dev/null) | grep 'KERNEL-TS' | tail -n 15
(( FAIL == 0 ))
