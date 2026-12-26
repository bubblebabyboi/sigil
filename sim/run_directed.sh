#!/bin/bash
# Run every directed core test (sw/core-tests/) on build/sim/core_tb
# in one memory-system configuration. Called by `make -C sim core`
# once per configuration; each run writes its own coverage file
# cov_<test>_<TAG>.dat.
#
# Usage: [CORE_TB=./core_tb] [COV_PREFIX=cov] run_directed.sh TAG [core_tb options...]
# (the SRAM-macro and vendor-model runs use a COV_PREFIX the coverage
# merge skips)
#   e.g. run_directed.sh rand --mem-lat 1:6 --mem-gap 2 --mem-ready 70
#        run_directed.sh nocache --no-cache
#        CORE_TB=./core_tb_xinit run_directed.sh xinit1 +verilator+rand+reset+2 +verilator+seed+1
set -euo pipefail
TAG=$1; shift
EXTRA=("$@")
cd "$(dirname "$0")/../build/sim"
TB=${CORE_TB:-./core_tb}
COV_PREFIX=${COV_PREFIX:-cov}
seed=1
run() {
  local cov=$1; shift
  echo "[$TAG] core_tb $* ${EXTRA[*]} --mem-seed $seed"
  COV_FILE="${COV_PREFIX}_${cov}_${TAG}.dat" "$TB" "$@" "${EXTRA[@]}" --mem-seed "$seed"
  seed=$((seed + 1))
}
run rv64i rv64i_directed.bin
run rv64m rv64m_directed.bin
run md md_directed.bin
run mdkill md_kill_directed.bin
# Timer IRQ at every offset across a window wider than the
# longest M op (64-bit divide), as the pre-cache core target.
for o in $(seq 100 171); do
  echo "[$TAG] core_tb md_irq_directed.bin --irq-timer-after $o ${EXTRA[*]} --mem-seed $seed"
  COV_FILE="${COV_PREFIX}_mdirq_${o}_${TAG}.dat" "$TB" md_irq_directed.bin \
    --irq-timer-after "$o" "${EXTRA[@]}" --mem-seed "$seed" > "md_irq_${o}_${TAG}.log" 2>&1 ||
    { cat "md_irq_${o}_${TAG}.log"; exit 1; }
done
echo "CORE TB PASS md_irq_directed.bin [$TAG] (72/72 IRQ offsets 100..171)"
seed=$((seed + 1))
run amo amo_directed.bin
run fp fp_directed.bin
run fpstall fp_stall_directed.bin
# Timer IRQ at every offset across a window wider than the
# longest multi-cycle FP op (as the pre-cache core target).
for o in $(seq 100 147); do
  echo "[$TAG] core_tb fp_irq_directed.bin --irq-timer-after $o ${EXTRA[*]} --mem-seed $seed"
  COV_FILE="${COV_PREFIX}_fpirq_${o}_${TAG}.dat" "$TB" fp_irq_directed.bin \
    --irq-timer-after "$o" "${EXTRA[@]}" --mem-seed "$seed" > "fp_irq_${o}_${TAG}.log" 2>&1 ||
    { cat "fp_irq_${o}_${TAG}.log"; exit 1; }
done
echo "CORE TB PASS fp_irq_directed.bin [$TAG] (48/48 IRQ offsets 100..147)"
seed=$((seed + 1))
run bextsw bext_directed.bin
run cryptopipe crypto_pipe_directed.bin 4000000
# Timer IRQ at every offset across one round of a chain of the
# instructions of slop_crypto_pipe, in the warm instruction cache.
for o in $(seq 250 339); do
  echo "[$TAG] core_tb crypto_irq_directed.bin --irq-timer-after $o ${EXTRA[*]} --mem-seed $seed"
  COV_FILE="${COV_PREFIX}_cryptoirq_${o}_${TAG}.dat" "$TB" crypto_irq_directed.bin \
    --irq-timer-after "$o" "${EXTRA[@]}" --mem-seed "$seed" > "crypto_irq_${o}_${TAG}.log" 2>&1 ||
    { cat "crypto_irq_${o}_${TAG}.log"; exit 1; }
done
echo "CORE TB PASS crypto_irq_directed.bin [$TAG] (90/90 IRQ offsets 250..339)"
seed=$((seed + 1))
run rvcsw rvc_directed.bin
run pipeline pipeline_directed.bin
run priv priv_directed.bin 6000000 --irq-timer-after 2000
# Timer IRQ at every offset across a run of trapping misaligned
# loads: the interrupt must survive exceptions taken while it is
# pending (as the pre-cache core target).
for o in $(seq 20 120); do
  echo "[$TAG] core_tb irq_exc_race_directed.bin --irq-timer-after $o ${EXTRA[*]} --mem-seed $seed"
  COV_FILE="cov_irqexc_${o}_${TAG}.dat" "$TB" irq_exc_race_directed.bin \
    --irq-timer-after "$o" "${EXTRA[@]}" --mem-seed "$seed" > "irq_exc_${o}_${TAG}.log" 2>&1 ||
    { echo "offset $o:"; cat "irq_exc_${o}_${TAG}.log"; exit 1; }
