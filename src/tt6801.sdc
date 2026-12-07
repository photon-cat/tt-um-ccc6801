# tt6801 timing constraints (PNR and sign-off), modelled on TinyQV's base.sdc
# (TinyTapeout/ttsky25a-tinyQV src/base.sdc) and on how the TT demo board's RP2040 drives the tile
# (../rp2040/README.md "Timing"). Standalone: it replaces LibreLane's scripts/base.sdc and uses the
# same environment variables for the library-related settings.
#
# Clock. The bus master generates clk itself (PIO side-set). Outputs are launched by the falling
# edge, so posedge -> negedge paths get the high time only; no internal path starts at the falling
# edge (the falling-edge flops drive only uo_out), so the low time constrains nothing inside the
# tile. The clock is specified with a high time of 80 % of CLOCK_PERIOD. GF180: hardened at
# CLOCK_PERIOD 60 (48 ns high); the half-cycle DO result path needs 56.4 ns high at max_ss, so the
# declared clock is 72 ns (57.6 ns high), met at all nine corners (docs/design.md "GF180 timing").
# The TT mux's large capacitance makes the duty cycle uncertain: 2.5 ns are taken off rise -> fall
# paths and 2 ns off fall -> rise paths (as TinyQV).
set period $::env(CLOCK_PERIOD)
create_clock [get_ports clk] -name clk -period $period -waveform [list 0 [expr 0.8 * $period]]
set clk_port [get_ports clk]
set clocks [get_clocks clk]
set_clock_uncertainty $::env(CLOCK_UNCERTAINTY_CONSTRAINT) $clocks
set_clock_uncertainty 2.5 -rise_from clk -fall_to clk
set_clock_uncertainty 2.0 -fall_from clk -rise_to clk
set_clock_transition $::env(CLOCK_TRANSITION_CONSTRAINT) $clocks
set_timing_derate -early [expr 1 - $::env(TIME_DERATING_CONSTRAINT) / 100.0]
set_timing_derate -late [expr 1 + $::env(TIME_DERATING_CONSTRAINT) / 100.0]
if { [info exists ::env(OPENLANE_SDC_IDEAL_CLOCKS)] && $::env(OPENLANE_SDC_IDEAL_CLOCKS) } {
    unset_propagated_clock [all_clocks]
} else {
    set_propagated_clock [all_clocks]
}

set_max_fanout $::env(MAX_FANOUT_CONSTRAINT) [current_design]
if { [info exists ::env(MAX_TRANSITION_CONSTRAINT)] } {
    set_max_transition $::env(MAX_TRANSITION_CONSTRAINT) [current_design]
}
if { [info exists ::env(MAX_CAPACITANCE_CONSTRAINT)] } {
    set_max_capacitance $::env(MAX_CAPACITANCE_CONSTRAINT) [current_design]
}

set inputs [get_ports {ui_in[*] uio_in[*] ena rst_n}]
set_driving_cell -lib_cell [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 0] \
    -pin [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 1] $inputs
set_driving_cell -lib_cell [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 0] \
    -pin [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 1] $clk_port
set_load [expr $::env(OUTPUT_CAP_LOAD) / 1000.0] [all_outputs]

# Inputs. The master changes uio_in (read data) and ui_in (READY, interrupts) while it holds the
# clock low in phase 15, at least one PIO setup delay before the rising edge, and leaves them
# alone for the whole following pass. Modelled as TinyQV does for inputs driven on the falling
# edge: arriving 65 % of the period after the previous rising edge (35 % setup window), held for
# at least 24 % of the period after it. rst_n: 1.5 ns as in TinyQV. This bounds the tile's input
# setup time only: the read turnaround in phase 15 (falling edge -> A15 out -> device -> uio_in)
# is the device's budget and needs phase 15's low time stretched (docs/info.md).
set_input_delay -clock $clocks -max [expr 0.65 * $period] [get_ports {ui_in[*] uio_in[*] ena}]
set_input_delay -clock $clocks -min [expr 0.24 * $period] [get_ports {ui_in[*] uio_in[*] ena}]
set_input_delay -clock $clocks 1.5 [get_ports rst_n]

# Outputs. Every uo_out pin is a falling-edge flip-flop; the master samples it a fixed, calibrated
# time after the falling edge (rp2040/README.md "Timing"), so the outputs are related to the
# falling edge with the small external delay TinyQV uses for uo_out. The clock -> output time this
# leaves (reported by STA) is the tile's part of the round trip. uio_out / uio_oe are constant 0.
set_output_delay -clock $clocks -clock_fall -max 1 [get_ports {uo_out[*]}]
set_output_delay -clock $clocks -clock_fall -min 1 [get_ports {uo_out[*]}]
set_output_delay -clock $clocks -max 1 [get_ports {uio_out[*] uio_oe[*]}]
set_output_delay -clock $clocks -min 1 [get_ports {uio_out[*] uio_oe[*]}]
