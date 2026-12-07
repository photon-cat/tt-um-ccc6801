# SPDX-FileCopyrightText: © 2026 Jacob Armstrong
# SPDX-License-Identifier: Apache-2.0
"""cocotb tests of tt_um_photon_cat_ccc6801 (RTL, or the gate-level netlist with GATES=yes).

The testbench is the bus device: it follows the serial bus protocol on the pins only (no internal
signals), so the same tests run on the hardened netlist.

test_program runs the self-checking program in prog.asm (bytes below) and checks the results it
stores, the bus cycle count, every bus access (address, direction, data) against the trace of
MAME's 6801 core running the same image, and the E/PH15/LIC/BT/loopback pins phase by phase.

Device timing used here: every output is launched by the falling clock edge of its phase, so the
testbench samples uo_out shortly after each falling edge. After the falling edge of phase 15 (PH15 =
uo_out[5] high) the full address (uo_out[0], LSB first over phases 0..15), write data (uo_out[1],
phases 8..15) and cycle type (uo_out[3:2]) are complete; the device performs the access and drives
the read data on uio_in for the pass-boundary rising edge only. At every other rising edge, and
after write and internal cycles, uio_in carries random junk (the tile captures it at that edge
alone, and ignores it after writes and internal cycles). READY (ui_in[0]) is held high except for a
few randomly stretched cycles; with READY low the data needs to be valid only at the edge where
READY is high again. ui_in[7] toggles at random and must come back on uo_out[7] one clock later
(loopback: captured at the rising edge, launched at the next falling edge).

Unknown (X/Z) pin values: the tile's registers are not all reset, so on the gate-level netlist the
pins may be unknown before reset has run its course. The testbench tolerates X only until it has
synchronised on the first PH15 after reset release (the end of the idle pass that follows reset);
from the first active pass on, any X/Z on any uo pin, in any phase, fails the test.
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, Timer

# prog.asm assembled with dasm (-f3); $F000-$F069 and the vectors at $FFF8
PROG = bytes.fromhex(
    "8e00ffce00808612c6343ded0086458b3819a702cc1234c3f00fdd8307978ac60a4f8b035a26fb9785bdf05b9786ce1000df8b"
    "de8b08df8d37c67f33d78f7f00870e8601b70f00968727fc0f3f86c3444647978986a5b70fff20fe48397c00877f0f003b865a"
    "97883b")
VECTORS = bytes.fromhex("f05df064f000f000")
# Expected $80-$8F (identical to MAME's 6801 core running the same image)
EXPECT = bytes.fromhex("03a88302431e3c015ad8d11000100100")
# E cycles from reset release to the done write. MAME's core (build/libm6801, run one instruction
# per call, IRQ1 raised by the write callback) starts the final STAA ext at cycle 270; its write is
# that instruction's 4th cycle (273), and the tile's reset sequence adds 3 cycles MAME does not
# count. The testbench raises IRQ1 before the pass boundary at which the tile decides on interrupts
# for the STAA's last cycle, so the interrupt is taken at the same instruction boundary as in MAME.
EXPECT_E = 270 + 3 + 3
# Every bus access of the program up to the done write, from MAME's 6801 core running the same
# image (one instruction per call, every address an I/O callback, IRQ1 = (last write to $0F00 != 0)):
# R/W, address, data. The tile's reads (BT 1 and 3) and writes (BT 2) must match it one for one;
# its internal cycles (BT 0) have no MAME counterpart.
GOLDEN = (
    "Rfffef0 Rffff00 Rf0008e Rf00100 Rf002ff Rf003ce Rf00400 Rf00580 Rf00686 Rf00712 Rf008c6 Rf00934 "
    "Rf00a3d Rf00bed Rf00c00 W008003 W0081a8 Rf00d86 Rf00e45 Rf00f8b Rf01038 Rf01119 Rf012a7 Rf01302 "
    "W008283 Rf014cc Rf01512 Rf01634 Rf017c3 Rf018f0 Rf0190f Rf01add Rf01b83 W008302 W008443 Rf01c07 "
    "Rf01d97 Rf01e8a W008ad1 Rf01fc6 Rf0200a Rf0214f Rf0228b Rf02303 Rf0245a Rf02526 Rf026fb Rf0228b "
    "Rf02303 Rf0245a Rf02526 Rf026fb Rf0228b Rf02303 Rf0245a Rf02526 Rf026fb Rf0228b Rf02303 Rf0245a "
    "Rf02526 Rf026fb Rf0228b Rf02303 Rf0245a Rf02526 Rf026fb Rf0228b Rf02303 Rf0245a Rf02526 Rf026fb "
    "Rf0228b Rf02303 Rf0245a Rf02526 Rf026fb Rf0228b Rf02303 Rf0245a Rf02526 Rf026fb Rf0228b Rf02303 "
    "Rf0245a Rf02526 Rf026fb Rf0228b Rf02303 Rf0245a Rf02526 Rf026fb Rf02797 Rf02885 W00851e Rf029bd "
    "Rf02af0 Rf02b5b W00ff2c W00fef0 Rf05b48 Rf05c39 R00fef0 R00ff2c Rf02c97 Rf02d86 W00863c Rf02ece "
    "Rf02f10 Rf03000 Rf031df Rf0328b W008b10 W008c00 Rf033de Rf0348b R008b10 R008c00 Rf03508 Rf036df "
    "Rf0378d W008d10 W008e01 Rf03837 W00ff00 Rf039c6 Rf03a7f Rf03b33 R00ff00 Rf03cd7 Rf03d8f W008f00 "
    "Rf03e7f Rf03f00 Rf04087 R008700 W008700 Rf0410e Rf04286 Rf04301 Rf044b7 Rf0450f Rf04600 W0f0001 "
    "W00ff47 W00fef0 W00fd01 W00fc10 W00fb01 W00fa00 W00f9c0 Rfff8f0 Rfff95d Rf05d7c Rf05e00 Rf05f87 "
    "R008700 W008701 Rf0607f Rf0610f Rf06200 R0f0001 W0f0000 Rf0633b R00f9c0 R00fa00 R00fb01 R00fc10 "
    "R00fd01 R00fef0 R00ff47 Rf04796 Rf04887 R008701 Rf04927 Rf04afc Rf04b0f Rf04c3f W00ff4d W00fef0 "
    "W00fd01 W00fc10 W00fb01 W00fa00 W00f9d0 Rfffaf0 Rfffb64 Rf06486 Rf0655a Rf06697 Rf06788 W00885a "
    "Rf0683b R00f9d0 R00fa00 R00fb01 R00fc10 R00fd01 R00fef0 R00ff4d Rf04d86 Rf04ec3 Rf04f44 Rf05046 "
    "Rf05147 Rf05297 Rf05389 W0089d8 Rf05486 Rf055a5 Rf056b7 Rf0570f Rf058ff W0fffa5 "
).split()


def bits(sig):
    """The signal's value as a string of 0/1 (MSB first); X/Z raise (caller decides when)."""
    s = str(sig.value)
    if any(c not in "01" for c in s):
        raise ValueError(s)
    return int(s, 2)