done
echo "CORE TB PASS irq_exc_race_directed.bin [$TAG] (101/101 IRQ offsets 20..120)"
seed=$((seed + 1))
run vm vm_directed.bin
run trap_illegal trap_illegal.bin 100000 --expect-trap 2
run trap_misalign trap_misalign.bin 100000 --expect-trap 4
run trap_ecall trap_ecall.bin 100000 --expect-trap 11
run trap_ebreak trap_ebreak.bin 100000 --expect-trap 3
run trap_smisalign trap_store_misalign.bin 100000 --expect-trap 6
run trap_ystore trap_younger_store.bin 100000 --expect-trap 4
run trap_ycsr trap_younger_csr.bin
run irq_seip_rmw irq_seip_rmw.bin
run irq_mip_rmw_variants irq_mip_rmw_variants.bin
run counter_time counter_time_directed.bin
run hyp hyp_directed.bin
run vecsw vec_directed.bin 4000000
run fpvecsw fpvec_directed.bin 4000000
# .vf scalar NaN-boxing in every .vf class (issue #8).
run fpvecnanbox fpvec_nanbox_directed.bin 4000000
# int16 <-> f32 conversions at SEW=16 (Zve32f), the reserved forms
# around them (issue #8).
run vfcvt16 vfcvt_sew16_directed.bin 1000000
run vectrap vec_trap_directed.bin 4000000 --irq-timer-after 2000
# viota.m (issue #8): vs2 is one mask register at any LMUL; random
# vtype/AVL/policies/masks, plus the encodings that must trap.
run viota viota_directed.bin 4000000
# viota.m cases with hand-computed results: LMUL 1-8, vl 0/VLMAX, mu/ma,
# vs2 = v0, back-to-back producers/consumers, illegal encodings.
run viotacases viota_cases_directed.bin 1000000
# viota.m with vstart != 0 and with vs2 inside the vd group must trap.
run viotavstart viota_vstart_directed.bin 4000000
run viotaoverlap viota_overlap_directed.bin 4000000
# Reductions, vcpop/vfirst, vmsbf/sif/sof, viota, vcompress trap on
# vstart != 0; one right behind a load/store that consumes vstart
# does not.
run vstartill vstart_illegal_directed.bin
run trap_pa_fetch trap_pa_fetch.bin 100000 --expect-trap 1
run trap_pa_load trap_pa_load.bin 100000 --expect-trap 5
# PMP: an entry matching part of an 8-byte access fails it (issue #8).
run pmp_partial pmp_partial_directed.bin
# The same rule as U/S (MPRV), for AMO/LR/SC, vector EEW=64 elements,
# Sv39 PTE reads (data and fetch walks), fetches straddling into a word
# without X, and locked entries in M.
run pmp_modes pmp_modes_directed.bin
# Whole-register loads with EEW=64: an element split by PMP fails.
run pmp_whole64 pmp_whole64_directed.bin
# L1 cache / memory-interface directed tests
run smc_fencei smc_fencei_directed.bin
run amo_cache amo_cache_directed.bin
run mmio_bypass mmio_bypass_directed.bin
run vm_sfence_cache vm_sfence_cache_directed.bin
run fp_hold_cache fp_hold_cache_directed.bin
run store_buffer store_buffer_directed.bin
run ptw_drop ptw_drop_directed.bin
# Data-miss preemption of a fetch walk (issue #73): the fetch walk's
# PTE read in flight (uncached / evicted tables) or issued in the
# preempting cycle must not reach the data walk.
run ptw_preempt ptw_preempt_directed.bin
run ptw_preempt_cached ptw_preempt_cached_directed.bin
run ptw_preempt_pmp ptw_preempt_pmp_directed.bin
run ptw_preempt_twoload ptw_preempt_twoload_directed.bin
# Review of that fix (issue #73): back-to-back preemptions, a
# preemption with a trap in the same cycle (dropped read still in
# flight), and preemption of two-stage (V=1) fetch walks in
# W_G_READ / W_VS_READ, also with HLV.
run ptw_preempt_b2b ptw_preempt_b2b_directed.bin 4000000
run ptw_preempt_trapdrop ptw_preempt_trapdrop_directed.bin 4000000
run ptw_preempt_hyp ptw_preempt_hyp_directed.bin 4000000
run ptw_preempt_guest ptw_preempt_guest_directed.bin 4000000
# A G-stage GPA-width fault ends a walk in the W_G_READ cycle that
# may issue its read; a later fetch, data or redirect walk must
# not take it.
run ptw_gwidth ptw_gwidth_directed.bin 4000000
run ptw_gwidth_load ptw_gwidth_load_directed.bin 4000000
run ptw_gwidth_redirect ptw_gwidth_redirect_directed.bin 4000000
# Svadu: the walker's A/D read-modify-write is atomic against an
# older store / AMO / SC to the same PTE (S and VS guest).
run ptw_ad_store_race ptw_ad_store_race_directed.bin 4000000
run ptw_svadu_race ptw_svadu_race_directed.bin 4000000
run ptw_svadu_race_hyp ptw_svadu_race_hyp_directed.bin 4000000
# A FENCE.I in MEM while a fetch walk holds the A/D lock (#53 merge:
# with FPGA_TIMING the walker must still get the port).
run ptw_lock_fencei ptw_lock_fencei_directed.bin 4000000
# #53 review: translation context, fetch translation and vector LS
# faults under Sv39, H-extension HLV/HSV/HLVX context, the walk-fault
# record, walker contention, CSR write intent (FPGA_TIMING registers
# the data translation and the fetch page).
run vm_ctx vm_ctx_directed.bin
run vm_fetch vm_fetch_directed.bin
run vm_vec vm_vec_directed.bin 4000000
run vm_satp_fetch vm_satp_fetch_directed.bin
run hlv_ctx hlv_ctx_directed.bin
run hlv_wf hlv_wf_directed.bin
run mem53_wf_sum mem53_wf_sum_directed.bin
run mem53_wf_hlv mem53_wf_hlv_directed.bin
run mem53_ifault_gpa mem53_ifault_gpa_directed.bin
run mem53_itlb_remap mem53_itlb_remap_directed.bin
run mem53_ctx mem53_ctx_directed.bin
run mem53_walk_contend mem53_walk_contend_directed.bin
run vm_ctx_switch vm_ctx_switch_directed.bin
run vm_ctx_switch_irq vm_ctx_switch_directed.bin 2000000 --irq-timer-after 20000
run fetch_page fetch_page_directed.bin
run hyp_ctx hyp_ctx_directed.bin
run hyp_fetch hyp_fetch_directed.bin
run vec_vm vec_vm_directed.bin 4000000
run vec_vm_irq vec_vm_directed.bin 4000000 --irq-timer-after 150000
run vm_walk_overlap vm_walk_overlap_directed.bin 3000000
run csr_intent csr_intent_directed.bin
run vm_stale_fetch vm_stale_fetch_directed.bin
# Timer IRQ across a paging loop in which every access walks (I/O
# reads, AMOs, a page-crossing vector load, a delegated page fault):
# at most one interrupt, precise mepc, every I/O read and AMO once.
n=0
for o in $(seq 300 37 5900); do
  echo "[$TAG] core_tb vm_irq_directed.bin --irq-timer-after $o ${EXTRA[*]} --mem-seed $seed"
  COV_FILE="${COV_PREFIX}_vmirq_${o}_${TAG}.dat" "$TB" vm_irq_directed.bin \
    --irq-timer-after "$o" "${EXTRA[@]}" --mem-seed "$seed" > "vm_irq_${o}_${TAG}.log" 2>&1 ||
    { echo "offset $o:"; cat "vm_irq_${o}_${TAG}.log"; exit 1; }
  n=$((n + 1))
