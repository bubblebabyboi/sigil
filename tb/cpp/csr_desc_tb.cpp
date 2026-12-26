// Checks slop_csr against the CSR description (regs/slop_csrs.rdl, as the
// table csr_desc.h). The rules for access and shared storage below are
// written from the specification, not from the RTL.
//   1 reset     every register reads its reset value
//   2 access    all 4096 numbers, read and write, in M, S, U and the two
//               guest modes, under random FS, VS, TVM, VTVM and counteren
//               settings: allowed, illegal or virtual instruction
//   3 writes    which bits stick, what an illegal field value does, and
//               that nothing else changes
//   4 views     registers that share storage agree in both directions,
//               under random delegation
//   5 guests    in VS-mode an S-mode number reaches the guest's register
#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <memory>
#include <random>
#include <string>

#include "Vslop_csr.h"
#include "csr_desc.h"
#include "verilated.h"
#if VM_COVERAGE
#include "verilated_cov.h"
#endif

namespace {
VerilatedContext g_ctx;
std::unique_ptr<Vslop_csr> d;
std::mt19937_64 g_rng(1);
uint64_t g_checks = 0;
int g_errors = 0;
std::map<std::string, int> g_seen;  // register: differences in this section

enum { kOk, kIllegal, kVirtual };
const char* const kResult[] = {"allowed", "illegal instruction", "virtual instruction"};
enum Mode { kM, kS, kU, kVS, kVU, kNumModes };
const char* const kMode[] = {"M", "S", "U", "VS", "VU"};
constexpr int kMstatus = 0x300, kMideleg = 0x303, kMcountinhibit = 0x320, kHideleg = 0x603;

// Prints the first two differences of each register in each section.
#define ERR(reg, ...)                              \
  do {                                             \
    g_errors++;                                    \
    if (++g_seen[reg] <= 2) {                      \
      std::printf("  ");                           \
      std::printf(__VA_ARGS__);                    \
      std::printf("\n");                           \
    }                                              \
  } while (0)

void Tick() {
  d->clk_i = 1;
  d->eval();
  d->clk_i = 0;
  d->eval();
}
void Reset() {
  d->rst_ni = 0;
  d->eval();
  d->rst_ni = 1;
  d->eval();
}
uint64_t Rd(int addr) {
  d->addr_i = addr;
  d->eval();
  return d->rdata_o;
}
void Wr(int addr, uint64_t v) {
  d->addr_i = addr;
  d->wdata_i = v;
  d->wr_en_i = d->wr_intent_i = 1;
  Tick();
  d->wr_en_i = d->wr_intent_i = 0;
  d->eval();
}
int Access(int addr, bool write) {
  d->addr_i = addr;
  d->wr_en_i = d->wr_intent_i = write;
  d->eval();
  const int r = !d->illegal_o ? kOk : d->virt_inst_o ? kVirtual : kIllegal;
  d->wr_en_i = d->wr_intent_i = 0;
  return r;
}
// From M-mode, by mret. Changes mstatus.MPP, MPV, MIE, MPIE, MPRV only.
void Enter(Mode m) {
  if (m == kM) return;
  uint64_t s = Rd(kMstatus) & ~((3ull << 11) | (1ull << 39));
  if (m == kS || m == kVS) s |= 1ull << 11;
  if (m == kVS || m == kVU) s |= 1ull << 39;
  Wr(kMstatus, s);
  d->sys_op_i = 1;
  d->ret_en_i = 1;
  Tick();
  d->ret_en_i = 0;
  d->sys_op_i = 0;
  d->eval();
}
void TrapToM() {  // machine external interrupt: never delegated
  d->trap_take_i = 1;
  d->trap_cause_i = (1ull << 63) | 11;
  Tick();
  d->trap_take_i = 0;
  d->eval();
}

const CsrReg* Find(int addr) {
  for (const CsrReg& r : kCsrs)
    if (r.addr == addr) return &r;
  return nullptr;
}
uint64_t FieldMask(const CsrField& f) {
  return (f.width == 64 ? ~0ull : (1ull << f.width) - 1) << f.lsb;
}
bool Legal(const CsrField& f, uint64_t w) {
  return f.legal == 0 || ((f.legal >> ((w & FieldMask(f)) >> f.lsb)) & 1);
}
enum Which { kAll, kWritable, kHwOnly };
uint64_t Mask(const CsrReg& r, Which which) {
  uint64_t m = 0;
  for (int i = 0; i < r.num_fields; i++) {
    const CsrField& f = r.fields[i];
    if (which == kAll || (which == kWritable && f.writable) ||
        (which == kHwOnly && f.hw && !f.writable))
      m |= FieldMask(f);
  }
  return m;
}
// A value that every field accepts and that locks nothing.
uint64_t RandomLegal(const CsrReg& r) {
  uint64_t v = g_rng();
  for (int i = 0; i < r.num_fields; i++) {
    const CsrField& f = r.fields[i];
    if (f.locks) v &= ~FieldMask(f);
    if (f.legal == 0) continue;
    uint64_t x;
    do x = g_rng() % (1ull << f.width);
    while (!((f.legal >> x) & 1));
    v = (v & ~FieldMask(f)) | (x << f.lsb);
  }
  return v;
}
// What the register holds after w is written over old.
uint64_t Written(const CsrReg& r, uint64_t old, uint64_t w) {
  uint64_t v = 0;
  for (int i = 0; i < r.num_fields; i++) {
    const CsrField& f = r.fields[i];
    if (!f.writable) {
      v |= old & FieldMask(f);
    } else if (Legal(f, w)) {
      v |= w & FieldMask(f);
    } else if (f.illegal == 'd') {
      return old;
    }
  }
  return v;
}
int Root(int i) {
  while (kCsrs[i].view_of >= 0) i = kCsrs[i].view_of;
  return i;
}

// ---- 1 ----
void CheckReset() {
  Reset();
  for (const CsrReg& r : kCsrs) {
    g_checks++;
    if (Rd(r.addr) != r.reset)
      ERR(r.name, "%s: reset value is 0x%" PRIx64 ", described as 0x%" PRIx64, r.name, Rd(r.addr), r.reset);
  }
}

// ---- 2 ----
struct Setup {
  uint64_t mstatus, vsstatus, hstatus, mcounteren, scounteren, hcounteren;
};
int Expected(int addr, Mode m, bool write, const Setup& s) {
  const CsrReg* r = Find(addr);
  if (r == nullptr) return kIllegal;
  const bool v = m == kVS || m == kVU;
  const int need = (addr >> 8) & 3;                          // 0 U, 1 S, 2 HS, 3 M
  const int have = m == kM ? 3 : m == kS ? 2 : m == kVS ? 1 : 0;
  if (write && (addr >> 10) == 3) return kIllegal;
  if (have < need) return v && need < 3 ? kVirtual : kIllegal;
  const int unit = r->needs == 'F' ? 13 : r->needs == 'V' ? 9 : 0;
  if (unit != 0 && (((s.mstatus >> unit) & 3) == 0 || (v && ((s.vsstatus >> unit) & 3) == 0)))
    return kIllegal;
  if (r->needs == 'T') {
    if (m == kS && ((s.mstatus >> 20) & 1)) return kIllegal;
    if (m == kVS && ((s.hstatus >> 20) & 1)) return kVirtual;
  }
  if (r->counter_bit >= 0 && m != kM) {
    if (!((s.mcounteren >> r->counter_bit) & 1)) return kIllegal;
    if (v && !((s.hcounteren >> r->counter_bit) & 1)) return kVirtual;
    if ((m == kU || m == kVU) && !((s.scounteren >> r->counter_bit) & 1))
      return v ? kVirtual : kIllegal;
  }
  return kOk;
}
void CheckAccess() {
  for (int round = 0; round < 24; round++) {
    for (int mi = 0; mi < kNumModes; mi++) {
      const Mode m = static_cast<Mode>(mi);
      // The first two rounds: everything open, everything closed.
      const auto pick = [&](uint64_t open, uint64_t mask) {
        return round == 0 ? open : round == 1 ? mask & ~open : g_rng() & mask;
      };
      Setup s;
      s.mstatus = pick((1ull << 13) | (1ull << 9), (3ull << 13) | (3ull << 9) | (1ull << 20));
      s.vsstatus = pick((1ull << 13) | (1ull << 9), (3ull << 13) | (3ull << 9));
      if (round == 1) s.mstatus &= 1ull << 20, s.vsstatus = 0;
      s.hstatus = pick(0, 1ull << 20);
      s.mcounteren = pick(0x7FF, 0x7FF);
      s.scounteren = pick(0x7FF, 0x7FF);
      s.hcounteren = pick(0x7FF, 0x7FF);
      Reset();
      Wr(0x200, s.vsstatus);
      Wr(0x600, s.hstatus);
      Wr(0x306, s.mcounteren);
      Wr(0x106, s.scounteren);
      Wr(0x606, s.hcounteren);
      Wr(kMstatus, s.mstatus);
      Enter(m);
      for (int addr = 0; addr < 4096; addr++) {
        for (int write = 0; write < 2; write++) {
          const int got = Access(addr, write != 0), want = Expected(addr, m, write != 0, s);
          g_checks++;
          if (got != want) {
            const CsrReg* r = Find(addr);
            ERR(std::to_string(addr), "%s (0x%03x): %s in %s-mode gives: %s, described: %s", r ? r->name : "no CSR",
                addr, write ? "write" : "read", kMode[m], kResult[got], kResult[want]);
          }
        }
      }
    }
  }
}

// ---- 3 ----
// FP and vector unit on, counters stopped.
void Prepare() {
  Reset();
  Wr(kMstatus, (1ull << 13) | (1ull << 9));
  Wr(kMcountinhibit, 0x7FD);
}
void CheckWrite(int index, uint64_t w, bool others) {
  const CsrReg& r = kCsrs[index];
  Prepare();
  if (r.delegated_by >= 0) Wr(kCsrs[r.delegated_by].addr, ~0ull);
  Wr(r.addr, RandomLegal(r));
  const uint64_t old = Rd(r.addr), skip = Mask(r, kHwOnly);
  uint64_t before[kNumCsrs];
  if (others)
    for (int i = 0; i < kNumCsrs; i++) before[i] = Rd(kCsrs[i].addr);
  Wr(r.addr, w);
  const bool ro = (r.addr >> 10) == 3;
  const uint64_t got = Rd(r.addr), want = ro ? old : Written(r, old, w);
  g_checks++;
  if ((got ^ want) & ~skip)
    ERR(r.name, "%s: 0x%" PRIx64 " written over 0x%" PRIx64 " reads 0x%" PRIx64 ", described: 0x%" PRIx64,
        r.name, w, old, got, want);
  if (!others) return;
  for (int i = 0; i < kNumCsrs; i++) {
    const CsrReg& q = kCsrs[i];
    if (Root(i) == Root(index) || q.delegated_by == index || q.counts) continue;
    g_checks++;
    if (Rd(q.addr) != before[i]) ERR(r.name, "%s: writing it also changes %s", r.name, q.name);
  }
}
void CheckWrites() {
  for (int i = 0; i < kNumCsrs; i++) {
    const CsrReg& r = kCsrs[i];
    if (r.counts && (r.addr >> 10) == 3) continue;  // cannot be frozen, cannot be written
    CheckWrite(i, ~0ull, true);
    CheckWrite(i, 0, true);
    for (int b = 0; b < 64; b++) {
      CheckWrite(i, 1ull << b, false);
      CheckWrite(i, ~(1ull << b), false);
    }
    for (int k = 0; k < r.num_fields; k++) {
      const CsrField& f = r.fields[k];
      for (uint64_t x = 0; f.legal != 0 && x < (1ull << f.width); x++)
        CheckWrite(i, (RandomLegal(r) & ~FieldMask(f)) | (x << f.lsb), false);
    }
    for (int k = 0; k < 64; k++) CheckWrite(i, g_rng(), k < 6);
  }
}
// SD summarises FS and VS.
void CheckSd() {
  for (int addr : {0x300, 0x100, 0x200}) {
    for (uint64_t x = 0; x < 16; x++) {
      Reset();
      Wr(addr, ((x & 3) << 9) | ((x >> 2) << 13));
      g_checks++;
      if ((Rd(addr) >> 63) != ((x & 3) == 3 || (x >> 2) == 3)) ERR(std::to_string(addr), "0x%03x: SD is wrong", addr);
    }
  }
}

// ---- 4 ----
void CheckViews() {
  for (const CsrReg& r : kCsrs) {
    if (r.view_of < 0) continue;
    const CsrReg& root = kCsrs[r.view_of];
    for (int k = 0; k < 200; k++) {
      Prepare();
      uint64_t on = ~0ull;
      if (r.delegated_by >= 0) {
        Wr(kCsrs[r.delegated_by].addr, g_rng());
        on = Rd(kCsrs[r.delegated_by].addr) >> r.delegated_shift;
      }
      Wr(root.addr, RandomLegal(root));
      const uint64_t before = Rd(root.addr), view = Rd(r.addr);
      const uint64_t want = (before >> r.view_shift) & Mask(r, kAll) & on;
      g_checks++;
      if (view != want)
        ERR(r.name, "%s reads 0x%" PRIx64 " while %s holds 0x%" PRIx64 ", described: 0x%" PRIx64, r.name,
            view, root.name, before, want);
      if ((r.addr >> 10) == 3) continue;
      const uint64_t w = RandomLegal(r), m = (Mask(r, kWritable) & on) << r.view_shift;
      Wr(r.addr, w);
      const uint64_t after = Rd(root.addr), exp = (before & ~m) | ((w << r.view_shift) & m);
      g_checks++;
      if ((after ^ exp) & ~Mask(root, kHwOnly))
        ERR(r.name, "0x%" PRIx64 " written to %s turns %s from 0x%" PRIx64 " into 0x%" PRIx64
            ", described: 0x%" PRIx64, w, r.name, root.name, before, after, exp);
    }
  }
}

// ---- 5 ----
void CheckGuests() {
  for (const CsrReg& r : kCsrs) {
    if (r.guest < 0) continue;
    const CsrReg& g = kCsrs[r.guest];
    for (int k = 0; k < 50; k++) {
      Reset();
      Wr(kMideleg, ~0ull);
      Wr(kHideleg, ~0ull);
      Wr(r.addr, RandomLegal(r));
      Wr(g.addr, RandomLegal(g));
      const uint64_t own = Rd(r.addr), guest = Rd(g.addr), w = RandomLegal(g);
      Enter(kVS);
      const uint64_t seen = Rd(r.addr);
      Wr(r.addr, w);
      const uint64_t now = Rd(r.addr);
      TrapToM();
      g_checks += 3;
      if (seen != guest)
        ERR(r.name, "%s in a guest reads 0x%" PRIx64 ", but %s holds 0x%" PRIx64, r.name, seen, g.name, guest);
      if (((Rd(g.addr) ^ Written(g, guest, w)) & ~Mask(g, kHwOnly)) || Rd(g.addr) != now)
        ERR(r.name, "%s written in a guest does not reach %s", r.name, g.name);
      if (Rd(r.addr) != own) ERR(r.name, "%s written in a guest changes the host's register", r.name);
    }
  }
}
}  // namespace

int main(int argc, char** argv) {
  g_ctx.commandArgs(argc, argv);
  d = std::make_unique<Vslop_csr>(&g_ctx);
  d->clk_i = 0;
  Reset();
  const struct { const char* name; void (*run)(); } parts[] = {
      {"reset values", CheckReset}, {"access", CheckAccess}, {"writes", CheckWrites},
      {"SD", CheckSd},              {"views", CheckViews},   {"guests", CheckGuests}};
  for (const auto& p : parts) {
    const int before = g_errors;
    g_seen.clear();
    p.run();
    if (g_errors != before) std::printf("FAIL %s: %d differences\n", p.name, g_errors - before);
  }
  d->final();
#if VM_COVERAGE
  if (const char* cov = std::getenv("COV_FILE")) g_ctx.coveragep()->write(cov);
#endif
  if (g_errors) {
    std::printf("CSR DESCRIPTION TB FAIL: the RTL and regs/slop_csrs.rdl differ (%d differences)\n", g_errors);
    return 1;
  }
  std::printf("CSR DESCRIPTION TB PASS (%d CSRs, %" PRIu64 " checks)\n", kNumCsrs, g_checks);
  return 0;
}
