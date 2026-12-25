/* timer_irq: CLINT machine-timer and software interrupts.
 *
 * The CLINT's mtime counts core clock cycles; the machine timer
 * interrupt is pending while mtime >= mtimecmp. The handler below
 * re-arms mtimecmp one PERIOD later each time, so the interrupt fires
 * periodically. Checks:
 *   1. masked (mstatus.MIE = 0): mip.MTIP goes pending, no trap taken
 *   2. enabled: exactly N_TICKS interrupts, each taken after its
 *      deadline and within MAX_LATENCY cycles of it, main() sleeping in
 *      wfi between them
 *   3. after slop_timer_off(), no further timer interrupts
 *   4. a CLINT software interrupt (msip) is taken once and cleared */
#include "slop.h"

#define PERIOD 2000      /* cycles between timer interrupts */
#define N_TICKS 10
#define MAX_LATENCY 1000 /* deadline -> handler entry, cycles (sim: ~200;
                            margin for DDR cache misses on F2) */

static volatile uint64_t ticks, soft_irqs, first_latency, worst_latency;
static volatile uint64_t deadline; /* current mtimecmp */
static volatile int late;

static void on_irq(uint64_t irq) {
  if (irq == SLOP_IRQ_M_TIMER) {
    uint64_t now = slop_mtime();
    if (now < deadline) late = -1; /* fired early: must never happen */
    uint64_t lat = now - deadline;
    if (ticks == 0) {
      first_latency = lat; /* the one held back by MIE = 0 */
    } else if (lat > worst_latency) {
      worst_latency = lat;
    }
    ticks++;
    deadline += PERIOD;
    slop_set_mtimecmp(deadline); /* clears the pending interrupt */
  } else if (irq == SLOP_IRQ_M_SOFT) {
    soft_irqs++;
    SLOP_REG32(SLOP_CLINT_MSIP) = 0; /* clear the source */
  }
}

int main(void) {
  slop_set_irq_handler(on_irq);

  /* 1. Masked: let the deadline pass with MIE = 0. */
  slop_irq_enable(SLOP_MIE_MTIE);
  deadline = slop_mtime() + 500;
  slop_set_mtimecmp(deadline);
  while (slop_mtime() < deadline + 100) {
  }
  SLOP_CHECK(slop_csr_read(mip) & SLOP_MIE_MTIE); /* MTIP pending */
  SLOP_CHECK(ticks == 0);

  /* 2. Enable: the pending interrupt is taken at once, then N_TICKS-1
   * more arrive every PERIOD cycles while we sleep. */
  uint64_t t0 = slop_mtime();
  slop_irq_global_enable();
  while (ticks < N_TICKS) slop_wfi();
  slop_timer_off();
  uint64_t elapsed = slop_mtime() - t0;
  slop_printf("%lu timer interrupts in %lu cycles; latency: first %lu "
               "(held by MIE=0), worst of the rest %lu cycles\n",
               (unsigned long)ticks, (unsigned long)elapsed,
               (unsigned long)first_latency, (unsigned long)worst_latency);
  SLOP_CHECK(late == 0);
  SLOP_CHECK(ticks == N_TICKS);
  /* The 1st fires on enable, the other N-1 PERIOD apart. */
  SLOP_CHECK(elapsed >= (N_TICKS - 1) * PERIOD - 200);
  SLOP_CHECK(elapsed <= (N_TICKS - 1) * PERIOD + MAX_LATENCY + 200);
  /* Handler entry within MAX_LATENCY of each deadline, except the
   * first, which waited for MIE on purpose. */
  SLOP_CHECK(first_latency >= 100);
  SLOP_CHECK(worst_latency <= MAX_LATENCY);

  /* 3. Timer off: nothing more for a while. */
  slop_delay_cycles(5 * PERIOD);
  SLOP_CHECK(ticks == N_TICKS);

  /* 4. Software interrupt via the CLINT msip register. */
  slop_irq_enable(SLOP_MIE_MSIE);
  SLOP_REG32(SLOP_CLINT_MSIP) = 1;
  for (int i = 0; i < 100 && soft_irqs == 0; i++) {
  }
  SLOP_CHECK(soft_irqs == 1);
  SLOP_CHECK((slop_csr_read(mip) & SLOP_MIE_MSIE) == 0);
  slop_irq_global_disable();
  return 0;
}
