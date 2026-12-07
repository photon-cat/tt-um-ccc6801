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
before the rising edge that ends phase 15. The tile captures uio[7:0], READY (ui[0]) and the
interrupt lines only at that edge. READY = 0 inserts an idle pass (no E cycle), so a slow device
can either drive READY or simply hold the clock low in phase 15 (the RP2040 provides the clock
itself). The clock may be asymmetric: the tile needs a minimum high time, the low time is free.
After reset the tile reads the vector at $FFFE/$FFFF and starts.

A minimal test: hold READY=1, return $01 (NOP) for every read except $FFFE/$FFFF, and watch an
opcode fetch (BT=3) every second pass with the address counting up by one. The tile is signed off
at 40 MHz with the clock high for 20 ns of the 25 ns period (E = 2.5 MHz).

## External hardware

A memory + I/O server on the bidirectional and output pins: the demo board RP2040 (bus server in
hw/tt6801/rp2040/, verified in simulation only), an FPGA, or any microcontroller fast enough for
the wanted E rate.
