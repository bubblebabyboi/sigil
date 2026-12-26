// Demand-paged instruction fetch (#53 review). U-mode code runs from VA
// 0x400000.. (Sv39, 4K pages) whose pages S maps when they fault:
//  - a sequential crossing into an unmapped page: fetch page fault (12)
//    with stval = sepc = the new page; S maps it and resumes;
//  - a 32-bit instruction straddling into an unmapped page: stval = the
//    second half, sepc = the instruction; S maps the page and resumes,
//    the instruction completes;
//  - ecall (8) ends it. Every U instruction must run once.
// With FPGA_TIMING the fetch translation comes from the fetch page
// register and faults from the registered I-port lookup.
// t0 = test number; exit store 0 = pass.
    .option norvc
    .option norelax
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ UVA0, 0x400000              // user code

.macro PTE dst, pa, flags
    srli \dst, \pa, 2
    ori \dst, \dst, \flags
.endm

_start:
    la sp, stack_top
    la t1, mtrap_stack_top
    csrw mscratch, t1
    la t1, trap_stack_top
    csrw sscratch, t1
    la t1, handler_m
    csrw mtvec, t1
    la t1, handler_s
    csrw stvec, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    // VA 0..2M identity (2M leaf, S RWX), EXIT, VA 0x400000.. through
    // l0 (page 0 mapped, the others on demand).
    la a0, root
    la a1, l1
    PTE a2, a1, 0x01
    sd a2, 0(a0)
    li a2, 0xcf
    sd a2, 0(a1)
    li a2, (EXIT >> 2) | 0xc7
    sd a2, 128 * 8(a1)
    la a3, l0
    PTE a2, a3, 0x01
    sd a2, 16(a1)
    la a4, upage0
    PTE a2, a4, 0xdb             // V R X U A D
    sd a2, 0(a3)
    srli a0, a0, 12
    li a1, (8 << 60) | (1 << 44)
    or a0, a0, a1
    csrw satp, a0
    sfence.vma
    li t1, (1 << 8) | (1 << 12)
    csrw medeleg, t1
    la t1, s_main
    csrw mepc, t1
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 11)
    csrs mstatus, t1
    li t1, (1 << 7)
    csrs mie, t1                 // MTIE: lower modes take M timer IRQs
    mret

s_main:
    li t0, 1
    li a5, 0
    li t1, (1 << 8)
    csrc sstatus, t1             // SPP = U
    li t1, UVA0 + 4096 - 16
    csrw sepc, t1
    sret                         // -> U, near the end of page 0

s_done:
    li t0, 2
    li t1, 4
    bne a5, t1, fail             // every U instruction once
    la t1, nrec
    ld t1, 0(t1)
    li t2, 3
    bne t1, t2, fail             // and no other trap
    la a0, rec
    ld t1, 0(a0)
    li t2, 12
    bne t1, t2, fail
    ld t1, 8(a0)
    li t2, UVA0 + 0x1000
    bne t1, t2, fail
    ld t1, 16(a0)
    bne t1, t2, fail
    li t0, 3
    ld t1, 32(a0)
    li t2, 12
    bne t1, t2, fail
    ld t1, 40(a0)
    li t2, UVA0 + 0x2000
    bne t1, t2, fail
    ld t1, 48(a0)
    li t2, UVA0 + 0x2000 - 2
    bne t1, t2, fail
    li t0, 4
    ld t1, 64(a0)
    li t2, 8
    bne t1, t2, fail
pass:
    li t1, EXIT
    sd x0, 0(t1)
1:  j 1b
fail:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

handler_m:
    csrrw sp, mscratch, sp       // M timer interrupts: just return
    sd t1, -8(sp)
    csrr t1, mcause
    bgez t1, 9f
    ld t1, -8(sp)
    csrrw sp, mscratch, sp
    mret
9:  csrr t0, mcause              // anything else fails
    slli t0, t0, 16
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

// S handler: record {scause, stval, sepc}; map the page that faulted
// and retry; an ecall ends the test.
handler_s:
    csrrw sp, sscratch, sp
    sd t1, -8(sp)
    sd t2, -16(sp)
    sd a0, -24(sp)
    sd a1, -32(sp)
    la t2, nrec
    ld t1, 0(t2)
    addi a0, t1, 1
    sd a0, 0(t2)
    slli t1, t1, 5
    la t2, rec
    add t2, t2, t1
    csrr t1, scause
    sd t1, 0(t2)
    csrr a0, stval
    sd a0, 8(t2)
    csrr a1, sepc
    sd a1, 16(t2)
    li a1, 8
    beq t1, a1, 3f
    li a1, 12
    bne t1, a1, fail
    li a1, UVA0
    sub a0, a0, a1               // offset of the page to map
    la a1, upage0
    add a1, a1, a0
    PTE a1, a1, 0xdb
    srli a0, a0, 9               // its PTE
    la t2, l0
    add t2, t2, a0
    sd a1, 0(t2)
    sfence.vma
    j 4f
3:  la a0, s_done                // ecall: back to S
    csrw sepc, a0
    li a0, (1 << 8)
    csrs sstatus, a0             // SPP = S
4:  ld t1, -8(sp)
    ld t2, -16(sp)
    ld a0, -24(sp)
    ld a1, -32(sp)
    csrrw sp, sscratch, sp
    sret

// ---- user pages (VA 0x400000 + i*4K -> upage_i) -------------------
    .p2align 12
upage0:
    .skip 4096 - 16, 0           // (never executed)
    nop
    nop
    nop
    addi a5, a5, 1               // last word of page 0
upage1:                          // sequential crossing
    addi a5, a5, 1
    j 1f
    .skip 4096 - 8 - 8, 0
1:  nop
    .option rvc
    c.nop
    .4byte 0x00178793            // addi a5, a5, 1, straddles into page 2
    .option norvc
    .set upage2, upage1 + 4096
upage2_word1:
    addi a5, a5, 1
    ecall
1:  j 1b
    .p2align 12, 0

    .data
    .align 3
nrec: .dword 0
rec:  .skip 8 * 4 * 8
    .skip 512
stack_top:
    .skip 512
trap_stack_top:
    .skip 256
mtrap_stack_top:
    .align 12
root: .skip 4096
l1:   .skip 4096
l0:   .skip 4096
