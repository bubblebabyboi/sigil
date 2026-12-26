// Packed vector loads and stores (#111): consecutive elements in one
// 64-bit word move together. Every case is compared byte by byte with a
// scalar model of the same instruction, over a background pattern, so a
// lost, extra or misplaced byte shows.
//  1: vle8/16/32/64 and 2: vse8/16/32/64, at every aligned offset in a
//     word, vl 1..40, vstart 0 and 5, unmasked and with two masks.
//  3: vle8 into a word the PMP splits: the elements before the denied
//     half are loaded, the first one in it faults (cause, tval, vstart).
//  4: the same for vse8.   5: the same for vle8ff: vl is trimmed.
//  6: vle8 from a device: one read per element.
// Exit value: 0 = pass, else the number of the failing test.
    .option arch, +v
    .option norvc
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ DEV,  0x20000000
.equ DEV_READS, 9                 // 8 elements and the first scalar read
.equ N,    96

// s0 test, s1 src, s2 dst/result, s3 expected, s4 log2 size, s5 offset,
// s6 vl, s7 vstart, s8 mask number, s9 1 = store, s10 mask bytes
_start:
    la t1, trap
    csrw mtvec, t1
    li t1, (1 << 9)
    csrs mstatus, t1
    la s1, src
    la s2, res
    la s3, exp
    // Pseudo-random source bytes.
    li t0, 0x5ac3
    li t1, 0
1:  slli t2, t0, 13
    xor t0, t0, t2
    srli t2, t0, 7
    xor t0, t0, t2
    slli t2, t0, 17
    xor t0, t0, t2
    add t3, s1, t1
    sb t0, 0(t3)
    addi t1, t1, 1
    li t2, 2 * N
    blt t1, t2, 1b

    li a7, 8
    li s9, 0
sweep_kind:
    addi s0, s9, 1
    li s4, 0
sweep_size:
    li s5, 0
sweep_off:
    li s6, 1
sweep_vl:
    li s7, 0
sweep_start:
    li s8, 0
sweep_mask:
    // Mask: 0 unmasked, 1 dense random, 2 sparse.
    la s10, masks
    slli t0, s8, 4
    add s10, s10, t0
    call one_case
    addi s8, s8, 1
    li t0, 3
    blt s8, t0, sweep_mask
    addi s7, s7, 5
    li t0, 6
    blt s7, t0, sweep_start
    // vl 1..10, then 13, 17, 24, 40 (at most 64 bytes of e64 x 8)
    la t0, next_vl
    add t0, t0, s6
    lbu s6, 0(t0)
    sll t1, s6, s4
    li t2, 64
    beqz s6, 1f
    ble t1, t2, sweep_vl
1:  li t0, 1
    sll t0, t0, s4
    add s5, s5, t0
    li t0, 8
    blt s5, t0, sweep_off
    addi s4, s4, 1
    li t0, 4
    blt s4, t0, sweep_size
    addi s9, s9, 1
    li t0, 2
    blt s9, t0, sweep_kind
    j pmp_cases

// One load or store against the scalar model.
one_case:
    // Background in the result and expected buffers.
    la t4, masks
    ld t4, 16(t4)                  // any pattern
    mv t2, s2
    mv t3, s3
    addi t1, s2, N
1:  sd t4, 0(t2)
    sd t4, 0(t3)
    addi t2, t2, 8
    addi t3, t3, 8
    addi t4, t4, 0x1b
    blt t2, t1, 1b
    // Model. Load: exp[i] = src[off + i]; store: exp[off + i] = src[i].
    mv t1, s7
2:  bge t1, s6, 4f
    beqz s8, 3f
    srli t2, t1, 3
    add t2, t2, s10
    lbu t2, 0(t2)
    andi t3, t1, 7
    srl t2, t2, t3
    andi t2, t2, 1
    beqz t2, 6f
3:  sll t2, t1, s4                 // byte index of element t1
    li t3, 1
    sll t3, t3, s4
5:  add t4, s1, t2
    add t5, s3, t2
    beqz s9, 7f
    add t5, t5, s5
    j 8f
7:  add t4, t4, s5
8:  lbu t6, 0(t4)
    sb t6, 0(t5)
    addi t2, t2, 1
    addi t3, t3, -1
    bnez t3, 5b
6:  addi t1, t1, 1
    j 2b
4:  // The instruction. v4 (m2, 128 bytes) holds the data.
    li t0, 1
    vsetvli zero, t0, e64, m1, ta, ma
    ld t1, 0(s10)
    vmv.s.x v0, t1
    li t0, 16
    vsetvli zero, t0, e64, m2, ta, ma
    beqz s9, 1f
    vlse64.v v4, (s1), a7          // a7 = 8: strided, never packed
    add a0, s2, s5
    j 2f
1:  vlse64.v v4, (s2), a7
    add a0, s1, s5
2:  la t0, ops
    slli t1, s9, 1
    or t1, t1, zero
    slli t1, t1, 2                 // kind * 8 + size * 2 + masked
    slli t2, s4, 1
    add t1, t1, t2
    snez t2, s8
    add t1, t1, t2
    slli t1, t1, 4                 // 16 bytes per entry
    add t0, t0, t1
    // vl and SEW = the element width, tail and mask undisturbed.
    la t3, sews
    slli t4, s4, 3
    add t3, t3, t4
    jalr t5, t3
    csrw vstart, s7
    jalr t5, t0
    csrr t1, vstart
    bnez t1, fail
    beqz s9, 3f
    j compare
