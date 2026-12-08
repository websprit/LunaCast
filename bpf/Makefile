# Optional Linux SO_ATTACH_REUSEPORT_EBPF accelerator (`--dispatch=ebpf`).
# Not invoked during pure-MoonBit builds (`--dispatch=pure`).

CLANG ?= clang
CFLAGS ?= -O2 -Wall -Wextra

.PHONY: all selftest linux-attach-check clean

all: cid_reuseport.bpf.o

cid_reuseport.bpf.o: cid_reuseport.c
	$(CLANG) $(CFLAGS) -g -target bpf -I/usr/include/$$(uname -m)-linux-gnu -c $< -o $@

selftest: cid_reuseport.c
	$(CLANG) $(CFLAGS) -DLUNACAST_BPF_SELFTEST $< -o cid_selftest && ./cid_selftest && rm -f cid_selftest

linux-attach-check: ebpf_attach_check.c ../driver/ebpf_reuseport.c
	@if [ "$$(uname -s)" = "Linux" ]; then \
		$(MAKE) cid_reuseport.bpf.o && \
		$(CLANG) $(CFLAGS) -DLUNACAST_EBPF_NO_MOONBIT_H ebpf_attach_check.c ../driver/ebpf_reuseport.c -lbpf -lelf -lz -o ebpf_attach_check && \
		./ebpf_attach_check cid_reuseport.bpf.o && \
		rm -f ebpf_attach_check; \
	else \
		$(CLANG) $(CFLAGS) -DLUNACAST_EBPF_NO_MOONBIT_H ebpf_attach_check.c ../driver/ebpf_reuseport.c -o ebpf_attach_check && \
		./ebpf_attach_check && \
		rm -f ebpf_attach_check; \
	fi

clean:
	rm -f cid_reuseport.bpf.o cid_selftest ebpf_attach_check
