#!/bin/sh
# Build the Verilator model of the tile and
#   build/lockstep          RTL vs MAME 6801 lockstep tester (links core/m6801.cpp)
#   build/libtt6801.dylib   drop-in replacement for build/libm6801 (same C API), for ccc/board.py
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
# Needs the parent emulator (MAME 6801 core in core/ + third_party/mame-m6800): this directory is
# hw/tt6801/sim there; from a standalone tile checkout set CCC_EMULATOR to the emulator root.
ROOT="${CCC_EMULATOR:-$(cd "$HERE/../../.." && pwd)}"
B="${TT6801_BUILD:-$HERE/build}"; mkdir -p "$B"
SRC="$HERE/../src"
[ -f "$ROOT/build/tables.inc" ] || "$ROOT/core/build.sh"
VROOT="$(verilator --getenv VERILATOR_ROOT)"
verilator --cc -O3 -fno-dfg --x-assign fast --x-initial fast -Wno-fatal -Wno-DECLFILENAME \
  -CFLAGS "-O2 -fPIC" -Mdir "$B/obj" --top-module tt_um_photon_cat_ccc6801 "$HERE/public.vlt" "$SRC/project.v" "$SRC/tt6801.v" >/dev/null
make -s -C "$B/obj" -f Vtt_um_photon_cat_ccc6801.mk OPT_FAST="-O2 -fPIC" OPT_GLOBAL="-O2 -fPIC" \
  Vtt_um_photon_cat_ccc6801__ALL.a libverilated.a >/dev/null
CXX="${CXX:-c++}"
INC="-I$B/obj -I$VROOT/include -I$VROOT/include/vltstd"
LIBS="$B/obj/Vtt_um_photon_cat_ccc6801__ALL.a $B/obj/libverilated.a"
$CXX -std=c++17 -O2 -Wno-unused $INC -I"$ROOT" -I"$ROOT/build" -I"$ROOT/third_party/mame-m6800" \
  -o "$B/lockstep" "$HERE/lockstep.cpp" $LIBS -lpthread
case "$(uname)" in Darwin) EXT=dylib;; *) EXT=so;; esac
$CXX -std=c++17 -O2 -fPIC -shared $INC -o "$B/libtt6801.$EXT" "$HERE/capi.cpp" $LIBS -lpthread
echo "built $B/lockstep $B/libtt6801.$EXT"
