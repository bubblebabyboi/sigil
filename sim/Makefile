# Verilator C++ testbenches for the in-house core (issue #18).
# Everything builds and runs on the host: verilator, verilator_coverage,
# and a riscv64 bare-metal gcc (riscv64-unknown-elf- or riscv64-elf-).
#
#   make -C sim            # unit + core tests, prints coverage summary
#   make -C sim coverage   # (re)build the annotated coverage report
#
# Coverage .dat files from every run in this directory's build output
# are merged; the annotated report lands in build/sim/coverage/.

ROOT   := ..
RTL    := $(ROOT)/rtl/core
BUILD  := $(ROOT)/build/sim
OBJ    := $(BUILD)/obj

VERILATOR ?= verilator
# Verilator build/verilation jobs; 0 = all cores. CI sets VJOBS=1: Ubuntu's
# Verilator 5.020 intermittently aborts with "attempted to destroy locked
# Thread Pool" when verilating multi-threaded. BJOBS=N keeps that safe and
# still compiles the generated C++ on N cores.
VJOBS     ?= 0
BJOBS     ?=
VJFLAGS   := $(if $(BJOBS),--verilate-jobs 1 --build-jobs $(BJOBS),-j $(VJOBS))
# COV=0 builds the testbenches without line and toggle coverage: the same
# checks, many times faster (CI; `make coverage` needs the default COV=1).
# --coverage-user only links the coverage library the testbenches call.
COV       ?= 1
COVFLAGS_1 := --coverage-line --coverage-toggle
COVFLAGS_0 := --coverage-user -O3
# -O2 for the code that runs every cycle only. In -CFLAGS it would also
# reach the run-once setup code (OPT_SLOW), where the coverage tables take
# the compiler minutes to optimize for nothing.
OPTFLAGS  := -MAKEFLAGS OPT_FAST=-O2 -MAKEFLAGS OPT_GLOBAL=-O2
VFLAGS    := --cc --exe --build $(VJFLAGS) -Wall -Wno-DECLFILENAME \
             $(COVFLAGS_$(COV)) --assert -I$(RTL) \
             -CFLAGS -std=c++17 $(OPTFLAGS) --Mdir
# The platform harness writes no coverage; build it without the
# (expensive) coverage instrumentation for long OS boots.
VFLAGS_FAST := --cc --exe --build $(VJFLAGS) -Wall -Wno-DECLFILENAME --assert -O3 -I$(RTL) \
               -CFLAGS "-std=c++17 -O2" --Mdir
PKG       := $(RTL)/slop_pkg.sv
# `included by slop_fpu_pkg.sv and slop_fpu.sv (dependency only)
FPU_INC   := $(RTL)/slop_fpu_ops.svh
# Everything that elaborates slop_cpu also `includes the simulation-only
# performance counters (dependency only).
CPU_INC   := $(FPU_INC) $(RTL)/slop_perf.svh
# Harness bus timing for the randomized-latency runs (core_tb).
CORE_RAND_ARGS := --mem-lat 1:6 --mem-gap 2 --mem-ready 70

RISCV_PREFIX ?= $(shell command -v riscv64-unknown-elf-gcc >/dev/null 2>&1 \
                  && echo riscv64-unknown-elf- || echo riscv64-elf-)
RISCV_GCC     := $(RISCV_PREFIX)gcc
RISCV_OBJCOPY := $(RISCV_PREFIX)objcopy
SWFLAGS       := -march=rv64imafdc_zba_zbb_zbc_zbs_zcb_zicond_zbkb_zbkx_zkne_zknd_zknh_zicsr_zifencei -mabi=lp64 -nostdlib -T $(ROOT)/sw/core-tests/link.ld

CORE_RTL := $(PKG) $(RTL)/slop_cache_pkg.sv $(RTL)/slop_regfile.sv \
            $(RTL)/slop_fpregfile.sv $(RTL)/slop_alu.sv \
            $(RTL)/slop_muldiv.sv \
            $(RTL)/slop_muldiv_mc.sv \
            $(RTL)/slop_mul_pipe.sv \
            $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
            $(RTL)/slop_bext_pkg.sv $(RTL)/slop_bext.sv \
            $(RTL)/slop_aes.sv $(RTL)/slop_clmul.sv $(RTL)/slop_crypto_pipe.sv \
            $(RTL)/slop_vregfile.sv \
            $(RTL)/slop_vec_pkg.sv $(RTL)/slop_vec.sv \
            $(RTL)/slop_rvc.sv \
            $(RTL)/slop_decoder.sv \
            $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(RTL)/slop_mmu.sv \
            $(RTL)/slop_core.sv
# L1 caches + CPU wrapper (slop_cpu is the harness top).
CACHE_RTL := $(RTL)/slop_cache_pkg.sv $(RTL)/slop_sram_sp.sv \
             $(RTL)/slop_icache.sv $(RTL)/slop_dcache.sv \
             $(RTL)/slop_bus_arb.sv
CPU_RTL  := $(CORE_RTL) $(filter-out $(RTL)/slop_cache_pkg.sv,$(CACHE_RTL)) \
            $(RTL)/slop_cpu.sv
TESTS    := rv64i_directed rv64m_directed md_directed md_irq_directed md_kill_directed irq_exc_race_directed amo_directed fp_directed fp_stall_directed fp_irq_directed bext_directed crypto_pipe_directed crypto_irq_directed rvc_directed pipeline_directed priv_directed counter_time_directed hyp_directed vec_directed fpvec_directed fpvec_nanbox_directed vfcvt_sew16_directed vec_trap_directed viota_directed viota_cases_directed \
            viota_vstart_directed viota_overlap_directed vstart_illegal_directed \
            vm_directed \
            trap_illegal trap_misalign trap_ecall trap_ebreak \
            trap_store_misalign trap_younger_store trap_younger_csr irq_seip_rmw irq_mip_rmw_variants \
            trap_pa_fetch trap_pa_load \
            smc_fencei_directed amo_cache_directed mmio_bypass_directed \
            vm_sfence_cache_directed fp_hold_cache_directed ptw_drop_directed \
            ptw_preempt_directed ptw_preempt_cached_directed ptw_preempt_pmp_directed ptw_preempt_twoload_directed \
            ptw_preempt_b2b_directed ptw_preempt_trapdrop_directed ptw_preempt_hyp_directed \
            ptw_preempt_guest_directed ptw_gwidth_directed ptw_gwidth_load_directed \
            ptw_gwidth_redirect_directed ptw_ad_store_race_directed ptw_svadu_race_directed \
            ptw_svadu_race_hyp_directed ptw_lock_fencei_directed \
            vm_ctx_directed vm_fetch_directed vm_vec_directed vm_satp_fetch_directed \
            vm_irq_directed hlv_ctx_directed hlv_wf_directed \
            mem53_wf_sum_directed mem53_wf_hlv_directed mem53_ifault_gpa_directed \
            mem53_itlb_remap_directed mem53_ctx_directed mem53_walk_contend_directed \
            vm_ctx_switch_directed fetch_page_directed hyp_ctx_directed hyp_fetch_directed \
            vec_vm_directed vm_walk_overlap_directed csr_intent_directed vm_stale_fetch_directed \
            pmp_partial_directed pmp_modes_directed pmp_whole64_directed \
            mem53r_vmisal_fault_directed mem53r_vmisal_dbit_directed \
            irq_csr_window_directed irq_csr_window_stall_directed instret_exact_directed irq_ctl_window_directed irq_mie_sweep_directed \
            pa56_trap_directed vm_bound_trap_directed vls_io_once_directed vls_pack_directed target_buffer_directed pair_directed block_timer_directed hpm_directed \
            mem53r_pmpvec_directed mem53r_pmpwalk_directed mem53r_vmisal_directed \
            mem53r_tlbthrash_directed mem53r_vst_ad_directed mem53r_race_directed \
            pipe53_page_hazard_directed pipe53_page_rand_1_directed pipe53_page_rand_2_directed \
            pipe53_page_rand_hlv_1_directed pipe53_page_rand_vu_1_directed \
            irq_mie_io_sweep_directed fs_dirty_load_directed spec_fetch_io_directed \
            store_buffer_directed

.PHONY: core-single all alu muldiv muldiv_mc decoder regfile csr csr-desc plic mmu fpu fpu-ds1 bext crypto_pipe rvc vec vec-xinit icache dcache core core-par core-quick core-quick-fpga core-par-fpga core-ds1 core-xinit sw coverage clean riscv-tests riscv-dv \
        core-mdcomb srammacro directed-bins \
        axibridge fpgatop-quick fpgatop-f2-quick fpgatop fpgatop-rvtests fpgatop-hello \
        fpgaocl-quick fpgaocl examples examples-bins crypto-header fpgatop-examples fpgatop-f2-examples
