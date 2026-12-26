// Command line of the core model, see docs/CORE_MODEL.md.
#include <cinttypes>
#include <cmath>
#include <cstdlib>

#include "config.h"

namespace {

enum Kind { kInteger, kFloat, kWithVector };

Kind KindOf(const Trace& t, const Region& g) {
  size_t fp = 0;
  for (size_t i = g.first; i < g.last; i++) {
    if (t.insts[i].cls == kVector) return kWithVector;
    fp += t.insts[i].cls == kFp;
  }
  return fp * 20 > g.last - g.first ? kFloat : kInteger;
}

// One column of the table: a region, or many regions of a trace with more
// than eight (the C kernels). Vector code is out of scope. Floating point
// has its own column and is not part of the mean.
struct Column {
  std::string name;
  size_t trace;
  std::vector<size_t> regions;
};

std::vector<Column> Columns(const std::vector<Trace>& traces, bool fp) {
  std::vector<Column> columns;
  for (size_t k = 0; k < traces.size(); k++) {
    const Trace& t = traces[k];
    Column all = {t.name + (fp ? ".fp" : ""), k, {}};
    for (size_t g = 0; g < t.regions.size(); g++) {
      if (KindOf(t, t.regions[g]) != (fp ? kFloat : kInteger)) continue;
      if (fp || t.regions.size() > 8) all.regions.push_back(g);
      else columns.push_back({t.regions[g].name, k, {g}});
    }
    if (!all.regions.empty()) columns.push_back(all);
  }
  return columns;
}

struct Sum {
  uint64_t cycles = 0, rtl = 0, insts = 0;
};

Sum Total(const Column& c, const Result& r) {
  Sum s;
  for (size_t g : c.regions) {
    s.cycles += r.cycles[g];
    s.rtl += r.rtl[g];
    s.insts += r.insts[g];
  }
  return s;
}

// Compares the in-order model with the cycles of the RTL in the trace.
int CompareRtl(const std::vector<Trace>& traces, const Config& c) {
  std::printf("%-14s %-18s %12s %12s %12s %8s\n", "trace", "region", "instructions",
              "RTL cycles", "model", "diff");
  for (const Trace& t : traces) {
    const Result r = Run(t, c);
    for (size_t g = 0; g < t.regions.size(); g++) {
      if (KindOf(t, t.regions[g]) == kWithVector) continue;
      std::printf("%-14s %-18s %12" PRIu64 " %12" PRIu64 " %12" PRIu64 " %+7.2f%%\n",
                  t.name.c_str(), t.regions[g].name.c_str(), r.insts[g], r.rtl[g], r.cycles[g],
                  100.0 * double(r.cycles[g]) / double(r.rtl[g]) - 100);
    }
  }
  return 0;
}

// Instructions per cycle of every configuration on every program, and the
// mean speed (geometric) against the first configuration.
int Table(const std::vector<Trace>& traces, const std::vector<Config>& configs, bool csv,
          bool gain) {
  std::vector<Column> columns = Columns(traces, false);
  const size_t in_mean = columns.size();
  for (const Column& c : Columns(traces, true)) columns.push_back(c);
  std::printf(csv ? "configuration" : "%-30s", "configuration");
  for (const Column& c : columns) std::printf(csv ? ",%s" : " %10.10s", c.name.c_str());
  std::printf(csv ? ",mean,wrong,imiss,dmiss\n" : " %8s %6s %6s %6s\n", "mean", "wrong",
              "imiss", "dmiss");
  std::vector<double> first(columns.size());
  for (const Config& c : configs) {
    std::vector<Result> results;
    double events[3] = {0, 0, 0}, insts = 0;
    for (const Trace& t : traces) {
      const Result r = Run(t, c);
      events[0] += double(r.wrong);
      events[1] += double(r.imiss);
      events[2] += double(r.dmiss);
      for (uint64_t n : r.insts) insts += double(n);
      results.push_back(r);
    }
    std::printf(csv ? "%s" : "%-30s", c.label.c_str());
    double log_sum = 0;
    for (size_t k = 0; k < columns.size(); k++) {
      const Sum s = Total(columns[k], results[columns[k].trace]);
      const double cycles = double(s.cycles);
      if (&c == &configs[0]) first[k] = cycles;
      if (k < in_mean) log_sum += std::log(first[k] / cycles);
      if (gain) std::printf(csv ? ",%.2f" : " %+9.1f%%", 100 * first[k] / cycles - 100);
      else std::printf(csv ? ",%.4f" : " %10.3f", double(s.insts) / cycles);
    }
    std::printf(csv ? ",%.4f" : " %7.3fx", std::exp(log_sum / double(in_mean)));
    // Events per 1,000 instructions, all programs together.
    for (double e : events) std::printf(csv ? ",%.2f" : " %6.2f", 1000 * e / insts);
    std::printf("\n");
    std::fflush(stdout);
  }
  return 0;
}

int Usage() {
  std::printf(
      "core-model run [csv] [gain] CONFIG [+ CONFIG]... : TRACE...  instructions per cycle\n"
      "core-model rtl [key=value]... : TRACE...                    in-order model against RTL\n"
      "core-model check : TRACE...                                  self-check\n"
      "core-model cut REGION SKIP COUNT : TRACE > OUT               a part of a region\n"
      "core-model pack [names=A,B..] [skip=N] [count=N] < +slop_trace text > TRACE\n\n"
      "CONFIG: PRESET [key=value[,value]...]...  every combination is one line\n");
  for (const Preset& p : kPresets) std::printf("  %-6s %s\n", p.name, p.what);
  for (const char* name : {"today", "ooo2"}) {
    Config c = FromPreset(name);
    std::printf("options of %s: pred=%s", name, (c.ooo ? c.out : OooConfig()).pred.direction.c_str());
    for (const auto& o : Options(&c)) std::printf(" %s=%d", o.first.c_str(), *o.second.value);
    std::printf("\n");
  }
  return 2;
}

}  // namespace