done
echo "CORE TB PASS vm_irq_directed.bin [$TAG] ($n IRQ offsets 300..5900)"
seed=$((seed + 1))
# A misaligned vector element k > 0 traps (vstart = k) without its
# translation: no hang while it misses (issue #79) and no walk that
# would set the page's D bit for a store not performed (#80).
run mem53r_vmisal_fault mem53r_vmisal_fault_directed.bin 4000000
run mem53r_vmisal_dbit mem53r_vmisal_dbit_directed.bin 4000000
# #53 review round 3 (trap state): an interrupt made pending or enabled
# by one CSR write and disabled by the next (M and S), the IRQ pin
# raised by a store right before the disabling CSR write, 2^56 PA
# access faults (scalar, AMO, LR/SC, vector element and ff trim, MPRV,
# HLV, fetch), Sv39 non-canonical VA and Sv39x4 GPA-width faults
# (scalar, vector element, fetch parcel).
run irq_csr_window irq_csr_window_directed.bin
run irq_csr_window_stall irq_csr_window_stall_directed.bin
run irq_ctl_window irq_ctl_window_directed.bin
run instret_exact instret_exact_directed.bin
run pa56_trap pa56_trap_directed.bin
run vm_bound_trap vm_bound_trap_directed.bin
# Vector element accesses to the I/O test device happen once (strided,
# indexed replay, store, page fault and retry, a misaligned element),
# also with a timer IRQ.
run vls_io_once vls_io_once_directed.bin 2000000
run vls_io_once_irq vls_io_once_directed.bin 2000000 --irq-timer-after 26000
# Packed vector loads and stores against a scalar model: every offset,
# element width, vl, vstart and mask, PMP splits, device reads.
run vls_pack vls_pack_directed.bin 20000000
# Jump targets at look-alike addresses, across a trap and an MRET.
run target_buffer target_buffer_directed.bin
run pair pair_directed.bin
run block_timer block_timer_directed.bin
run hpm hpm_directed.bin
# Machine timer interrupt across a short csrsi/csrci MIE window (every
# offset).
for o in $(seq 300 380); do
  echo "[$TAG] core_tb irq_mie_sweep_directed.bin --irq-timer-after $o ${EXTRA[*]} --mem-seed $seed"
  COV_FILE="${COV_PREFIX}_miesweep_${o}_${TAG}.dat" "$TB" irq_mie_sweep_directed.bin \
    --irq-timer-after "$o" "${EXTRA[@]}" --mem-seed "$seed" > "mie_sweep_${o}_${TAG}.log" 2>&1 ||
    { echo "offset $o:"; cat "mie_sweep_${o}_${TAG}.log"; exit 1; }
