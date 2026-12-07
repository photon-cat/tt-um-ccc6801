// RtlCpu: the Verilated tt_um_photon_cat_ccc6801 tile plus a bus device that serves its serial bus protocol
// from a 64 KB memory image and host callbacks (the same memory model as core/m6801.cpp).
//
// Bus device: one active pass (16 clk) = one E cycle. During a pass the tile shifts out the address
// (phases 0-15) and write data (phases 8-15) of the NEXT bus cycle; the device performs that cycle
// while phase 15 is held (before the pass-boundary clock edge) and keeps the read data on uio_in
// for the following pass. READY (sampled at that edge) inserts wait passes.
//
// MAME-compatible accounting (core/m6801.cpp). The reference adds an instruction's cycles after
// its handler, checks interrupts only at the start of cpu_run_until() and inside CLI/TAP/RTI/WAI
// (CLI with I set and TAP execute the next instruction inside their handler first), and its WAI
// eats the rest of the run before adding its own 9 cycles. This wrapper reproduces that
// bookkeeping, so bus callbacks see the same cycle counter values (timestamps) and
// cpu_run_until() returns at the same totals as libm6801:
//  - the tile decides on interrupts at the end of the pass before an instruction's last cycle
//    (a "pause point"); the wrapper stops runs only at pause points where MAME's run would end;
//  - timestamps of accesses are the pass-based total minus the cycles of enclosing handlers that
//    MAME has not added yet ("deferred" cycles).
// None of this affects the hardware: the tile simply runs one E cycle per active pass.
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "Vtt_um_photon_cat_ccc6801.h"
#include "Vtt_um_photon_cat_ccc6801___024root.h"
#include "verilated.h"

#define RTL(x) (m->rootp->tt_um_photon_cat_ccc6801__DOT__cpu__DOT__##x)

namespace tt {

typedef uint8_t (*read_cb)(uint16_t);
typedef void (*write_cb)(uint16_t, uint8_t);
enum { A_IO = 0, A_RAM = 1, A_ROM = 2 };

struct Access {
  char kind;          // 'R' read, 'F' opcode fetch, 'W' write
  uint16_t addr;
  uint8_t data;
  uint64_t t;         // MAME-style timestamp
  bool operator==(const Access &o) const {
    return addr == o.addr && data == o.data && t == o.t && ((kind == 'W') == (o.kind == 'W'));
  }
};

struct Regs { uint16_t pc, s, x, d; uint8_t cc; };

// MAME's m6803 illegal-opcode handlers (illegl1): the wrapper flags these like the reference does.
static inline bool mame_illegal(uint8_t op) {
  static const uint8_t ill[] = {0x00, 0x02, 0x03, 0x12, 0x13, 0x14, 0x15, 0x18, 0x1a, 0x1c, 0x1d, 0x1e, 0x1f,
                                0x41, 0x42, 0x45, 0x4b, 0x4e, 0x51, 0x52, 0x55, 0x5b, 0x5e, 0x61, 0x62, 0x65,
                                0x6b, 0x71, 0x72, 0x75, 0x7b};
  for (uint8_t o : ill)
    if (o == op) return true;
  return false;
}

struct RtlCpu {
  Vtt_um_photon_cat_ccc6801 *m;
  uint8_t mem[0x10000], attr[0x10000], hit[0x10000];
  read_cb rd = nullptr;
  write_cb wr = nullptr;

  // interrupt lines as the host set them (API state) and as presented to the tile
  bool api_irq1 = false, api_irq2 = false, api_nmi_req = false;
  int api_vsel = 0;
  bool pin_irq1 = false, pin_irq2 = false, pin_nmi = false;
  int pin_vsel = 0;
  bool mame_irq = true;        // present host line changes only at MAME's check points

  // bus device state
  uint8_t din = 0xFF;
  bool ready = true;
  uint32_t waitprob = 0;       // 0..65535: probability of a wait pass after each pass (tests)
  uint64_t rng = 0x9E3779B97F4A7C15ull;
  uint32_t aoacc = 0, doacc = 0;

