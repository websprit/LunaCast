# Optional Linux SO_ATTACH_REUSEPORT_EBPF accelerator (`--dispatch=ebpf`).
# Not invoked during pure-MoonBit builds (`--dispatch=pure`).

CLANG ?= clang
CFLAGS ?= -O2 -Wall -Wextra

.PHONY: all selftest clean

all: cid_reuseport.bpf.o

cid_reuseport.bpf.o: cid_reuseport.c
	$(CLANG) $(CFLAGS) -g -target bpf -c $< -o $@

selftest: cid_reuseport.c
	$(CLANG) $(CFLAGS) -DLUNACAST_BPF_SELFTEST $< -o cid_selftest && ./cid_selftest && rm -f cid_selftest

clean:
	rm -f cid_reuseport.bpf.o cid_selftest
