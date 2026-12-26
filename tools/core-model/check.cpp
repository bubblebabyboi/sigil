// Self-check of the core model (`make check`).
#include <cinttypes>
#include <cmath>

#include "config.h"

namespace {

// ---- Programs whose time is known without a model ----

struct Program {
  Trace trace;
  uint64_t pc = 0x80000000;
};

void Add(Program* p, uint32_t insn, uint64_t aux = 0) {
  Inst x = Decode(p->pc, insn);
  x.aux = aux;
  x.priv = 3;
  p->trace.insts.push_back(x);
  p->pc += x.len;
}

constexpr uint64_t kData = 0x80100000;
uint32_t R(int rd, int rs1, int rs2) { return uint32_t(rd << 7 | rs1 << 15 | rs2 << 20); }
uint32_t Addi(int rd, int rs1) { return 0x13 | R(rd, rs1, 1); }
uint32_t Mul(int rd, int rs1) { return 0x02000033 | R(rd, rs1, 0); }
uint32_t Div(int rd, int rs1) { return 0x02004033 | R(rd, rs1, 0); }
uint32_t Ld(int rd, int rs1) { return 0x3003 | R(rd, rs1, 0); }
uint32_t Sd(int rs2, int rs1) { return 0x3023 | R(0, rs1, rs2); }
uint32_t Beqz(int rs1) { return 0x63 | R(0, rs1, 0); }
constexpr uint32_t kJump = 0x6f;

// Runs `rounds` rounds and compares the time of the later half.
int Expect(const Config& start, bool print, const char* what, const char* options, uint64_t per_100_rounds,
           void (*round)(Program*, int)) {
  constexpr int kRounds = 1200, kMeasured = 600;
  Program p;
  size_t first = 0, last = 0;
  for (int i = 0; i < kRounds; i++) {
    if (i == kRounds - kMeasured - 100) first = p.trace.insts.size();
    if (i == kRounds - 100) last = p.trace.insts.size();
    round(&p, i);
  }
  Link(&p.trace);
  Config c = start;
  for (const std::string& o : Split(options, ' '))
    Set(&c, o.substr(0, o.find('=')), o.substr(o.find('=') + 1));
  const Result r = Run(p.trace, c);
  const uint64_t cycles = r.retire[last] - r.retire[first];
  const uint64_t expected = per_100_rounds * kMeasured / 100;
  if (cycles + 2 >= expected && cycles <= expected + 2) return 0;
  if (print)
    std::printf("FAIL %s %s: %" PRIu64 " cycles, expected %" PRIu64 "\n", start.label.c_str(),
                what, cycles, expected);
  return 1;
}

int CheckKnown(const Config& c, bool print) {
  const OooConfig& o = c.out;
  const uint64_t wrong = 100 * (3 + o.recover + o.front + 1);
  const char* const ideal = "icache=0 dcache=0 pred=perfect";
  const char* const guessing = "icache=0 dcache=0 pred=counters:131072";
  int failed = 0;
  failed += Expect(c, print, "chain of additions", ideal, 100 * o.alu,
                   [](Program* p, int) { Add(p, Addi(5, 5)); });
  failed += Expect(c, print, "independent additions", ideal, 1200 / o.width, [](Program* p, int) {
    for (int k = 0; k < 12; k++) Add(p, Addi(5 + k, 0));
  });
  failed += Expect(c, print, "chain of loads", ideal, 100 * o.load,
                   [](Program* p, int) { Add(p, Ld(5, 5), kData); });
  failed += Expect(c, print, "independent loads", ideal, 1200 / o.mems, [](Program* p, int) {
    for (int k = 0; k < 12; k++) Add(p, Ld(5 + k, 4), kData + 8 * k);
  });
  failed += Expect(c, print, "chain of multiplications", ideal, 100 * o.mul,
                   [](Program* p, int) { Add(p, Mul(5, 5)); });
  failed += Expect(c, print, "independent multiplications", ideal, 1200, [](Program* p, int) {
    for (int k = 0; k < 12; k++) Add(p, Mul(5 + k, 4));
  });
  failed += Expect(c, print, "independent divisions of 20 cycles", ideal, 2000,
                   [](Program* p, int i) { Add(p, Div(5 + i % 8, 4), 20); });
  failed += Expect(c, print, "value through memory", ideal, 100 * o.load, [](Program* p, int) {
    Add(p, Sd(5, 4), kData);
    Add(p, Ld(5, 4), kData);
  });
  failed += Expect(c, print, "chain of misses", "icache=0 pred=perfect lat=40", 100 * (o.load + 50),
                   [](Program* p, int i) { Add(p, Ld(5, 5), kData + 64 * i); });
  // 400 lines in turn: too many for the L1, all in the L2 after one pass.
  failed += Expect(c, print, "chain of L2 hits",
                   "icache=0 dcache=1 dways=1 pred=perfect lat=100 l2=64 l2lat=9",
                   100 * (o.load + 10 + 9),
                   [](Program* p, int i) { Add(p, Ld(5, 5), kData + 64 * (i % 400)); });
  failed += Expect(c, print, "jumps", ideal, 100 / o.jumps, [](Program* p, int) {
    Add(p, kJump);
    p->pc += 60;
  });
  // Every branch is new and taken, so guessed wrong. The second one crosses
  // two fetch blocks of any size.
  failed += Expect(c, print, "wrong guesses", guessing, wrong, [](Program* p, int i) {
    p->pc = 0x80000000 + 128 * i + 48;
    for (int k = 0; k < 3; k++) Add(p, Addi(5, 5));
    Add(p, Beqz(5));
  });
  failed += Expect(c, print, "wrong guesses across blocks", guessing, wrong, [](Program* p, int i) {
    p->pc = 0x80000000 + 128 * i + 50;
    for (int k = 0; k < 3; k++) Add(p, Addi(5, 5));
    Add(p, Beqz(5));
  });
  return failed;
}

// ---- Predictors on patterns they have to learn ----

// Wrong guesses in the last 700 of 7,000 rounds.
int WrongLate(const PredictorConfig& cfg, Inst (*branch)(int)) {
  Predictor p = MakePredictor(cfg);
  int wrong = 0;
  for (int i = 0; i < 7000; i++) {
    const Inst x = branch(i);
    const Guess g = Predict(&p, x);
    Train(&p, x, g);
    wrong += i >= 6300 && g.wrong;
  }
  return wrong;
}

Inst LoopOfSeven(int i) {
  Inst x = Decode(0x80000000, Beqz(5));
  x.taken = i % 7 != 6;
  return x;
}

Inst JumpToOneOfThree(int i) {
  Inst x = Decode(0x80000000, 0x67 | R(0, 5 + 1, 0));  // jr x6
  x.next = 0x80001000 + 64 * uint64_t(i % 3);
  x.taken = true;
  return x;
}

int CheckPredictors() {
  int failed = 0;
  auto expect = [&](const char* what, int wrong, int expected) {
    if (wrong == expected) return;
    failed++;
    std::printf("FAIL %s: %d wrong guesses, expected %d\n", what, wrong, expected);
  };
  expect("counters, loop of 7", WrongLate({"counters:64", 0, 4}, LoopOfSeven), 100);
  for (const char* name : {"gshare:4096", "tage:256", "tage:4096", "tagebig:1024"})
    expect(name, WrongLate({name, 0, 4}, LoopOfSeven), 0);
  expect("last target, 3 targets", WrongLate({"counters:64", 1, 4}, JumpToOneOfThree), 700);
  expect("path history, 3 targets", WrongLate({"counters:64", 2, 4}, JumpToOneOfThree), 0);
  return failed;
}

// ---- More of anything must not make a program slower ----

// What may still happen: with other instructions in flight the predictor
// learns in another order, the caches replace other lines, and "oldest ready
// first" does not always start the most urgent instruction. That evens out
// over all programs, a single short one can lose more.
constexpr double kAllTolerance = 0.005, kOneTolerance = 0.025;

const std::vector<std::string> kInOrderSteps = {
    "lanes=1,2",
    "front=5,3,1,0",
    "queue=2,4,8",
    "btb=1,4,16,256",
    "load=4,3,2",
    "mul=4,3,2,1",
    "lat=100,40,10,1",
    "icache=2,8,32",
    "dcache=4,16,64",
    "returns=1,4,16",
    "indirect=0,1,2",
    "pred=counters:64,tage:1024,perfect",
};

const std::vector<std::string> kSteps = {
    "width=1,2,3,4,8",
    "fetch=8,16,32,64",
    "jumps=1,2,4",
    "btb=16,64,256,1024",
    "btbmiss=5,3,1",
    "front=8,5,3,1",
    "fq=4,8,16,64",
    "window=4,8,16,24,48,96,192",
    "iqint=2,4,8,32",
    "iqmem=2,4,8,32",
    "iqmul=1,2,4,8",
    "lq=2,4,8,32",
    "sq=2,4,8,32",
    "snaps=1,2,4,8,32",
    "pregs=40,48,64,96,224",
    "alus=1,2,3,4",
    "branches=1,2",
    "mems=1,2,3",
    "alu=2,1",
    "load=5,4,3,2",
    "mul=8,4,2,1",
    "recover=8,5,3,1",
    "misses=1,2,4,8",
    "lat=100,40,10,1",
    "pairbranch=0,1",
    "wholegroup=1,0",
    "guessstores=0,1",
    "halves=1,0",
    "early=0,1",
    "returns=1,4,16",
    "indirect=0,1,2",
    "pred=counters:64,tage:1024,perfect",
};

int CheckSteps(const std::vector<Trace>& traces, const Config& start, bool print) {
  int failed = 0;
  auto compare = [&](const std::string& step, const std::string& program, uint64_t before,
                     uint64_t now, double tolerance) {
    if (double(now) <= double(before) * (1 + tolerance)) return;
    failed++;
    if (print)
      std::printf("FAIL %s %s: %s is slower, %" PRIu64 " -> %" PRIu64 " cycles\n",
                  start.label.c_str(), program.c_str(), step.c_str(), before, now);
  };
  for (const std::string& text : start.ooo ? kSteps : kInOrderSteps) {
    const std::string key = text.substr(0, text.find('='));
    std::vector<uint64_t> before;
    for (const std::string& value : Split(text.substr(key.size() + 1), ',')) {
      Config c = start;
      Set(&c, key, value);
      std::vector<uint64_t> now(1, 0);  // all programs, then each one
      for (const Trace& t : traces) {
        now.push_back(Run(t, c).retire.back());
        now[0] += now.back();
      }
      for (size_t k = 0; k < before.size(); k++)
        compare(key + "=" + value, k ? traces[k - 1].name : "all programs", before[k], now[k],
                k ? kOneTolerance : kAllTolerance);
      before = now;
    }
  }
  return failed;
}

}  // namespace