int main(int argc, char** argv) {
  const std::vector<std::string> args(argv + 1, argv + argc);
  if (args.empty()) return Usage();

  if (args[0] == "pack") {
    std::string names;
    uint64_t skip = 0, count = 0;
    for (size_t i = 1; i < args.size(); i++) {
      const std::string value = args[i].substr(args[i].find('=') + 1);
      if (args[i].rfind("names=", 0) == 0) names = value;
      else if (args[i].rfind("skip=", 0) == 0) skip = std::strtoull(value.c_str(), nullptr, 10);
      else if (args[i].rfind("count=", 0) == 0) count = std::strtoull(value.c_str(), nullptr, 10);
      else return Usage();
    }
    for (char& c : names)
      if (c == ',') c = ' ';
    return Pack(stdin, stdout, names, skip, count) ? 0 : 1;
  }

  if (args[0] == "cut") {
    if (args.size() != 6 || args[4] != ":") return Usage();
    const Trace t = LoadTrace(args[5]);
    const uint64_t skip = std::strtoull(args[2].c_str(), nullptr, 10);
    for (const Region& g : t.regions)
      if (g.name == args[1]) {
        SaveTrace(t, g.first + 1 + skip, std::strtoull(args[3].c_str(), nullptr, 10), stdout);
        return 0;
      }
    Fail("no region " + args[1]);
  }

  bool csv = false, gain = false, in_traces = false;
  std::vector<Trace> traces;
  std::vector<Config> configs, group;
  if (args[0] == "rtl") group = {FromPreset("today")};
  for (size_t i = 1; i < args.size(); i++) {
    const std::string& a = args[i];
    if (in_traces) {
      traces.push_back(LoadTrace(a));
    } else if (a == ":") {
      in_traces = true;
    } else if (a == "csv") {
      csv = true;
    } else if (a == "gain") {
      gain = true;
    } else if (a == "+") {
      configs.insert(configs.end(), group.begin(), group.end());
      group.clear();
    } else if (a.find('=') == std::string::npos) {
      group = {FromPreset(a)};
    } else {
      const std::string key = a.substr(0, a.find('='));
      std::vector<Config> more;
      for (const Config& c : group)
        for (const std::string& value : Split(a.substr(key.size() + 1), ',')) {
          more.push_back(c);
          Set(&more.back(), key, value);
          more.back().label += " " + key + "=" + value;
        }
      group = more;
    }
  }
  configs.insert(configs.end(), group.begin(), group.end());
  if (traces.empty()) return Usage();
  if (args[0] == "check") return Check(traces) ? 1 : 0;
  if (configs.empty()) return Usage();
  if (args[0] == "rtl") return CompareRtl(traces, configs[0]);
  if (args[0] == "run") return Table(traces, configs, csv, gain);
  return Usage();
}
