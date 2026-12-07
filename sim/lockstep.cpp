// Lockstep co-simulation: the tt6801 tile (Verilated RTL + bus device, rtlcpu.h) against the
// reference CPU (MAME's 6801 opcode handlers, core/m6801.cpp, compiled unmodified into this binary).
//
// Both are driven through the same cpu_run_until() interface the board uses, in chunks of mostly
// one instruction. After every chunk the following must be identical:
//   - the cycle counter (so every instruction's / interrupt entry's cycle count),
//   - the complete bus trace: every read, opcode fetch and write with address, data and the
//     MAME-style timestamp the access is made at,
//   - A, B, X, SP, PC, CC (whenever the tile has finished the same unit; CC bits 7,6 are forced to 1
//     in the reference, as on the real chip; MAME's TAP/RTI would store them).
// Interrupt lines (IRQ1, NMI edges, the four IRQ2 sources with their vectors) change at random
// between chunks; READY inserts random wait passes.
//
//   lockstep random  SEED CHUNKS RUNS     random documented-opcode streams
//   lockstep irq     SEED CHUNKS RUNS     the same with frequent interrupts, CLI/SEI/TAP/WAI/RTI-heavy
//   lockstep opcodes SEED TRIALS          each documented opcode first, edge-case operands/registers
#include <cstdio>
#include <cstdlib>
#include <algorithm>
#include <map>
#include <string>

#include "rtlcpu.h"

double sc_time_stamp() { return 0; }
#include "core/m6801.cpp"   // the reference (from $CCC_EMULATOR): `cpu`, `bus`, cpu_* C API

using tt::Access;
using tt::Regs;
using tt::RtlCpu;

static std::vector<Access> rlog, mlog;
static uint8_t refmem[0x10000];
static uint64_t xs = 1;
static uint32_t rnd() { xs ^= xs << 13; xs ^= xs >> 7; xs ^= xs << 17; return (uint32_t)(xs >> 11); }
// The real 6801 has CC bits 7,6 = 1; MAME's TAP/RTI store them. Fix them before every access the
// reference makes (so also inside TAP's nested instruction).
static uint8_t ref_rd(u16 a) { cpu.m_cc |= 0xC0; uint8_t v = refmem[a]; mlog.push_back({'R', a, v, cpu.total}); return v; }
static void ref_wr(u16 a, u8 v) { cpu.m_cc |= 0xC0; refmem[a] = v; mlog.push_back({'W', a, v, cpu.total}); }

static bool documented[256];
static uint8_t doc_list[256];
static int ndoc = 0;
static uint64_t op_count[256], vec_count[8];
static uint64_t n_chunks, n_cmp, n_access, n_wait, n_clk;

static void init_doc() {
  for (int i = 0; i < 256; i++) {
    // MAME's illegal handlers, plus the undocumented immediate stores and $CD (also not in the
    // MC6801 opcode map)
    bool ill = tt::mame_illegal((uint8_t)i) || i == 0x87 || i == 0xC7 || i == 0x8F || i == 0xCF || i == 0xCD;
    documented[i] = !ill;
    if (!ill) doc_list[ndoc++] = (uint8_t)i;
  }
}

static const uint8_t EDGE8[] = {0x00, 0x01, 0x0F, 0x10, 0x7F, 0x80, 0x81, 0x99, 0x9A, 0xFE, 0xFF, 0x09, 0x90, 0x55};

struct Lines { bool irq1, icf, ocf, tof, sci; };

static std::string fmt_access(const std::vector<Access> &v, size_t i) {
  if (i >= v.size()) return "-";
  char b[64];
  snprintf(b, sizeof b, "%c %04X=%02X t=%llu", v[i].kind, v[i].addr, v[i].data, (unsigned long long)v[i].t);
  return b;
}

