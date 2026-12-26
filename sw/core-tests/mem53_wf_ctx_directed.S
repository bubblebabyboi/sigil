// Recorded walk fault vs a following access of the same VA in another
// translation context (#53 review). M-mode with MPRV=1, MPP=S runs a
// fault-only-first load through satp; its element 1 (a U page, SUM=0)
// page-faults in the walker and trims vl, so the walk-fault record for
// that VA outlives the instruction. A load of the same numeric VA in a
// context where it is valid must load, not take the recorded fault.
//  1: FF trim, MPRV cleared (M, no translation), load.
//  2: the same with one instruction in between.
//  3: FF trim, csrw satp to another address space (ASID 2, no
//     SFENCE.VMA) that maps the VA to an S page, load.
//  4: FF trim, then a load of the same VA in the same context: faults
//     (13).
// Each runs twice; the first pass warms the I$.
// Traps go to M, which records mcause, clears MPRV (MRET would leave
// MPP=U) and skips the instruction. t0 = test number, exit 0 = pass.
    .option arch, +v
    .option norvc
    .text
    .globl _start

.equ PGROOT, 0x100000
.equ PGL1,   0x101000
.equ PGL0,   0x102000
.equ PGROOT2, 0x103000         // the second address space (ASID 2)
.equ PGL1_2, 0x104000
.equ PGL0_2, 0x105000
.equ VA_S,   0x200000          // -> PA 0x180000 RW
.equ VA_U,   0x201000          // -> PA 0x181000 RW U
                               // ASID 2: -> PA 0x182000 RW

.macro PTEW tbl, idx, pa, flags
    li t1, \pa
    srli t1, t1, 2
    ori t1, t1, \flags
    li t2, \tbl + \idx * 8
    sd t1, 0(t2)
.endm

.macro MPRV_S                    // data accesses translate as S
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 17) | (1 << 11)
    csrs mstatus, t1
.endm
.macro MPRV_OFF
    li t1, (1 << 17)
    csrc mstatus, t1
.endm
// A fault-only-first load that trims at VA_U. The TLB-missing load in
// front of it stalls MEM while the front end fills, so what follows runs
// right behind it.
.macro TRIM
    call clear_trap
    li a0, VA_U - 8
    li a1, VA_U
    li a3, 0
    vsetivli x0, 2, e64, m1, tu, mu
    MPRV_S
    sfence.vma                     // element 1 must walk
    .rept 8
    nop
    .endr
    ld a6, -0x100(a0)
    vle64ff.v v1, (a0)
.endm

_start:
    la sp, main_stack_top
    la t1, trap_stack_top
    addi t1, t1, -64
    csrw mscratch, t1
    la t1, handler_m
    csrw mtvec, t1
    li t1, -1                      // PMP catch-all RWX for S
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    li t1, (1 << 9)                // VS = Initial
    csrs mstatus, t1
    li t1, PGROOT
    li t2, PGROOT + 0x6000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    blt t1, t2, 1b
    // Flags: V1 R2 W4 X8 U16 G32 A64 D128.
    PTEW PGROOT, 0, PGL1, 0x01
    PTEW PGL1, 0, 0x000000, 0xCF
    PTEW PGL1, 1, PGL0, 0x01
    PTEW PGL0, 0, 0x180000, 0xC7
    PTEW PGL0, 1, 0x181000, 0xD7
    PTEW PGROOT2, 0, PGL1_2, 0x01
    PTEW PGL1_2, 1, PGL0_2, 0x01
    PTEW PGL0_2, 1, 0x182000, 0xC7
    // Payload.
    li t1, 0x180FF8
    li t2, 0x5100
    sd t2, 0(t1)
    li t1, 0x181000
    li t2, 0x5101
    sd t2, 0(t1)
    li t1, 0x182000
    li t2, 0x5201
    sd t2, 0(t1)
    li t1, VA_U                    // the PA the untranslated load reaches
    li t2, 0x6A01
    sd t2, 0(t1)
    li s2, (8 << 60) | (1 << 44) | (PGROOT >> 12)
    li s3, (8 << 60) | (2 << 44) | (PGROOT2 >> 12)
    csrw satp, s2
    sfence.vma
    li s4, (1 << 17)               // MPRV

    // 1: FF trim, MPRV off, load of the same VA.
    li t0, 1
    li s1, 2
1:  TRIM
    csrc mstatus, s4
    ld a3, 0(a1)
    call check_no_trap
    csrr a4, vl
    li a5, 1
    bne a4, a5, fail
    li a5, 0x6A01
    bne a3, a5, fail
    addi s1, s1, -1
    bnez s1, 1b

    // 2: one instruction between.
    li t0, 2
    li s1, 2
1:  TRIM
    csrc mstatus, s4
    nop
    ld a3, 0(a1)
    call check_no_trap
    li a5, 0x6A01
    bne a3, a5, fail
    addi s1, s1, -1
    bnez s1, 1b

    // 3: the other address space.
    li t0, 3
    li s1, 2
1:  TRIM
    csrw satp, s3
    ld a3, 0(a1)
    csrw satp, s2
    MPRV_OFF
    call check_no_trap
    li a5, 0x5201
    bne a3, a5, fail
    addi s1, s1, -1
    bnez s1, 1b

    // 4: the same context faults.
    li t0, 4
    li s1, 2
1:  TRIM
    ld a3, 0(a1)                   // traps; handler clears MPRV
    MPRV_OFF
    la a4, trap_cause
    ld a5, 0(a4)
    li a6, 13
    bne a5, a6, fail
    ld a5, 8(a4)
    bne a5, a1, fail               // tval = VA
    bnez a3, fail
    addi s1, s1, -1
    bnez s1, 1b

pass:
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
fail:
    la t1, dbg_regs                // a3/a4/a5 at the failure (debug)
    sd a3, 0(t1)
    sd a4, 8(t1)
    sd a5, 16(t1)
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

clear_trap:
    la a4, trap_cause
    sd x0, 0(a4)
    sd x0, 8(a4)
    ret
check_no_trap:
    la a4, trap_cause
    ld a5, 0(a4)
    bnez a5, fail
    ret

handler_m:
    csrrw sp, mscratch, sp
    sd t1, 0(sp)
    sd t2, 8(sp)
    li t1, (1 << 17)               // MPRV off first: MPP is now M,
    csrc mstatus, t1               // MRET would leave MPP = U
    csrr t1, mcause
    la t2, trap_cause
    sd t1, 0(t2)
    csrr t1, mtval
    sd t1, 8(t2)
    csrr t1, mepc
    addi t1, t1, 4
    csrw mepc, t1
    ld t1, 0(sp)
    ld t2, 8(sp)
    csrrw sp, mscratch, sp
    mret

    .data
    .align 3
trap_cause: .quad 0
trap_tval:  .quad 0
dbg_regs:   .quad 0, 0, 0
    .align 4
main_stack:  .skip 1024
main_stack_top:
trap_stack:  .skip 1024
trap_stack_top:
