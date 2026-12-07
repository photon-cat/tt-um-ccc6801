/*
 * Copyright (c) 2026 Jacob Armstrong
 * SPDX-License-Identifier: Apache-2.0
 *
 * Tiny Tapeout wrapper for tt6801, an MC6801-instruction-set CPU with a serial bus.
 * Pinout (see ../docs/info.md and ../README.md):
 *   ui_in[0]  READY   next pass may run; read data valid on uio_in
 *   ui_in[1]  IRQ1    level, active high, vector $FFF8
 *   ui_in[2]  NMI     rising edge, vector $FFFC
 *   ui_in[3]  IRQ2    level, active high, vector $FFF0 + 2*VSEL (timer / SCI sources)
 *   ui_in[5:4] VSEL   IRQ2 vector select: 0 $FFF0 SCI, 1 $FFF2 TOF, 2 $FFF4 OCF, 3 $FFF6 ICF
 *   ui_in[7]  LBI     loopback input (timing calibration), echoed on uo_out[7]
 *   uio_in[7:0] D     read data (all uio pins are inputs), captured at the rising edge ending phase 15
 *   uo_out[0] AO      serial address of the next bus cycle, LSB first, phases 0..15
 *   uo_out[1] DO      serial write data, LSB first, phases 8..15
 *   uo_out[3:2] BT    next bus cycle type: 0 internal, 1 read, 2 write, 3 opcode fetch
 *   uo_out[4] E       high in phases 0..7 of every active pass (one pulse per E cycle)
 *   uo_out[5] PH15    high in the last clock of every pass (READY is sampled at its end)
 *   uo_out[6] LIC     the active pass is the last cycle of an instruction
 *   uo_out[7] LBO     ui_in[7] captured at a rising edge, launched at the next falling edge
 * Every uo_out pin is a flip-flop clocked by the FALLING edge: the value of phase ph appears
 * clock -> Q after the falling edge inside phase ph and holds until the next falling edge.
 */
`default_nettype none

module tt_um_photon_cat_ccc6801 (
    input  wire [7:0] ui_in,    // Dedicated inputs
    output wire [7:0] uo_out,   // Dedicated outputs
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
    input  wire       ena,      // always 1 when the design is powered, so you can ignore it
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
);

  wire       ao, dout, e_out, bnd, lic;
  wire [1:0] btype;

  tt6801 cpu (
      .clk    (clk),
      .rst_n  (rst_n),
      .ready  (ui_in[0]),
      .irq1   (ui_in[1]),
      .nmi    (ui_in[2]),
      .irq2   (ui_in[3]),
      .vsel   (ui_in[5:4]),
      .din    (uio_in),
      .ao     (ao),
      .dout   (dout),
      .btype  (btype),
      .e_out  (e_out),
      .bnd_out(bnd),
      .lic    (lic)
  );

  // Latency-calibration loopback: ui_in[7] is captured at the rising edge like the read data and
  // launched on uo_out[7] at the falling edge like every other output, so the bus master can
  // measure its input setup and clock-to-output round trip through the TT mux on real silicon.
  reg lb_in, lb_out;
  always @(posedge clk) lb_in <= ui_in[7];
  always @(negedge clk) lb_out <= lb_in;

  assign uo_out  = {lb_out, lic, bnd, e_out, btype, dout, ao};
  assign uio_out = 8'h00;
  assign uio_oe  = 8'h00;

  wire _unused = &{ena, ui_in[6], 1'b0};

endmodule