class BusDevice:
    """Pin-level bus device: memory + IRQ1 latch at $0F00 + done flag at $0FFF."""

    def __init__(self, dut, mem, seed=6801, wait_p=0.05):
        self.dut, self.mem = dut, mem
        self.rng = random.Random(seed)
        self.wait_p = wait_p
        self.irq1 = 0
        self.nmi = 0
        self.trace = []             # (R|W, addr, data) of active passes with BT != 0
        self.kinds = []             # BT of every active pass
        self.e_pulses = self.fetches = self.lic = self.waits = self.lb_checked = 0
        self.done_e = None

    async def reset(self, clocks=20):
        dut = self.dut
        dut.ena.value = 1
        dut.ui_in.value = 1 | self.nmi << 2
        dut.uio_in.value = 0xFF
        dut.rst_n.value = 0
        await ClockCycles(dut.clk, clocks)
        dut.rst_n.value = 1
        self.ph = None              # synchronised on the first PH15 after reset release
        self.lbi = 0                # ui_in[7] at the last rising edge
        self.ready = 1              # this pass is active (READY seen high at the last boundary)
        self.addr = self.data = 0
        self.e_prev = 0

    def _ui(self, lb):
        return self.ready | self.irq1 << 1 | self.nmi << 2 | lb << 7

    async def run(self, passes, stop=lambda: False):
        dut, rng = self.dut, self.rng
        n = 0
        while n < passes and not stop():
            await FallingEdge(dut.clk)
            await Timer(10, unit="ns")              # outputs: clock -> Q after the falling edge (the
                                                    # gate-level netlist's unit delays: clock tree + flop)
            lb = rng.getrandbits(1)
            if self.ph is None:                     # before synchronisation: X allowed, PH15 = 1 only
                if str(dut.uo_out.value)[2] == "1":  # uo_out[5]
                    self.ph = 0                     # the next sample is phase 0 of an active pass
                self.lbi = lb
                dut.ui_in.value = self._ui(lb)
                dut.uio_in.value = 0xFF
                continue
            try:
                uo = bits(dut.uo_out)
                assert bits(dut.uio_oe) == 0
            except ValueError as x:
                raise AssertionError(f"unknown value on the pins in phase {self.ph}: uo_out={x}") from None
            ph, active = self.ph, self.ready
            assert (uo >> 7) == self.lbi, "loopback"
            self.lb_checked += 1
            self.lbi = lb
            bnd = uo >> 5 & 1
            assert bnd == (ph == 15), "PH15 out of step"
            e = uo >> 4 & 1
            assert e == (active and ph < 8), f"E = {e} in phase {ph} of an {'active' if active else 'idle'} pass"
            if e and not self.e_prev:
                self.e_pulses += 1
            self.e_prev = e
            self.addr |= (uo & 1) << ph
            if ph >= 8:
                self.data |= (uo >> 1 & 1) << (ph - 8)
            if not bnd:
                self.ph += 1
                dut.ui_in.value = self._ui(lb)
                dut.uio_in.value = rng.getrandbits(8)   # junk: captured only at the edge ending phase 15
                continue
            kind = uo >> 2 & 3
            self.lic += uo >> 6 & 1
            addr, data, mem = self.addr, self.data, self.mem
            if active:                              # perform this pass's bus cycle
                self.kinds.append(kind)
                if kind in (1, 3):
                    self.fetches += kind == 3
                    rd = mem[addr]
                    self.trace.append(("R", addr, rd))
                else:
                    rd = rng.getrandbits(8)         # after a write / internal cycle: don't care
                    if kind == 2:
                        self.trace.append(("W", addr, data))
                        mem[addr] = data
                        if addr == 0x0F00:
                            self.irq1 = int(data != 0)
                        elif addr == 0x0FFF and data == 0xA5:
                            self.done_e = self.e_pulses
            else:
                assert kind == 0, f"BT = {kind} in an idle pass"
                assert not uo >> 6 & 1, "LIC in an idle pass"
            self.ready = 0 if rng.random() < self.wait_p else 1   # occasional wait pass
            self.waits += 1 - self.ready
            dut.ui_in.value = self._ui(lb)
            dut.uio_in.value = rd if self.ready else rng.getrandbits(8)
            self.addr = self.data = 0
            self.ph = 0
            n += 1