  // accounting
  uint64_t passes = 0;         // active passes so far
  int64_t offset = 0;          // MAME total = pass count + offset
  uint64_t cycles = 0;         // counter seen by callbacks / cpu_cycles()
  uint64_t t_inst = 0;         // timestamp of the current unit's accesses
  uint64_t pause_total = 0;    // MAME total when the unit at the current pause point has finished
  uint64_t clocks = 0, wait_passes = 0;

  // units: instructions, interrupt entries (incl. reset), WAI idle cycles
  enum Kind { INSN, ENTRY, WIDLE };
  Kind ukind = ENTRY;
  uint64_t ustart = 0;         // pass index of the unit's first pass
  enum DefSt { AWAIT, CHECK, AFTER_ENTRY };
  struct Def { int n; DefSt st; };
  std::vector<Def> defs;
  int64_t deferred = 0;

  // pause-point state
  bool at_pause = false, pause_wloop = false, pause_inh = false, pause_check = false;
  bool pause_wai_first = false;
  bool l_done = false, last_l_fetch = false, unit_done = false;
  bool stopreq = false;
  uint32_t illegal = 0;
  uint16_t illegal_pc = 0;
  Regs snap{};                 // registers after the last finished unit
  uint64_t snap_total = 0;     // MAME total at that point
  std::vector<Access> *log = nullptr;

  RtlCpu() {
    m = new Vtt_um_photon_cat_ccc6801;
    memset(mem, 0, sizeof mem);
    memset(attr, 0, sizeof attr);
    memset(hit, 0, sizeof hit);
    m->ena = 1;
    m->rst_n = 0;
    m->clk = 0;
    m->ui_in = 0;
    m->uio_in = 0xFF;
    m->eval();
  }
  ~RtlCpu() { delete m; }

  uint32_t rand32() {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
  }

  // The tile captures uio_in only at the pass boundary (the rising edge that ends phase 15): the
  // device drives the read data there and random junk at every other edge, so any use of the
  // pins outside the capture edge shows up as a mismatch.
  // With READY low the data is needed only at the boundary where READY is high again.
  bool junk = true;
  uint32_t jx = 0x2545F491u;
  void apply_inputs() {
    m->ui_in = (ready ? 1 : 0) | (pin_irq1 ? 2 : 0) | (pin_nmi ? 4 : 0) | (pin_irq2 ? 8 : 0) | ((pin_vsel & 3) << 4);
    jx ^= jx << 13; jx ^= jx >> 17; jx ^= jx << 5;
    m->uio_in = (!junk || (RTL(ph) == 15 && ready)) ? din : (uint8_t)jx;
  }
  // one tile clock: the rising edge (state, read-data capture), then the falling edge that
  // launches the new phase's outputs; uo_out then shows phase RTL(ph)
  void edge() {
    apply_inputs();
    m->clk = 1; m->eval();
    m->clk = 0; m->eval();
    clocks++;
  }

  // ---------------------------------------------------------------- bus device
  uint8_t bus_read(uint16_t a, bool fetch) {
    cycles = t_inst;
    uint8_t v = attr[a] == A_IO ? (rd ? rd(a) : 0xFF) : mem[a];
    if (fetch) {
      hit[a] = 1;
      if (mame_illegal(v) && !illegal++) illegal_pc = a;
    }
    if (log) log->push_back({fetch ? 'F' : 'R', a, v, t_inst});
    return v;
  }
  void bus_write(uint16_t a, uint8_t v) {
    cycles = t_inst;
    if (log) log->push_back({'W', a, v, t_inst});
    if (attr[a] == A_RAM) mem[a] = v;
    else if (wr) wr(a, v);                      // ROM writes go to the host too (as in MAME)
  }