3:  li t0, 16
    vsetvli zero, t0, e64, m2, ta, ma
    vsse64.v v4, (s2), a7
compare:
    mv t2, s2
    mv t3, s3
    addi t1, s2, N
1:  ld t4, 0(t2)
    ld t5, 0(t3)
    bne t4, t5, fail
    addi t2, t2, 8
    addi t3, t3, 8
    blt t2, t1, 1b
    ret

    .balign 16
sews:
    vsetvli zero, s6, e8, m2, tu, mu
    jr t5
    vsetvli zero, s6, e16, m2, tu, mu
    jr t5
    vsetvli zero, s6, e32, m2, tu, mu
    jr t5
    vsetvli zero, s6, e64, m2, tu, mu
    jr t5
.macro OP insn:vararg
    .balign 16
    \insn
    jr t5
.endm
    .balign 16
ops:
    OP vle8.v v4, (a0)
    OP vle8.v v4, (a0), v0.t
    OP vle16.v v4, (a0)
    OP vle16.v v4, (a0), v0.t
    OP vle32.v v4, (a0)
    OP vle32.v v4, (a0), v0.t
    OP vle64.v v4, (a0)
    OP vle64.v v4, (a0), v0.t
    OP vse8.v v4, (a0)
    OP vse8.v v4, (a0), v0.t
    OP vse16.v v4, (a0)
    OP vse16.v v4, (a0), v0.t
    OP vse32.v v4, (a0)
    OP vse32.v v4, (a0), v0.t
    OP vse64.v v4, (a0)
    OP vse64.v v4, (a0), v0.t

// PMP: entry 0 (NA4) denies buf + 12..15, entry 1 allows the rest.
pmp_cases:
    la t1, pbuf + 12
    srli t1, t1, 2
    csrw pmpaddr0, t1
    li t1, -1
    csrw pmpaddr1, t1
    li t1, (0x1f << 8) | 0x10
    csrw pmpcfg0, t1
    la s1, src
    la s2, pbuf
    li s11, 1 << 17                // MPRV with MPP = U
    li t0, 32
    vsetvli zero, t0, e8, m1, tu, mu
    vmv.v.i v8, 7
    vmv.v.i v9, 5

    li s0, 3
    li a6, 0
    csrs mstatus, s11
    vle8.v v8, (s2)
    csrc mstatus, s11
    li t1, 5
    call check_fault
    la s3, res
    vsetvli zero, t0, e8, m1, tu, mu
    li t1, 1
    vsse8.v v8, (s3), t1
    li t4, 0                       // pbuf holds 0xee
    li t5, 0xee
    li t6, 7
    call check_split

    li s0, 4
    li a6, 0
    csrs mstatus, s11
    vse8.v v9, (s2)
    csrc mstatus, s11
    li t1, 7
    call check_fault
    csrw pmpcfg0, zero
    la s3, pbuf
    li t5, 5
    li t6, 0xee
    call check_split
    li t1, (0x1f << 8) | 0x10
    csrw pmpcfg0, t1

    li s0, 5
    li a6, 0
    csrs mstatus, s11
    vle8ff.v v8, (s2)
    csrc mstatus, s11
    bnez a6, fail
    csrr t1, vl
    li t2, 12
    bne t1, t2, fail
    csrw pmpcfg0, zero

    // Device reads: the counter at DEV counts every read of it.
    li s0, 6
    li t1, DEV
    ld s4, 0(t1)
    li t2, 8
    vsetvli zero, t2, e8, m1, ta, ma
    vle8.v v8, (t1)
    ld s5, 0(t1)
    sub s5, s5, s4
    li t2, DEV_READS
    bne s5, t2, fail

    li t1, EXIT
    sd zero, 0(t1)
1:  j 1b
fail:
    li t1, EXIT
    sd s0, 0(t1)
1:  j 1b

// One trap: cause t1, tval pbuf + 12, vstart 12.
check_fault:
    li t2, 1
    bne a6, t2, fail
    bne a2, t1, fail
    addi t2, s2, 12
    bne a3, t2, fail
    li t2, 12
    bne a4, t2, fail
    ret
// 12 bytes of t5, then 20 of t6, at s3.
check_split:
    li t1, 0
1:  add t2, s3, t1
    lbu t2, 0(t2)
    mv t3, t5
    li a5, 12
    blt t1, a5, 2f
    mv t3, t6
2:  bne t2, t3, fail
    addi t1, t1, 1
    li a5, 32
    blt t1, a5, 1b
    ret

    .balign 4
trap:                              // skip the instruction, record it
    addi a6, a6, 1
    csrr a2, mcause
    csrr a3, mtval
    csrr a4, vstart
    csrw vstart, zero
    csrr a5, mepc
    addi a5, a5, 4
    csrw mepc, a5
    mret

    .data
    .balign 64
src:   .zero 2 * N
    .balign 64
res:   .zero N
    .balign 64
exp:   .zero N
    .balign 64
pbuf:  .fill 64, 1, 0xee
masks: .dword 0, 0
       .dword 0x6db7f3c5a91e8f37, 0
       .dword 0x8000010002100420, 0
next_vl:
    .byte 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 13
    .byte 0, 0, 17, 0, 0, 0, 24, 0, 0, 0, 0, 0, 0, 40
    .zero 16
