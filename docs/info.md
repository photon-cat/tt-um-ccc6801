<!---
This file is used to generate the project datasheet (Tiny Tapeout format).
-->

## How it works

tt6801 is a CPU that executes the Motorola MC6801/6803 instruction set: all documented opcodes,
with the condition codes and the bus cycle count of every instruction equal to the 6801 cycle table
(the one MAME uses). It is the processor of the GM "CCC" engine control modules, and it was
verified against MAME's 6801 core running that firmware.

To fit one tile it is bit-serial: every register (A, B, X, SP, PC and a temporary T) is a shift ring
that rotates one bit per clock. 16 clocks form a *pass*; one active pass is one 6801 E cycle, so
E = clk / 16. In each pass an address adder produces the address of the next bus cycle and a data
adder does the ALU work on the data of the current one.

The 6801's on-chip peripherals (ports, timer, serial interface, the 128 bytes of RAM) are **not** in
the tile: all of them, like memory, are served by an external bus device (the demo board RP2040, an
FPGA or a microcontroller), which sees every bus cycle including the on-chip register addresses.
The device also provides the interrupt lines: IRQ1 ($FFF8), NMI ($FFFC, edge) and a second maskable
request IRQ2 whose vector is chosen with VSEL ($FFF0 + 2*VSEL, i.e. SCI, TOF, OCF or ICF of the
6801). SWI, WAI and RTI behave as on the 6801, including the one-instruction interrupt delay after
CLI and TAP.

Undocumented opcodes do not trap: each behaves as its neighbour in the opcode map (see docs/design.md), and
all of them terminate.

## How to test

The tile is a bus master on a serial bus. Per pass (phase 0..15, PH15 = uo[5] high in phase 15):

- uo[0] AO: address of the next bus cycle, bit *ph* in phase *ph* (LSB first);
- uo[1] DO: write data, bit *ph*-8 in phases 8..15;
- uo[3:2] BT: type of that cycle: 0 internal, 1 read, 2 write, 3 opcode fetch;
- uo[4] E: high in phases 0..7 of an active pass; uo[6] LIC: last cycle of an instruction;
- uo[7] LBO: ui[7] (LBI) as captured at the previous rising edge (timing calibration loopback).

All uo pins are flip-flops on the *falling* clock edge: phase *ph*'s value appears shortly after
the falling edge inside phase *ph* and holds for one full clock. After phase 15's falling edge the
address is complete: the device performs the access and presents the read data on uio[7:0]
before the rising edge that ends phase 15. The tile uses uio[7:0], READY (ui[0]), IRQ1, IRQ2 and
VSEL only at that edge. READY = 0 inserts an idle pass (no E cycle); during it the pins do not
repeat the request, so the device must latch the address/type/data of the last active pass and
return that read data at the edge where it raises READY again. NMI is sampled at *every* rising
edge (a low-to-high change between any two edges is an NMI), so change NMI, like the other
inputs, only while the clock is low in phase 15. Reset is synchronous: rst_n must be low for at
least one rising clock edge (a reset pulse while the clock is stopped is not seen; use 16 clocks).
After reset the tile reads the vector at $FFFE/$FFFF and starts.

Timing (GF180 sign-off STA of the submitted layout, worst of the RC corners, including 0.25 ns
clock uncertainty and 5 % derating; tile pins only, without the TT mux and pads):

| | ss 125C 3.0V | tt 25C 3.3V | ff -40C 3.6V |
|---|---|---|---|
| minimum clock high time | 56.4 ns | 29.5 ns | 18.1 ns |
| minimum rising-to-rising period | 58.8 ns | 29.4 ns | 17.1 ns |
| minimum period with an 80 % high clock | 70.5 ns | 36.9 ns | 22.7 ns |
| falling edge to uo valid (max / min) | 8.3 / 5.6 ns | 4.3 / 2.9 ns | 2.5 / 1.7 ns |
| uio / READY setup before the rising edge | 15.2 ns | 7.7 ns | 4.3 ns |
| NMI / IRQ1 / IRQ2 / rst_n setup | 21.5 ns | 10.8 ns | 5.9 ns |
| hold after the rising edge (any input) | 1.8 ns | 1.2 ns | 0.8 ns |

The declared clock is 13.89 MHz: 72 ns with the clock high for at least 57.6 ns (met at every
corner; E = 868 kHz with READY=1). The low time inside the tile needs only a few ns, but in phase
15 the device has to answer within it: the address is complete only after the falling edge, so
phase 15's low time must be at least clock-to-output + read-data setup + the device's own and the
mux delays (23.5 ns at ss, 12 ns at tt for a zero-delay device; the interrupt lines, changed in
the same low time, need 21.5 / 10.8 ns). A free-running 80/20 clock does not leave that at the
slow corner, so the device stretches the low time of phase 15 (the RP2040 owns the clock); READY
gives a slow device whole extra passes but does not remove this minimum. With the minimum high
time in every phase and phase 15 stretched, E reaches about 1.04 MHz at the slow corner and about
2 MHz at the typical corner. The loopback (LBI -> LBO) measures the round trip, but LBI's own setup
time is near 0: it does not bound the read-data and READY setup in this table.

A minimal test: hold READY=1, return $01 (NOP) for every read except $FFFE/$FFFF, and watch an
opcode fetch (BT=3) every second pass with the address counting up by one.

Known differences from a 6801 and caveats: LIC does not pulse for WAI (it next pulses at the end of
the interrupt entry); the undocumented immediate stores ($8F, $CF, $CD) write their high byte over
the operand byte and the low byte to a stray address, and take one operand byte (MAME: two), so the
next byte is executed as an opcode; TAP and CLI (with I set) defer
NMI as well as IRQ by one instruction; A, B, X and SP are not reset and may change during a warm
reset.

## External hardware

A memory + I/O server on the bidirectional and output pins: the demo board RP2040 (bus server in
hw/tt6801/rp2040/, verified in simulation only), an FPGA, or any microcontroller fast enough for
the wanted E rate.