all: alu muldiv muldiv_mc decoder regfile csr plic mmu fpu fpu-ds1 bext crypto_pipe rvc vec vec-xinit icache dcache core core-ds1 core-single core-mdcomb core-xinit srammacro axibridge fpgatop-quick fpgatop-f2-quick fpgatop-f2-examples fpgaocl-quick \
     examples crypto-header fpgatop-example-hello fpgatop-example-timer_irq coverage

## ---- Stage gate: upstream riscv-tests (not part of `all`) -------------
# Caches on, seeded random bus latency/gaps/backpressure.
riscv-tests: $(BUILD)/core_tb
	CORE_TB_ARGS="$(CORE_RAND_ARGS)" bash $(ROOT)/sim/run_riscv_tests.sh

## ---- riscv-dv random-instruction regression vs Spike (issue #8) --------
# Not part of `all`. TESTS=a,b on the command line (default: every
# supported test; this Makefile's own TESTS list of directed programs is
# not used), SEEDS=1,2,3 or 1-10 (default 1,2,3), JOBS=N (default
# min(16, cores)); other driver options via RDV_ARGS (see
# scripts/riscv_dv_regress.sh --help). Results in
# build/riscv-dv/run/results.csv; see docs/VERIFICATION.md.
RDV_TESTS := $(if $(filter command line,$(origin TESTS)),$(TESTS))
riscv-dv: $(BUILD)/core_tb
	bash $(ROOT)/scripts/riscv_dv_regress.sh $(if $(RDV_TESTS),--tests $(RDV_TESTS)) \
	  $(if $(SEEDS),--seeds $(SEEDS)) $(if $(JOBS),--jobs $(JOBS)) $(RDV_ARGS)

$(BUILD) $(OBJ):
	mkdir -p $@

## ---- ALU unit test ----------------------------------------------------
$(BUILD)/alu_tb: $(ROOT)/tb/cpp/alu_tb.cpp $(PKG) $(RTL)/slop_alu.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/alu --top-module slop_alu \
	  -o $(abspath $(BUILD)/alu_tb) $(PKG) $(RTL)/slop_alu.sv \
	  $(abspath $(ROOT)/tb/cpp/alu_tb.cpp)

alu: $(BUILD)/alu_tb
	cd $(BUILD) && COV_FILE=cov_alu.dat ./alu_tb

## ---- Muldiv unit test ---------------------------------------------------
$(BUILD)/muldiv_tb: $(ROOT)/tb/cpp/muldiv_tb.cpp $(ROOT)/tb/cpp/muldiv_golden.h \
                    $(RTL)/slop_muldiv.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/muldiv --top-module slop_muldiv \
	  -o $(abspath $(BUILD)/muldiv_tb) $(RTL)/slop_muldiv.sv \
	  $(abspath $(ROOT)/tb/cpp/muldiv_tb.cpp)

muldiv: $(BUILD)/muldiv_tb
	cd $(BUILD) && COV_FILE=cov_muldiv.dat ./muldiv_tb

## ---- Multi-cycle muldiv unit test (COMB=0 and the COMB=1 legacy mode) ----
MULDIV_MC_SRC := $(RTL)/slop_muldiv.sv $(RTL)/slop_muldiv_mc.sv
MULDIV_MC_DEP := $(ROOT)/tb/cpp/muldiv_mc_tb.cpp $(ROOT)/tb/cpp/muldiv_golden.h $(MULDIV_MC_SRC)
$(BUILD)/muldiv_mc_tb: $(MULDIV_MC_DEP) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/muldiv_mc --top-module slop_muldiv_mc \
	  -o $(abspath $(BUILD)/muldiv_mc_tb) $(MULDIV_MC_SRC) \
	  $(abspath $(ROOT)/tb/cpp/muldiv_mc_tb.cpp)

$(BUILD)/muldiv_mc_comb_tb: $(MULDIV_MC_DEP) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/muldiv_mc_comb --top-module slop_muldiv_mc \
	  -GCOMB=1 -CFLAGS -DMDU_COMB \
	  -o $(abspath $(BUILD)/muldiv_mc_comb_tb) $(MULDIV_MC_SRC) \
	  $(abspath $(ROOT)/tb/cpp/muldiv_mc_tb.cpp)

muldiv_mc: $(BUILD)/muldiv_mc_tb $(BUILD)/muldiv_mc_comb_tb
	cd $(BUILD) && COV_FILE=cov_muldiv_mc.dat ./muldiv_mc_tb
	cd $(BUILD) && COV_FILE=cov_muldiv_mc_comb.dat ./muldiv_mc_comb_tb 100000

## ---- Decoder unit test -------------------------------------------------
$(BUILD)/decoder_tb: $(ROOT)/tb/cpp/decoder_tb.cpp $(PKG) $(RTL)/slop_decoder.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/decoder --top-module slop_decoder \
	  -o $(abspath $(BUILD)/decoder_tb) $(PKG) $(RTL)/slop_decoder.sv \
	  $(abspath $(ROOT)/tb/cpp/decoder_tb.cpp)

decoder: $(BUILD)/decoder_tb
	cd $(BUILD) && COV_FILE=cov_decoder.dat ./decoder_tb

## ---- Register file unit test --------------------------------------------
$(BUILD)/regfile_tb: $(ROOT)/tb/cpp/regfile_tb.cpp $(RTL)/slop_regfile.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/regfile --top-module slop_regfile \
	  -o $(abspath $(BUILD)/regfile_tb) $(RTL)/slop_regfile.sv \
	  $(abspath $(ROOT)/tb/cpp/regfile_tb.cpp)

$(BUILD)/regfile_lvt_tb: $(ROOT)/tb/cpp/regfile_tb.cpp $(RTL)/slop_regfile.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/regfile_lvt --top-module slop_regfile "-GLVT=1'b1" \
	  -o $(abspath $(BUILD)/regfile_lvt_tb) $(RTL)/slop_regfile.sv \
	  $(abspath $(ROOT)/tb/cpp/regfile_tb.cpp)

regfile: $(BUILD)/regfile_tb $(BUILD)/regfile_lvt_tb
	cd $(BUILD) && COV_FILE=cov_regfile.dat ./regfile_tb
	cd $(BUILD) && COV_FILE=cov_regfile_lvt.dat ./regfile_lvt_tb

## ---- CSR / privileged unit test ------------------------------------------
$(BUILD)/csr_tb: $(ROOT)/tb/cpp/csr_tb.cpp $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/csr --top-module slop_csr \
	  -o $(abspath $(BUILD)/csr_tb) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv \
	  $(abspath $(ROOT)/tb/cpp/csr_tb.cpp)

# FPGA_TIMING form (#53): write-intent read-only check, parallel PMP.
# (1'b1: CI's Verilator 5.020 -Wall rejects a 32-bit 1 for the bit parameter.)
$(BUILD)/csr_tb_fpga: $(ROOT)/tb/cpp/csr_tb.cpp $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/csr_fpga --top-module slop_csr "-GFPGA_TIMING=1'b1" \
	  -o $(abspath $(BUILD)/csr_tb_fpga) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv \
	  $(abspath $(ROOT)/tb/cpp/csr_tb.cpp)