// One stream from reset. Returns an empty string on success.
static std::string one(uint64_t seed, uint64_t chunks, int irq_rate, uint32_t waitprob, int first_op, int bias) {
  xs = seed * 0x9E3779B97F4A7C15ull + 12345;
  for (int i = 0; i < 4; i++) rnd();
  // memory: documented opcodes only (every byte may end up executed); `bias` mixes in
  // interrupt-related ones
  static const uint8_t hot[] = {0x0E, 0x0F, 0x06, 0x07, 0x3B, 0x3E, 0x3F, 0x0E, 0x01};
  for (int a = 0; a < 0x10000; a++)
    refmem[a] = ((int)(rnd() % 1000) < bias) ? hot[rnd() % sizeof hot] : doc_list[rnd() % ndoc];
  uint16_t start = (uint16_t)rnd();
  if (first_op >= 0) {
    start = (uint16_t)(0x4000 | (rnd() & 0x3FFF));
    refmem[start] = (uint8_t)first_op;
    for (int i = 1; i < 3; i++) {
      uint8_t v = (rnd() & 1) ? EDGE8[rnd() % sizeof EDGE8] : (uint8_t)rnd();
      refmem[(uint16_t)(start + i)] = documented[v] ? v : doc_list[rnd() % ndoc];
    }
  }
  refmem[0xFFFE] = start >> 8;
  refmem[0xFFFF] = start & 0xFF;

  RtlCpu *r = new RtlCpu;
  r->rng = seed * 7 + 1;
  r->waitprob = waitprob;
  memcpy(r->mem, refmem, sizeof refmem);
  memset(r->attr, tt::A_RAM, sizeof r->attr);
  rlog.clear(); mlog.clear();
  r->log = &rlog;

  cpu_clear();
  memset(bus.attr, A_IO, sizeof bus.attr);
  cpu_callbacks(ref_rd, ref_wr);
  cpu_reset();
  auto pick16 = [&]() -> uint16_t {
    if (rnd() & 1) return (uint16_t)(EDGE8[rnd() % sizeof EDGE8] << 8 | EDGE8[rnd() % sizeof EDGE8]);
    return (uint16_t)rnd();
  };
  // random registers; I = 1 (the reset sequence sets it)
  Regs init{start, pick16(), pick16(), pick16(), (uint8_t)(0xD0 | (rnd() & 0x2F))};
  cpu.m_s.d = init.s; cpu.m_x.d = init.x; cpu.m_d.d = init.d; cpu.m_cc = init.cc;
  r->reset_with(init);

  std::map<uint64_t, Regs> hist;
  auto mregs = [&]() {
    cpu.m_cc |= 0xC0;
    return Regs{cpu.m_pc.w.l, cpu.m_s.w.l, cpu.m_x.w.l, cpu.m_d.w.l, cpu.m_cc};
  };
  hist[cpu.total] = mregs();
  Lines ln{false, false, false, false, false};
  size_t mpos = 0, rlog_chunk = 0;
  std::string fail;
  char buf[512];
  for (uint64_t k = 0; k < chunks && fail.empty(); k++) {
    // random interrupt line changes between runs (like the board's scheduled events)
    if ((int)(rnd() % 1000) < irq_rate) ln.irq1 = !ln.irq1;
    if ((int)(rnd() % 1000) < irq_rate / 2) {
      switch (rnd() % 4) {
        case 0: ln.icf = !ln.icf; break;
        case 1: ln.ocf = !ln.ocf; break;
        case 2: ln.tof = !ln.tof; break;
        default: ln.sci = !ln.sci; break;
      }
    }
    bool nmi = (int)(rnd() % 1000) < irq_rate / 6;
    cpu.irq1 = ln.irq1; cpu.irq_icf = ln.icf; cpu.irq_ocf = ln.ocf; cpu.irq_tof = ln.tof; cpu.irq_sci = ln.sci;
    if (nmi) cpu.nmi_pending = true;
    r->api_irq1 = ln.irq1;
    r->api_irq2 = ln.icf || ln.ocf || ln.tof || ln.sci;
    r->api_vsel = ln.icf ? 3 : ln.ocf ? 2 : ln.tof ? 1 : 0;
    if (nmi) r->api_nmi_req = true;

    if (!documented[refmem[cpu.m_pc.w.l]] && !cpu.m_wai_state) break;   // undocumented: end of stream
    uint64_t len = (rnd() % 8 == 0) ? 1 + rnd() % 60 : 1;
    uint64_t target = cpu.total + len;
    uint8_t op = refmem[cpu.m_pc.w.l];
    uint16_t pc0 = cpu.m_pc.w.l;
    bool was_wai = cpu.m_wai_state;
    cpu_run_until(target);
    r->run_until(target);
    if (!was_wai) op_count[op]++;
    n_chunks++;
    if (cpu.illegal) break;   // the reference ran into an undocumented opcode: end of stream
    bool undoc = false;       // also the store-immediate forms, which MAME executes
    for (size_t i = rlog_chunk; i < rlog.size(); i++) undoc |= rlog[i].kind == 'F' && !documented[rlog[i].data];
    rlog_chunk = rlog.size();
    if (undoc) break;
    for (size_t n = std::min(rlog.size(), mlog.size()); fail.empty() && mpos < n; mpos++)
      if (!(rlog[mpos] == mlog[mpos])) {
        snprintf(buf, sizeof buf, "chunk %llu (op %02X at %04X): bus access #%zu rtl %s ref %s",
                 (unsigned long long)k, op, pc0, mpos, fmt_access(rlog, mpos).c_str(), fmt_access(mlog, mpos).c_str());
        fail = buf;
      }
    if (fail.empty() && r->pause_total != cpu.total) {
      snprintf(buf, sizeof buf, "chunk %llu (op %02X at %04X): cycle counter rtl %llu ref %llu",
               (unsigned long long)k, op, pc0, (unsigned long long)r->pause_total, (unsigned long long)cpu.total);
      fail = buf;
    }
    if (fail.empty() && rlog.size() != mlog.size()) {
      snprintf(buf, sizeof buf, "chunk %llu (op %02X at %04X): bus access count rtl %zu ref %zu", (unsigned long long)k,
               op, pc0, rlog.size(), mlog.size());
      fail = buf;
    }
    hist[cpu.total] = mregs();
    auto it = hist.find(r->snap_total);
    if (fail.empty() && it != hist.end()) {
      const Regs &a = r->snap, &b = it->second;
      n_cmp++;
      if (a.pc != b.pc || a.s != b.s || a.x != b.x || a.d != b.d || a.cc != b.cc) {
        snprintf(buf, sizeof buf,
                 "chunk %llu (op %02X at %04X): registers at t=%llu: rtl PC=%04X S=%04X X=%04X D=%04X CC=%02X | "
                 "ref PC=%04X S=%04X X=%04X D=%04X CC=%02X",
                 (unsigned long long)k, op, pc0, (unsigned long long)r->snap_total, a.pc, a.s, a.x, a.d, a.cc, b.pc,
                 b.s, b.x, b.d, b.cc);
        fail = buf;
      }
    }
    while (hist.size() > 64) hist.erase(hist.begin());
    if (cpu.illegal) break;
  }
  if (!fail.empty()) {
    fail += "\n  recent bus accesses (rtl | ref):";
    for (size_t i = mpos > 12 ? mpos - 12 : 0; i < mpos + 3; i++)
      fail += "\n   #" + std::to_string(i) + "  " + fmt_access(rlog, i) + "  |  " + fmt_access(mlog, i);
  }
  n_access += mlog.size();
  n_wait += r->wait_passes;
  n_clk += r->clocks;
  for (const Access &a : mlog)
    if (a.kind == 'R' && a.addr >= 0xFFF0 && (a.addr & 1) == 0) vec_count[(a.addr - 0xFFF0) / 2]++;
  delete r;
  return fail;
}

