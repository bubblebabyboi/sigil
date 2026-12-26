#include "trace.h"

#include <cinttypes>
#include <cstdlib>
#include <cstring>

namespace {

uint32_t Bits(uint32_t w, int hi, int lo) { return (w >> lo) & ((2u << (hi - lo)) - 1); }
int64_t Sext(uint64_t v, int bits) { return int64_t(v << (64 - bits)) >> (64 - bits); }
bool Link(int r) { return r == 1 || r == 5; }

constexpr int kF = 32;  // first FP register

void Mem(Inst* x, Class cls, int size, int base, int data) {
  x->cls = cls;
  x->size = size;
  x->rs1 = base;
  (cls == kStore ? x->rs2 : x->rd) = data;
}

void Jalr(Inst* x, int rd, int rs1) {
  x->cls = kJalr;
  x->rd = rd;
  x->rs1 = rs1;
  x->call = Link(rd);
  x->ret = Link(rs1) && !Link(rd);
}

void DecodeCompressed(uint32_t w, Inst* x) {
  const int f3 = Bits(w, 15, 13), r = Bits(w, 11, 7), r2 = Bits(w, 6, 2);
  const int a = 8 + Bits(w, 9, 7), b = 8 + Bits(w, 4, 2);
  switch (w & 3) {
    case 0:
      switch (f3) {
        case 0: x->cls = kAlu; x->rd = b; x->rs1 = 2; break;  // addi4spn
        case 1: Mem(x, kLoad, 8, a, kF + b); break;
        case 2: Mem(x, kLoad, 4, a, b); break;
        case 3: Mem(x, kLoad, 8, a, b); break;
        case 4: {  // Zcb
          const int g = Bits(w, 11, 10);
          Mem(x, g < 2 ? kLoad : kStore, g & 1 ? 2 : 1, a, b);
          break;
        }
        case 5: Mem(x, kStore, 8, a, kF + b); break;
        case 6: Mem(x, kStore, 4, a, b); break;
        case 7: Mem(x, kStore, 8, a, b); break;
      }
      break;
    case 1:
      switch (f3) {
        case 0: case 1: x->cls = kAlu; x->rd = x->rs1 = r; break;  // addi, addiw
        case 2: x->cls = kAlu; x->rd = r; break;                   // li
        case 3: x->cls = kAlu; x->rd = r; x->rs1 = r == 2 ? 2 : 0; break;  // lui, addi16sp
        case 4: {
          x->cls = kAlu;
          x->rd = x->rs1 = a;
          if (Bits(w, 11, 10) != 3) break;
          const int f = Bits(w, 12, 12) << 2 | Bits(w, 6, 5);
          if (f < 6) { x->rs2 = b; break; }
          if (f == 6) { x->cls = kMul; x->rs2 = b; break; }
          // Zcb unary: zext.b and not are plain ALU instructions.
          if (b - 8 != 0 && b - 8 != 5) x->cls = kBext;
          break;
        }
        case 5: x->cls = kJal; break;
        default: x->cls = kBranch; x->rs1 = a; break;
      }
      break;
    case 2:
      switch (f3) {
        case 0: x->cls = kAlu; x->rd = x->rs1 = r; break;  // slli
        case 1: Mem(x, kLoad, 8, 2, kF + r); break;
        case 2: Mem(x, kLoad, 4, 2, r); break;
        case 3: Mem(x, kLoad, 8, 2, r); break;
        case 4:
          if (r2 != 0) {  // mv, add
            x->cls = kAlu;
            x->rd = r;
            x->rs2 = r2;
            x->rs1 = Bits(w, 12, 12) ? r : 0;
          } else if (r != 0) {
            Jalr(x, Bits(w, 12, 12), r);
          }  // else ebreak
          break;
        case 5: Mem(x, kStore, 8, 2, kF + r2); break;
        case 6: Mem(x, kStore, 4, 2, r2); break;
        case 7: Mem(x, kStore, 8, 2, r2); break;
      }
      break;
  }
}

void DecodeFp(uint32_t w, Inst* x) {
  const int f7 = Bits(w, 31, 27), rd = Bits(w, 11, 7);
  x->cls = kFp;
  x->rs1 = kF + Bits(w, 19, 15);
  x->rs2 = kF + Bits(w, 24, 20);
  x->rd = kF + rd;
  if (f7 == 0x08 || f7 == 0x0b) x->rs2 = 0;                        // fcvt.s.d, fsqrt
  if (f7 == 0x14 || f7 == 0x18 || f7 == 0x1c) x->rd = rd;          // to integer
  if (f7 == 0x18 || f7 == 0x1c) x->rs2 = 0;
  if (f7 == 0x1a || f7 == 0x1e) { x->rs1 = Bits(w, 19, 15); x->rs2 = 0; }  // from integer
}

void DecodeFull(uint32_t w, Inst* x) {
  const int op = w & 127, f3 = Bits(w, 14, 12), f7 = Bits(w, 31, 25);
  const int rd = Bits(w, 11, 7), a = Bits(w, 19, 15), b = Bits(w, 24, 20);
  switch (op) {
    case 0x37: case 0x17: x->cls = kAlu; x->rd = rd; break;
    case 0x13: case 0x1b:
      x->rd = rd;
      x->rs1 = a;
      x->cls = kAlu;
      // Shifts with any other upper bits are bit manipulation or crypto.
      if (f3 == 1 && f7 >> 1 != 0) x->cls = kBext;
      if (f3 == 5 && f7 >> 1 != 0 && f7 >> 1 != 0x10) x->cls = kBext;
      break;
    case 0x33: case 0x3b:
      x->rd = rd;
      x->rs1 = a;
      x->rs2 = b;
      if (f7 == 1) x->cls = f3 == 0 ? kMul : f3 < 4 ? kMulh : kDiv;
      else x->cls = f7 == 0 || (f7 == 0x20 && (f3 == 0 || f3 == 5)) ? kAlu : kBext;
      break;
    case 0x03: Mem(x, kLoad, 1 << (f3 & 3), a, rd); break;
    case 0x23: Mem(x, kStore, 1 << (f3 & 3), a, b); break;
    case 0x07:
      if (f3 == 2 || f3 == 3) Mem(x, kLoad, 1 << f3, a, kF + rd);
      else x->cls = kVector;
      break;
    case 0x27:
      if (f3 == 2 || f3 == 3) Mem(x, kStore, 1 << f3, a, kF + b);
      else x->cls = kVector;
      break;
    case 0x57: x->cls = kVector; break;
    case 0x63: x->cls = kBranch; x->rs1 = a; x->rs2 = b; break;
    case 0x6f: x->cls = kJal; x->rd = rd; x->call = Link(rd); break;
    case 0x67: Jalr(x, rd, a); break;
    case 0x2f: Mem(x, kAmo, 1 << (f3 & 3), a, rd); x->rs2 = b; break;
    case 0x43: case 0x47: case 0x4b: case 0x4f:
      x->cls = kFp;
      x->rd = kF + rd;
      x->rs1 = kF + a;
      x->rs2 = kF + b;
      x->rs3 = kF + Bits(w, 31, 27);
      break;
    case 0x53: DecodeFp(w, x); break;
    case 0x0f: x->cls = f3 == 1 ? kSystem : kFence; break;
    case 0x73:
      if (f3 != 0) {
        x->cls = kCsr;
        x->rd = rd;
        if (f3 < 4) x->rs1 = a;
      } else if (f7 == 0x09 || w == 0x30200073 || w == 0x10200073) {
        x->cls = kSystem;  // sfence.vma, mret, sret
      }
      break;
  }
}

}  // namespace