# The RTL against the CSR description (regs/slop_csrs.rdl via csr_desc.h).
CSRDESC_SRC := $(ROOT)/tb/cpp/csr_desc_tb.cpp $(ROOT)/tb/cpp/csr_desc.h $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv
$(BUILD)/csr_desc_tb: $(CSRDESC_SRC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/csrdesc --top-module slop_csr \
	  -o $(abspath $@) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(abspath $<)
$(BUILD)/csr_desc_tb_fpga: $(CSRDESC_SRC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/csrdesc_fpga --top-module slop_csr "-GFPGA_TIMING=1'b1" \
	  -o $(abspath $@) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(abspath $<)

csr-desc: $(BUILD)/csr_desc_tb $(BUILD)/csr_desc_tb_fpga
	cd $(BUILD) && COV_FILE=cov_csr_desc.dat ./csr_desc_tb
	cd $(BUILD) && COV_FILE=nocov_csr_desc_fpga.dat ./csr_desc_tb_fpga | sed 's/TB PASS.*/& [FPGA_TIMING]/' | tee csr_desc_fpga.log; \
	  grep -q "TB PASS" csr_desc_fpga.log

csr: csr-desc $(BUILD)/csr_tb $(BUILD)/csr_tb_fpga
	cd $(BUILD) && COV_FILE=cov_csr.dat ./csr_tb
	cd $(BUILD) && { COV_FILE=nocov_csr_fpga.dat ./csr_tb_fpga > csr_fpga.log 2>&1 || { cat csr_fpga.log; exit 1; }; } && \
	  tail -1 csr_fpga.log | sed 's/$$/ [FPGA_TIMING]/'

## ---- RTL PLIC unit test (claim arbitration vs a reference model) ----
$(BUILD)/plic_tb: $(ROOT)/tb/cpp/plic_tb.cpp $(ROOT)/rtl/soc/slop_plic.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/plic --top-module slop_plic \
	  -o $(abspath $(BUILD)/plic_tb) $(ROOT)/rtl/soc/slop_plic.sv \
	  $(abspath $(ROOT)/tb/cpp/plic_tb.cpp)

plic: $(BUILD)/plic_tb
	cd $(BUILD) && COV_FILE=cov_plic.dat ./plic_tb

## ---- MMU unit test -------------------------------------------------------
$(BUILD)/mmu_tb: $(ROOT)/tb/cpp/mmu_tb.cpp $(RTL)/slop_mmu.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/mmu --top-module slop_mmu \
	  -o $(abspath $(BUILD)/mmu_tb) $(RTL)/slop_mmu.sv \
	  $(abspath $(ROOT)/tb/cpp/mmu_tb.cpp)

# FPGA_TIMING form (#53): one-hot port lookups, registered data port.
$(BUILD)/mmu_tb_fpga: $(ROOT)/tb/cpp/mmu_tb.cpp $(RTL)/slop_mmu.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/mmu_fpga --top-module slop_mmu "-GFPGA_TIMING=1'b1" \
	  -CFLAGS -DMMU_TB_DREG \
	  -o $(abspath $(BUILD)/mmu_tb_fpga) $(RTL)/slop_mmu.sv \
	  $(abspath $(ROOT)/tb/cpp/mmu_tb.cpp)

mmu: $(BUILD)/mmu_tb $(BUILD)/mmu_tb_fpga
	cd $(BUILD) && COV_FILE=cov_mmu.dat ./mmu_tb
	cd $(BUILD) && { COV_FILE=nocov_mmu_fpga.dat ./mmu_tb_fpga > mmu_fpga.log 2>&1 || { cat mmu_fpga.log; exit 1; }; } && \
	  tail -1 mmu_fpga.log | sed 's/$$/ [FPGA_TIMING]/'

## ---- FPU unit test --------------------------------------------------------
SOFTFLOAT := $(ROOT)/third_party/berkeley-softfloat-3
SF_HOST   := $(ROOT)/build/softfloat-host
$(SF_HOST)/softfloat.a: softfloat-host/Makefile softfloat-host/platform.h
	mkdir -p $(SF_HOST)
	cp softfloat-host/Makefile softfloat-host/platform.h $(SF_HOST)/
	cd $(SF_HOST) && sed -i.bak 's|../../source|../../third_party/berkeley-softfloat-3/source|' Makefile && $(MAKE) -j8
$(BUILD)/fpu_tb: $(ROOT)/tb/cpp/fpu_tb.cpp $(FPU_INC) \
                 $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
                 $(SF_HOST)/softfloat.a | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/fpu --top-module slop_fpu \
	  -CFLAGS "-I$(abspath $(SOFTFLOAT))/source/include -I$(abspath $(SF_HOST))" \
	  -LDFLAGS "$(abspath $(SF_HOST))/softfloat.a" \
	  -o $(abspath $(BUILD)/fpu_tb) $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(abspath $(ROOT)/tb/cpp/fpu_tb.cpp)

fpu: $(BUILD)/fpu_tb
	cd $(BUILD) && COV_FILE=cov_fpu.dat ./fpu_tb

# Same TB without coverage instrumentation (about 2x faster): for
# long TestFloat vector runs (scripts/testfloat_fpu_l2.sh).
$(BUILD)/fpu_tb_fast: $(ROOT)/tb/cpp/fpu_tb.cpp $(FPU_INC) \
                 $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
                 $(SF_HOST)/softfloat.a | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpu_fast --top-module slop_fpu \
	  -CFLAGS "-I$(abspath $(SOFTFLOAT))/source/include -I$(abspath $(SF_HOST))" \
	  -LDFLAGS "$(abspath $(SF_HOST))/softfloat.a" \
	  -o $(abspath $(BUILD)/fpu_tb_fast) $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(abspath $(ROOT)/tb/cpp/fpu_tb.cpp)

# Same TB on the FPU_DS_BITS=1 configuration (one div/sqrt step
# per cycle: the shorter-critical-path alternative).
$(BUILD)/fpu_tb_ds1: $(ROOT)/tb/cpp/fpu_tb.cpp $(FPU_INC) \
                 $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
                 $(SF_HOST)/softfloat.a | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/fpu_ds1 --top-module slop_fpu \
	  +define+SLOP_FPU_DS_BITS=1 -CFLAGS -DFPU_DS_BITS=1 \
	  -CFLAGS "-I$(abspath $(SOFTFLOAT))/source/include -I$(abspath $(SF_HOST))" \
	  -LDFLAGS "$(abspath $(SF_HOST))/softfloat.a" \
	  -o $(abspath $(BUILD)/fpu_tb_ds1) $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(abspath $(ROOT)/tb/cpp/fpu_tb.cpp)

fpu-ds1: $(BUILD)/fpu_tb_ds1
	cd $(BUILD) && COV_FILE=cov_fpu_ds1.dat ./fpu_tb_ds1

## ---- B/crypto unit test ---------------------------------------------------
$(BUILD)/bext_tb: $(ROOT)/tb/cpp/bext_tb.cpp $(ROOT)/tb/cpp/bext_golden.h \
                  $(RTL)/slop_bext_pkg.sv $(RTL)/slop_bext.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/bext --top-module slop_bext \
	  -o $(abspath $(BUILD)/bext_tb) $(RTL)/slop_bext_pkg.sv \
	  $(RTL)/slop_bext.sv \
            $(RTL)/slop_rvc.sv \
	  $(abspath $(ROOT)/tb/cpp/bext_tb.cpp)

bext: $(BUILD)/bext_tb
	cd $(BUILD) && COV_FILE=cov_bext.dat ./bext_tb

CRYPTO_RTL := $(RTL)/slop_bext_pkg.sv $(RTL)/slop_aes.sv $(RTL)/slop_clmul.sv \
              $(RTL)/slop_crypto_pipe.sv
$(BUILD)/crypto_pipe_tb: $(ROOT)/tb/cpp/crypto_pipe_tb.cpp $(ROOT)/tb/cpp/bext_golden.h \
                         $(CRYPTO_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/crypto_pipe --top-module slop_crypto_pipe \
	  -o $(abspath $(BUILD)/crypto_pipe_tb) $(CRYPTO_RTL) \
	  $(abspath $(ROOT)/tb/cpp/crypto_pipe_tb.cpp)

crypto_pipe: $(BUILD)/crypto_pipe_tb
	cd $(BUILD) && COV_FILE=cov_crypto_pipe.dat ./crypto_pipe_tb

## ---- RVC decompressor unit test --------------------------------------------
$(BUILD)/rvc_tb: $(ROOT)/tb/cpp/rvc_tb.cpp $(RTL)/slop_rvc.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/rvc --top-module slop_rvc \
	  -o $(abspath $(BUILD)/rvc_tb) $(RTL)/slop_rvc.sv \
	  $(abspath $(ROOT)/tb/cpp/rvc_tb.cpp)

rvc: $(BUILD)/rvc_tb
	cd $(BUILD) && COV_FILE=cov_rvc.dat ./rvc_tb

## ---- Vector unit test ------------------------------------------------------
# Harness = slop_vec + banked slop_vregfile + TB backdoor.
$(BUILD)/vec_tb: $(ROOT)/tb/cpp/vec_tb.cpp $(PKG) $(RTL)/slop_cache_pkg.sv $(FPU_INC) \
                 $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
                 $(RTL)/slop_fpu.sv \
                 $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
                 $(ROOT)/tb/sv/slop_vec_harness.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/vec --top-module slop_vec_harness \
	  -o $(abspath $(BUILD)/vec_tb) $(PKG) $(RTL)/slop_cache_pkg.sv \
	  $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
	  $(ROOT)/tb/sv/slop_vec_harness.sv \
	  $(abspath $(ROOT)/tb/cpp/vec_tb.cpp)

vec: $(BUILD)/vec_tb
	cd $(BUILD) && COV_FILE=cov_vec.dat ./vec_tb

# Same harness with randomized initial state (--x-initial unique,
# +verilator+rand+reset+2): the simulation cross-checks must stay
# quiet until reset. Short runs; seeds 1, 2 and 4 each fired a
# cross-check at time 0 before the reset gating. No coverage.
$(BUILD)/vec_tb_xinit: $(ROOT)/tb/cpp/vec_tb.cpp $(PKG) $(RTL)/slop_cache_pkg.sv $(FPU_INC) \
                 $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
                 $(RTL)/slop_fpu.sv \
                 $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
                 $(ROOT)/tb/sv/slop_vec_harness.sv | $(BUILD) $(OBJ)
	$(VERILATOR) --cc --exe --build $(VJFLAGS) -Wall -Wno-DECLFILENAME --assert --coverage-line \
	  --x-initial unique -I$(RTL) -CFLAGS "-std=c++17 -O2" \
	  --Mdir $(OBJ)/vec_xinit --top-module slop_vec_harness \
	  -o $(abspath $(BUILD)/vec_tb_xinit) $(PKG) $(RTL)/slop_cache_pkg.sv \
	  $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
	  $(ROOT)/tb/sv/slop_vec_harness.sv \
	  $(abspath $(ROOT)/tb/cpp/vec_tb.cpp)

vec-xinit: $(BUILD)/vec_tb_xinit
	cd $(BUILD) && for s in 1 2 4; do \
	  ./vec_tb_xinit 20 +verilator+rand+reset+2 +verilator+seed+$$s > vec_xinit.log 2>&1 \
	    || { cat vec_xinit.log; exit 1; }; \
	  tail -1 vec_xinit.log | sed "s/^VEC TB PASS/VEC TB PASS [random initial state, seed $$s]/"; \
	done

## ---- L1 cache unit tests ----------------------------------------------
# Small geometry (4 sets x 2 ways x 32 B lines) so the random
# streams hit every miss/evict/write-back path constantly; two
# cacheable windows with I/O around them.
CACHE_TB_G := -GSETS=4 -GWAYS=2 -GLINE_BYTES=32 \
              "-GC0_BASE=64'h1000" "-GC0_SIZE=64'h2000" \
              "-GC1_BASE=64'h0080000000000000" "-GC1_SIZE=64'h0080000000000000"
$(BUILD)/dcache_tb: $(ROOT)/tb/cpp/dcache_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CACHE_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/dcache --top-module slop_dcache $(CACHE_TB_G) \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/dcache_tb) $(CACHE_RTL) \
	  $(abspath $(ROOT)/tb/cpp/dcache_tb.cpp)

dcache: $(BUILD)/dcache_tb
	cd $(BUILD) && COV_FILE=cov_dcache.dat ./dcache_tb

$(BUILD)/icache_tb: $(ROOT)/tb/cpp/icache_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CACHE_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/icache --top-module slop_icache $(CACHE_TB_G) \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/icache_tb) $(CACHE_RTL) \
	  $(abspath $(ROOT)/tb/cpp/icache_tb.cpp)

icache: $(BUILD)/icache_tb
	cd $(BUILD) && COV_FILE=cov_icache.dat ./icache_tb

## ---- Core harness + directed software ---------------------------------
# core_tb cacheability: [0, 0x1000_0000) (directed tests at PA 0)
# plus the default DRAM window at 0x8000_0000 (ELF tests).
# SLOP_COMMIT_TRACE: the core's sim-only retire trace reads
# +slop_trace=FILE (riscv-dv regression, docs/VERIFICATION.md).
$(BUILD)/core_tb: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core --top-module slop_cpu +define+SLOP_COMMIT_TRACE \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

## ---- SoC platform harness (Linux/OpenSBI boot, issue #21) --------------
# Default cacheability: DRAM 0x8000_0000.. only; ROM/CLINT/PLIC/UART are I/O.
$(BUILD)/soc_tb: $(ROOT)/tb/cpp/soc_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/soc --top-module slop_cpu \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/soc_tb) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/soc_tb.cpp)