  Regs read_regs() const {                      // valid at phase 0 (rings aligned)
    Regs r;
    r.d = (uint16_t)(RTL(ra) << 8 | RTL(rb));
    r.x = RTL(rx); r.s = RTL(rs); r.pc = RTL(rp);
    r.cc = 0xC0 | RTL(fh) << 5 | RTL(fi) << 4 | RTL(fn) << 3 | RTL(fz) << 2 | RTL(fv) << 1 | RTL(fc);
    return r;
  }
  void write_regs(const Regs &r) {              // only at phase 0
    RTL(ra) = r.d >> 8; RTL(rb) = r.d & 0xFF;
    RTL(rx) = r.x; RTL(rs) = r.s; RTL(rp) = r.pc;
    RTL(fh) = r.cc >> 5 & 1; RTL(fi) = r.cc >> 4 & 1; RTL(fn) = r.cc >> 3 & 1;
    RTL(fz) = r.cc >> 2 & 1; RTL(fv) = r.cc >> 1 & 1; RTL(fc) = r.cc & 1;
    m->eval();
  }

  // ---------------------------------------------------------------- deferred-cycle bookkeeping
  void release(size_t i) { deferred -= defs[i].n; defs.erase(defs.begin() + (long)i); }
  // the current unit ends; `take` = an interrupt entry follows; `first` = pass index after it
  void unit_end(bool take, uint64_t first, bool widle_next) {
    if (ukind == ENTRY)
      for (size_t i = defs.size(); i-- > 0;)
        if (defs[i].st == AFTER_ENTRY) release(i);
    for (size_t i = defs.size(); i-- > 0;)
      if (defs[i].st == CHECK) {
        if (take) defs[i].st = AFTER_ENTRY;
        else release(i);
      }
    ukind = take ? ENTRY : widle_next ? WIDLE : INSN;
    ustart = first;
    t_inst = (uint64_t)((int64_t)first + offset - deferred);
    cycles = t_inst;
  }
  void on_pause(uint64_t c, bool wl) {
    pause_wloop = wl;
    pause_inh = RTL(inh);
    pause_total = (uint64_t)((int64_t)c + (wl ? 1 : 2) + offset);
    uint8_t ir = RTL(ir);
    int n = (int)(c - ustart) + (wl ? 1 : 2);
    bool check = false;
    if (!pause_inh)
      for (Def &d : defs)
        if (d.st == AWAIT) { d.st = CHECK; check = true; }
    pause_wai_first = ukind == INSN && wl;
    bool self = ukind == INSN && (ir == 0x0E || ir == 0x06 || ir == 0x3B || (ir == 0x3E && wl));
    if (self) {
      defs.push_back({n, pause_inh ? AWAIT : CHECK});
      deferred += n;
      check |= !pause_inh;
    }
    pause_check = check;
    if (getenv("TTDBG"))
      fprintf(stderr, "pause c=%llu wl=%d inh=%d ir=%02X ukind=%d n=%d check=%d deferred=%lld ndefs=%zu total=%llu\n",
              (unsigned long long)c, wl, pause_inh, ir, (int)ukind, n, check, (long long)deferred, defs.size(),
              (unsigned long long)pause_total);
  }

  // One clock. Returns true when the tile is now at a pause point (phase 15 of an active pass that
  // ends with an interrupt decision), with that pass's bus cycle already performed.
  bool clock() {
    edge();
    int p = RTL(ph);
    uint8_t uo = m->uo_out;
    if (p == 0) {
      aoacc = doacc = 0;
      if (l_done) {                              // a unit's last pass just ended: registers final
        l_done = false;
        Regs r = read_regs();
        if (last_l_fetch) r.pc--;
        snap = r;
        snap_total = (uint64_t)((int64_t)ustart + offset);
        unit_done = true;
      }
    }
    aoacc |= (uint32_t)(uo & 1) << p;
    if (p >= 8) doacc |= (uint32_t)(uo >> 1 & 1) << (p - 8);
    if (p != 15) return false;
    bool pause = false;
    if (RTL(act)) {
      int type = uo >> 2 & 3;
      uint64_t c = passes++;
      if (RTL(isl)) {                            // last cycle of the unit; the next starts after it
        unit_end(RTL(tk), c + 1, false);
        l_done = true;
        last_l_fetch = (type == 3);
      }
      // read data after a write or an internal cycle is "don't care": the device drives junk
      if (type == 1 || type == 3) din = bus_read((uint16_t)aoacc, type == 3);
      else if (type == 2) { bus_write((uint16_t)aoacc, (uint8_t)doacc); if (junk) din = (uint8_t)rand32(); }
      else if (junk) din = (uint8_t)rand32();
      bool wl = RTL(wloop);
      if (RTL(nxtl) || wl) {
        pause = true;
        on_pause(c, wl);
      }
    } else wait_passes++;
    ready = waitprob ? (rand32() & 0xFFFF) >= waitprob : true;
    at_pause = pause;
    return pause;
  }

