#include "config.h"

#include <cstdlib>

const std::vector<Preset> kPresets = {
    {"today", "the in-order core of this repository", false, ""},
    {"frost", "the out-of-order core FROST, from its documents", true,
     "window=32 iqint=16 iqmem=8 iqmul=4 lq=8 sq=16 snaps=12 pregs=99 mul=7 "
     "pairbranch=0 wholegroup=1 icache=0 dcache=0"},
    {"ooo2", "planned core, 2 lanes (#185)", true, ""},
    {"ooo3", "planned core, 3 lanes (#187)", true,
     "width=3 fetch=16 window=48 iqint=16 iqmem=16 iqmul=6 lq=16 sq=16 snaps=16 pregs=96 "
     "alus=3 mems=2"},
    {"ooo4", "planned core, 4 lanes (#195)", true,
     "width=4 fetch=32 jumps=2 window=96 iqint=32 iqmem=32 iqmul=12 lq=32 sq=32 snaps=32 "
     "pregs=160 alus=4 branches=2 mems=2"},
};

std::map<std::string, Option> Options(Config* c) {
  PredictorConfig* p = c->ooo ? &c->out.pred : &c->in.pred;
  MemoryConfig* m = c->ooo ? &c->out.mem : &c->in.mem;
  const int small = c->ooo ? 0 : 1;
  std::map<std::string, Option> all = {
      {"indirect", {&p->indirect, 0}}, {"returns", {&p->returns, 1}},
      {"icache", {&m->icache, small}}, {"iways", {&m->iways, 1}},
      {"dcache", {&m->dcache, small}}, {"dways", {&m->dways, 1}},
      {"lat", {&m->lat, 1}},           {"tlb", {&m->tlb, 0}},
  };
  InOrderConfig* i = &c->in;
  OooConfig* o = &c->out;
  const std::map<std::string, Option> in_order = {
      {"lanes", {&i->lanes, 1}}, {"btb", {&i->btb, 1}},   {"queue", {&i->queue, 2}},
      {"front", {&i->front, 0}}, {"load", {&i->load, 2}}, {"mul", {&i->mul, 1}},
      {"mulh", {&i->mulh, 1}},   {"late", {&i->late, 0}},
  };
  const std::map<std::string, Option> out_of_order = {
      {"width", {&o->width, 1}},           {"fetch", {&o->fetch, 4}},
      {"jumps", {&o->jumps, 1}},           {"btb", {&o->btb, 1}},
      {"btbmiss", {&o->btbmiss, 1}},       {"front", {&o->front, 1}},
      {"fq", {&o->fq, 1}},                 {"window", {&o->window, 1}},
      {"iqint", {&o->iqint, 1}},           {"iqmem", {&o->iqmem, 1}},
      {"iqmul", {&o->iqmul, 1}},           {"lq", {&o->lq, 1}},
      {"sq", {&o->sq, 1}},                 {"snaps", {&o->snaps, 1}},
      {"pregs", {&o->pregs, 33}},          {"alus", {&o->alus, 1}},
      {"branches", {&o->branches, 1}},     {"mems", {&o->mems, 1}},
      {"alu", {&o->alu, 1}},               {"load", {&o->load, 1}},
      {"mul", {&o->mul, 1}},               {"recover", {&o->recover, 1}},
      {"misses", {&o->misses, 1}},         {"l2", {&m->l2, 0}},
      {"l2ways", {&m->l2ways, 1}},         {"l2lat", {&m->l2lat, 1}},
              {"pairbranch", {&o->pairbranch, 0}},
      {"wholegroup", {&o->wholegroup, 0}}, {"guessstores", {&o->guessstores, 0}},
      {"halves", {&o->halves, 0}},         {"early", {&o->early, 0}},
      {"plantbug", {&o->plantbug, 0}},
  };
  const auto& own = c->ooo ? out_of_order : in_order;
  all.insert(own.begin(), own.end());
  return all;
}

void Fail(const std::string& why) {
  std::fprintf(stderr, "core-model: %s\n", why.c_str());
  std::exit(2);
}

void Set(Config* c, const std::string& key, const std::string& value) {
  if (key == "pred") {
    (c->ooo ? c->out.pred : c->in.pred).direction = value;
    return;
  }
  const auto options = Options(c);
  const auto it = options.find(key);
  if (it == options.end()) {
    std::string names = "pred";
    for (const auto& o : options) names += " " + o.first;
    Fail("no option " + key + "; there are: " + names);
  }
  char* end;
  const long v = std::strtol(value.c_str(), &end, 10);
  if (value.empty() || *end || v < it->second.least || v > 1 << 20)
    Fail("bad value " + key + "=" + value + ", at least " + std::to_string(it->second.least));
  *it->second.value = int(v);
}

std::vector<std::string> Split(const std::string& s, char at) {
  std::vector<std::string> parts;
  size_t from = 0;
  for (size_t to; (to = s.find(at, from)) != std::string::npos; from = to + 1)
    parts.push_back(s.substr(from, to - from));
  parts.push_back(s.substr(from));
  return parts;
}

Config FromPreset(const std::string& name) {
  for (const Preset& p : kPresets) {
    if (name != p.name) continue;
    Config c;
    c.label = name;
    c.ooo = p.ooo;
    if (*p.options)
      for (const std::string& o : Split(p.options, ' '))
        Set(&c, o.substr(0, o.find('=')), o.substr(o.find('=') + 1));
    return c;
  }
  Fail("no preset " + name);
}

Result Run(const Trace& t, const Config& c) {
  return c.ooo ? RunOoo(t, c.out) : RunInOrder(t, c.in);
}