$(ROOT)/build/linux/boot_stub.bin: $(ROOT)/sw/linux/boot_stub.S
	mkdir -p $(ROOT)/build/linux
	$(RISCV_GCC) -march=rv64imac -mabi=lp64 -nostdlib -Wl,-Ttext=0x1000 $< -o $(ROOT)/build/linux/boot_stub.elf
	$(RISCV_OBJCOPY) -O binary $(ROOT)/build/linux/boot_stub.elf $@

$(ROOT)/build/linux/s_hello.bin: $(ROOT)/sw/linux/s_hello.S
	mkdir -p $(ROOT)/build/linux
	$(RISCV_GCC) -march=rv64imac -mabi=lp64 -nostdlib -Wl,-Ttext=0x80200000 $< -o $(ROOT)/build/linux/s_hello.elf
	$(RISCV_OBJCOPY) -O binary $(ROOT)/build/linux/s_hello.elf $@

soc: $(BUILD)/soc_tb $(ROOT)/build/linux/boot_stub.bin $(ROOT)/build/linux/s_hello.bin

## ---- RTL SoC harness (synthesizable SoC, issue #4) ---------------------
SOCDIR    := $(ROOT)/rtl/soc
SOC_RTL   := $(CPU_RTL) \
             $(SOCDIR)/slop_clint.sv $(SOCDIR)/slop_plic.sv \
             $(SOCDIR)/slop_uart16550.sv \
             $(SOCDIR)/slop_bootrom.sv \
             $(SOCDIR)/slop_test_finisher.sv \
             $(SOCDIR)/slop_rtc_goldfish.sv \
             $(SOCDIR)/slop_soc_fabric.sv \
             $(SOCDIR)/slop_soc_top.sv
# Absolute: recipes below cd into $(BUILD), where ROOT-relative paths break.
SOCFW     := $(abspath $(ROOT)/build/soc-tests)

# Long firmware runs: no coverage instrumentation (as soc_tb).
$(BUILD)/soc_rtl_tb: $(ROOT)/tb/cpp/soc_rtl_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(SOC_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/socrtl --top-module slop_soc_top \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/soc_rtl_tb) $(SOC_RTL) \
	  $(abspath $(ROOT)/tb/cpp/soc_rtl_tb.cpp)

# cpu_soc_test: SHA-256, AES-128 and X25519 on the CPU, known answers.
$(SOCFW)/cpu_soc_test.bin: $(ROOT)/sw/soc-tests/cpu_soc_test.c \
		$(ROOT)/sw/sdk/include/slop_crypto.h \
		$(ROOT)/sw/soc-tests/crt.S $(ROOT)/sw/soc-tests/link.ld
	mkdir -p $(SOCFW)
	$(RISCV_GCC) -march=rv64imafdc_zkne_zknd_zknh -mabi=lp64 -mcmodel=medany \
	  -I$(ROOT)/sw/sdk/include -nostdlib -ffreestanding -fno-builtin -O2 -mstrict-align \
	  -fno-tree-loop-distribute-patterns \
	  -T $(ROOT)/sw/soc-tests/link.ld \
	  $(ROOT)/sw/soc-tests/crt.S $< -o $(SOCFW)/cpu_soc_test.elf
	$(RISCV_OBJCOPY) -O binary $(SOCFW)/cpu_soc_test.elf $@

