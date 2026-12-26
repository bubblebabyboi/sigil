/* Slopcore bare-metal SDK: the one header a program includes.
 *
 * Programs run in M-mode, alone on the hart, linked at 0x8000_0000
 * (sw/sdk/link.ld). The startup code (sw/sdk/lib/crt0.S) sets up the
 * stack and gp, clears .bss, turns on the FPU and vector unit
 * (mstatus.FS/VS), installs a trap vector, calls main() and passes its
 * return value to slop_exit(). Guide: docs/PROGRAMMING.md.
 *
 * Contents:
 *   memory map (docs/SPEC.md section 4) and MMIO helpers
 *   UART console: slop_putc / slop_puts / slop_printf (printf-lite)
 *   pass/fail convention: SLOP TEST PASS <name> / SLOP TEST FAIL <name>
 *   CSR, performance counter, CLINT timer and interrupt helpers
 */
#ifndef SLOP_H
#define SLOP_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------------------ */
/* Memory map (slop_soc_top, sw/linux/slop.dts)                      */
/* ------------------------------------------------------------------ */
#define SLOP_BOOTROM_BASE 0x00001000UL /* 4 KiB; jumps to 0x8000_0000 */
#define SLOP_CLINT_BASE   0x02000000UL
#define SLOP_PLIC_BASE    0x0C000000UL
#define SLOP_UART_BASE    0x10000000UL /* 16550, byte registers */
#define SLOP_RAM_BASE     0x80000000UL
#define SLOP_RAM_SIZE     0x08000000UL /* 128 MiB (sim and F2) */

/* CLINT registers (one mtime tick per core clock cycle). */
#define SLOP_CLINT_MSIP     (SLOP_CLINT_BASE + 0x0000)
#define SLOP_CLINT_MTIMECMP (SLOP_CLINT_BASE + 0x4000)
#define SLOP_CLINT_MTIME    (SLOP_CLINT_BASE + 0xBFF8)

/* 16550 UART registers (byte offsets). */
#define SLOP_UART_THR 0 /* write: transmit byte   */
#define SLOP_UART_RBR 0 /* read: received byte    */
#define SLOP_UART_IER 1
#define SLOP_UART_LSR 5
#define SLOP_UART_LSR_DR   0x01 /* receive data ready */
#define SLOP_UART_LSR_THRE 0x20 /* transmitter can take a byte */

/* MMIO accessors. Devices are uncached (only RAM is cacheable). */
#define SLOP_REG8(a)  (*(volatile uint8_t *)(uintptr_t)(a))
#define SLOP_REG32(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define SLOP_REG64(a) (*(volatile uint64_t *)(uintptr_t)(a))

/* ------------------------------------------------------------------ */
/* Console (UART)                                                      */
/* ------------------------------------------------------------------ */
void slop_putc(char c); /* '\n' is sent as "\r\n" */
void slop_puts(const char *s); /* no newline appended */
/* Returns the next received byte, or -1 if none is waiting. */
int slop_getc(void);
/* printf-lite: %c %s %d %i %u %x %X %p %%, length modifiers l / ll / z,
 * flags '0' and '-', field width (e.g. %08x, %-10s, %16llx). No
 * floating point: print doubles with slop_print_fixed(). Returns the
 * number of characters written. */
int slop_printf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
/* Prints x with `decimals` digits after the point (|x| < 2^63). */
void slop_print_fixed(double x, int decimals);
/* Prints n bytes as lowercase hex (no separators). */
void slop_print_hex(const void *buf, size_t n);

/* ------------------------------------------------------------------ */
/* Pass/fail convention                                                */
/* ------------------------------------------------------------------ */
/* The test name defaults to the program name (PROG in the Makefile).
 * slop_pass() prints "SLOP TEST PASS <name>" and halts;
 * slop_fail() prints "SLOP TEST FAIL <name>: <why>" and halts.
 * Returning from main() calls slop_exit(ret): 0 = pass, else fail.
 * soc_rtl_tb / fpga_top_tb (--exit-string / --fail-string) and the F2
 * host runtime (slop_host --exit / --fail) end the run on these. */
void slop_set_test_name(const char *name);
const char *slop_test_name(void);
__attribute__((noreturn)) void slop_pass(void);
__attribute__((noreturn)) void slop_fail(const char *why);
__attribute__((noreturn)) void slop_exit(int code);
/* Halt the hart: interrupts off, wfi forever. */
__attribute__((noreturn)) void slop_halt(void);

