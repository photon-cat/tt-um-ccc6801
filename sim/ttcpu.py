"""The tt6801 tile as a CPU backend for the existing board harness (ccc/board.py), unchanged.

`TtCPU` has the interface of ccc.cpu.CPU but loads hw/tt6801/sim/build/libtt6801 (the Verilated
RTL plus bus device, same C API as build/libm6801). `install(backend, trace)` points
`ccc.board.CPU` at the chosen backend (monkeypatching the name the board module imported; nothing in
ccc/ is modified) and optionally records every callback-visible bus access as
(cycle counter, R/W, address, data) for trace comparison between backends.
"""
import ctypes as C
import struct
import sys
from pathlib import Path

from ccc import cpu as _cpu

HERE = Path(__file__).resolve().parent
LIB = HERE / "build" / ("libtt6801.dylib" if sys.platform == "darwin" else "libtt6801.so")


class TtCPU(_cpu.CPU):
    """ccc.cpu.CPU on the RTL model."""
    LIBPATH = LIB

    def __init__(self, read=None, write=None):
        lib = self.lib = C.CDLL(str(self.LIBPATH))
        page = C.POINTER(C.c_uint8 * 0x10000)
        for f in ("cpu_mem", "cpu_attr", "cpu_hits"):
            getattr(lib, f).restype = page
        lib.cpu_cycles.restype = C.c_uint64
        lib.cpu_run_until.argtypes = [C.c_uint64]
        for f in ("tt_clocks", "tt_passes", "tt_wait_passes"):
            getattr(lib, f).restype = C.c_uint64
        lib.cpu_clear()
        self.mem, self.attr, self.hits = (getattr(lib, f)().contents for f in ("cpu_mem", "cpu_attr", "cpu_hits"))
        self._cbs = _cpu.READ(read or (lambda a: 0xFF)), _cpu.WRITE(write or (lambda a, v: None))
        lib.cpu_callbacks(*self._cbs)

    @property
    def clocks(self):
        return self.lib.tt_clocks()


class Tracer:
    """Bus accesses that reach the host callbacks, packed (u64 cycles, u8 kind, u16 addr, u8 data)."""

    def __init__(self):
        self.buf = bytearray()
        self.n = 0
        self.lib = None

    def wrap(self, read, write):
        rec = struct.Struct("<QBHB")

        def r(a):
            v = read(a)
            self.buf += rec.pack(self.lib.cpu_cycles(), 0, a, v)
            self.n += 1
            return v

        def w(a, v):
            self.buf += rec.pack(self.lib.cpu_cycles(), 1, a, v)
            self.n += 1
            write(a, v)
        return r, w


def install(backend="rtl", tracer=None):
    """Make ccc.board build its CPU from `backend` ("rtl" or "mame")."""
    import ccc.board
    base = TtCPU if backend == "rtl" else _cpu.CPU

    class Traced(base):
        def __init__(self, read=None, write=None):
            if tracer is not None:
                read, write = tracer.wrap(read, write)
            super().__init__(read, write)
            if tracer is not None:
                tracer.lib = self.lib
    ccc.board.CPU = Traced
    return Traced


def records(buf):
    rec = struct.Struct("<QBHB")
    return [rec.unpack_from(buf, i) for i in range(0, len(buf), rec.size)]