# SOCRTL_ARGS=--no-cache runs it with the L1 caches off.
SOCRTL_ARGS ?=
socrtl: $(BUILD)/soc_rtl_tb $(SOCFW)/cpu_soc_test.bin
	cd $(BUILD) && ./soc_rtl_tb 50000000 $(CORE_RAND_ARGS) $(SOCRTL_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin \
	  --exit-string "SOC CPU PASS"

## ---- SDK example programs (sw/examples, sw/sdk) -----------------------
# Each example is self-checking and ends with "SLOP TEST PASS <name>"
# or "SLOP TEST FAIL <name>: ..." (docs/PROGRAMMING.md). `examples`
# builds every one through its own Makefile (sw/sdk/sdk.mk, output in
# build/examples/<name>/) and runs it on soc_rtl_tb (default SoC
# build, caches on, randomized memory latency) to its PASS line; a FAIL
# line, a trap or EXAMPLE_MAX_CYCLES without PASS fails the target.
# Independent per-example targets, so `make -j` runs them in parallel.
# Logs: build/examples/<name>.log.
EXAMPLES     := hello timer_irq sha256 crypto_instr vector_dot fp_math block_timer event_counters
# Examples that need the F2 memory map (DDR4 64 GiB + HBM 16 GiB): built
# by examples-bins, run on fpga_top_tb_f2 (fpgatop-f2-examples), not on
# the 128 MiB window of soc_rtl_tb / fpga_top_tb.
F2_EXAMPLES  := hbm_touch
EXDIR        := $(abspath $(ROOT)/build/examples)
EXAMPLE_MAX_CYCLES ?= 60000000
EXAMPLES_ARGS ?= $(CORE_RAND_ARGS)

# Always delegate to the example's Makefile (it knows its sources and
# rebuilds only when something changed).
.PHONY: $(addprefix example-bin-,$(EXAMPLES) $(F2_EXAMPLES)) $(addprefix example-,$(EXAMPLES)) \
        $(addprefix fpgatop-example-,$(EXAMPLES)) $(addprefix fpgatop-f2-example-,$(F2_EXAMPLES))
$(addprefix example-bin-,$(EXAMPLES) $(F2_EXAMPLES)): example-bin-%: | $(EXDIR)
	@$(MAKE) --no-print-directory -s -C $(ROOT)/sw/examples/$* OUT=$(EXDIR)/$* \
	  RISCV_PREFIX=$(RISCV_PREFIX) > $(EXDIR)/$*.build.log 2>&1 || \
	  { cat $(EXDIR)/$*.build.log; exit 1; }
$(EXDIR):
	mkdir -p $@
examples-bins: $(addprefix example-bin-,$(EXAMPLES) $(F2_EXAMPLES))

$(addprefix example-,$(EXAMPLES)): example-%: example-bin-% $(BUILD)/soc_rtl_tb
	@start=$$(date +%s); \
	if $(BUILD)/soc_rtl_tb $(EXAMPLE_MAX_CYCLES) $(EXAMPLES_ARGS) \
	    --load 0x80000000=$(EXDIR)/$*/$*.bin \
	    --exit-string "SLOP TEST PASS $*" --fail-string "SLOP TEST FAIL" \
	    > $(EXDIR)/$*.log 2>&1; then \
	  echo "EXAMPLE PASS $* ($$(grep -o 'at [0-9]* cycles' $(EXDIR)/$*.log), $$(( $$(date +%s) - start )) s)"; \
	else \
	  tail -30 $(EXDIR)/$*.log; echo "EXAMPLE FAIL $* (log: $(EXDIR)/$*.log)"; exit 1; \
	fi

examples: $(addprefix example-,$(EXAMPLES))
	@echo "ALL $(words $(EXAMPLES)) EXAMPLES PASS on soc_rtl_tb"

# slop_crypto.h: warnings, C++ and the intended compile errors (seconds).
crypto-header:
	bash $(ROOT)/sw/sdk/tests/crypto_header.sh $(RISCV_GCC)

## ---- FPGA SoC top + mbus->AXI4 bridge (issue #52) ---------------------
FPGADIR    := $(ROOT)/rtl/fpga
BRIDGE_RTL := $(FPGADIR)/slop_mbus_axi4.sv
FPGA_RTL   := $(SOC_RTL) $(FPGADIR)/slop_fifo.sv $(BRIDGE_RTL) \
              $(FPGADIR)/slop_axi_memeng.sv $(FPGADIR)/slop_fpga_top.sv
AXI_TB_H   := $(ROOT)/tb/cpp/axi4_slave_model.h
AXIB_WIDTHS := 64 128 512
# Bridge unit TB at each AXI data width (window 64 KiB, AXI base
# 0x4_0000: must match the constants in axi_bridge_tb.cpp).
$(BUILD)/axi_bridge_tb_%: $(ROOT)/tb/cpp/axi_bridge_tb.cpp $(AXI_TB_H) $(BRIDGE_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/axib_$* --top-module slop_mbus_axi4 \
	  -GAXI_DATA_W=$* "-GMEM_SIZE=64'h10000" "-GAXI_BASE=64'h40000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DAXI_DW_BYTES=$$(($*/8)) \
	  -o $(abspath $@) $(BRIDGE_RTL) $(abspath $(ROOT)/tb/cpp/axi_bridge_tb.cpp)

# Part of `all` (core-test): seconds. Per width: ideal slave, then
# DDR-like latency with R gaps and AW/W/AR backpressure at two seeds.
AXIB_SLOW := --axi-lat 1:24 --axi-gap 3 --axi-ready 60
axibridge: $(addprefix $(BUILD)/axi_bridge_tb_,$(AXIB_WIDTHS))
	cd $(BUILD) && for w in $(AXIB_WIDTHS); do \
	  ./axi_bridge_tb_$$w --txns 20000 || exit 1; \
	  for s in 1 2; do ./axi_bridge_tb_$$w --txns 20000 $(AXIB_SLOW) --axi-seed $$s || exit 1; done; \
	done

# FPGA top harness: 64-bit AXI (default) and 512-bit (F2 Shell DDR4
# width). Long firmware runs: no coverage instrumentation.
$(BUILD)/fpga_top_tb: $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgatop --top-module slop_fpga_top \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)
$(BUILD)/fpga_top_tb_w512: $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgatop_w512 --top-module slop_fpga_top \
	  -GAXI_DATA_W=512 -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DAXI_DW_BYTES=64 \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)