Inst Decode(uint64_t pc, uint32_t insn) {
  Inst x{};
  x.pc = pc;
  x.insn = insn;
  x.cls = kFence;
  x.len = (insn & 3) == 3 ? 4 : 2;
  if (x.len == 4) DecodeFull(insn, &x);
  else DecodeCompressed(insn, &x);
  return x;
}

int64_t ImmOf(uint32_t w) {
  if ((w & 3) == 3) {
    const int op = w & 127;
    if (op == 0x23 || op == 0x27) return Sext(Bits(w, 31, 25) << 5 | Bits(w, 11, 7), 12);
    if (op == 0x03 || op == 0x07) return Sext(w >> 20, 12);
    return 0;
  }
  const int f3 = Bits(w, 15, 13);
  const bool wide = f3 != 2 && f3 != 6;
  if ((w & 3) == 0) {
    if (f3 == 4) return Bits(w, 10, 10) ? Bits(w, 5, 5) << 1 : Bits(w, 5, 5) << 1 | Bits(w, 6, 6);
    return wide ? Bits(w, 12, 10) << 3 | Bits(w, 6, 5) << 6
                : Bits(w, 12, 10) << 3 | Bits(w, 6, 6) << 2 | Bits(w, 5, 5) << 6;
  }
  if (f3 >= 5) return wide ? Bits(w, 12, 10) << 3 | Bits(w, 9, 7) << 6
                           : Bits(w, 12, 9) << 2 | Bits(w, 8, 7) << 6;
  return wide ? Bits(w, 12, 12) << 5 | Bits(w, 6, 5) << 3 | Bits(w, 4, 2) << 6
              : Bits(w, 12, 12) << 5 | Bits(w, 6, 4) << 2 | Bits(w, 3, 2) << 6;
}

