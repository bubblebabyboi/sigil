// Unit test for slop_regfile (four read ports, two write ports): every
// register written through both ports and read back on every port, both
// ports writing in one cycle, x0 hardwired, and synchronous-write
// semantics (a read in the write cycle returns the old value; the
// bypass is in the core). Built with LVT = 0 and LVT = 1 (sim/Makefile).
#include "Vslop_regfile.h"
#include "verilated.h"
#include "verilated_cov.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <random>

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  const std::unique_ptr<Vslop_regfile> dut{new Vslop_regfile{&context}};
  const char* cov_path = std::getenv("COV_FILE");
  std::mt19937_64 rng(0x5eed5eedULL);
  uint64_t checks = 0;
  uint64_t model[32] = {0};

  auto set_write = [&](int port, bool en, int reg, uint64_t value) {
    dut->we_i = (dut->we_i & ~(1 << port)) | (int(en) << port);
    dut->waddr_i = (dut->waddr_i & ~(0x1f << (5 * port))) | (reg << (5 * port));
    dut->wdata_i[2 * port] = uint32_t(value);
    dut->wdata_i[2 * port + 1] = uint32_t(value >> 32);
  };
  // Reads four registers and compares them with the model.
  auto check = [&](int a, int b, int c, int d) -> bool {
    const int reg[4] = {a, b, c, d};
    dut->raddr_i = uint32_t(a | (b << 5) | (c << 10) | (d << 15));
    dut->eval();
    for (int p = 0; p < 4; ++p) {
      const uint64_t got = dut->rdata_o[2 * p] | (uint64_t(dut->rdata_o[2 * p + 1]) << 32);
      const uint64_t want = reg[p] == 0 ? 0 : model[reg[p]];
      ++checks;
      if (got != want) {
        std::printf("FAIL port %d x%d got 0x%016llx want 0x%016llx\n", p, reg[p],
                    (unsigned long long)got, (unsigned long long)want);
        return false;
      }
    }
    return true;
  };
  auto tick = [&]() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
    dut->clk_i = 0; dut->eval();
  };

  dut->we_i = 0;
  dut->waddr_i = 0;
  const uint64_t patterns[] = {0, ~0ull, 0xaaaaaaaaaaaaaaaaULL,
                               0x5555555555555555ULL, 0x8000000000000000ULL, 1};
  for (int port = 0; port < 2; ++port) {
    for (uint64_t p : patterns) {
      for (int r = 0; r < 32; ++r) {
        set_write(port, true, r, p ^ uint64_t(r));
        tick();
        set_write(port, false, 0, 0);
        if (r != 0) model[r] = p ^ uint64_t(r);
      }
      for (int r = 0; r < 32; ++r)
        if (!check(r, (r + 7) % 32, (r + 13) % 32, 31 - r)) return 1;
    }
  }
  for (int i = 0; i < 20000; ++i) {
    const bool en0 = rng() % 4 != 0, en1 = rng() % 4 != 0;
    const int r0 = int(rng() % 32);
    int r1 = int(rng() % 32);
    if (en0 && en1 && r0 == r1) r1 = (r1 + 1) % 32;
    const uint64_t v0 = rng(), v1 = rng();
    set_write(0, en0, r0, v0);
    set_write(1, en1, r1, v1);
    // The written registers still read as before.
    if (!check(r0, r1, r1, r0)) return 1;
    tick();
    if (en0 && r0 != 0) model[r0] = v0;
    if (en1 && r1 != 0) model[r1] = v1;
    set_write(0, false, 0, 0);
    set_write(1, false, 0, 0);
    if (!check(r0, r1, int(rng() % 32), int(rng() % 32))) return 1;
  }

  dut->final();
  if (cov_path != nullptr) context.coveragep()->write(cov_path);
  std::printf("REGFILE TB PASS (%llu checks)\n", static_cast<unsigned long long>(checks));
  return 0;
}
