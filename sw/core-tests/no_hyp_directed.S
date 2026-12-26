// The hypervisor extension is not implemented (#206). Every hypervisor
// instruction and every CSR number in its three ranges (0x200-0x2FF,
// 0x600-0x6FF, 0xE00-0xEFF) and mtinst/mtval2 must be an illegal
// instruction in M, S and U: cause 2, tval = the instruction, epc = its
// address, no register or memory written.
//  1-3: M, S and U, with the traps going to M.
//  4-5: S and U, with illegal instructions delegated to S (scause,
//       stval, sepc).
//  6:   misa.H reads 0 and cannot be set; mstatus.MPV and GVA read 0,
//       and mret with them written enters plain S (its ecall is cause 9).
//  7:   the bits of medeleg, mideleg, mie and mip that belong to H read 0.
// Exit store 0 = pass; else t0 = test number, | (index of the first
// instruction that went wrong + 1) << 8.
    .option arch, +h
    .option norvc
    .text
    .globl _start
.equ EXIT, 0x10000000

_start:
    la t1, m_trap
    csrw mtvec, t1
    la t1, s_trap
    csrw stvec, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    csrw medeleg, x0
    // Operands: a0 = destination, a1 = a valid address, a2 = store data.
    li a0, 0x5a5a
    la a1, word
    li a2, 0x7777
    li s0, 3                        // mode of tests 1-3: M, S, U
    li t0, 1
next_mode:
    la s1, probes                   // the instruction that must trap next
    li s2, 0                        // set by the S handler
    li t1, (3 << 11)
    csrc mstatus, t1
    slli t1, s0, 11
    csrs mstatus, t1
    csrw mepc, s1
    mret

// Every trap of tests 1-5 ends here or in s_trap. M: an ecall at the end
// of the probes moves on.
    .balign 64
m_trap:
    csrr t1, mcause
    li t2, 2
    bne t1, t2, m_end
    csrr t1, medeleg                // delegated: must not reach M
    bnez t1, fail_probe
    csrr t1, mepc
    bne t1, s1, fail_probe
    lwu t2, 0(s1)
    csrr t1, mtval
    bne t1, t2, fail_probe
    csrr t1, mstatus
    srli t1, t1, 11
    andi t1, t1, 3
    bne t1, s0, fail_probe          // MPP = the mode it ran in
    addi s1, s1, 4
    csrw mepc, s1
    mret
m_end:
    la t2, probes_end
    bne s1, t2, fail_probe          // one of them did not trap
    li t2, 8
    add t2, t2, s0                  // ecall cause = 8 + mode
    bne t1, t2, fail_probe
    li t1, 0x5a5a
    bne a0, t1, fail
    ld t1, 0(a1)
    li t2, 0x1111
    bne t1, t2, fail
    csrr t1, medeleg
    sltu t1, x0, t1
    bne s2, t1, fail                // the S handler ran iff delegated
    // M, S, U; then S, U again with illegal instructions delegated.
    addi t0, t0, 1
    li t1, 1
    li t2, 2
    beq t0, t2, 1f
    li t1, 0
    li t2, 3
    beq t0, t2, 1f
    li t2, 5
    beq t0, t2, 1f
    bgtu t0, t2, checks
    li t1, (1 << 2)
    csrw medeleg, t1
    li t1, 1
1:  mv s0, t1
    j next_mode

    .balign 64
s_trap:
    csrr t1, scause
    li t2, 2
    bne t1, t2, fail_probe
    csrr t1, sepc
    bne t1, s1, fail_probe
    lwu t2, 0(s1)
    csrr t1, stval
    bne t1, t2, fail_probe
    csrr t1, sstatus
    srli t1, t1, 8
    andi t1, t1, 1
    bne t1, s0, fail_probe          // SPP
    li s2, 1
    addi s1, s1, 4
    csrw sepc, s1
    sret

checks:
    li t0, 6
    csrr t1, misa
    andi t2, t1, (1 << 7)
    bnez t2, fail
    li t2, (1 << 7)
    csrs misa, t2
    csrr t3, misa
    bne t1, t3, fail
    li t2, (1 << 38) | (1 << 39)    // GVA, MPV
    csrs mstatus, t2
    csrr t1, mstatus
    and t1, t1, t2
    bnez t1, fail
    la t1, 2f
    csrw mtvec, t1
    csrw medeleg, x0
    la t1, 1f
    csrw mepc, t1
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 11) | (1 << 39)
    csrs mstatus, t1
    mret
1:  ecall
    .balign 4
2:  csrr t1, mcause
    li t2, 9
    bne t1, t2, fail
    csrr t1, mstatus
    li t2, (1 << 38) | (1 << 39)
    and t1, t1, t2
    bnez t1, fail

    li t0, 7
    li t2, -1
    csrw medeleg, t2
    csrr t1, medeleg
    csrw medeleg, x0
    li t3, 0xF00400                 // 10, 20-23
    and t1, t1, t3
    bnez t1, fail
    li t3, 0x1444                   // 2, 6, 10, 12
    csrw mideleg, t2
    csrr t1, mideleg
    and t1, t1, t3
    bnez t1, fail
    csrw mideleg, x0
    csrw mie, t2
    csrr t1, mie
    csrw mie, x0
    and t1, t1, t3
    bnez t1, fail
    csrw mip, t2
    csrr t1, mip
    csrw mip, x0
    and t1, t1, t3
    bnez t1, fail
pass:
    li t1, EXIT
    sd x0, 0(t1)
1:  j 1b
fail_probe:
    la t1, probes
    sub t1, s1, t1
    slli t1, t1, 6                  // (index + 1) << 8
    addi t1, t1, 256
    or t0, t0, t1
fail:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .balign 64
probes:
    hlv.b a0, (a1)
    hlv.bu a0, (a1)
    hlv.h a0, (a1)
    hlv.hu a0, (a1)
    hlvx.hu a0, (a1)
    hlv.w a0, (a1)
    hlv.wu a0, (a1)
    hlvx.wu a0, (a1)
    hlv.d a0, (a1)
    hsv.b a2, (a1)
    hsv.h a2, (a1)
    hsv.w a2, (a1)
    hsv.d a2, (a1)
    hfence.vvma
    hfence.vvma a1
    hfence.vvma a1, a2
    hfence.vvma x0, a2
    hfence.gvma
    hfence.gvma a1
    hfence.gvma a1, a2
    hfence.gvma x0, a2
    // csrr and csrw of every number
    .irp base, 0x200, 0x600, 0xE00
    .set num, \base
    .rept 256
    .insn i SYSTEM, 2, a0, x0, num - ((num & 0x800) << 1)
    .insn i SYSTEM, 1, a0, a2, num - ((num & 0x800) << 1)
    .set num, num + 1
    .endr
    .endr
    .irp num, 0x34A, 0x34B          // mtinst, mtval2
    csrr a0, \num
    csrrw a0, \num, a2
    csrrsi a0, \num, 1
    csrrc a0, \num, a2
    .endr
probes_end:
    ecall
1:  j 1b

    .data
    .balign 8
word: .dword 0x1111