// rtl/core/slop_muldiv_mc.sv, table in docs/CORE.md.
int DivCycles(uint32_t w, uint64_t a, uint64_t b) {
  const int f3 = Bits(w, 14, 12);
  const bool word = (w & 127) == 0x3b, sign = !(f3 & 1);
  if (word) {
    a = sign ? uint64_t(Sext(a, 32)) : uint32_t(a);
    b = sign ? uint64_t(Sext(b, 32)) : uint32_t(b);
  }
  const uint64_t lowest = word ? UINT64_C(0xffffffff80000000) : UINT64_C(1) << 63;
  if (b == 0 || (sign && b == ~UINT64_C(0) && a == lowest)) return 2;
  if (sign && int64_t(a) < 0) a = -a;
  if (sign && int64_t(b) < 0) b = -b;
  auto clz = [](uint64_t v) { return v ? __builtin_clzll(v) : 64; };
  const int digits = clz(b) - clz(a) + 1;
  return 3 + (digits > 0 ? (digits + 1) / 2 : 0);
}

bool Pack(FILE* in, FILE* out, uint64_t skip, uint64_t count) {
  uint64_t reg[32] = {0}, last_cycle = 0, seen = 0, kept = 0;
  bool trap = false;
  char line[8192];
  while (std::fgets(line, sizeof line, in)) {
    if (line[0] == 'E') trap = true;
    if (line[0] != 'I') continue;
    char* p = line + 1;
    const uint64_t cycle = std::strtoull(p, &p, 10);
    const uint32_t priv = std::strtoul(p, &p, 10);
    const uint64_t pc = std::strtoull(p, &p, 16);
    const uint32_t insn = std::strtoul(p, &p, 16);
    const Inst x = Decode(pc, insn);
    Record r{pc, 0, insn, 0};
    const uint64_t base = x.rs1 < kF ? reg[x.rs1] : 0;
    if (x.cls == kLoad || x.cls == kStore || x.cls == kAmo) r.aux = base + ImmOf(insn);
    if (x.cls == kDiv) r.aux = DivCycles(insn, base, reg[x.rs2]);
    if (x.cls == kCsr) r.aux = base;
    // Effects: " x<n>=<v>", " m<va>:<bytes>=<v>"; others are not needed.
    while ((p = std::strchr(p, ' '))) {
      const char kind = *++p;
      if (kind == 'x') {
        const int n = std::strtol(p + 1, &p, 10);
        reg[n & 31] = std::strtoull(p + 1, &p, 16);
      } else if (kind == 'm') {
        const uint64_t va = std::strtoull(p + 1, &p, 16);
        const int size = std::strtol(p + 1, &p, 10);
        if (x.cls != kVector && (va != r.aux || size != x.size)) {
          std::fprintf(stderr, "pack: store at pc %" PRIx64 " insn %x: decoded %" PRIx64
                       ":%d, logged %" PRIx64 ":%d\n", pc, insn, r.aux, x.size, va, size);
          return false;
        }
      }
    }
    if (seen++ >= skip) {
      const uint64_t gap = kept ? cycle - last_cycle : 0;
      r.info = uint32_t(gap > 0xffffff ? 0xffffff : gap) | priv << 24 | uint32_t(trap) << 26;
      std::fwrite(&r, sizeof r, 1, out);
      if (++kept == count) break;
    }
    last_cycle = cycle;
    trap = false;
  }
  std::fprintf(stderr, "pack: %" PRIu64 " of %" PRIu64 " instructions kept\n", kept, seen);
  return kept > 0;
}

