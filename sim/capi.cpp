// libtt6801: the tt6801 tile (Verilated RTL + bus device) behind the same C API as
// build/libm6801 (core/m6801.cpp), so ccc/cpu.py's CPU class and ccc/board.py can run the
// firmware on the RTL instead of MAME's core. One CPU per process.
//
// Differences from libm6801:
//  - cpu_set() is not supported (the tile has no register load port); it only sets the counter.
//  - cpu_get() returns the registers after the last finished instruction. When the run stopped at
//    a decision point, the last instruction's final cycle has not been simulated yet; its bus
//    cycles have (the board only reads `illegal` and memory there).
//  - IRQ lines OCF/ICF/TOF/SCI drive the tile's IRQ2 input with VSEL set to the highest-priority
//    active source (ICF $FFF6, OCF $FFF4, TOF $FFF2, SCI $FFF0); IRQ1 drives IRQ1.
#include "rtlcpu.h"

double sc_time_stamp() { return 0; }

using tt::RtlCpu;

static RtlCpu *g = nullptr;
static bool lines[6];

static void update_irq2() {
  // priority ICF (3), OCF (1), TOF (4), SCI (5)
  if (lines[3]) { g->api_irq2 = true; g->api_vsel = 3; }
  else if (lines[1]) { g->api_irq2 = true; g->api_vsel = 2; }
  else if (lines[4]) { g->api_irq2 = true; g->api_vsel = 1; }
  else if (lines[5]) { g->api_irq2 = true; g->api_vsel = 0; }
  else g->api_irq2 = false;
}

extern "C" {
struct cpu_regs { uint16_t pc, ppc, s, x, d; uint8_t cc, wai; uint32_t illegal; uint16_t illegal_pc; uint64_t cycles; };

static void ensure() {
  if (!g) {
    Verilated::randReset(0);
    g = new RtlCpu;
  }
}
uint8_t *cpu_mem() { ensure(); return g->mem; }
uint8_t *cpu_attr() { ensure(); return g->attr; }
uint8_t *cpu_hits() { ensure(); return g->hit; }
void cpu_callbacks(tt::read_cb r, tt::write_cb w) { ensure(); g->rd = r; g->wr = w; }
void cpu_clear() {
  ensure();
  memset(g->mem, 0, sizeof g->mem);
  memset(g->attr, 0, sizeof g->attr);
  memset(g->hit, 0, sizeof g->hit);
  g->cycles = g->pause_total = 0;
  g->passes = 0;
  g->offset = 0;
  for (bool &l : lines) l = false;
}
void cpu_reset() {
  ensure();
  for (bool &l : lines) l = false;
  g->api_irq1 = g->api_irq2 = g->api_nmi_req = false;
  g->pin_irq1 = g->pin_irq2 = g->pin_nmi = false;
  g->reset();
  g->cycles = g->pause_total;
}
void cpu_irq(int line, int state) {
  ensure();
  if (line == 2) { if (state) g->api_nmi_req = true; return; }
  if (line < 0 || line > 5) return;
  lines[line] = state != 0;
  g->api_irq1 = lines[0];
  update_irq2();
}
uint64_t cpu_cycles() { return g ? g->cycles : 0; }
int cpu_run_until(uint64_t target) { ensure(); return (int)g->run_until(target); }
int cpu_run(int n) { ensure(); return (int)g->run_until(g->pause_total + (uint64_t)(n > 0 ? n : 1)); }
void cpu_stop() { if (g) g->stopreq = true; }
void cpu_get(cpu_regs *r) {
  ensure();
  const tt::Regs &s = g->snap;
  *r = {s.pc, s.pc, s.s, s.x, s.d, s.cc, (uint8_t)(g->pause_wloop ? 8 : 0), g->illegal, g->illegal_pc, g->cycles};
}
void cpu_set(const cpu_regs *r) { ensure(); (void)r; }
// extras for the tests
uint64_t tt_clocks() { return g ? g->clocks : 0; }
uint64_t tt_passes() { return g ? g->passes : 0; }
uint64_t tt_wait_passes() { return g ? g->wait_passes : 0; }
void tt_set_waitprob(uint32_t p) { ensure(); g->waitprob = p; }
void tt_set_mame_irq(int on) { ensure(); g->mame_irq = on != 0; }
}