# The F2 map (issues #65, #66): 512-bit AXI, 80 GiB RAM window (DDR4 64 GiB
# at AXI 0 + HBM 16 GiB at AXI 0x10_0000_0000) over a sparse memory model.
$(BUILD)/fpga_top_tb_f2: $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(FPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgatop_f2 --top-module slop_fpga_top \
	  -GAXI_DATA_W=512 "-GRAM_SIZE=64'h1400000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DAXI_DW_BYTES=64 -CFLAGS -DSLOP_F2_MAP \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)

# FPGA smoke firmware: D$-thrashing memory test with partial
# stores, then a 170-byte line over the virtual UART RX path.
$(SOCFW)/fpga_smoke_test.bin: $(ROOT)/sw/fpga-tests/fpga_smoke_test.c \
		$(ROOT)/sw/soc-tests/crt.S $(ROOT)/sw/soc-tests/link.ld
	mkdir -p $(SOCFW)
	$(RISCV_GCC) -march=rv64imafdc -mabi=lp64 -mcmodel=medany \
	  -nostdlib -ffreestanding -fno-builtin -O1 \
	  -T $(ROOT)/sw/soc-tests/link.ld \
	  $(ROOT)/sw/soc-tests/crt.S $< -o $(SOCFW)/fpga_smoke_test.elf
	$(RISCV_OBJCOPY) -O binary $(SOCFW)/fpga_smoke_test.elf $@

# F2 platform test firmware (issues #62-#67): RTC, window edges of DDR4
# and HBM, Linux-style 16-byte UART bursts, finisher; and the F2 memory
# test (sparse DDR4 + HBM test and load latency).
$(SOCFW)/f2_%.bin: $(ROOT)/sw/fpga-tests/f2_%.c \
		$(ROOT)/sw/soc-tests/crt.S $(ROOT)/sw/fpga-tests/link.ld
	mkdir -p $(SOCFW)
	$(RISCV_GCC) -march=rv64imafdc_zicsr_zifencei -mabi=lp64 -mcmodel=medany \
	  -nostdlib -ffreestanding -fno-builtin -O1 \
	  -T $(ROOT)/sw/fpga-tests/link.ld \
	  $(ROOT)/sw/soc-tests/crt.S $< -o $(SOCFW)/f2_$*.elf
	$(RISCV_OBJCOPY) -O binary $(SOCFW)/f2_$*.elf $@

# DDR-like AXI timing for the FPGA-top runs (Shell DDR4 round trips
# are tens of core cycles; seeded random backpressure on every
# channel).
FPGA_AXI_ARGS ?= --axi-lat 8:40 --axi-gap 2 --axi-ready 70
FPGA_FW := $(addprefix $(SOCFW)/,fpga_smoke_test.bin cpu_soc_test.bin)
# fpgatop-quick is part of `all` (core-test, ~1.5 min): the smoke
# test on 64- and 512-bit AXI (a SoC reset mid-traffic, then two
# full runs with a SoC reset between them) and cpu_soc_test through the
# FPGA top. fpgatop adds cpu_soc_test on 512-bit AXI and every SDK
# example (fpgatop-examples).
# fpgatop-rvtests / fpgatop-hello are separate. `all` (core-test) runs
# the SDK examples on soc_rtl_tb (~35 s) and hello + timer_irq through
# the FPGA top (a few seconds).
fpgatop-quick: $(BUILD)/fpga_top_tb $(BUILD)/fpga_top_tb_w512 $(FPGA_FW)
	cd $(BUILD) && for tb in fpga_top_tb fpga_top_tb_w512; do \
	  ./$$tb 50000000 $(FPGA_AXI_ARGS) --reset-mid 3000000 --rerun 1 \
	    --load 0x80000000=$(SOCFW)/fpga_smoke_test.bin \
	    --uart-in $(abspath $(ROOT)/sw/fpga-tests/fpga_smoke_uart_in.txt) \
	    --exit-string "FPGA SMOKE PASS" || exit 1; \
	done
	cd $(BUILD) && ./fpga_top_tb 50000000 $(FPGA_AXI_ARGS) --engine-test \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS"

# The F2 map (fpgatop-f2-quick is in `all`): memory engine across 4 GiB
# and the DDR4/HBM boundary; f2_platform_test with the TX FIFO drained
# slowly (back-pressure, every burst byte checked), then with an
# out-of-window read (error capture), a fail code and a reboot through
# the finisher (the pmem-window image kept across it); cpu_soc_test on the 80 GiB window; f2_memtest with a 16 MiB
# stride (mailbox) over all of DDR4 and HBM.
F2_RTC_NS := 1761091200000000000
F2_MAILBOX := 0x80080000
fpgatop-f2-quick: $(BUILD)/fpga_top_tb_f2 $(SOCFW)/f2_platform_test.bin $(SOCFW)/cpu_soc_test.bin \
		$(SOCFW)/f2_memtest.bin
	cd $(BUILD) && ./fpga_top_tb_f2 20000000 $(FPGA_AXI_ARGS) --engine-test --rtc-ns $(F2_RTC_NS) \
	  --uart-pop 3 --check-bursts 64 --finisher \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	cd $(BUILD) && ./fpga_top_tb_f2 20000000 $(FPGA_AXI_ARGS) --rtc-ns $(F2_RTC_NS) --finisher \
	  --poke $(F2_MAILBOX)=0x1 --expect-err 0x1480000000 \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	cd $(BUILD) && ./fpga_top_tb_f2 20000000 $(FPGA_AXI_ARGS) --rtc-ns $(F2_RTC_NS) --finisher \
	  --poke $(F2_MAILBOX)=0x100 --expect-fin 0x2a3333 \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	printf 'PMEMDISK' > $(SOCFW)/f2_pmem_marker.bin
	cd $(BUILD) && ./fpga_top_tb_f2 40000000 $(FPGA_AXI_ARGS) --rtc-ns $(F2_RTC_NS) --finisher \
	  --poke $(F2_MAILBOX)=0x202 --load 0xC80000000=$(SOCFW)/f2_pmem_marker.bin \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	cd $(BUILD) && ./fpga_top_tb_f2 50000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS"
	cd $(BUILD) && ./fpga_top_tb_f2 200000000 $(FPGA_AXI_ARGS) --finisher --poke $(F2_MAILBOX)=0x0618 \
	  --load 0x80000000=$(SOCFW)/f2_memtest.bin --fail-string "F2 MEMTEST FAIL"
# SDK examples through the FPGA top (64-bit AXI, DDR-like latency):
# the same binaries and pass/fail strings as `examples`.
FPGATOP_EXAMPLES ?= $(EXAMPLES)
$(addprefix fpgatop-example-,$(EXAMPLES)): fpgatop-example-%: example-bin-% $(BUILD)/fpga_top_tb
	@start=$$(date +%s); \
	if $(BUILD)/fpga_top_tb $(EXAMPLE_MAX_CYCLES) $(FPGA_AXI_ARGS) \
	    --load 0x80000000=$(EXDIR)/$*/$*.bin \
	    --exit-string "SLOP TEST PASS $*" --fail-string "SLOP TEST FAIL" \
	    > $(EXDIR)/$*.fpgatop.log 2>&1; then \
	  echo "FPGATOP EXAMPLE PASS $* ($$(grep -o 'at [0-9]* cycles' $(EXDIR)/$*.fpgatop.log), $$(( $$(date +%s) - start )) s)"; \
	else \
	  tail -30 $(EXDIR)/$*.fpgatop.log; echo "FPGATOP EXAMPLE FAIL $* (log: $(EXDIR)/$*.fpgatop.log)"; exit 1; \
	fi
fpgatop-examples: $(addprefix fpgatop-example-,$(FPGATOP_EXAMPLES))
	@echo "ALL $(words $(FPGATOP_EXAMPLES)) EXAMPLES PASS on fpga_top_tb"
# F2-map examples (in `all`): fpga_top_tb_f2, same pass/fail strings.
$(addprefix fpgatop-f2-example-,$(F2_EXAMPLES)): fpgatop-f2-example-%: example-bin-% $(BUILD)/fpga_top_tb_f2
	@start=$$(date +%s); \
	if $(BUILD)/fpga_top_tb_f2 $(EXAMPLE_MAX_CYCLES) $(FPGA_AXI_ARGS) \
	    --load 0x80000000=$(EXDIR)/$*/$*.bin \
	    --exit-string "SLOP TEST PASS $*" --fail-string "SLOP TEST FAIL" \
	    > $(EXDIR)/$*.fpgatop-f2.log 2>&1; then \
	  echo "FPGATOP-F2 EXAMPLE PASS $* ($$(grep -o 'at [0-9]* cycles' $(EXDIR)/$*.fpgatop-f2.log), $$(( $$(date +%s) - start )) s)"; \
	else \
	  tail -30 $(EXDIR)/$*.fpgatop-f2.log; echo "FPGATOP-F2 EXAMPLE FAIL $* (log: $(EXDIR)/$*.fpgatop-f2.log)"; exit 1; \
	fi
fpgatop-f2-examples: $(addprefix fpgatop-f2-example-,$(F2_EXAMPLES))
	@echo "ALL $(words $(F2_EXAMPLES)) F2-MAP EXAMPLES PASS on fpga_top_tb_f2"

fpgatop: fpgatop-quick fpgatop-examples
	cd $(BUILD) && ./fpga_top_tb_w512 400000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS"

# Upstream riscv-tests (ELFs from `make riscv-tests`) through the
# FPGA top with the L1 caches off, so every access -- including the
# HTIF tohost store -- is an AXI transaction.
# FPGA_RVTESTS_CSV=path writes a per-test CSV.
fpgatop-rvtests: $(BUILD)/fpga_top_tb
	FPGA_TB=build/sim/fpga_top_tb FPGA_TB_ARGS="$(FPGA_AXI_ARGS)" \
	  bash $(ROOT)/sim/run_riscv_tests.sh $(FPGA_RVTESTS_CSV)

# OpenSBI fw_jump + DTB + S-mode payload through the FPGA top
# (images from scripts/build_opensbi.sh / `make soc`; FW_DIR and
# DTB override where they are found).
FW_DIR ?= $(abspath $(ROOT)/build/linux)
DTB    ?= $(FW_DIR)/slop.dtb
fpgatop-hello: $(BUILD)/fpga_top_tb $(ROOT)/build/linux/s_hello.bin
	cd $(BUILD) && ./fpga_top_tb 100000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(FW_DIR)/fw_jump.bin \
	  --load 0x83000000=$(DTB) \
	  --load 0x80200000=$(abspath $(ROOT)/build/linux/s_hello.bin) \
	  --exit-string "HELLO FROM S-MODE"

## ---- AWS F2 CL core-clock half via its OCL registers (issue #54) ------
FPGA_OCL_RTL := $(FPGA_RTL) $(FPGADIR)/slop_ocl_regs.sv $(FPGADIR)/slop_fpga_ocl.sv
$(BUILD)/fpga_ocl_tb: $(ROOT)/tb/cpp/fpga_ocl_tb.cpp $(AXI_TB_H) $(FPGA_OCL_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgaocl --top-module slop_fpga_ocl \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(FPGA_OCL_RTL) $(abspath $(ROOT)/tb/cpp/fpga_ocl_tb.cpp)
# fpgaocl-quick (in `all`): register map, cycle counter, cpu_soc_test run to
# its pass string with the UART drained over OCL, re-hold. fpgaocl adds
# the smoke test (virtual-UART RX line pushed over OCL).
fpgaocl-quick: $(BUILD)/fpga_ocl_tb $(SOCFW)/cpu_soc_test.bin
	cd $(BUILD) && ./fpga_ocl_tb 50000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS"
fpgaocl: fpgaocl-quick $(FPGA_FW)
	cd $(BUILD) && ./fpga_ocl_tb 100000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/fpga_smoke_test.bin \
	  --uart-in $(abspath $(ROOT)/sw/fpga-tests/fpga_smoke_uart_in.txt) \
	  --exit-string "FPGA SMOKE PASS"

$(BUILD)/%.bin: $(ROOT)/sw/core-tests/%.S $(ROOT)/sw/core-tests/link.ld | $(BUILD)
	$(RISCV_GCC) $(SWFLAGS) $< -o $(BUILD)/$*.elf
	$(RISCV_OBJCOPY) -O binary $(BUILD)/$*.elf $@

# Tests written by a script are generated here, not kept in git. The
# output is the same on every run (fixed seeds).
GEN_S := $(BUILD)/gen
GEN_mem53r_race_directed            := gen_mem53r_race.py
GEN_pipe53_page_hazard_directed     := gen_page_hazard.py
GEN_pipe53_page_rand_1_directed     := gen_page_rand.py 1 250
GEN_pipe53_page_rand_2_directed     := gen_page_rand.py 2 250
GEN_pipe53_page_rand_hlv_1_directed := gen_page_rand.py 1 200 --hlv
GEN_pipe53_page_rand_vu_1_directed  := gen_page_rand.py 1 200 --vu
GEN_vm_walk_overlap_directed        := gen_walk_race.py root0
GEN_TESTS := mem53r_race_directed pipe53_page_hazard_directed \
             pipe53_page_rand_1_directed pipe53_page_rand_2_directed \
             pipe53_page_rand_hlv_1_directed pipe53_page_rand_vu_1_directed \
             vm_walk_overlap_directed
$(addprefix $(GEN_S)/,$(addsuffix .S,$(GEN_TESTS))): $(GEN_S)/%.S: $(wildcard $(ROOT)/sw/core-tests/gen_*.py)
	@mkdir -p $(GEN_S)
	python3 $(ROOT)/sw/core-tests/$(GEN_$*) > $@.tmp && mv $@.tmp $@
$(addprefix $(BUILD)/,$(addsuffix .bin,$(GEN_TESTS))): $(BUILD)/%.bin: $(GEN_S)/%.S $(ROOT)/sw/core-tests/link.ld | $(BUILD)
	$(RISCV_GCC) $(SWFLAGS) $< -o $(BUILD)/$*.elf
	$(RISCV_OBJCOPY) -O binary $(BUILD)/$*.elf $@

# Every directed test runs twice: caches on with seeded random bus
# latency/gaps/backpressure, and caches off (all accesses uncached
# single beats, minimum latency).
core: $(BUILD)/core_tb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	bash $(ROOT)/sim/run_directed.sh rand $(CORE_RAND_ARGS)
	bash $(ROOT)/sim/run_directed.sh nocache --no-cache

# The same runs, one per CPU at a time (CORE_JOBS overrides).
core-par: $(BUILD)/core_tb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh rand $(CORE_RAND_ARGS)
	JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh nocache --no-cache

# One half of core-par each: CI runs them on two machines.
CORE_PAR_rand    := rand $(CORE_RAND_ARGS)
CORE_PAR_nocache := nocache --no-cache
core-par-rand core-par-nocache: core-par-%: $(BUILD)/core_tb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh $(CORE_PAR_$*)

# Pull-request subset: every directed test program, with six offsets of
# each interrupt-timing sweep instead of all of them.
core-quick: $(BUILD)/core_tb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	QUICK=1 JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh rand $(CORE_RAND_ARGS)

# The same on the FPGA version of the core, and every run of it: that
# version has its own memory-protection table and timing registers.
core-quick-fpga core-par-fpga: $(BUILD)/core_tb_fpga $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	QUICK=$(if $(filter core-quick-fpga,$@),1) JOBS=$(CORE_JOBS) CORE_TB=./core_tb_fpga COV_PREFIX=nocov \
	  bash $(ROOT)/sim/run_directed_par.sh fpga $(CORE_RAND_ARGS)

## ---- M unit in COMB=1 (legacy single-cycle) mode: whole directed suite --
# Proves the core still elaborates and runs with the combinational M
# unit behind the handshake (+define+SLOP_MULDIV_COMB). No coverage
# is written (the main `core` run owns the cov_*.dat files).
MDCOMB_RUNS := rv64i_directed.bin rv64m_directed.bin md_directed.bin md_kill_directed.bin \
  amo_directed.bin fp_directed.bin fp_stall_directed.bin bext_directed.bin "crypto_pipe_directed.bin 4000000" \
  rvc_directed.bin pipeline_directed.bin "priv_directed.bin 6000000 --irq-timer-after 2000" "irq_exc_race_directed.bin --irq-timer-after 40" \
  vm_directed.bin "trap_illegal.bin 100000 --expect-trap 2" \
  "trap_misalign.bin 100000 --expect-trap 4" "trap_ecall.bin 100000 --expect-trap 11" \
  "trap_ebreak.bin 100000 --expect-trap 3" "trap_store_misalign.bin 100000 --expect-trap 6" \
  "trap_younger_store.bin 100000 --expect-trap 4" trap_younger_csr.bin \
  irq_seip_rmw.bin irq_mip_rmw_variants.bin \
  counter_time_directed.bin hyp_directed.bin vec_directed.bin \
  fpvec_directed.bin "vec_trap_directed.bin --irq-timer-after 2000" \
  "trap_pa_fetch.bin 100000 --expect-trap 1" "trap_pa_load.bin 100000 --expect-trap 5"
$(BUILD)/core_tb_mdcomb: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_mdcomb --top-module slop_cpu \
	  +define+SLOP_MULDIV_COMB \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb_mdcomb) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

core-mdcomb: $(BUILD)/core_tb_mdcomb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	cd $(BUILD) && for r in $(MDCOMB_RUNS); do \
	  ./core_tb_mdcomb $$r $(CORE_RAND_ARGS) > mdcomb.log 2>&1 || { cat mdcomb.log; exit 1; }; \
	  tail -1 mdcomb.log | sed 's/^CORE TB PASS/CORE TB PASS [M COMB=1]/'; \
	done
	cd $(BUILD) && for o in $$(seq 100 7 171); do \
	  ./core_tb_mdcomb md_irq_directed.bin --irq-timer-after $$o $(CORE_RAND_ARGS) > mdcomb.log 2>&1 \
	    || { cat mdcomb.log; exit 1; }; \
	done; echo "CORE TB PASS [M COMB=1] md_irq_directed.bin (11 IRQ offsets 100..170)"

## ---- Core with random initial state -----------------------------------
# --x-initial unique build: the whole directed suite (run_directed.sh,
# caches on, random bus latency) with +verilator+rand+reset+2 at two
# seeds. Every simulation check must stay quiet until reset, and the
# core and the test programs must not depend on initial register
# contents (e.g. a test using sp without setting it).
$(BUILD)/core_tb_xinit: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_xinit --top-module slop_cpu \
	  --x-initial unique \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb_xinit) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

