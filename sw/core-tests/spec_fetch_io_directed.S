// Wrong-path instruction fetches never reach an I/O device (#57).
// core_tb fails a run when any fetch enters its test device. The code
// under test runs in S-mode at VA 0x2FF000 (Sv39); the next page, VA
// 0x300000, maps the device with execute permission, so only the core's
// own rule (slop_icache req_spec_i) can stop the fetch. Each case sends
// the wrong path to the device while a division keeps the instruction
// that decides the path waiting, eight times:
//  1: a never-taken branch to the device whose counter an aliasing
//     branch (same pc[6:1]) has trained to "taken".
//  2: a jump to the device behind a taken branch guessed not taken.
//  3: a jump to the device behind an ecall.
//  4: a return with a changed ra: the return stack still names the
//     device page (the call was the last instruction of the code page).
//  5: a taken branch guessed not taken as the last instruction of the
//     code page: the wrong path falls through into the device.
//  6: the same with an indirect jump (never predicted).
//  7: the same with a load that page-faults in MEM.
// The device is then read as data: the count must be 0 (no reads).
    .option norvc
    .text
    .globl _start
.equ EXIT,   0x10000000
.equ DEV,    0x20000000
.equ PGROOT, 0x100000
.equ PGL1,   0x101000
.equ PGL0,   0x102000
.equ VA_C,   0x2FF000
.equ VA_D,   0x300000
.equ VA_NONE,0x301000

.macro SLOW                      // x5 = 0, late
    div t0, x0, s1
.endm
// Map VA_C to \page, then run it: enters at \page + \entry with s2 = 8
// rounds; the page code jumps to s3 when it is done.
.macro RUNPAGE page, entry, n
    li s10, \n
    la t1, \page
    srli t1, t1, 2
    ori t1, t1, 0xCF
    li t2, PGL0 + 255 * 8
    sd t1, 0(t2)
    sfence.vma
    fence.i
    li s2, 8
    la s3, 9f
    la t1, \entry
    la t2, \page
    sub t1, t1, t2
    li t2, VA_C
    add t1, t1, t2
    jr t1
    .balign 4
9:
.endm

_start:
    la t1, unexpected
    csrw mtvec, t1
    la t1, handler
    csrw stvec, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    li t1, PGROOT
    li t2, PGROOT + 0x3000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    blt t1, t2, 1b
    li t2, PGROOT
    li t1, (PGL1 >> 2) | 1
    sd t1, 0(t2)
    li t2, PGL1
    li t1, 0xEF                  // VA 0..2M identity RWX G A D
    sd t1, 0(t2)
    li t1, (PGL0 >> 2) | 1
    sd t1, 8(t2)                 // VA 2M..4M via PGL0
    li t1, (EXIT >> 2) | 0xE7
    li t3, PGL1 + 128 * 8
    sd t1, 0(t3)
    li t2, PGL0 + 256 * 8        // VA_D -> DEV, RWX A D
    li t1, (DEV >> 2) | 0xCF
    sd t1, 0(t2)
    li t1, (1 << 9) | (1 << 13)
    csrw medeleg, t1
    li t1, (8 << 60) | (PGROOT >> 12)
    csrw satp, t1
    sfence.vma
    la t1, s_main
    csrw mepc, t1
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 11)
    csrs mstatus, t1
    mret

s_main:
    li s1, 3
    RUNPAGE pg1, pg1, 1
    RUNPAGE pg2, pg2, 2
    RUNPAGE pg3, pg3, 3
    RUNPAGE pg4, pg4e, 4
    RUNPAGE pg5, pg5e, 5
    RUNPAGE pg6, pg6e, 6
    RUNPAGE pg7, pg7e, 7
    li t1, VA_D
    ld a0, 0(t1)                 // device reads before this one
    beqz a0, 1f
    li a0, 98
1:  li t1, EXIT
    sd a0, 0(t1)
2:  j 2b

// ecall (case 3) and load page fault (case 7) resume at s4; anything
// else ends the test with the case number.
    .balign 4
handler:
    csrr t1, scause
    li t2, 9
    beq t1, t2, 1f
    li t2, 13
    beq t1, t2, 1f
unexpected:
    li t1, EXIT
    sd s10, 0(t1)
2:  j 2b
1:  csrw sepc, s4
    sret

    .balign 4096
pg1:
1:  li t1, 3                     // train the counter to "taken"
2:  addi t1, t1, -1
    .balign 128
    bgez t1, 2b                  // pc[6:1] = 0
    SLOW
    .balign 128
    bnez t0, pg1 + 4096          // pc[6:1] = 0, never taken
    addi s2, s2, -1
    bnez s2, 1b
    jr s3

    .balign 4096
pg2:
1:  li t1, 3                     // train the counter to "not taken"
2:  addi t1, t1, -1
    .balign 128
    bltz t1, 3f                  // pc[6:1] = 0
    j 2b
3:  SLOW
    .balign 128
    beqz t0, 4f                  // pc[6:1] = 0, always taken
    j pg2 + 4096
4:  addi s2, s2, -1
    bnez s2, 1b
    jr s3

    .balign 4096
pg3:
    lla s4, 2f
1:  SLOW
    ecall
    j pg3 + 4096
2:  addi s2, s2, -1
    bnez s2, 1b
    jr s3

    .balign 4096
pg4:
f4: lla ra, 1f
    SLOW
    add ra, ra, t0
    ret                          // the return stack says pg4 + 4096
1:  addi s2, s2, -1
    bnez s2, pg4e
    jr s3
    .org pg4 + 4096 - 4
pg4e:
    jal ra, f4

    .balign 4096
pg5:
    addi s2, s2, -1
    bnez s2, pg5e
    jr s3
    .org pg5 + 4096 - 128 - 16
pg5e:
    li t1, 3
3:  addi t1, t1, -1
    nop
    .org pg5 + 4096 - 128 - 4
    bltz x0, pg5                 // pc[6:1] = 62, never taken
    bgtz t1, 3b
    j 5f
    .org pg5 + 4096 - 8
5:  SLOW
    beqz t0, pg5                 // pc[6:1] = 62, always taken

    .balign 4096
pg6:
    addi s2, s2, -1
    bnez s2, pg6e
    jr s3
    .org pg6 + 4096 - 20
pg6e:
    lla t1, pg6
    SLOW
    add t1, t1, t0
    jr t1

    .balign 4096
pg7:
    addi s2, s2, -1
    bnez s2, pg7e
    jr s3
    .org pg7 + 4096 - 20
pg7e:
    lla s4, pg7
    li t2, VA_NONE
    SLOW
    ld t0, 0(t2)
