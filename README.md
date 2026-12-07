From the ccc-emulator project (emulating 1980s GM engine computers), built on the Tiny Tapeout GF180 Verilog template.

# Serial Bus In to MC6801 CPU Out: the GM C3 Engine Computer Processor in One Tile

This is a Motorola MC6801 compatible CPU that fits a single Tiny Tapeout tile on GF180. It runs the complete documented 6801 instruction set with the same cycle counts as the original part. To fit in one tile it is bit-serial: one 6801 bus cycle takes 16 clocks, and all memory and peripherals live outside the chip. An external device (the demo board RP2040, or an FPGA) receives each address one bit at a time and returns the data byte. The target is the firmware of GM's 1228746 "C3" fuel injection computer, but it will run any 6801 program.

The CPU is in src/tt6801.v. Pin names are in info.yaml. The bus protocol and design notes are in docs/design.md.

It has been checked in lockstep against the MAME 6801 core and has run the real engine computer firmware in simulation, cycle for cycle identical to the emulator. No silicon yet. Submitted to shuttle ttgf26e.

Clock: 13.89 MHz (72 ns period, high for at least 57.6 ns), the period static timing meets at every GF180 corner, giving E = 868 kHz; the bus server stretches the low time of phase 15 to answer reads. Bus timing per corner is in docs/info.md.

---

Build

1. **Clone.**

       git clone https://github.com/photon-cat/tt-um-ccc6801
       cd tt-um-ccc6801

2. **Install tools.** Mac: `brew install icarus-verilog`. Linux: `sudo apt install iverilog`. Windows: use WSL and follow Linux. Then:

       pip3 install -r test/requirements.txt

3. **Run.**

       cd test
       make

   It worked if the last line reads TESTS=1 PASS=1 FAIL=0.

Links

Tiny Tapeout: https://tinytapeout.com
3D view of the layout: https://photon-cat.github.io/tt-um-ccc6801/
Design notes: docs/design.md

Copyright 2026 Jacob Armstrong. Apache-2.0.