core-xinit: $(BUILD)/core_tb_xinit $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	for s in 1 3; do \
	  CORE_TB=./core_tb_xinit bash $(ROOT)/sim/run_directed.sh xinit$$s $(CORE_RAND_ARGS) \
	    +verilator+rand+reset+2 +verilator+seed+$$s || exit 1; \
	done

## ---- SRAM-macro builds (ORFS flows) ---------------------------------
# Under SLOP_SRAM_FAKERAM45 (nangate45) / SLOP_SRAM_SKY130
# (sky130hd) the VRF banks and the L1 data/tag ways instantiate SRAM
# macros. Rebuild the vector unit TB, the core TB (slop_cpu with
# the real cache geometry) and the RTL SoC on each macro family's
# behavioural models (which, like the real macros, do not hold read
# data) and rerun the vector TB, every directed core test (random bus
# latency) and the SoC firmware check, so the wrappers (masks,
# selects, half select, read capture) are checked bit-exactly.
# The sky130 builds use the sky130 SoC configuration (registered SRAM
# outputs, SRAM_OREG, and the cache geometry in
# SLOP_SOC_PARAMS_SKY130). The "oreg" family is the default
# behavioural arrays and cache geometry with SLOP_SRAM_OREG: the
# two-cycle read pipelines with multi-way caches; srammacro also
# reruns the small-geometry I$/D$ unit tests with that latency. The
# "vrforeg" family registers only the VRF read outputs (SLOP_VRF_OREG),
# caches unchanged. The "fpga" family is the FPGA configuration (#53):
# SLOP_VRF_OREG plus the SLOP_FPGA_TIMING structures.
include $(ROOT)/rtl/slop_soc_files.mk
SRAM_DEF_fakeram45 := +define+SLOP_SRAM_FAKERAM45
SRAM_DEF_sky130    := +define+SLOP_SRAM_SKY130
SRAM_DEF_oreg      := +define+SLOP_SRAM_OREG
SRAM_DEF_vrforeg   := +define+SLOP_VRF_OREG
SRAM_DEF_fpga      := +define+SLOP_VRF_OREG +define+SLOP_FPGA_TIMING
# Cache geometry overrides (slop_cpu / slop_soc_top parameters).
SRAM_GEO_sky130    := $(addprefix -G,$(SLOP_SOC_PARAMS_SKY130))
SRAM_MOD_fakeram45 := $(addprefix $(ROOT)/flow/designs/nangate45/slop_soc/sram/,\
  fakeram45_256x64_1r1w.v fakeram45_512x64.v fakeram45_64x44.v)
