// Slopcore in-house core: testbench of the one-cycle B/Zicond
// unit (slop_bext) against the golden model in bext_golden.h.
// Operations of slop_crypto_pipe (crypto_pipe_tb.cpp) and
// unassigned ones must return 0 here.

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>

#include "verilated.h"
#include "verilated_cov.h"
#include "Vslop_bext.h"
#include "bext_golden.h"

static Vslop_bext* dut;
static long checks = 0, fails = 0;

static uint64_t run(uint8_t op, uint64_t a, uint64_t b) {
  dut->op_i = op; dut->a_i = a; dut->b_i = b;
  dut->eval();
  return dut->result_o;
}

static void cmp(int op, uint64_t a, uint64_t b) {
  checks++;
  uint64_t got = run(op, a, b);
  uint64_t want = gold::in_pipe(op) ? 0 : gold::eval(op, a, b);
  if (got != want) {
    if (fails < 15)
      std::printf("FAIL op=%d a=%016llx b=%016llx got=%016llx want=%016llx\n",
                  op, (unsigned long long)a, (unsigned long long)b,
                  (unsigned long long)got, (unsigned long long)want);
    fails++;
  }
}

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  const char* cov_path = std::getenv("COV_FILE");
  dut = new Vslop_bext{&context};

  std::mt19937_64 rng(0xB17B00B5ULL);
  const uint64_t edges[] = {0, 1, ~0ULL, 0x8000000000000000ULL,
    0x00FF00FF00FF00FFULL, 0x0123456789ABCDEFULL,
    0x00000000FFFFFFFFULL, 0xFFFFFFFF00000000ULL, 3, 63, 64};
  for (int op = 0; op <= 63; op++) {
    for (uint64_t x : edges)
      for (uint64_t y : edges) cmp(op, x, y);
    for (int i = 0; i < 800; i++) cmp(op, rng(), rng());
    // shift-amount sweeps for rotate/bit ops
    if (op == 23 || op == 24 || op == 25 || op == 26 ||
        (op >= 32 && op <= 35) || op == 7)
      for (int sh = 0; sh < 70; sh++) cmp(op, rng(), sh);
  }

  cmp(0, 1, 2);  // back to a low op (op_i[5] 1->0 toggle)

  dut->final();
  // Write coverage while the model (which owns the counters) is
  // still alive; writing after `delete dut` read freed memory and
  // produced garbage line counts.
  if (cov_path != nullptr) context.coveragep()->write(cov_path);
  delete dut;
  if (fails) { std::printf("BEXT TB FAIL (%ld/%ld)\n", fails, checks);
    return 1; }
  std::printf("BEXT TB PASS (%ld checks)\n", checks);
  return 0;
}
