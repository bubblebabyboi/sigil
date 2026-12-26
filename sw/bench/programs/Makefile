# Five small programs that behave differently from CoreMark (README.md).
# Built with the Slopcore SDK; run by the performance harness:
# make -C sim perf BENCHES=programs.
PROG      := programs
SLOP_SDK := ../../sdk

BENCH_ITERATIONS ?= 4
# 1: data fits in the L1 caches; 24: 10 to 20 times more than fits.
PROGRAMS_SCALE ?= 1
EXTRA_CFLAGS += -DPROGRAMS_ITERATIONS=$(BENCH_ITERATIONS) -DPROGRAMS_SCALE=$(PROGRAMS_SCALE)

include $(SLOP_SDK)/sdk.mk