def fmt(t):
    return f"{t[0]}{t[1]:04x}{t[2]:02x}"


@cocotb.test()
async def test_program(dut):
    mem = bytearray(0x10000)
    mem[0xF000:0xF000 + len(PROG)] = PROG
    mem[0xFFF8:0x10000] = VECTORS
    clock = Clock(dut.clk, 100, unit="ns")          # 10 MHz: E = 625 kHz
    cocotb.start_soon(clock.start())
    bus = BusDevice(dut, mem)
    await bus.reset()
    await bus.run(2000, stop=lambda: bus.done_e is not None)
    assert bus.done_e is not None, "program did not finish"
    dut._log.info("done after %d E cycles (%d wait passes), %d bus accesses, %d opcode fetches, %d LIC "
                  "pulses, %d loopback checks, results %s", bus.done_e, bus.waits, len(bus.trace),
                  bus.fetches, bus.lic, bus.lb_checked, mem[0x80:0x90].hex())
    got = [fmt(t) for t in bus.trace]
    for i, (g, m) in enumerate(zip(got, GOLDEN)):
        assert g == m, f"bus access {i}: tile {g}, MAME {m} (previous: {got[max(0, i - 4):i]})"
    assert len(got) == len(GOLDEN), (len(got), len(GOLDEN))
    assert bus.kinds[:3] == [1, 1, 3], bus.kinds[:3]   # reset: R $FFFE, R $FFFF, fetch at the vector
    assert bytes(mem[0x80:0x90]) == EXPECT, mem[0x80:0x90].hex()
    assert bus.done_e == EXPECT_E, bus.done_e
    assert bus.e_pulses == len(bus.kinds), (bus.e_pulses, len(bus.kinds))   # one 8-clock E per active pass
    assert bus.lic == bus.fetches + 1   # every opcode fetch ends a unit, plus the cycle IRQ1 replaced

