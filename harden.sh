#!/bin/sh
# Harden tt_um_photon_cat_ccc6801 for one Tiny Tapeout sky130 tile with LibreLane 3.0.17 in Docker, the way
# tt-gds-action (ttsky) does: src/config.json (TT template) merged with what
# `tt_tool.py --create-user-config` adds (DESIGN_NAME, VERILOG_FILES, DIE_AREA of a 1x1 tile,
# the TT 1x1 DEF template, power pins, met4 routing limit), then `python -m librelane --dockerized`.
# Needs: hw/.venv with librelane==3.0.17, docker (colima), hw/_ext/tt-support-tools (for the DEF),
# PDK in ~/.ciel (open_pdks 8afc8346a57fe1ab7934ba5a6056ea8b43078e71, the ttsky one).
#   ./harden.sh [TAG] [EXTRA_JSON]     e.g. ./harden.sh p20 '{"CLOCK_PERIOD": 20}'
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
HW="$(cd "$HERE/.." && pwd)"
TAG="${1:-wokwi}"
EXTRA="${2:-}"
cd "$HW"
.venv/bin/python - "$HERE" "$EXTRA" <<'PY'
import json, re, sys
here, extra = sys.argv[1], (json.loads(sys.argv[2]) if sys.argv[2] else {})
def load(p):   # the TT config files repeat the "//" comment key; keep the last value of others
    return json.loads(open(p).read())
cfg = load(f"{here}/src/config.json")
cfg.pop("//", None)
user = {
    "DESIGN_NAME": "tt_um_photon_cat_ccc6801",
    "VERILOG_FILES": ["dir::project.v", "dir::tt6801.v"],
    "DIE_AREA": "0 0 161 111.52",
    "FP_DEF_TEMPLATE": "dir::../../_ext/tt-support-tools/tech/sky130A/def/tt_block_1x1_pg.def",
    "VDD_PIN": "VPWR",
    "GND_PIN": "VGND",
    "RT_MAX_LAYER": "met4",
}
cfg.update(user)
cfg.update(extra)
json.dump(user, open(f"{here}/src/user_config.json", "w"), indent=2)
json.dump(cfg, open(f"{here}/src/config_merged.json", "w"), indent=2)
PY
rm -rf "$HERE/runs/$TAG"; mkdir -p "$HERE/runs/$TAG"
.venv/bin/python -m librelane --docker-no-tty --dockerized --pdk-root "$HOME/.ciel" \
  --run-tag "$TAG" --force-run-dir "$HERE/runs/$TAG" "$HERE/src/config_merged.json"
