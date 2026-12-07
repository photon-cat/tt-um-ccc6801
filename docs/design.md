# tt6801: the CCC ECM's 6801 CPU in one Tiny Tapeout tile

Detailed design notes. Written for the sky130 hardening of this design; the submitted GF180 layout's
timing is in "GF180 timing" below and in docs/info.md (the sky130 sections are kept as history). The `sim/` and `harden.sh` flows need the parent emulator project, and the `rp2040/`
bus server described here is not published in this repo yet.

`tt_um_photon_cat_ccc6801` is a CPU for the Motorola MC6801/6803 instruction set, small enough for a single
sky130 Tiny Tapeout tile (1x1, 161 x 111.52 um). It runs the open CCC firmware
(`firmware/ccc/`) on the parent project's 1228330 ECM board model with a bus trace that is
cycle-identical to MAME's 6801 core. Nothing has been submitted to Tiny Tapeout.

**Repository note.** This repo is the tile in Tiny Tapeout template layout and is a submodule of a
larger emulator project (at `hw/tt6801`). `src/`, `test/`, `docs/` and the GitHub Actions are
self-contained. `sim/` (lockstep against MAME's 6801 core, and the closed-loop engine run) and
`harden.sh` need that parent project and paths outside this repo.

| | |
|---|---|
| Instruction set | all documented MC6801 opcodes (220), flags and cycle counts of the 6801 table (= MAME's `cycles_6803`) |
| Interrupts | RESET, NMI (edge), SWI, IRQ1 ($FFF8), IRQ2 with external vector select ($FFF0/$FFF2/$FFF4/$FFF6), WAI, RTI; one-instruction delay after CLI (with I set) and TAP |
| On-chip 6801 peripherals | **not in the tile**: ports, timer, SCI and the internal RAM are served by the external bus device like memory |
| Bus | serial address/data out, 8-bit parallel read data in; one pass of 16 clocks per E cycle |
| Clock | E = clk / 16: 868 kHz at the declared GF180 clock (72 ns, high >= 57.6 ns, all corners; phase 15's low time stretched, see "GF180 timing"); READY or a stopped clock slows it to anything |
| Area (LibreLane, sky130_fd_sc_hd) | 163 flip-flops; 1,403 standard cells (excl. fill) in a 16,493 um2 core: 78.5 % utilisation (`runs/n25s`) |
| sky130 sign-off (history; TT 1x1 config, LibreLane 3.0.17, `runs/n25s`) | GDS with Magic DRC 0, route DRC 0, LVS clean, antenna 0; setup/hold met in all 9 corners at 40 MHz with the clock high 20 ns (worst setup +1.23 ns, hold +0.106 ns); 236 max-slew and 1 max-cap violations remain (see "Hardening") |

## Architecture

```
                 +-------------------------------- tt6801 ---------------------------------+
  uio_in[7:0] -->| din --+--> DU (bit-serial ALU: add/and/or/xor/shift, DAA, MUL step)        |--> DO  (uo[1])
                 |       |     ^ operands: A B X SP PC T, CC, din        result -> rings, DO   |
                 |       +--> AU (bit-serial address adder: src + offset + carry, +1/-1)     |--> AO  (uo[0])
                 |             ^ sources: PC SP X T, {T_hi,din}, {0,din}, vectors            |
                 |  rings: A B (8 bit)  X SP PC T (16 bit), one bit per clock, LSB first      |
                 |  IR + 4-bit step counter, combinational decode (no microcode ROM)         |--> BT  (uo[3:2])
  READY IRQ1 --->|  phase counter ph (0..15), act, interrupt decision (tk, vec, NMI latch)   |--> E PH15 LIC
  NMI IRQ2 VSEL  +--------------------------------------------------------------------------+
```

* **Rings.** Every register is a circulating shift register that rotates one bit per clock. In a
  pass (16 clocks, phase `ph` 0..15) a 16-bit ring shows bit `ph` at its output; an 8-bit ring
  goes round twice and shows bit `ph mod 8`. A register is written by feeding the new bit into the
  ring instead of the old one, so each ring has exactly one 2- or 3-input mux, and there is no
  register file, no parallel adder and no barrel shifting.
* **One pass = one E cycle.** In every active pass two serial adders work in parallel:
  * the address unit (AU) produces the address of the *next* bus cycle, LSB first, straight onto
    the AO pin (PC, SP, X or T, plus an offset: the read byte for direct/indexed, the sign-extended
    branch offset, B for ABX; carry-in for +1), and writes back S, S+1 or S-1 to PC/SP/X/T
    (`PC <= PC+1` while fetching, `SP <= SP-1` while pushing, ...);
  * the data unit (DU) does the ALU operation on the read data of the *current* cycle and the
    selected register, writing the result into a ring and/or out on DO as write data. 8-bit
    operations use phases 8..15, 16-bit ones (ADDD, LDX, INX, ...) all 16 phases, low byte first.
    H is taken at phase 11, N/V/C at phase 15, Z accumulates over the result bits. Right shifts
    read the ring one bit ahead. MUL is eight shift-and-add passes over D with the multiplier
    in T; DAA prescans A in one pass and adds the correction in the next.
* **Sequencer.** The opcode register IR and a 4-bit step counter select the control signals
  through one combinational decoder (grouped by the 6801 opcode map: $00-$1F inherent,
  branches, $3x stack/misc, $4x-$7x unary, $8x-$Fx two-operand by addressing mode). The number of
  passes of every instruction equals the 6801 cycle table; the step at which an opcode starts
  depends on its addressing mode (immediate 3, direct 2, indexed/extended 1) so the shared tail
  sequences line up.
* **Interrupts.** The tile decides at the end of the pass *before* the last cycle of each
  instruction (and at the end of every WAI idle pass): if NMI is pending, or I is clear and IRQ1 or
  IRQ2 is high, the last cycle's opcode fetch is replaced by an internal cycle and the entry
  sequence (push PC, X, A, B, CC; set I; read the vector) runs instead of the next instruction:
  12 cycles, or 4 cycles out of WAI, as on the 6801. Priority NMI > IRQ1 > IRQ2. The decision after
  TAP, and after CLI executed with I set, is skipped (the 6801's one-instruction delay); this
  defers a pending NMI as well (by one instruction per TAP). The decision uses the I flag the
  instruction leaves, so SEI/CLI/TAP/RTI take effect at once. LIC does not pulse for WAI: it next
  pulses in the last cycle of the interrupt entry that ends the wait.
* **Reset.** `rst_n` low: IR = SWI sequence at its vector step. The tile reads $FFFE/$FFFF and
  fetches the first opcode (3 bus cycles); A, B, X, SP are not reset (the 6801 does not either), CC
  = $D0 (I set). Reset is synchronous: it takes effect at a rising edge with `rst_n` low (one is
  enough; a pulse while the clock is stopped is missed). The rings keep rotating while the phase
  counter is held, so A, B, X, SP after a warm reset are not the values before it.
* **Undocumented opcodes.** They are not trapped. Each one behaves like the instruction group it
  sits in and always terminates (tested, see below):

  | Opcodes | Behaviour on the tile | cycles (MAME table) |
  |---|---|---|
  | $00 $02 $03 $12-$15 $18 $1A $1C-$1F | no operation | 2 (MAME: illegal, 4) |
  | $41 $42 $45 $4B $4E, $51 $52 $55 $5B $5E | accumulator unchanged, N Z from it, V = C = 0 | 2 (illegal, 4) |
  | $61 $62 $65 $6B, $71 $72 $75 $7B | memory read and written back unchanged, N Z from it, V = C = 0 | 6 (illegal, 4) |
  | $87 $C7 (STA immediate) | A/B written to the operand byte's address, N Z, V = 0 | 2 (2) |
  | $8F $CF $CD (STS/STX/STD immediate) | high byte written to the operand byte's address, low byte to T+1 (T = last temporary address; effectively undefined); only one operand byte is consumed (MAME: two), so the byte after it is executed as an opcode | 3 (3, $CD: illegal, 4) |

  The C API wrapper flags MAME's illegal opcodes exactly like `libm6801` does (`illegal`,
  `illegal_pc`), so the board harness stops on them in the same way.

Register state: 147 flip-flops = A 8, B 8, X/SP/PC/T 4 x 16, CC 6, IR 8, step 4, phase 4, plus
carries, the DAA/MUL helper bits, interrupt state and the latched read-data bit.

## Pinout

| Pin | Name | Dir | Function |
|---|---|---|---|
| ui[0] | READY | in | sampled at the end of every pass: 1 = the next pass is an active E cycle (read data valid); 0 = idle pass |
| ui[1] | IRQ1 | in | maskable interrupt, level, active high, vector $FFF8 |
| ui[2] | NMI | in | non-maskable interrupt, rising edge, vector $FFFC |
| ui[3] | IRQ2 | in | second maskable interrupt (the 6801 timer/SCI sources), level, below IRQ1 |
| ui[5:4] | VSEL | in | IRQ2 vector: 0 $FFF0 (SCI), 1 $FFF2 (TOF), 2 $FFF4 (OCF), 3 $FFF6 (ICF) |
| ui[6] | - | in | unused |
| ui[7] | LBI | in | loopback input (timing calibration), echoed on uo[7] |
| uo[0] | AO | out | address of the next bus cycle, bit `ph` in phase `ph` (LSB first) |
| uo[1] | DO | out | write data of the next bus cycle, bit `ph`-8 in phases 8..15 |
| uo[3:2] | BT | out | next bus cycle type: 0 internal, 1 read, 2 write, 3 opcode fetch (0 in idle passes) |
| uo[4] | E | out | high in phases 0..7 of every active pass: one pulse per E cycle |
| uo[5] | PH15 | out | high in phase 15 of every pass |
| uo[6] | LIC | out | high during the last cycle of an instruction (or of an interrupt entry) |
| uo[7] | LBO | out | ui[7] as captured at the previous rising edge |
| uio[7:0] | D7..D0 | in | read data (uio_oe = 0: the tile never drives them) |

**Every uo pin is a flip-flop clocked by the falling edge** of `clk`. The value of phase `ph` is
computed while the clock is high and launched at the falling edge inside phase `ph`. It then
holds until the falling edge inside phase `ph`+1. The only input that is captured is the read
data: `uio_in` goes into a register at the single rising edge that ends phase 15, together with
READY and the interrupt lines.

## Bus protocol

Each pass carries the address/type/write data of bus cycle n+1 out and the read data of cycle n in.
The device executes cycle n+1 at the end of pass n, in the low half of phase 15:

```
clk       ‾|_|‾|_|‾|_|‾ ... ‾|_|‾|_|‾|_______________________|‾|_|‾|_ ...
ph        | 0 | 1 | 2 | ... |13 |14 | 15 (low half stretched) | 0 | 1 |
            ^ rising edge: state advances; the edge that ends phase 15 captures uio_in, READY, IRQs
              v falling edge in phase ph: uo pins change to phase ph's values (clk -> Q later)
AO          |a0 |a1 |a2 | ... |a13|a14| a15                     |a0'|   address of cycle n+1, LSB first
DO          | (phases 0..7: don't care) |d6 | d7                 |       write data of cycle n+1
BT, LIC     |<=========== cycle n+1 type, stable all pass ==========>|
E, PH15     E: phases 0..7 of active passes; PH15: phase 15
uio_in      don't care ................... | read data n+1 | (setup/hold only around the edge)
```

Each uo value is valid from (falling edge + the tile's clock-to-output time + the TT mux) until
the next falling edge plus the minimum of that delay: a full clock period at the pins.

* After the falling edge of phase 15 the address and write data are complete (A15 and D7 are the
  last bits). The device performs the access. On a read it drives `uio_in`, which must meet the
  setup time before the rising edge that ends phase 15 and the hold time after it; at all other
  times `uio_in` is ignored. The tile ignores read data after write and internal cycles.
* READY, IRQ1, IRQ2 and VSEL are used at that same edge. READY=0 makes the following pass idle:
  E stays low, BT = 0 and no state changes, but AO/DO do **not** repeat the request (AO shows the
  address the address unit computes in the idle pass, e.g. the next one). The device must latch
  the address, type and write data of the last active pass, can keep READY low as long as it
  needs, and must have that read data valid at the edge where it raises READY again. READY itself
  has the same setup time as the read data, so READY does not remove the minimum phase-15 low
  time (see "GF180 timing").
* Alternatively the device owns the clock (the TT demo board's RP2040 does) and simply holds the
  clock low in phase 15 for as long as the access takes. It needs no READY, and E cycles stay
  exactly 16 clocks for the purposes of counting.
* NMI is sampled at **every** rising edge, not only at pass boundaries: NMI low at one edge and
  high at the next is an edge, so a pulse spanning any rising edge is an NMI. It is not
  synchronised; change it only while the clock is low in phase 15, with the setup time below.
* Because the outputs are launched by the falling edge, the logic before them gets only the
  clock's high time. The clock may be asymmetric: the low time constrains almost nothing inside
  the tile (flop minimum pulse width), but phase 15's low time carries the device's whole read
  turnaround (see "GF180 timing").
* **Loopback.** LBO = LBI as captured at a rising edge, launched at the next falling edge: the
  same capture and launch flops as the bus. A master can measure its whole round trip (its
  output pad, the TT mux, the tile's clock-to-output, the TT mux back, its input pad) without
  depending on the CPU state. LBI feeds one flop directly (setup about 0 ns), whereas read data
  and READY go through decode logic (setup up to 15.2 ns at ss): calibrate with that margin.

Reset and the first instruction:

```
rst_n   ____/‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾
pass        | idle      | s10          | s11          | s12          | 1st instruction...
BT,AO       |  0        | R $FFFE      | R $FFFF      | F (vector)   |
```

### Counting E cycles

Every active pass is one E cycle of a 6801 (E rises at phase 0 of active passes). A device that
counts E pulses has exactly the 6801's E-cycle clock for its timer/SCI models; LIC marks instruction
boundaries and BT = 3 marks opcode fetches (the 6801's instruction sync). With READY always 1 the
tile runs at clk/16: 868 kHz at the declared 72 ns clock. The CCC ECM's 1.048 MHz E (954 ns per
pass) needs about 59.6 ns per phase; at the slow corner the minimum high time in every phase plus
a phase 15 stretched for the read turnaround gives about 961 ns (1.04 MHz), at the typical corner
about 500 ns (2 MHz), so real time is expected on typical silicon only.

## Verification

All results below are from runs made for this report (Verilator 5.054, Icarus Verilog, cocotb
2.1, Apple M-series host).

### 1. Lockstep against MAME's 6801 core (`hw/tt6801/sim`)

`sim/lockstep.cpp` links the Verilated tile (`sim/rtlcpu.h`: the tile plus a bus device serving the
protocol above, with a MAME-compatible C API) and the unmodified reference `core/m6801.cpp` into
one program, and drives both through `cpu_run_until()` exactly as the board harness does, in chunks
of mostly one instruction (1 in 8 chunks is 1..60 cycles). After every chunk it requires identical:

* cycle counter (so every instruction's and interrupt entry's cycle count),
* complete bus trace: every read, opcode fetch and write with address, data and the MAME-style
  timestamp (the cycle counter value the callback sees),
* A, B, X, SP, PC, CC whenever both have finished the same instruction (CC bits 7,6 forced to 1 in
  the reference: MAME's TAP/RTI store them, the 6801 reads them as 1).

Memory is random documented opcodes; registers start random with edge-case values ($00, $7F,
$80, $FF, $99, ...). Interrupt lines change at random between chunks: IRQ1, NMI edges, and the four
6801 internal sources (ICF/OCF/TOF/SCI), which the tile receives as IRQ2 with VSEL = the
highest-priority active one. Half of the streams insert random READY wait passes. In `irq` mode 6 %
of the opcodes are CLI/SEI/TAP/TPA/RTI/WAI/SWI.

| Campaign | Streams | Chunks | Register comparisons | Bus accesses compared | Failures |
|---|---|---|---|---|---|
| `opcodes 202 1000`: each of the 220 documented opcodes first, 1000 trials each | 220,000 | 659,975 | 575,498 | 4,148,619 | 0 |
| `random 20000 5000 2000` | 2,000 | 7,639,018 | 6,692,740 | 26,337,633 | 0 |
| `irq 50000 5000 2000` | 2,000 | 6,408,315 | 5,499,113 | 24,217,081 | 0 |

The table is the run with the registered pins (falling-edge outputs, single-edge read-data
capture); the bus device in `sim/rtlcpu.h` drives junk on `uio_in` at every edge but the capture
edge. Every documented opcode started a chunk in each campaign; vector reads show all of NMI, SWI, IRQ1
and the four IRQ2 vectors taken thousands of times, also out of WAI and right after CLI/TAP/RTI.
`lockstep undoc 1 40`: each of the 255 non-WAI opcode bytes from 40 random contexts finishes
and the program keeps running afterwards (0 hangs); it prints the undocumented opcodes' cycle
counts (table above).

Bugs found this way and fixed: read-data bit 7 was consumed in phase 15 while the device already
presented the next byte (now latched); the wrapper's WAI exit bookkeeping with a wait pass
right after the decision; and the MAME timestamp rules below.

MAME details the wrapper reproduces (`sim/rtlcpu.h`, bookkeeping only, not hardware): MAME adds
an instruction's cycles after its handler, checks interrupts only at the start of a
`cpu_run_until()` and inside CLI/TAP/RTI/WAI (CLI with I set and TAP execute the next instruction
inside their handler), and its WAI eats the rest of the run before adding its own 9 cycles. The
wrapper stops runs only where MAME's would end and timestamps each access with the counter value
MAME's callback would see.

### 2. System acceptance: the tile as the board's CPU (`sim/ttcpu.py`, `sim/systest.py`)

`sim/build.sh` also builds `libtt6801.dylib` with the same C API as `build/libm6801`;
`ttcpu.install("rtl")` points `ccc.board.CPU` at it from outside (no file in `ccc/` changed), so the
1228330 board model, its chips (Delco timer/IO, A/D, ports...) and the olds307_ccc engine run
unchanged with the tile as processor. `systest.py` runs key-on, crank at 0.5 s, idle in park, with
either backend, recording every bus access that reaches the chip models (cycle counter,
direction, address, data), samples every 0.1 s, codes and ALDL frames.

| Run | Software CPU (MAME) | tt6801 RTL |
|---|---|---|
| 3 s, cold crank and start | start (rpm >= 450) 2.199 s, no codes, 16,154 chip accesses | **identical trace** (byte-for-byte), same results |
| 60 s, start to warm closed-loop idle | start 2.199 s, closed loop from 44.599 s, 50-60 s: 681 rpm, M/C duty 116..144, no codes, 40 ALDL frames, 354,612 chip accesses, 62,896,501 E cycles | **identical trace** (byte-for-byte, 354,612 accesses, same E-cycle count); identical samples, codes and ALDL frames |

Simulation speed of the RTL backend: 0.32x real time (60 simulated seconds in 189 s wall, 1.006e9
tile clocks, ~5.3 M clocks/s on one core); MAME's core runs the same scenario at ~25x real time.

### 3. Template testbench (`test/`, cocotb + Icarus, RTL and gate level)

`test/test.py` is a bus device written against the pins only. It runs `test/prog.asm` (MUL, DAA,
ADDD/STD, loops, JSR/RTS, PSHB/PULB, LDX/STX/INX, CLI + IRQ1 served by an ISR with RTI, SWI,
LSR/ROR/ASR) with READY randomly low on 5 % of the passes, and checks the 16 result bytes (equal to
MAME's core running the same image), the E-cycle count to the final write (276 = MAME's count +
the 3 uncounted reset cycles), PH15 alignment, LIC pulses and the loopback (ui[7] toggled at
random, uo[7] checked one clock later). It samples the outputs 10 ns after each falling edge and
puts random junk on `uio_in` at every rising edge except the pass boundary, so it fails if the
tile used the read data anywhere but at that one edge.

* RTL: `cd hw/tt6801/test && make` -> PASS (done after 276 E cycles, 17 wait passes, 4,688
  loopback checks).
* Gate level, the netlists of `runs/n25s` (in `test/`) and `runs/n25g3`:
  `cp runs/n25s/final/pnl/tt_um_photon_cat_ccc6801.pnl.v test/gate_level_netlist.v && make GATES=yes
  PDK_ROOT=~/.ciel` -> PASS, same results and counts. (The first gate-level run failed the
  loopback check: the testbench sampled 1 ns after the falling edge, before the unit-delay clock
  tree and flop had switched. Sampling 10 ns after the edge fixed it; the RTL was not changed.)

### Running the tests

```
.venv/bin/python -m unittest tests.test_tt6801_lockstep tests.test_tt6801_system tests.test_tt6801_cocotb
TT6801_LONG=1 ...   # long lockstep campaign and the 50 s closed-loop system run
TT6801_GL=1  ...    # also the gate-level cocotb run (needs test/gate_level_netlist.v)
hw/tt6801/sim/build.sh && hw/tt6801/sim/build/lockstep irq 1 3000 40     # by hand
```

The tests skip cleanly without verilator (lockstep, system) or without iverilog/cocotb in
`hw/.venv` (cocotb). Default runtime is about 15 s after the one-time model build (~1 min);
the long mode takes about 4 minutes.

## GF180 timing (submitted layout)

OpenSTA on the final netlist and extracted SPEF of the submitted run, with `src/tt6801.sdc`
(0.25 ns clock uncertainty, 2.5 ns rise->fall duty uncertainty, 5 % derating), all nine
corners. The hardening target was CLOCK_PERIOD 60 (48 ns high), which max_ss misses by 8.4 ns on
the half-cycle path IR -> decode -> DU result -> DO output flop; the declared clock is the one met
at every corner:

| | ss 125C 3.0V | tt 25C 3.3V | ff -40C 3.6V |
|---|---|---|---|
| minimum clock high time (posedge -> falling-edge output flops) | 56.4 ns | 29.5 ns | 18.1 ns |
| minimum rising-to-rising period | 58.8 ns | 29.4 ns | 17.1 ns |
| minimum period with an 80 % high clock | 70.5 ns | 36.9 ns | 22.7 ns |
| falling edge to uo pin (max / min) | 8.3 / 5.6 ns | 4.3 / 2.9 ns | 2.5 / 1.7 ns |
| uio_in / READY setup before the rising edge | 15.2 ns | 7.7 ns | 4.3 ns |
| NMI / IRQ1 / IRQ2 / rst_n setup | 21.5 ns | 10.8 ns | 5.9 ns |
| VSEL / LBI setup | 3.9 / 0.6 ns | 1.9 / 0.2 ns | 0.9 / 0.2 ns |
| hold after the rising edge, any input | 1.8 ns (LBI; data 0.5) | 1.2 ns | 0.8 ns |
| internal hold slack (after the 0.25 ns uncertainty) | +1.21 ns | +0.46 ns | +0.14 ns |

Declared clock: 72 ns (13.89 MHz) with at least 57.6 ns high: +1.2 ns setup slack at max_ss.
The read turnaround is not covered by the SDC's input model (inputs at 65 % of the period, i.e.
before the falling edge that completes the address): with a zero-delay device phase 15's low time
must be at least 8.3 + 15.2 = 23.5 ns at ss (12 ns at tt) plus the device's and the TT mux's delays,
and the interrupt lines changed in the same low time need 21.5 ns at ss, so the device stretches
phase 15's low time (READY adds whole passes but does not shorten this). max_ss also reports 514 max-slew (worst 7.3 ns against
the 3 ns limit, on resizer fanout buffers inside the critical path; within the 10 ns liberty table
range) and one max-cap/max-fanout violation (the clock root buffer, 0.257 pF / 16 against 0.2 pF /
10); none on a clock pin.

## Hardening (sky130A, Tiny Tapeout 1x1)

**Current design (registered pins): `runs/n25s`**, `./harden.sh n25s` with `src/config.json` as is
(CLOCK_PERIOD 25, `src/tt6801.sdc` with the clock high 80 % = 20 ns, GRT_LAYER_ADJUSTMENTS
[0.99, 0.25, 0, 0, 0, 0]). `runs/p25r` (below) is the previous design with combinational outputs
and LibreLane's default SDC, kept for comparison.

| | `runs/p25r` (old RTL) | `runs/n25g3` (new RTL, SDC 70 % high) | **`runs/n25s` (new RTL, SDC 80 % high)** |
|---|---|---|---|
| Std cells / flip-flops / utilisation | 1,358 / 147 / 75.2 % | 1,403 / 163 / 78.6 % | 1,403 / 163 / 78.5 % |
| Magic DRC / route DRC / LVS / antenna | 0 / 0 / clean / 0 | 0 / 0 / clean / 0 | 0 / 0 / clean / 0 (6 diodes) |
| Detailed-routing iterations to 0 | 7 | 15 | 22 |
| Setup WS worst (max_ss) / nom_tt | +3.76 / +10.49 ns (default SDC) | **-0.72** / +5.70 ns | +1.23 / +5.72 ns |
| Hold WS worst (ff) | +0.134 ns | +0.111 ns | +0.106 ns |
| Max-slew violations nom_tt / max_ss; max-cap | 11 / 144; 0 | 12 / 225; 0 | 22 / 236; 1 (5 fF) |
| Pin STA, ss: clk -> uo / uio setup / hold | 15.2 ns (rising edge, combinational) / 8.7 / 0.08 ns | 1.8-2.2 / 4.9 / 0.16 ns | 1.8-2.3 / 4.9 / 0.19 ns |
| Minimum clock high / period, ss, raw STA | - / 15.7 ns | 14.9 / 17.2 ns | 15.5 / 17.7 ns |

Without the met1 layer adjustment (template value 0) detailed routing of the new RTL did not
converge (134 violations after 34 iterations); 0.15 stalled at 3. CTS sink clustering (size 30,
diameter 70) changed nothing measurable before routing and was dropped. The 70 % SDC fails at the
ss corner by 0.72 ns (step -> decode -> DU result -> DO output flop); every PIO setting the RP2040
uses has at least 20 ns high, hence the 80 % sign-off. Pin numbers: `pinsta.py` (OpenSTA, raw
corners, no uncertainty or derating).

### Previous design (combinational outputs)

Flow: LibreLane 3.0.17 in Docker (`ghcr.io/librelane/librelane:3.0.17`, colima on arm64), open_pdks
8afc8346a57fe1ab7934ba5a6056ea8b43078e71 (the ttsky PDK) from `ciel`. `harden.sh` reproduces
what `tt-gds-action` does: `src/config.json` merged with the keys `tt_tool.py --create-user-config`
adds for a 1x1 tile (DIE_AREA 0 0 161 111.52, the TT `tt_block_1x1_pg.def` template, VPWR/VGND,
RT_MAX_LAYER met4), then `python -m librelane --dockerized`. (`tt_tool.py` itself needs a git
checkout, which this project is not.) `src/config.json` is the TT template with three changes in
the user-editable part: CLOCK_PERIOD 25 (40 MHz) and post-global-route design repair with a 30 %
slew margin. The first column is the unmodified template, for reference.

```
cd hw/tt6801 && ./harden.sh final                                   # src/config.json as is (= runs/p25r)
./harden.sh wokwi '{"CLOCK_PERIOD": 20, "RUN_POST_GRT_DESIGN_REPAIR": 0, "DESIGN_REPAIR_MAX_SLEW_PCT": 20, "GRT_DESIGN_REPAIR_MAX_SLEW_PCT": 10}'   # = template
```

| | template config, 50 MHz (`runs/wokwi`) | 40 MHz (`runs/p25`) | **project config: 40 MHz + post-GRT repair (`runs/p25r`)** |
|---|---|---|---|
| Standard cells (excl. fill/decap) | 1,339: 147 flip-flops, 62 clock buffers, 160 timing-repair + 88 hold buffers | 1,339 | 1,358 |
| Cell area / core area / utilisation | 12,522 / 16,493 um2 / 75.9 % | 12,520 um2 / 75.9 % | 75.2 % |
| Magic DRC / route DRC / LVS / antenna | 0 / 0 / clean / 0 (3 diodes) | 0 / 0 / clean / 0 | 0 / 0 / clean / 0 |
| Setup WNS tt / ss (nom), worst of 9 corners | +7.33 / **-1.40**, **-1.63** (max_ss) | +10.53 / +2.44, +2.19 | +10.49 / +3.98, **+3.76** |
| Hold WNS, worst of 9 corners | +0.134 ns (ff) | +0.135 ns | +0.134 ns |
| Max-slew violations, nom tt / nom ss / max ss | 11 / 311 / 388 | 11 / 331 / 377 | 11 / 121 / 144 |
| Max-cap / max-fanout violations | 1 / 1 | 0 / 1 | 0 / 1 |
| GDS | `runs/wokwi/final/gds/tt_um_photon_cat_ccc6801.gds` | `runs/p25/final/gds/...` | `runs/p25r/final/gds/tt_um_photon_cat_ccc6801.gds` |

* Template config (50 MHz): the only setup violation at the slow corner is the combinational output
  path step -> decode -> DU -> DO pin (17.4 ns at ss against 20 ns minus the template's 4 ns output
  delay); register-to-register paths have margin. LibreLane's own checkers pass the run anyway, because
  they count setup only at typical corners and do not count slew.
* Project config (40 MHz, E = 2.5 MHz): setup and hold met at all nine corners. The remaining max-slew
  violations are on resizer-inserted fanout buffers; at the typical corner all 11 are the pins of one
  net (a `buf_1` on `ir[0]` driving 10 inputs: 0.84 ns against the 0.75 ns limit). They are not
  timing failures (the STA includes the slow transitions), but they are not zero.
* The yosys-only estimate (`synth/`, abc on the tt library) is 7,427 um2 for 985 cells; placement,
  CTS, hold and timing repair bring it to the numbers above. Density is not the limit: the tile has
  about 25 % free.

**Fits one tile: yes.** Full ISA, all interrupts, no subset needed.

Other PDKs (IHP sg13g2, GF180) were not attempted.

## Running the CCC firmware on the demo board

`rp2040/` contains the bus server for the TT demo board (RP2040; RP2350 demo board v3 compiled
only). See `rp2040/README.md`. The server:

* owns `clk` through three PIO state machines: one gives the 16 clocks of a pass and holds the
  clock low in phase 15 until the read data is on `uio_in` (so it needs no READY), two sample the
  outputs a calibrated delay after each falling edge;
* serves ROM/RAM on a fast path, and the 6801 on-chip registers and the 1228330 Delco chips (C
  ports of `ccc/onchip.py` and `ccc/ecm1228330.py`) on a slow path;
* rebuilds MAME's cycle accounting from the pins, so device time is exact E-cycle time at any
  clock;
* talks USB CDC in two modes:
  * **cosim**: the Python engine on the host, with a byte-identical I/O trace to the software
    emulator;
  * **bench**: a synthetic engine on the RP2040 (REF at a commanded rpm, A/D and switches), with
    M/C, EST, ISC, lamp and the ALDL stream reported over USB and mirrored on spare pins.

**Verified in simulation only.** No RP2040 or silicon was used. The simulation covers:

* the C sources compiled for the host against the Python models and MAME;
* the PIO program on a PIO emulator against the Verilated tile with a pad/mux delay model.

The estimated speed (M0+ emulator with a cycle model, not hardware) is 1.08x real time at
125 MHz and 1.15x at 133 MHz, 1.35-1.48x overclocked, 1.27x on an RP2350 at 150 MHz.
`rp2040/README.md` "Timing" gives the basis and the assumptions, and the first-silicon bring-up
procedure.

## Files

| Path | |
|---|---|
| `src/tt6801.v`, `src/project.v` | the core and the TT wrapper (`tt_um_photon_cat_ccc6801`) |
| `src/config.json`, `info.yaml`, `docs/info.md` | TT project files (template config unchanged) |
| `harden.sh`, `runs/` | LibreLane hardening and its runs |
| `synth/` | quick yosys area estimate |
| `sim/` | Verilator model, MAME-compatible wrapper, lockstep tester, `libtt6801`, system test |
| `test/` | template-style cocotb testbench (RTL and gate level), `prog.asm` |
| `rp2040/` | demo-board bus server: RP2040 firmware (PIO), host tools, simulators (`rp2040/README.md`) |

## Not tested / limitations

* No silicon, no FPGA, no RP2040: the bus server (`rp2040/`) is verified in simulation only.
* Gate-level simulation is zero-delay (`FUNCTIONAL`, unit delays); no SDF-annotated simulation.
* The 6801's on-chip peripherals are outside the tile by design; their models live in the bus
  device (in this repository: `ccc/onchip.py`).
* Undocumented opcodes differ from MAME (which traps most as illegal) and were not compared with a
  real 6801.
* The MAME-compatible accounting is a property of the simulation wrapper; on hardware the device
  simply counts E pulses.