int Check(const std::vector<Trace>& traces) {
  int failed = CheckPredictors() + CheckSteps(traces, FromPreset("today"), true);
  for (const char* name : {"ooo2", "ooo3", "ooo4"}) {
    const Config c = FromPreset(name);
    failed += CheckKnown(c, true) + CheckSteps(traces, c, true);
  }
  // The checks have to notice the mistake an early version made.
  Config bug = FromPreset("ooo2");
  Set(&bug, "plantbug", "1");
  if (CheckKnown(bug, false) == 0) {
    failed++;
    std::printf("FAIL the known programs do not notice the planted bug\n");
  }
  if (CheckSteps(traces, bug, false) == 0) {
    failed++;
    std::printf("FAIL the steps do not notice the planted bug\n");
  }
  for (const Trace& t : traces) {
    if (!t.marked) continue;  // cut out: the RTL started it with warm caches
    const Result r = Run(t, FromPreset("today"));
    const double diff = double(r.cycles[0]) / double(r.rtl[0]) - 1;
    std::printf("%s: in-order model %" PRIu64 " cycles, RTL %" PRIu64 "\n", t.name.c_str(),
                r.cycles[0], r.rtl[0]);
    if (std::fabs(diff) <= 0.02) continue;
    failed++;
    std::printf("FAIL %s: in-order model %+.2f%% from the RTL\n", t.name.c_str(), 100 * diff);
  }
  for (const Preset& p : kPresets) {
    std::printf("%s, cycles:", p.name);
    for (const Trace& t : traces)
      std::printf(" %s %" PRIu64, t.name.c_str(), Run(t, FromPreset(p.name)).retire.back());
    std::printf("\n");
  }
  std::printf(failed ? "core-model check: %d FAILED\n" : "core-model check: OK\n", failed);
  return failed;
}
