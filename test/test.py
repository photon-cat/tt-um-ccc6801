# SPDX-FileCopyrightText: © 2026 Jacob Armstrong
# SPDX-License-Identifier: Apache-2.0
"""cocotb test of tt_um_photon_cat_ccc6801 (RTL, or the gate-level netlist with GATES=yes).

The testbench is the bus device: it follows the serial bus protocol on the pins only (no internal
signals), so the same test runs on the hardened netlist. It runs the self-checking program in
prog.asm (bytes below) and checks the results it stores, the bus cycle count, and the E/PH15/LIC
status pins.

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


XBITS = []


def u(sig, record=True):
    """Integer value; X/Z bits read as 0 and are recorded (checked below for the status pins)."""
    s = str(sig.value)
    if record and any(c not in "01" for c in s):
        XBITS.append(s)
    return int("".join(c if c in "01" else "0" for c in s), 2)


@cocotb.test()
async def test_program(dut):
    mem = bytearray(0x10000)
    mem[0xF000:0xF000 + len(PROG)] = PROG
    mem[0xFFF8:0x10000] = VECTORS
    clock = Clock(dut.clk, 100, unit="ns")          # 10 MHz: E = 625 kHz
    cocotb.start_soon(clock.start())
    dut.ena.value = 1
    irq1 = 0
    dut.ui_in.value = 1                             # READY
    dut.uio_in.value = 0xFF
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 20)
    dut.rst_n.value = 1

    rng = random.Random(6801)
    addr = data = 0
    ph = None                                       # synchronised on the first PH15
    e_pulses = 0
    e_prev = 0
    fetches = lic = 0
    done_e = None
    waits = 0
    ready = 1
    rd = 0xFF                                       # read data for the coming capture edge
    lbi = [0, 0]                                    # ui_in[7] at the last two rising edges
    lb_checked = 0
    for _ in range(16 * 2000):
        await FallingEdge(dut.clk)
        await Timer(10, unit="ns")                  # outputs: clock -> Q after the falling edge (the
                                                    # gate-level netlist's unit delays: clock tree + flop)
        uo = u(dut.uo_out, ph is not None)
        assert u(dut.uio_oe) == 0
        if ph is not None:                          # uo7 = ui7 captured at the last rising edge
            assert (uo >> 7) == lbi[-1], "loopback"
            lb_checked += 1
        bnd = uo >> 5 & 1
        lb = rng.getrandbits(1)
        lbi = [lbi[-1], lb]
        if ph is None:
            dut.ui_in.value = 1 | lb << 7
            if bnd:
                ph = 0                              # the next sample is phase 0
                dut.uio_in.value = 0xFF
            continue
        e = uo >> 4 & 1
        if e and not e_prev:
            e_pulses += 1
        e_prev = e
        addr |= (uo & 1) << ph
        if ph >= 8:
            data |= (uo >> 1 & 1) << (ph - 8)
        assert bnd == (ph == 15), "PH15 out of step"
        if bnd:
            kind = uo >> 2 & 3
            lic += uo >> 6 & 1
            if ready:                               # an active pass: perform its bus cycle
                if kind in (1, 3):
                    fetches += kind == 3
                    rd = mem[addr]
                else:
                    rd = rng.getrandbits(8)         # after a write / internal cycle: don't care
                    if kind == 2:
                        mem[addr] = data
                        if addr == 0x0F00:
                            irq1 = int(data != 0)
                        elif addr == 0x0FFF and data == 0xA5:
                            done_e = e_pulses
            ready = 0 if rng.random() < 0.05 else 1   # occasional wait pass
            waits += 1 - ready
            dut.ui_in.value = ready | irq1 << 1 | lb << 7
            dut.uio_in.value = rd if ready else rng.getrandbits(8)
            addr = data = 0
            ph = 0
            if done_e is not None:
                break
        else:
            ph += 1
            dut.ui_in.value = ready | irq1 << 1 | lb << 7
            dut.uio_in.value = rng.getrandbits(8)   # junk: captured only at the edge ending phase 15
    assert done_e is not None, "program did not finish"
    dut._log.info("done after %d E cycles (%d wait passes), %d opcode fetches, %d LIC pulses, %d loopback "
                  "checks, results %s", done_e, waits, fetches, lic, lb_checked, mem[0x80:0x90].hex())
    assert bytes(mem[0x80:0x90]) == EXPECT, mem[0x80:0x90].hex()
    assert done_e == EXPECT_E, done_e
    status_x = [x for x in XBITS if any(c not in "01" for c in x[:4])]   # uo_out[7:4]: LIC PH15 E, 0
    assert not status_x, status_x[:3]
    assert lic == fetches + 1   # every opcode fetch ends a unit, plus the cycle IRQ1 replaced
