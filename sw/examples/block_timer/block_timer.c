/* block_timer: measure how long a block of C code takes, to the cycle.
 *
 * Shows the three ways to use slop_time.h and checks the timer itself:
 *   - an empty block takes exactly 0 cycles, every time
 *   - a chain of n dependent additions takes exactly n cycles
 *   - nested timers agree
 *   - a block hit by an interrupt says so
 *   - neither writing mtime nor stopping mcycle disturbs the timer, and
 *     the time CSR follows mtime
 * Returning 0 from main prints "SLOP TEST PASS block_timer". */
#include "slop.h"
#include "slop_time.h"

#define ADD10(r)                                                       \
  "addi " r "," r ",1\n addi " r "," r ",1\n addi " r "," r ",1\n"     \
  "addi " r "," r ",1\n addi " r "," r ",1\n addi " r "," r ",1\n"     \
  "addi " r "," r ",1\n addi " r "," r ",1\n addi " r "," r ",1\n"     \
  "addi " r "," r ",1\n"

/* Cycles of n dependent additions; the first runs warm the caches. */
#define CHAIN(n, code)                                                 \
  __attribute__((noinline)) static uint64_t chain##n(void) {           \
    uint64_t best = 0;                                                 \
    for (int i = 0; i < 4; i++) {                                      \
      uint64_t x = 0;                                                  \
      SLOP_KEEP(x);                                                    \
      slop_timer_t t = slop_timer_start();                             \
      __asm__ volatile(".option push\n .option norvc\n" code           \
                       ".option pop\n" : "+r"(x));                     \
      best = slop_timer_stop(t).cycles;                                \
      SLOP_CHECK(x == n);                                              \
    }                                                                  \
    return best;                                                       \
  }
CHAIN(1, "addi %0,%0,1\n")
CHAIN(10, ADD10("%0"))
CHAIN(100, ".rept 10\n" ADD10("%0") ".endr\n")
CHAIN(1000, ".rept 100\n" ADD10("%0") ".endr\n")

static volatile int g_irqs;
static void on_timer(uint64_t cause) {
  (void)cause;
  slop_timer_off();
  g_irqs++;
}

static uint32_t g_buf[256];
__attribute__((noinline)) static uint32_t sum(const uint32_t *p, int n) {
  uint32_t s = 0;
  for (int i = 0; i < n; i++) s += p[i];
  return s;
}

int main(void) {
  /* The easy way: name a block, get a line. */
  uint32_t s = 0;
  SLOP_TIME_BLOCK("sum of 256 words, cold cache") { s = sum(g_buf, 256); }
  SLOP_KEEP(s);
  SLOP_TIME_REPEAT("sum of 256 words, warm cache", 9) {
    s = sum(g_buf, 256);
    SLOP_KEEP(s);
  }

  /* Exactness. */
  for (int i = 0; i < 20; i++) {
    slop_timer_t t = slop_timer_start();
    slop_time_t r = slop_timer_stop(t);
    SLOP_CHECK(r.cycles == 0 && r.ns == 0 && r.interrupts == 0 && r.traps == 0);
  }
  const uint64_t c1 = chain1(), c10 = chain10(), c100 = chain100(), c1000 = chain1000();
  slop_printf("1, 10, 100, 1000 dependent additions: %lu, %lu, %lu, %lu cycles\n",
              (unsigned long)c1, (unsigned long)c10, (unsigned long)c100,
              (unsigned long)c1000);
  SLOP_CHECK(c1 == 1 && c10 == 10 && c100 == 100 && c1000 == 1000);

  /* Conversion: exact where a 32-bit or floating-point one would not be. */
  slop_time_set_hz(62500000);
  SLOP_CHECK(slop_cycles_to_ns(1) == 16);
  slop_time_set_hz(99999600); /* 4 ppm slow */
  SLOP_CHECK(slop_cycles_to_ns(99999600ULL * 86400 * 365) == 1000000000ULL * 86400 * 365);
  slop_time_set_hz(100000000);
  SLOP_CHECK(slop_cycles_to_ns(~0ULL / 10) == ~0ULL / 10 * 10);

  /* Nested. */
  slop_timer_t outer = slop_timer_start();
  slop_timer_t inner = slop_timer_start();
  slop_delay_cycles(1000);
  slop_time_t ri = slop_timer_stop(inner), ro = slop_timer_stop(outer);
  SLOP_CHECK(ri.cycles >= 1000 && ro.cycles > ri.cycles && ro.cycles < ri.cycles + 500);

  /* An interrupt inside the block is reported. */
  slop_timer_off(); /* pending since reset */
  slop_set_irq_handler(on_timer);
  slop_irq_enable(SLOP_MIE_MTIE);
  slop_irq_global_enable();
  slop_timer_t t = slop_timer_start();
  slop_timer_after(300);
  slop_delay_cycles(2000);
  slop_time_t r = slop_timer_stop(t);
  slop_irq_global_disable();
  slop_time_print("a disturbed block", r);
  SLOP_CHECK(g_irqs == 1 && r.interrupts == 1 && r.traps == 0);

  /* mtime and mcycle may be changed; the timer does not care. */
  t = slop_timer_start();
  SLOP_REG64(SLOP_CLINT_MTIME) = 1ULL << 40;
  const uint64_t csr = slop_rdtime(), mt = slop_mtime();
  slop_csr_write(mcountinhibit, 1);
  slop_csr_write(mcycle, 0);
  for (int i = 0; i < 200; i++) __asm__ volatile("nop");
  slop_csr_write(mcountinhibit, 0);
  r = slop_timer_stop(t);
  SLOP_CHECK(csr >= (1ULL << 40) - 1 && csr <= mt && mt - csr < 200);
  SLOP_CHECK(r.cycles >= 200 && r.cycles < 5000);
  return 0;
}