/* Fails the test with file:line and the expression text if !cond. */
#define SLOP_CHECK(cond)                                         \
  do {                                                            \
    if (!(cond)) slop_check_failed(#cond, __FILE__, __LINE__);   \
  } while (0)
__attribute__((noreturn)) void slop_check_failed(const char *expr,
                                                  const char *file, int line);

/* ------------------------------------------------------------------ */
/* CSRs, counters                                                      */
/* ------------------------------------------------------------------ */
#define SLOP_STR_(x) #x
#define SLOP_STR(x) SLOP_STR_(x)
#define slop_csr_read(csr)                                   \
  ({                                                          \
    uint64_t v_;                                              \
    __asm__ volatile("csrr %0, " SLOP_STR(csr) : "=r"(v_)); \
    v_;                                                       \
  })
#define slop_csr_write(csr, val) \
  __asm__ volatile("csrw " SLOP_STR(csr) ", %0" ::"rK"((uint64_t)(val)) : "memory")
#define slop_csr_set(csr, bits) \
  __asm__ volatile("csrs " SLOP_STR(csr) ", %0" ::"rK"((uint64_t)(bits)) : "memory")
#define slop_csr_clear(csr, bits) \
  __asm__ volatile("csrc " SLOP_STR(csr) ", %0" ::"rK"((uint64_t)(bits)) : "memory")

/* The counter reads and the perf-region markers below are always
 * inlined, also under -fno-inline (Dhrystone's ground rules), so a
 * measured region has no call overhead at its edges. */
#define SLOP_ALWAYS_INLINE static inline __attribute__((always_inline))

/* Core clock cycles / retired instructions since reset (64-bit). */
SLOP_ALWAYS_INLINE uint64_t slop_rdcycle(void) {
  uint64_t v;
  __asm__ volatile("rdcycle %0" : "=r"(v));
  return v;
}
SLOP_ALWAYS_INLINE uint64_t slop_rdinstret(void) {
  uint64_t v;
  __asm__ volatile("rdinstret %0" : "=r"(v));
  return v;
}
/* time CSR = CLINT mtime (one tick per core clock). */
static inline uint64_t slop_rdtime(void) {
  uint64_t v;
  __asm__ volatile("rdtime %0" : "=r"(v));
  return v;
}

/* Cycle + instret snapshot for measuring a code region. */
typedef struct {
  uint64_t cycles, instret;
} slop_perf_t;
SLOP_ALWAYS_INLINE slop_perf_t slop_perf_now(void) {
  slop_perf_t p;
  p.cycles = slop_rdcycle();
  p.instret = slop_rdinstret();
  return p;
}
SLOP_ALWAYS_INLINE slop_perf_t slop_perf_since(slop_perf_t start) {
  slop_perf_t p = slop_perf_now();
  p.cycles -= start.cycles;
  p.instret -= start.instret;
  return p;
}

/* Measured region for the performance harness (make -C sim perf,
 * docs/PERFORMANCE.md):
 *   slop_perf_begin();  work();  slop_perf_t t = slop_perf_end();
 * slop_perf_begin() writes the begin marker, then snapshots
 * mcycle/minstret; slop_perf_end() snapshots them, writes the end
 * marker, prints "SLOP PERF region=<id> cycles=<n> instret=<n>" and
 * returns the delta. A marker is one write to mhpmevent31, which this
 * core ignores (no architectural effect, no pipeline flush). In
 * simulation the event counters in slop_cpu count every cycle between
 * the two markers and write a SLOP_PERF record; on hardware only the
 * mcycle/minstret numbers exist. One region is open at a time; the
 * _id forms tag it (0..255) when a program measures several. */
#define SLOP_PERF_MARK_CSR mhpmevent31
#define SLOP_PERF_MAGIC 0x50450000UL /* marker[63:16] = "PE" */
extern slop_perf_t slop_perf_start_;
SLOP_ALWAYS_INLINE void slop_perf_mark_(uint64_t v) {
  __asm__ volatile("csrw " SLOP_STR(SLOP_PERF_MARK_CSR) ", %0" ::"r"(v)
                   : "memory");
}
SLOP_ALWAYS_INLINE void slop_perf_begin_id(unsigned id) {
  slop_perf_mark_(SLOP_PERF_MAGIC | ((uint64_t)(id & 0xffu) << 8) | 1u);
  slop_perf_start_ = slop_perf_now();
}
slop_perf_t slop_perf_report_(unsigned id, slop_perf_t t);
SLOP_ALWAYS_INLINE slop_perf_t slop_perf_end_id(unsigned id) {
  slop_perf_t t = slop_perf_since(slop_perf_start_);
  slop_perf_mark_(SLOP_PERF_MAGIC | ((uint64_t)(id & 0xffu) << 8) | 2u);
  return slop_perf_report_(id, t);
}
SLOP_ALWAYS_INLINE void slop_perf_begin(void) { slop_perf_begin_id(0); }
SLOP_ALWAYS_INLINE slop_perf_t slop_perf_end(void) { return slop_perf_end_id(0); }

static inline void slop_fence(void) { __asm__ volatile("fence" ::: "memory"); }
/* Required after writing instructions to memory (D$ write-back +
 * I$ invalidate), before executing them. */
static inline void slop_fence_i(void) { __asm__ volatile("fence.i" ::: "memory"); }
static inline void slop_wfi(void) { __asm__ volatile("wfi"); }

/* Busy-wait (in core clock cycles). */
void slop_delay_cycles(uint64_t n);

/* ------------------------------------------------------------------ */
/* CLINT timer and interrupts                                          */
/* ------------------------------------------------------------------ */
#define SLOP_MSTATUS_MIE (1UL << 3)
#define SLOP_MIE_MSIE (1UL << 3)
#define SLOP_MIE_MTIE (1UL << 7)
#define SLOP_MIE_MEIE (1UL << 11)
#define SLOP_MCAUSE_IRQ (1UL << 63)
#define SLOP_IRQ_M_SOFT 3
#define SLOP_IRQ_M_TIMER 7
#define SLOP_IRQ_M_EXT 11

static inline uint64_t slop_mtime(void) { return SLOP_REG64(SLOP_CLINT_MTIME); }
static inline void slop_set_mtimecmp(uint64_t t) { SLOP_REG64(SLOP_CLINT_MTIMECMP) = t; }
static inline uint64_t slop_get_mtimecmp(void) { return SLOP_REG64(SLOP_CLINT_MTIMECMP); }
/* mtimecmp = mtime + ticks. */
static inline void slop_timer_after(uint64_t ticks) { slop_set_mtimecmp(slop_mtime() + ticks); }
/* mtimecmp = all ones: the timer interrupt is never pending. */
static inline void slop_timer_off(void) { slop_set_mtimecmp(~0ULL); }

static inline void slop_irq_global_enable(void) { slop_csr_set(mstatus, SLOP_MSTATUS_MIE); }
static inline void slop_irq_global_disable(void) { slop_csr_clear(mstatus, SLOP_MSTATUS_MIE); }
static inline void slop_irq_enable(uint64_t mie_bits) { slop_csr_set(mie, mie_bits); }
static inline void slop_irq_disable(uint64_t mie_bits) { slop_csr_clear(mie, mie_bits); }

/* Interrupt handler: called from the trap vector with the interrupt
 * number (mcause without bit 63). It must clear the source (e.g. move
 * mtimecmp) before returning, or the interrupt is taken again. The
 * trap vector saves the integer and caller-saved FP registers; handlers
 * must not use vector instructions (vector state is not saved). */
typedef void (*slop_irq_handler_t)(uint64_t irq);
void slop_set_irq_handler(slop_irq_handler_t fn);

/* Synchronous exceptions (illegal instruction, misaligned or faulting
 * access, ecall, ...) print "SLOP TRAP mcause=.. mepc=.. mtval=.."
 * and fail the test. A program can take them instead: the handler
 * gets mcause/mepc/mtval and returns the PC to resume at, or 0 to
 * fall back to the default (fail). */
typedef uint64_t (*slop_exc_handler_t)(uint64_t mcause, uint64_t mepc,
                                         uint64_t mtval);
void slop_set_exc_handler(slop_exc_handler_t fn);
/* PC of the instruction after the one at `pc` (2 or 4 bytes: the
 * program is built with C, so an instruction may be compressed). Use it
 * to return past a faulting instruction from an exception handler. */
static inline uint64_t slop_next_pc(uint64_t pc) {
  return pc + (((*(volatile uint16_t *)(uintptr_t)pc) & 3) == 3 ? 4 : 2);
}

/* ------------------------------------------------------------------ */
/* Bump allocator over the RAM after the stack (no free).               */
/* ------------------------------------------------------------------ */
void *slop_alloc(size_t n, size_t align); /* NULL when out of RAM */

/* libc subset provided by the SDK (the compiler may call these). */
void *memset(void *dst, int c, size_t n);
void *memcpy(void *dst, const void *src, size_t n);
void *memmove(void *dst, const void *src, size_t n);
int memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);
int strcmp(const char *a, const char *b);

#ifdef __cplusplus
}
#endif
#endif /* SLOP_H */