  // Interrupt lines presented to the tile follow the host's.
  void refresh() {
    pin_irq1 = api_irq1; pin_irq2 = api_irq2; pin_vsel = api_vsel;
    if (api_nmi_req) { pin_nmi = true; api_nmi_req = false; }
  }
  bool take_now() {                             // the decision the tile is about to make
    apply_inputs();
    m->eval();
    return RTL(take);
  }

  // From a pause point: take the decision edge and finish the unit (stop at phase 0 after its last
  // pass, registers aligned). A WAI pause's unit ends at the decision edge.
  void finish_unit() {
    at_pause = false;
    unit_done = false;
    bool wl = pause_wloop;
    clock();                                     // the decision edge
    pin_nmi = false;                             // NMI is an edge: one clock is enough
    if (wl) {
      unit_end(RTL(tk), passes, true);            // tk: IR may load only after a wait pass
      l_done = false;
      last_l_fetch = false;
      snap = read_regs();
      snap_total = (uint64_t)((int64_t)passes + offset);
      return;
    }
    for (uint32_t n = 0; !unit_done; n++) {
      if (n > HANG_CLOCKS) { hung = true; return; }
      clock();
    }
  }
  void to_pause() {
    for (uint32_t n = 0; !clock(); n++)
      if (n > HANG_CLOCKS) { hung = true; return; }
  }
  // no instruction is longer than 12 E cycles: 64 passes without a pause point means a hang
  // (with random READY waits the limit is not meaningful; the tests use it without waits)
  static const uint32_t HANG_CLOCKS = 64 * 16 * 8;
  bool hung = false;
  bool stop_illegal = true;    // like libm6801: stop a run after an opcode MAME treats as illegal

  // ---------------------------------------------------------------- MAME-like API
  void reset() { reset_with(Regs{0, 0, 0, 0, 0xD0}); }
  void reset_with(const Regs &init) {
    m->rst_n = 0;
    for (int i = 0; i < 3; i++) edge();
    m->rst_n = 1;
    m->eval();                                   // phase 0 of an idle pass, then s10 s11 s12
    write_regs(init);
    aoacc = doacc = 0;
    l_done = unit_done = at_pause = false;
    stopreq = false;
    illegal = 0; illegal_pc = 0;
    din = 0xFF; ready = true;
    defs.clear(); deferred = 0;
    // MAME's reset reads the vector in zero time: the reset unit (s10, s11, s12) reports no cycles
    offset = (int64_t)cycles - (int64_t)passes - 3;
    ukind = ENTRY;
    ustart = passes;
    t_inst = cycles;
    to_pause();
    snap = init;
    snap_total = cycles;
  }

  // Run whole instructions until the counter reaches target (cpu_run_until). Returns cycles used.
  uint64_t run_until(uint64_t target) {
    if (!at_pause || pause_total >= target) return 0;
    uint64_t t0 = pause_total;
    stopreq = false;
    refresh();                                   // MAME checks the lines at the start of a run
    uint64_t eff = target;
    for (;;) {
      finish_unit();
      to_pause();
      if (!mame_irq || pause_check) refresh();
      if (pause_inh) continue;                   // MAME runs CLI/TAP and the next one as one
      if (pause_check && take_now()) continue;   // the handler's own check enters the interrupt
      if (pause_wai_first && !stopreq) eff = target + (uint64_t)deferred;   // WAI eats, then adds 9
      if (pause_total >= eff || stopreq || (illegal && stop_illegal) || hung) break;
    }
    // MAME's handler (CLI/TAP/RTI) has returned without taking an interrupt: its cycles are added
    // now, and the decision made when the next run starts is that run's own check.
    for (size_t i = defs.size(); i-- > 0;)
      if (defs[i].st == CHECK) release(i);
    cycles = pause_total;
    return pause_total - t0;
  }
};

}  // namespace tt
