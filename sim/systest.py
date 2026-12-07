"""System acceptance run: the open CCC firmware on the 1228330 board model with the olds307_ccc
engine, CPU = MAME's 6801 core ("mame") or the tt6801 RTL tile ("rtl"); chips and engine unchanged.

    python hw/tt6801/sim/systest.py --backend rtl --seconds 20 --out /tmp/rtl.json --trace /tmp/rtl.bin

Scenario (as tests/test_ccc_open.py DriveTest): key on at 0 s, crank at 0.5 s, then idle in park.
Writes a JSON summary (start time, closed-loop time, rpm / duty / codes samples every 0.1 s, ALDL
frames, errors, speed) and optionally the callback-visible bus trace.
"""
import argparse
import json
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import ttcpu  # noqa: E402


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--backend", choices=("rtl", "mame"), default="rtl")
    ap.add_argument("--seconds", type=float, default=6.0)
    ap.add_argument("--out", required=True)
    ap.add_argument("--trace")
    a = ap.parse_args(argv)

    tracer = ttcpu.Tracer() if a.trace else None
    ttcpu.install(a.backend, tracer)
    from ccc.run import build, sample
    from engine import DriveCycle

    ecm, eng = build("1228330", "open", thermal_mass_scale=0.1, aldl_mode="10k")
    DriveCycle([(0.0, "key", "on"), (0.5, "key", "start")]).apply(eng)
    rows = []

    def snap(b):
        r = sample(b, eng)
        s = b.state()
        r["duty"] = s.get("duty")
        r["codes_now"] = " ".join(str(c) for c in s.get("codes_now", []))
        rows.append(r)
    ecm.add_sampler(0.1, snap)
    t0 = time.time()
    ecm.run(a.seconds)
    wall = time.time() - t0
    st = ecm.state()
    start = next((r["t"] for r in rows if r["rpm"] >= 450), None)
    cl = next((r["t"] for r in rows if r["closed_loop"]), None)
    frames = ecm.frames()
    out = {
        "backend": a.backend, "seconds": a.seconds, "wall_s": round(wall, 2),
        "speed_x_realtime": round(a.seconds / wall, 3), "e_cycles": ecm.cpu.cycles,
        "errors": ecm.errors, "resets": ecm.resets, "unknown": {"%s %04X" % k: v for k, v in ecm.unknown.items()},
        "start_t": start, "closed_loop_t": cl, "codes": st.get("codes"), "codes_now": st.get("codes_now"),
        "lamp": st.get("lamp"), "rows": rows,
        "aldl_frames": [[round(t, 4), {k: v for k, v in f.items() if isinstance(v, (int, float, str, bool, list))}]
                        for t, f in frames],
        "trace_records": tracer.n if tracer else 0,
    }
    if a.backend == "rtl":
        out["clocks"] = ecm.cpu.clocks
    Path(a.out).write_text(json.dumps(out, indent=1, default=str))
    if tracer:
        Path(a.trace).write_bytes(bytes(tracer.buf))
    print(json.dumps({k: v for k, v in out.items() if k not in ("rows", "aldl_frames")}))


if __name__ == "__main__":
    main()