done
echo "CORE TB PASS irq_mie_sweep_directed.bin [$TAG] (81/81 IRQ offsets 300..380)"
seed=$((seed + 1))
# #53 review round 3 (memory): PMP on vector element accesses (TOR,
# NA4, NAPOT, locked M entry; every access kind, TLB-cold page
# crossings) and on the walker's PTE reads and A/D write-backs,
# misaligned vector elements (TLB hit, cold, A/D re-walk), TLB thrash
# (48 data pages), vector A/D updates (masked-off and below-vstart
# elements set nothing), and accesses racing the next code page's
# fetch walk (generated by gen_mem53r_race.py).
run mem53r_pmpvec mem53r_pmpvec_directed.bin 4000000
run mem53r_pmpwalk mem53r_pmpwalk_directed.bin 4000000
run mem53r_vmisal mem53r_vmisal_directed.bin 4000000
run mem53r_tlbthrash mem53r_tlbthrash_directed.bin 4000000
run mem53r_vst_ad mem53r_vst_ad_directed.bin 4000000
run mem53r_race mem53r_race_directed.bin 4000000
# #53 review round 3 (pipeline): hazards cut by a code-page boundary
# (every boundary position of every kernel; gen_page_hazard.py) and
# random blocks across page boundaries (gen_page_rand.py), run in M
# (reference) and in S/VS (and HS/U with HLV/HSV, VS/VU), compared
# register for register.
run pipe53_page_hazard pipe53_page_hazard_directed.bin 3000000
run pipe53_page_hazard_irq pipe53_page_hazard_directed.bin 3000000 --irq-timer-after 250000
run pipe53_page_rand_1 pipe53_page_rand_1_directed.bin 8000000
run pipe53_page_rand_2 pipe53_page_rand_2_directed.bin 8000000
run pipe53_page_rand_hlv_1 pipe53_page_rand_hlv_1_directed.bin 8000000
run pipe53_page_rand_vu_1 pipe53_page_rand_vu_1_directed.bin 8000000
# An interrupt is not taken after the CSR write that disables it, with
# an uncached load stalling MEM inside the MIE window (issue #81).
for o in $(seq 300 380); do
  echo "[$TAG] core_tb irq_mie_io_sweep_directed.bin --irq-timer-after $o ${EXTRA[*]} --mem-seed $seed"
  COV_FILE="${COV_PREFIX}_mieio_${o}_${TAG}.dat" "$TB" irq_mie_io_sweep_directed.bin \
    --irq-timer-after "$o" "${EXTRA[@]}" --mem-seed "$seed" > "mie_io_${o}_${TAG}.log" 2>&1 ||
    { echo "offset $o:"; cat "mie_io_${o}_${TAG}.log"; exit 1; }
done
echo "CORE TB PASS irq_mie_io_sweep_directed.bin [$TAG] (81/81 IRQ offsets 300..380)"
seed=$((seed + 1))
# mstatus/sstatus right behind an FP load sees FS = Dirty and does not
# write the old FS back (issue #82).
run fs_dirty_load fs_dirty_load_directed.bin
# Wrong-path fetches never reach an I/O device (#57).
run spec_fetch_io spec_fetch_io_directed.bin
