# Makefile proyek (user-space). Kernel di-build lewat ./setup_kernel.sh
CC      = gcc
CFLAGS  = -Wall -Wextra -O2
ZIPNAME = TimeShare_Submission.zip

all: timeshare_sim

timeshare_sim: timeshare_sim.c
	$(CC) $(CFLAGS) -o $@ $<

test: all
	./run_tests.sh

# Kumpulkan: kode, executable, patch kernel, log test (video ditambahkan manual)
package: all
	@test -f kernel/kernel_changes.patch || { echo "Jalankan ./setup_kernel.sh patch dulu"; exit 1; }
	@test -d test_logs || { echo "Jalankan ./run_tests.sh dulu (di kernel baru)"; exit 1; }
	rm -f $(ZIPNAME)
	zip -r $(ZIPNAME) Makefile timeshare_sim.c timeshare_sim setup_kernel.sh run_tests.sh kernel test_logs \
	    -x 'kernel/*.o' 'kernel/.*'
	@echo "Dibuat: $(ZIPNAME)  (tambahkan link/file VIDEO demo sebelum upload)"

clean:
	rm -f timeshare_sim $(ZIPNAME)

.PHONY: all test package clean