int main(int argc, char **argv) {
  init_doc();
  std::string mode = argc > 1 ? argv[1] : "random";
  uint64_t seed = argc > 2 ? strtoull(argv[2], 0, 0) : 1;
  uint64_t n = argc > 3 ? strtoull(argv[3], 0, 0) : 2000;
  uint64_t runs = argc > 4 ? strtoull(argv[4], 0, 0) : 20;
  int fails = 0;
  uint64_t streams = 0;
  if (mode == "opcode") {   // replay one trial of `opcodes`: lockstep opcode SEED OPCODE TRIAL
    int op = (int)strtoul(argv[3], 0, 16), i = 0;
    while (doc_list[i] != op) i++;
    uint64_t t = runs;
    std::string f = one(seed * 1000003 + i * 7919 + t, 3, (t % 3) ? 0 : 150, (t % 2) ? 0 : 12000, op, 0);
    printf("%s\n", f.empty() ? "pass" : f.c_str());
    return !f.empty();
  }
  if (mode == "undoc") {
    // Every opcode byte (except WAI) from random contexts, RTL only: it must finish and fetch
    // the next opcode. Prints the tile's cycle count next to MAME's table for the undocumented ones.
    int bad = 0;
    for (int op = 0; op < 256; op++) {
      if (op == 0x3E) continue;
      int cyc_min = 99, cyc_max = 0;
      for (uint64_t t = 0; t < n; t++) {
        xs = (seed + t) * 0x9E3779B97F4A7C15ull + op;
        for (int i = 0; i < 4; i++) rnd();
        RtlCpu *r = new RtlCpu;
        r->stop_illegal = false;
        for (int a = 0; a < 0x10000; a++) r->mem[a] = (uint8_t)rnd();
        memset(r->attr, tt::A_RAM, sizeof r->attr);
        uint16_t start = (uint16_t)rnd();
        r->mem[start] = (uint8_t)op;
        r->mem[0xFFFE] = start >> 8; r->mem[0xFFFF] = start & 0xFF;
        r->reset_with(Regs{start, (uint16_t)rnd(), (uint16_t)rnd(), (uint16_t)rnd(), (uint8_t)(0xD0 | (rnd() & 0x2F))});
        uint64_t t0 = r->pause_total;
        r->run_until(t0 + 1);
        int cyc = (int)(r->pause_total - t0);
        uint64_t p0 = r->passes;
        r->run_until(r->pause_total + 200);    // and the code after it keeps running
        if (r->hung || r->passes - p0 < 150) { bad++; printf("HANG after opcode %02X (trial %llu)\n", op, (unsigned long long)t); }
        cyc_min = std::min(cyc_min, cyc); cyc_max = std::max(cyc_max, cyc);
        delete r;
      }
      if (!documented[op])
        printf("undocumented %02X: tile %d..%d cycles, MAME table %d%s\n", op, cyc_min, cyc_max,
               m6801_cpu_device::cycles_6803[op], tt::mame_illegal((uint8_t)op) ? " (illegal handler)" : "");
      else if (cyc_min != cyc_max && !((op & 0xF0) == 0x20) && op != 0x3B && op != 0x3F)
        printf("note: documented %02X %d..%d cycles\n", op, cyc_min, cyc_max);
    }
    printf("undoc: %d hangs\n", bad);
    return bad ? 1 : 0;
  }
  if (mode == "opcodes") {
    for (int i = 0; i < ndoc && fails < 8; i++)
      for (uint64_t t = 0; t < n; t++) {
        streams++;
        std::string f = one(seed * 1000003 + i * 7919 + t, 3, (t % 3) ? 0 : 150, (t % 2) ? 0 : 12000, doc_list[i], 0);
        if (!f.empty()) {
          printf("FAIL opcode %02X trial %llu: %s\n", doc_list[i], (unsigned long long)t, f.c_str());
          fails++;
          break;
        }
      }
  } else {
    bool irq = mode == "irq";
    for (uint64_t k = 0; k < runs && fails < 5; k++) {
      streams++;
      std::string f = one(seed + k, n, irq ? 150 : 15, (k & 1) ? 9000 : 0, -1, irq ? 60 : 0);
      if (!f.empty()) {
        printf("FAIL seed %llu: %s\n", (unsigned long long)(seed + k), f.c_str());
        fails++;
      }
    }
  }
  int covered = 0;
  for (int i = 0; i < ndoc; i++) covered += op_count[doc_list[i]] > 0;
  printf("%s: %llu streams, %llu chunks, %llu register comparisons, %llu bus accesses compared, "
         "%d/%d documented opcodes started a chunk, vector reads $FFF0..$FFFE: %llu %llu %llu %llu %llu %llu %llu %llu, "
         "%llu wait passes, %llu clocks, %d failing streams\n",
         mode.c_str(), (unsigned long long)streams, (unsigned long long)n_chunks, (unsigned long long)n_cmp,
         (unsigned long long)n_access, covered, ndoc, (unsigned long long)vec_count[0],
         (unsigned long long)vec_count[1], (unsigned long long)vec_count[2], (unsigned long long)vec_count[3],
         (unsigned long long)vec_count[4], (unsigned long long)vec_count[5], (unsigned long long)vec_count[6],
         (unsigned long long)vec_count[7], (unsigned long long)n_wait, (unsigned long long)n_clk, fails);
  return fails ? 1 : 0;
}