SRAM_MOD_sky130 := $(addprefix $(ROOT)/flow/designs/sky130hd/slop_soc/sram/,\
  sky130_sram_1rw1r_64x256_8.v sky130_sram_1rw1r_128x256_8.v sky130_sram_1rw1r_44x64_8.v)
SRAM_MOD_oreg :=
SRAM_MOD_vrforeg :=
SRAM_MOD_fpga :=
SRAM_MACROS := fakeram45 sky130 oreg vrforeg fpga
.SECONDEXPANSION:
$(BUILD)/vec_tb_%: $(ROOT)/tb/cpp/vec_tb.cpp $(PKG) $(RTL)/slop_cache_pkg.sv $(FPU_INC) $(RTL)/slop_vec_pkg.sv \
                 $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
                 $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
                 $(ROOT)/tb/sv/slop_vec_harness.sv $$(SRAM_MOD_$$*) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/vec_$* --top-module slop_vec_harness \
	  $(SRAM_DEF_$*) $(SRAM_MOD_$*) -o $(abspath $@) $(PKG) $(RTL)/slop_cache_pkg.sv \
	  $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
	  $(ROOT)/tb/sv/slop_vec_harness.sv \
	  $(abspath $(ROOT)/tb/cpp/vec_tb.cpp)

$(BUILD)/core_tb_%: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) \
                  $$(SRAM_MOD_$$*) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_$* --top-module slop_cpu \
	  $(SRAM_DEF_$*) $(SRAM_GEO_$*) $(SRAM_MOD_$*) \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

$(BUILD)/soc_rtl_tb_%: $(ROOT)/tb/cpp/soc_rtl_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(SOC_RTL) $(CPU_INC) \
                     $$(SRAM_MOD_$$*) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/socrtl_$* --top-module slop_soc_top \
	  $(SRAM_DEF_$*) $(SRAM_GEO_$*) $(SRAM_MOD_$*) \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(SOC_RTL) \
	  $(abspath $(ROOT)/tb/cpp/soc_rtl_tb.cpp)

# All directed-test binaries (used by vendor_model_check.sh).
directed-bins: $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))

# I$/D$ unit tests (small geometry) with two-cycle array reads.
$(BUILD)/%cache_tb_oreg: $(ROOT)/tb/cpp/%cache_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CACHE_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/$*cache_oreg --top-module slop_$*cache $(CACHE_TB_G) \
	  $(SRAM_DEF_oreg) -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(CACHE_RTL) \
	  $(abspath $(ROOT)/tb/cpp/$*cache_tb.cpp)

# The same with the FPGA_TIMING structures (#53: idle-cycle array reads).
$(BUILD)/%cache_tb_fpga: $(ROOT)/tb/cpp/%cache_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CACHE_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/$*cache_fpga --top-module slop_$*cache $(CACHE_TB_G) \
	  $(SRAM_DEF_fpga) -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(CACHE_RTL) \
	  $(abspath $(ROOT)/tb/cpp/$*cache_tb.cpp)

srammacro: $(addprefix $(BUILD)/vec_tb_,$(SRAM_MACROS)) $(addprefix $(BUILD)/core_tb_,$(SRAM_MACROS)) \
           $(addprefix $(BUILD)/soc_rtl_tb_,$(SRAM_MACROS)) \
           $(BUILD)/dcache_tb_oreg $(BUILD)/icache_tb_oreg \
           $(BUILD)/dcache_tb_fpga $(BUILD)/icache_tb_fpga \
           $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS))) $(SOCFW)/cpu_soc_test.bin
	cd $(BUILD) && for c in dcache icache; do \
	  COV_FILE=nocov_$${c}_oreg.dat ./$${c}_tb_oreg > srammacro.log 2>&1 || { cat srammacro.log; exit 1; }; \
	  tail -1 srammacro.log | sed "s/$$/ [SRAM_OREG]/"; \
	  COV_FILE=nocov_$${c}_fpga.dat ./$${c}_tb_fpga > srammacro.log 2>&1 || { cat srammacro.log; exit 1; }; \
	  tail -1 srammacro.log | sed "s/$$/ [FPGA_TIMING]/"; \
	done; \
	for m in $(SRAM_MACROS); do \
	  ./vec_tb_$$m > srammacro.log 2>&1 || { cat srammacro.log; exit 1; }; \
	  tail -1 srammacro.log | sed "s/$$/ [SRAM macro $$m]/"; \
	  CORE_TB=./core_tb_$$m COV_PREFIX=nocov bash $(abspath $(ROOT))/sim/run_directed.sh $$m $(CORE_RAND_ARGS) \
	    > srammacro_core_$$m.log 2>&1 || { tail -40 srammacro_core_$$m.log; exit 1; }; \
	  echo "CORE TB PASS: $$(grep -c 'CORE TB PASS' srammacro_core_$$m.log) directed runs, 0 FAIL [SRAM macro $$m]"; \
	  ./soc_rtl_tb_$$m 400000000 $(CORE_RAND_ARGS) \
	    --load 0x80000000=$(abspath $(SOCFW))/cpu_soc_test.bin \
	    --exit-string "SOC CPU PASS" > srammacro.log 2>&1 || { tail -20 srammacro.log; exit 1; }; \
	  tail -1 srammacro.log | sed "s/$$/ [SRAM macro $$m]/"; \
	done

## ---- FPU_DS_BITS=1 core build: FP directed suites ---------------------
$(BUILD)/core_tb_ds1: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_ds1 --top-module slop_cpu \
	  +define+SLOP_FPU_DS_BITS=1 \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb_ds1) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

## ---- Single-issue build (+define+SLOP_SINGLE_ISSUE, #58) -------------
$(BUILD)/core_tb_single: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_single --top-module slop_cpu \
	  +define+SLOP_SINGLE_ISSUE \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb_single) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

core-single: $(BUILD)/core_tb_single $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	QUICK=1 JOBS=$(CORE_JOBS) CORE_TB=./core_tb_single COV_PREFIX=cov_single \
	  bash $(ROOT)/sim/run_directed_par.sh single $(CORE_RAND_ARGS)

core-ds1: $(BUILD)/core_tb_ds1 $(BUILD)/fp_directed.bin $(BUILD)/fp_stall_directed.bin $(BUILD)/fp_irq_directed.bin $(BUILD)/fpvec_directed.bin
	cd $(BUILD) && ./core_tb_ds1 fp_directed.bin $(CORE_RAND_ARGS)
	cd $(BUILD) && ./core_tb_ds1 fp_stall_directed.bin $(CORE_RAND_ARGS)
	cd $(BUILD) && ./core_tb_ds1 fpvec_directed.bin $(CORE_RAND_ARGS)
	cd $(BUILD) && for o in $$(seq 100 3 172); do \
	  ./core_tb_ds1 fp_irq_directed.bin --irq-timer-after $$o $(CORE_RAND_ARGS) \
	    > fp_irq_ds1_$$o.log 2>&1 || { cat fp_irq_ds1_$$o.log; exit 1; }; \
	done; echo "CORE TB PASS fp_irq_directed.bin on FPU_DS_BITS=1 (25 IRQ offsets 100..172)"

## ---- Coverage ----------------------------------------------------------
# Annotate from this directory: the .dat files record source paths
# relative to sim/, where verilator was invoked.
# Every cov_*.dat written by this build's runs (globbed at recipe
# time; the merged output is excluded so it never feeds back).
coverage:
	@rm -f $(BUILD)/cov_merged.dat
	@verilator_coverage --write $(BUILD)/cov_merged.dat $$(ls $(BUILD)/cov_*.dat | grep -v cov_merged)
	@verilator_coverage --annotate $(BUILD)/coverage $(BUILD)/cov_merged.dat | tail -5

clean:
	rm -rf $(BUILD)

## ---- Performance harness: make -C sim perf (sim/perf.mk) --------------
include $(ROOT)/sim/perf.mk