Trace FromRecords(const std::vector<Record>& records, size_t warm) {
  Trace t;
  t.insts.reserve(records.size());
  uint64_t cycle = 0;
  int open = -1;
  size_t first = 0;
  for (size_t i = 0; i < records.size(); i++) {
    const Record& r = records[i];
    Inst x = Decode(r.pc, r.insn);
    x.aux = r.aux;
    x.rtl = cycle += r.info & 0xffffff;
    x.priv = r.info >> 24 & 3;
    x.trap = r.info >> 26 & 1;
    x.next = i + 1 < records.size() ? records[i + 1].pc : r.pc + x.len;
    x.taken = x.next != r.pc + x.len;
    // Machine mode sees physical addresses: below DRAM is I/O.
    const bool mem = x.cls == kLoad || x.cls == kStore || x.cls == kAmo;
    x.io = mem && x.priv == 3 && r.aux < 0x80000000u;
    t.insts.push_back(x);
    // slop_perf_begin / _end: csrw mhpmevent31, 0x5045 << 16 | id << 8 | 1 or 2.
    if (x.cls == kCsr && r.insn >> 20 == 0x33f && r.aux >> 16 == 0x5045) {
      if ((r.aux & 0xff) == 1) {
        open = r.aux >> 8 & 0xff;
        first = i;
      } else if (open >= 0) {
        t.regions.push_back({open, first, i});
        open = -1;
      }
    }
  }
  if (t.regions.empty() && records.size() > warm + 1)
    t.regions.push_back({0, warm, records.size() - 1});
  return t;
}

Trace LoadTrace(const std::string& path, size_t warm) {
  const bool gz = path.size() > 3 && path.compare(path.size() - 3, 3, ".gz") == 0;
  FILE* f = gz ? popen(("gzip -dc '" + path + "'").c_str(), "r") : std::fopen(path.c_str(), "rb");
  std::vector<Record> records;
  if (f) {
    Record buf[4096];
    size_t n;
    while ((n = std::fread(buf, sizeof(Record), 4096, f)) > 0)
      records.insert(records.end(), buf, buf + n);
    gz ? pclose(f) : std::fclose(f);
  }
  if (records.empty()) {
    std::fprintf(stderr, "core-model: no records in %s\n", path.c_str());
    std::exit(2);
  }
  Trace t = FromRecords(records, warm);
  size_t slash = path.rfind('/');
  t.name = path.substr(slash == std::string::npos ? 0 : slash + 1);
  t.name = t.name.substr(0, t.name.find('.'));
  return t;
}
