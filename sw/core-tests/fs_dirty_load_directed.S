// mstatus/sstatus accesses right behind an FP load (issue #82). The
// load sets FS = Dirty when it leaves MEM, the same edge on which a CSR
// op in EX commits: the CSR op has to read Dirty, and a read-modify-
// write must not put the old FS back. Every sequence runs with FS =
// Clean before the load, behind an integer load that misses the D$, and
// with 0..2 nops between the FP load and the CSR op.
// Per mode (M: mstatus; S and VS: sstatus):
//  1: csrr after fld    2: csrr after flw     3: csrs/csrc of SUM keep Dirty
//  4: SD reads 1        5: csrrw returns Dirty, its new FS (Clean) wins
// and in M only:
//  6: csrc FS right behind the fld leaves FS = Off (the younger write wins)
//  7: an fld that faults leaves FS = Clean
// t0 = mode * 16 + test; exit store 0 = pass.
    .option norvc
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ FS_CLEAN, 0x4000
.equ FS_DIRTY, 0x6000
.equ SUM, 0x40000

// FS = Clean, then an integer load of a line not in the D$ (s2 walks
// through fresh lines) and the FP load.
.macro SETUP csr, load
    csrc \csr, s8               // s8 = FS field
    csrs \csr, s9               // s9 = Clean
    addi s2, s2, 64
    ld t4, 0(s2)
    \load f1, 8(s2)
.endm
.macro NOPS n
    .rept \n
    nop
    .endr
.endm
.macro WANT reg, fs             // FS field of reg = fs
    and t1, \reg, s8
    li t2, \fs
    bne t1, t2, fail
.endm
.macro SEQS csr, n
    addi t0, s10, 1
    SETUP \csr, fld
    NOPS \n
    csrr a0, \csr
    WANT a0, FS_DIRTY
    addi t0, s10, 4
    bgez a0, fail               // SD
    csrr a0, \csr
    WANT a0, FS_DIRTY
    addi t0, s10, 2
    SETUP \csr, flw
    NOPS \n
    csrr a0, \csr
    WANT a0, FS_DIRTY
    addi t0, s10, 3
    SETUP \csr, fld
    NOPS \n
    csrs \csr, s11              // s11 = SUM
    csrc \csr, s11
    csrr a0, \csr
    WANT a0, FS_DIRTY
    SETUP \csr, fld
    NOPS \n
    csrc \csr, s11
    nop
    nop
    nop
    csrr a0, \csr
    WANT a0, FS_DIRTY
    addi t0, s10, 5
    csrr a1, \csr
    or a1, a1, s8
    xor a1, a1, s8
    or a1, a1, s9
    SETUP \csr, fld
    NOPS \n
    csrrw a0, \csr, a1
    WANT a0, FS_DIRTY
    csrr a0, \csr
    WANT a0, FS_CLEAN
.endm
.macro ALL csr
    SEQS \csr, 0
    SEQS \csr, 1
    SEQS \csr, 2
.endm

_start:
    la t1, handler
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1
    li s8, FS_DIRTY             // the whole field
    li s9, FS_CLEAN
    li s11, SUM
    la s2, data
    // M mode
    li s10, 16
    ALL mstatus
    li t0, 16 + 6
    SETUP mstatus, fld
    csrc mstatus, s8
    csrr a0, mstatus
    WANT a0, 0
    li t0, 16 + 7
    csrs mstatus, s9
    li a2, 1
    slli a2, a2, 60             // PA >= 2^56: access fault
    addi s2, s2, 64
    li s7, 0
    ld t4, 0(s2)
    fld f1, 0(a2)
    csrr a0, mstatus
    li t2, 1
    bne s7, t2, fail            // it did trap
    WANT s6, FS_CLEAN           // mstatus in the handler
    WANT a0, FS_CLEAN
    // S mode
    li s10, 32
    li t1, 0x1800
    csrc mstatus, t1
    li t1, 0x0800
    csrs mstatus, t1
    la t1, smode
    csrw mepc, t1
    mret
smode:
    ALL sstatus
    ecall                       // back to M: enter VS
vsmode:
    ALL sstatus
    li t1, EXIT
    sd x0, 0(t1)
1:  j 1b

    .balign 64
handler:
    csrr t5, mcause
    li t6, 9                    // ecall from S
    beq t5, t6, to_vs
    li t6, 5                    // load access fault: skip the fld
    bne t5, t6, fail
    csrr s6, mstatus
    addi s7, s7, 1
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret
to_vs:
    li s10, 48
    csrs mstatus, s8            // mstatus.FS on for the guest
    li t1, 1
    slli t1, t1, 39             // MPV
    csrs mstatus, t1
    li t1, 0x1800
    csrc mstatus, t1
    li t1, 0x0800
    csrs mstatus, t1
    la t1, vsmode
    csrw mepc, t1
    mret
fail:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .data
    .align 6
data:
    .rept 1024
    .dword 0x3ff0000000000000
    .endr
