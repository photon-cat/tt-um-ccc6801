/*
 * tt6801: a bit-serial MC6801-instruction-set CPU core for one Tiny Tapeout tile.
 * Copyright (c) 2026 Jacob Armstrong. SPDX-License-Identifier: Apache-2.0
 *
 * Architecture (see ../README.md for the full description and bus timing):
 *  - Every register is a circulating shift ring that rotates one bit per clock, LSB first:
 *    A, B (8 bit), X, SP, PC, T (16 bit). A "pass" is 16 clocks (phase ph = 0..15); in a pass a
 *    16-bit ring presents bits 0..15 at [0], an 8-bit ring presents its bits twice.
 *    A ring holds its value by recirculating; writing it means feeding a new bit stream in.
 *  - One active pass = one 6801 E cycle. Two bit-serial adders work in every pass:
 *    the address unit (AU) produces the address of the NEXT bus cycle (S = src + offset, and a
 *    write-back S+1 / S-1 / S into PC, SP, X or T); the data unit (DU) does the ALU work on the
 *    data of THIS bus cycle (read data from uio_in) and produces the write data (DO pin).
 *  - 8-bit DU operations run in phases 8..15, 16-bit ones in phases 0..15 (low byte first).
 *  - Sequencing: opcode register IR + step counter, decoded combinationally (no microcode ROM).
 *    The number of active passes per instruction equals the MC6801 / MAME cycle table.
 *
 * Bus (one pass per E cycle, see README "Bus protocol"). All outputs are flip-flops launched by
 * the falling clock edge of the phase they belong to; all inputs are used at rising edges only.
 *  - ao     : address of the next bus cycle, serial, bit ph in phase ph (LSB first)
 *  - dout   : write data of the next bus cycle, bit (ph-8) in phases 8..15
 *  - btype  : type of the next bus cycle: 0 internal, 1 read, 2 write, 3 opcode fetch
 *  - din    : read data of the next bus cycle, parallel, captured at the pass boundary (the
 *             rising edge that ends phase 15) and used from there for the whole next pass
 *  - ready  : sampled at the pass boundary; 1 = the next pass is an active (E) cycle
 */
`default_nettype none

module tt6801 (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       ready,     // next pass may run (read data valid)
    input  wire       irq1,      // level, vector $FFF8, masked by I
    input  wire       nmi,       // rising edge, vector $FFFC
    input  wire       irq2,      // level, vector $FFF0 + 2*vsel, masked by I, below IRQ1
    input  wire [1:0] vsel,
    input  wire [7:0] din,       // read data
    output wire       ao,        // serial address out
    output wire       dout,      // serial write data out
    output wire [1:0] btype,     // next bus cycle type
    output wire       e_out,     // E: high in phases 0..7 of an active pass
    output wire       bnd_out,   // high in the last clock (phase 15) of every pass
    output wire       lic        // active pass is the last cycle of an instruction
);
  // ------------------------------------------------------------------ phase / pass control
  reg [3:0] ph;
  reg       act;                       // current pass is an active E cycle
  wire      bnd = &ph;                 // last clock of the pass
  wire      adv = bnd & ready;         // sequencer advances: next pass is active

  always @(posedge clk) begin
    if (!rst_n) begin
      ph  <= 4'd0;
      act <= 1'b0;
    end else begin
      ph <= ph + 4'd1;
      if (bnd) act <= ready;
    end
  end

  // ------------------------------------------------------------------ registers (rings)
  reg [7:0]  ra, rb;
  reg [15:0] rx, rs, rp, rt;
  reg        fh, fi, fn, fz, fv, fc;   // condition codes (bits 7,6 read as 1)
  reg [7:0]  ir;
  reg [3:0]  step;
  reg        isl;                      // this pass is the last cycle of the instruction
  reg        tk;                       // interrupt decision (take) for the coming L / WAI exit
  reg [2:0]  vec;                      // vector index: $FFF0 + 2*vec
  reg        nmi_q, nmi_p;             // NMI edge detector / pending
  reg        dc;                       // DU carry
  reg        ca, cb;                   // AU carries (adder, incrementer)
  reg        f1, f2;                   // DAA prescan results; f1 = MUL multiplier bit

  // Read data: captured from the pins at one edge only, the pass boundary (the rising edge that
  // ends phase 15), into dq; the datapath uses dq for the whole following pass. The only other
  // users of the pins at that edge are IR and the start step of a new opcode (pad -> flop), so
  // there is no combinational path from uio_in to any output.
  reg [7:0] dq;
  always @(posedge clk) if (bnd) dq <= din;
  wire p15 = (ph == 4'd15);
  wire [2:0] pl = ph[2:0];
  wire din7  = dq[7];
  wire din_n = dq[pl];                 // read data, bit (ph mod 8)
  wire din_l = dq[pl + 3'd1];          // read data, next bit (right shifts; unused in phase 15)

  // ------------------------------------------------------------------ decode
  // AU
  localparam AS_PC = 3'd0, AS_SP = 3'd1, AS_T = 3'd2, AS_X = 3'd3, AS_EXT = 3'd4, AS_DIR = 3'd5, AS_VEC = 3'd6;
  localparam AF_0 = 2'd0, AF_DIN = 2'd1, AF_SEXT = 2'd2, AF_B = 2'd3;
  localparam W_NONE = 3'd0, W_PC = 3'd1, W_SP = 3'd2, W_X = 3'd3, W_T = 3'd4;
  localparam BT_NONE = 2'd0, BT_RD = 2'd1, BT_WR = 2'd2, BT_FETCH = 2'd3;
  // DU
  localparam DA_ZERO = 4'd0, DA_ACC = 4'd1, DA_A = 4'd2, DA_B = 4'd3, DA_D = 4'd4, DA_X = 4'd5,
             DA_SP = 4'd6, DA_PC = 4'd7, DA_X8 = 4'd8, DA_PC8 = 4'd9, DA_R16 = 4'd10, DA_R16L = 4'd11,
             DA_DIN = 4'd12, DA_CC = 4'd13;
  localparam DB_ZERO = 3'd0, DB_DIN = 3'd1, DB_M16 = 3'd2, DB_RB = 3'd3, DB_ONES = 3'd4, DB_SELF = 3'd5,
             DB_DAA = 3'd6, DB_MUL = 3'd7;
  localparam DC_0 = 2'd0, DC_1 = 2'd1, DC_C = 2'd2, DC_NC = 2'd3;
  localparam FN_ADD = 3'd0, FN_AND = 3'd1, FN_OR = 3'd2, FN_XOR = 3'd3, FN_RSH = 3'd4;
  localparam DD_NONE = 3'd0, DD_ACC = 3'd1, DD_A = 3'd2, DD_B = 3'd3, DD_D = 3'd4, DD_X = 3'd5, DD_R16 = 3'd6,
             DD_T = 3'd7;
  localparam V_KEEP = 2'd0, V_OVF = 2'd1, V_ZERO = 2'd2, V_RSH = 2'd3;
  localparam C_KEEP = 3'd0, C_ADD = 3'd1, C_SUB = 3'd2, C_RSH = 3'd3, C_DAA = 3'd4, C_MUL = 3'd5;

  reg [2:0] asrc;  reg [1:0] aoff;  reg acin, ainc, adec;  reg [2:0] awb;  reg [1:0] atype;
  reg [3:0] da;    reg dla, dinva;  reg [2:0] db;  reg dinvb;  reg [1:0] dcin;  reg [2:0] dfn;
  reg dw16;        reg [2:0] ddst;
  reg uh, un, uz;  reg [1:0] vmode; reg [2:0] cmode; reg [1:0] rsh;   // rsh fill: 0 zero, 1 C, 2 sign
  reg nxtl, mul, mul1, daa_scan, tap, rti_cc, flagop, ccset;

  // register-pair selection for the $8x-$Fx 16-bit operations: 0 = D, 1 = X, 2 = SP
  wire [3:0] opn  = ir[3:0];
  wire [1:0] mode = ir[5:4];
  wire       sideb = ir[6];
  wire [1:0] r16 = (opn == 4'h3 || opn == 4'hD || (opn == 4'hC && sideb)) ? 2'd0 :
                   ((opn == 4'hC) || sideb) ? 2'd1 : 2'd2;
  // accumulator select: $8x-$Fx bit 6, $4x/$5x bit 4, $3x bit 0
  wire accb = ir[7] ? ir[6] : (ir[6] ? ir[4] : ir[0]);

  // branch condition
  reg brc;
  always @* begin
    case (ir[3:1])
      3'd0: brc = 1'b1;                      // BRA / BRN
      3'd1: brc = ~(fc | fz);                // BHI / BLS
      3'd2: brc = ~fc;                       // BCC / BCS
      3'd3: brc = ~fz;                       // BNE / BEQ
      3'd4: brc = ~fv;                       // BVC / BVS
      3'd5: brc = ~fn;                       // BPL / BMI
      3'd6: brc = ~(fn ^ fv);                // BGE / BLT
      default: brc = ~(fz | (fn ^ fv));      // BGT / BLE
    endcase
  end
  wire taken = brc ^ ir[0];

  // unary operation on the DU operand already selected in da ($4x-$7x low nibble)
  task unary;
    begin
      un = 1'b1; uz = 1'b1; vmode = V_OVF; cmode = C_ADD;
      case (opn)
        4'h0: begin dinva = 1'b1; dcin = DC_1; cmode = C_SUB; end                 // NEG
        4'h3: begin dinva = 1'b1; cmode = C_SUB; end                              // COM (C=1)
        4'h4: begin dfn = FN_RSH; dla = 1'b1; rsh = 2'd0; vmode = V_RSH; cmode = C_RSH; end  // LSR
        4'h6: begin dfn = FN_RSH; dla = 1'b1; rsh = 2'd1; vmode = V_RSH; cmode = C_RSH; end  // ROR
        4'h7: begin dfn = FN_RSH; dla = 1'b1; rsh = 2'd2; vmode = V_RSH; cmode = C_RSH; end  // ASR
        4'h8: begin db = DB_SELF; end                                             // ASL
        4'h9: begin db = DB_SELF; dcin = DC_C; end                                // ROL
        4'hA: begin db = DB_ONES; cmode = C_KEEP; end                             // DEC
        4'hC: begin dcin = DC_1; cmode = C_KEEP; end                              // INC
        4'hD: begin end                                                           // TST
        4'hF: begin da = DA_ZERO; end                                             // CLR
        default: begin end                                                        // undocumented
      endcase
    end
  endtask

  // the address-unit shorthands
  task au_fetch;    // address = PC, PC <= PC + 1
    begin asrc = AS_PC; ainc = 1'b1; awb = W_PC; atype = BT_FETCH; end
  endtask
  task au_rdpc;
    begin asrc = AS_PC; ainc = 1'b1; awb = W_PC; atype = BT_RD; end
  endtask
  task au_push;     // address = SP, SP <= SP - 1
    begin asrc = AS_SP; adec = 1'b1; awb = W_SP; atype = BT_WR; end
  endtask
  task au_pull;     // address = SP + 1, SP <= SP + 1
    begin asrc = AS_SP; acin = 1'b1; awb = W_SP; atype = BT_RD; end
  endtask
  task du_thi;      // T[15:8] <= read data
    begin db = DB_DIN; ddst = DD_T; end
  endtask
  task du_m16;      // {T_hi, read data} as a 16-bit operand
    begin db = DB_M16; dw16 = 1'b1; end
  endtask

  always @* begin
    asrc = AS_PC; aoff = AF_0; acin = 1'b0; ainc = 1'b0; adec = 1'b0; awb = W_NONE; atype = BT_NONE;
    da = DA_ZERO; dla = 1'b0; dinva = 1'b0; db = DB_ZERO; dinvb = 1'b0; dcin = DC_0; dfn = FN_ADD;
    dw16 = 1'b0; ddst = DD_NONE;
    uh = 1'b0; un = 1'b0; uz = 1'b0; vmode = V_KEEP; cmode = C_KEEP; rsh = 2'd0;
    nxtl = 1'b0; mul = 1'b0; mul1 = 1'b0; daa_scan = 1'b0; tap = 1'b0; rti_cc = 1'b0; flagop = 1'b0;
    ccset = 1'b0;

    if (ir[7]) begin
      // ---------------------------------------------------------- $80-$FF: two-operand group
      // classes: ALU8 (0-2,4-6,8-B), STA (7), ALU16 (3, CPX), LD16 (LDD/LDS/LDX), ST16, JSR/BSR
      // steps: mode prefix 1..2 (start: imm 3, dir 2, ix/ext 1), 3 = address out, 4.. data
      case (step)
        4'd1: au_rdpc;
        4'd2: begin
          if (opn == 4'hD && !sideb && mode == 2'd0) begin        // BSR: T <= PC + offset
            asrc = AS_PC; aoff = AF_SEXT; awb = W_T;
          end else if (mode == 2'd2) begin                        // ix: T <= X + offset
            asrc = AS_X; aoff = AF_DIN; awb = W_T;
          end else begin
            au_rdpc;
            if (mode == 2'd3) du_thi;                             // ext: T_hi <= address high
          end
        end
        4'd3: begin
          if (opn == 4'hD && !sideb && mode == 2'd0) begin
            // BSR: internal cycle
          end else begin
            case (mode)
              2'd0: begin asrc = AS_PC; ainc = 1'b1; awb = W_PC; end
              2'd1: begin asrc = AS_DIR; awb = W_T; end
              2'd2: begin asrc = AS_T; end
              default: begin asrc = AS_EXT; awb = W_T; end
            endcase
            if (opn == 4'hD && !sideb) atype = BT_NONE;            // JSR: EA -> T only
            else if (opn == 4'h7 || opn == 4'hF || (opn == 4'hD && sideb)) atype = BT_WR;
            else atype = BT_RD;
            if (opn == 4'h7) begin                                 // STA: data = ACC, flags NZ0
              da = DA_ACC; un = 1'b1; uz = 1'b1; vmode = V_ZERO;
            end else if (opn == 4'hF || (opn == 4'hD && sideb)) begin   // ST16 high byte
              da = DA_R16; dw16 = 1'b1; un = 1'b1; uz = 1'b1; vmode = V_ZERO;
            end
            nxtl = !(opn == 4'h3 || opn == 4'hC || opn == 4'hD || opn == 4'hE || opn == 4'hF);
          end
        end
        4'd4: begin
          if (opn == 4'h3 || opn == 4'hC || opn == 4'hE) begin      // ALU16 / LD16: high byte
            du_thi;
            if (mode == 2'd0) au_rdpc;
            else begin asrc = AS_T; acin = 1'b1; atype = BT_RD; end
            nxtl = (opn == 4'hE || (opn == 4'hC && sideb));
          end else if (opn == 4'hF || (opn == 4'hD && sideb)) begin  // ST16 low byte
            da = DA_R16L; asrc = AS_T; acin = 1'b1; atype = BT_WR; nxtl = 1'b1;
          end else if (opn == 4'hD) begin                        // JSR / BSR: push PC low
            da = DA_PC8; au_push;
          end else begin                                         // ALU8 / STA: last cycle
            au_fetch;
            if (opn != 4'h7) begin
              da = DA_ACC; db = DB_DIN; ddst = DD_ACC; un = 1'b1; uz = 1'b1;
              case (opn)
                4'h0: begin dinvb = 1'b1; dcin = DC_1; vmode = V_OVF; cmode = C_SUB; end        // SUB
                4'h1: begin dinvb = 1'b1; dcin = DC_1; vmode = V_OVF; cmode = C_SUB; ddst = DD_NONE; end // CMP
                4'h2: begin dinvb = 1'b1; dcin = DC_NC; vmode = V_OVF; cmode = C_SUB; end       // SBC
                4'h4: begin dfn = FN_AND; vmode = V_ZERO; end                                  // AND
                4'h5: begin dfn = FN_AND; vmode = V_ZERO; ddst = DD_NONE; end                  // BIT
                4'h6: begin da = DA_ZERO; vmode = V_ZERO; end                                  // LDA
                4'h8: begin dfn = FN_XOR; vmode = V_ZERO; end                                  // EOR
                4'h9: begin dcin = DC_C; uh = 1'b1; vmode = V_OVF; cmode = C_ADD; end           // ADC
                4'hA: begin dfn = FN_OR; vmode = V_ZERO; end                                   // ORA
                default: begin uh = 1'b1; vmode = V_OVF; cmode = C_ADD; end                    // ADD
              endcase
            end
          end
        end
        4'd5: begin
          if (opn == 4'hE || (opn == 4'hC && sideb)) begin         // LD16: R <= M16, last
            du_m16; ddst = DD_R16; un = 1'b1; uz = 1'b1; vmode = V_ZERO; au_fetch;
          end else if (opn == 4'h3 || opn == 4'hC) begin           // SUBD / ADDD / CPX
            du_m16; un = 1'b1; uz = 1'b1; vmode = V_OVF; nxtl = 1'b1;
            if (opn == 4'hC) begin da = DA_X; dinvb = 1'b1; dcin = DC_1; cmode = C_SUB; end
            else begin
              da = DA_D; ddst = DD_D;
              if (sideb) cmode = C_ADD; else begin dinvb = 1'b1; dcin = DC_1; cmode = C_SUB; end
            end
          end else if (opn == 4'hF || (opn == 4'hD && sideb)) begin
            au_fetch;                                              // ST16 last
          end else begin                                           // JSR / BSR: push PC high
            da = DA_PC; au_push; nxtl = 1'b1;
          end
        end
        default: begin                                             // 6: ALU16 / JSR last
          if (opn == 4'hD) begin asrc = AS_T; ainc = 1'b1; awb = W_PC; atype = BT_FETCH; end
          else au_fetch;
        end
      endcase
    end else begin
      case (ir[6:4])
        3'd0, 3'd1: begin
          // -------------------------------------------------------- $00-$1F inherent
          case (step)
            4'd1: begin
              nxtl = !(ir[4:1] == 4'b0010 || ir[4:1] == 4'b0100);  // 3 cycles: 04 05 08 09
              case (ir[4:0])
                5'h04: begin da = DA_D; dla = 1'b1; dfn = FN_RSH; dw16 = 1'b1; ddst = DD_D;       // LSRD
                             un = 1'b1; uz = 1'b1; vmode = V_RSH; cmode = C_RSH; end
                5'h05: begin da = DA_D; db = DB_SELF; dw16 = 1'b1; ddst = DD_D;                   // ASLD
                             un = 1'b1; uz = 1'b1; vmode = V_OVF; cmode = C_ADD; end
                5'h06: tap = 1'b1;                                                               // TAP
                5'h07: begin da = DA_CC; ddst = DD_A; end                                        // TPA
                5'h08: begin da = DA_X; dcin = DC_1; dw16 = 1'b1; ddst = DD_X; uz = 1'b1; end     // INX
                5'h09: begin da = DA_X; db = DB_ONES; dw16 = 1'b1; ddst = DD_X; uz = 1'b1; end    // DEX
                5'h10: begin da = DA_A; db = DB_RB; dinvb = 1'b1; dcin = DC_1; ddst = DD_A;       // SBA
                             un = 1'b1; uz = 1'b1; vmode = V_OVF; cmode = C_SUB; end
                5'h11: begin da = DA_A; db = DB_RB; dinvb = 1'b1; dcin = DC_1;                    // CBA
                             un = 1'b1; uz = 1'b1; vmode = V_OVF; cmode = C_SUB; end
                5'h16: begin da = DA_A; ddst = DD_B; un = 1'b1; uz = 1'b1; vmode = V_ZERO; end   // TAB
                5'h17: begin da = DA_B; ddst = DD_A; un = 1'b1; uz = 1'b1; vmode = V_ZERO; end   // TBA
                5'h19: daa_scan = 1'b1;                                                          // DAA
                5'h1B: begin da = DA_A; db = DB_RB; ddst = DD_A;                                 // ABA
                             uh = 1'b1; un = 1'b1; uz = 1'b1; vmode = V_OVF; cmode = C_ADD; end
                default: flagop = (ir[4:3] == 2'b01) && (ir[2:1] != 2'b00);                    // CLV..SEI
              endcase
            end
            4'd2: begin
              if (ir[4:1] == 4'b0010 || ir[4:1] == 4'b0100) nxtl = 1'b1;
              else begin
                au_fetch;
                if (ir[4:0] == 5'h19) begin                          // DAA: add the correction
                  da = DA_A; db = DB_DAA; ddst = DD_A; un = 1'b1; uz = 1'b1; vmode = V_ZERO; cmode = C_DAA;
                end
              end
            end
            default: au_fetch;
          endcase
        end
        3'd2: begin
          // -------------------------------------------------------- $20-$2F branches
          case (step)
            4'd1: au_rdpc;
            4'd2: begin
              if (taken) begin asrc = AS_PC; aoff = AF_SEXT; awb = W_PC; end
              nxtl = 1'b1;
            end
            default: au_fetch;
          endcase
        end
        3'd3: begin
          // -------------------------------------------------------- $30-$3F stack / misc
          case (ir[3:0])
            4'h0, 4'h1, 4'h4, 4'h5, 4'hA: begin                        // TSX INS DES TXS ABX
              case (step)
                4'd1: begin
                  case (ir[3:0])
                    4'h0: begin asrc = AS_SP; acin = 1'b1; awb = W_X; end
                    4'h1: begin asrc = AS_SP; acin = 1'b1; awb = W_SP; end
                    4'h4: begin asrc = AS_SP; adec = 1'b1; awb = W_SP; end
                    4'h5: begin asrc = AS_X; adec = 1'b1; awb = W_SP; end
                    default: begin asrc = AS_X; aoff = AF_B; awb = W_X; end
                  endcase
                end
                4'd2: nxtl = 1'b1;
                default: au_fetch;
              endcase
            end
            4'h2, 4'h3: begin                                          // PULA / PULB
              case (step)
                4'd1: ;
                4'd2: au_pull;
                4'd3: begin db = DB_DIN; ddst = DD_ACC; nxtl = 1'b1; end
                default: au_fetch;
              endcase
            end
            4'h6, 4'h7: begin                                          // PSHA / PSHB
              case (step)
                4'd1: begin da = DA_ACC; au_push; end
                4'd2: nxtl = 1'b1;
                default: au_fetch;
              endcase
            end
            4'hC: begin                                                // PSHX
              case (step)
                4'd1: begin da = DA_X8; au_push; end
                4'd2: begin da = DA_X; au_push; end
                4'd3: nxtl = 1'b1;
                default: au_fetch;
              endcase
            end
            4'hD: begin                                                // MUL
              case (step)
                4'd1: begin da = DA_A; ddst = DD_T; end                // T_hi <= A
                4'd10: au_fetch;
                default: begin
                  mul = 1'b1; mul1 = (step == 4'd2); da = DA_D; dla = 1'b1; db = DB_MUL; dw16 = 1'b1;
                  ddst = DD_D; cmode = C_MUL; nxtl = (step == 4'd9);
                end
              endcase
            end
            4'h8, 4'h9, 4'hB: begin                                    // PULX RTS RTI
              case (step)
                4'd1: ;
                4'd2: au_pull;
                4'd3: begin
                  au_pull;
                  if (ir[1]) rti_cc = 1'b1; else du_thi;
                end
                4'd4: begin
                  if (ir[1]) begin db = DB_DIN; ddst = DD_B; au_pull; end
                  else begin du_m16; ddst = ir[0] ? DD_T : DD_X; nxtl = 1'b1; end
                end
                4'd5: begin
                  if (ir[1]) begin db = DB_DIN; ddst = DD_A; au_pull; end
                  else if (ir[0]) begin asrc = AS_T; ainc = 1'b1; awb = W_PC; atype = BT_FETCH; end
                  else au_fetch;
                end
                4'd6: begin du_thi; au_pull; end
                4'd7: begin du_m16; ddst = DD_X; au_pull; end
                4'd8: begin du_thi; au_pull; end
                4'd9: begin du_m16; ddst = DD_T; nxtl = 1'b1; end
                default: begin asrc = AS_T; ainc = 1'b1; awb = W_PC; atype = BT_FETCH; end
              endcase
            end
            default: begin                                             // 3E WAI / 3F SWI (+ IRQ, NMI, reset)
              case (step)
                4'd1: ;
                4'd2: begin da = DA_PC8; au_push; end
                4'd3: begin da = DA_PC; au_push; end
                4'd4: begin da = DA_X8; au_push; end
                4'd5: begin da = DA_X; au_push; end
                4'd6: begin da = DA_A; au_push; end
                4'd7: begin da = DA_B; au_push; end
                4'd8: begin da = DA_CC; au_push; end
                4'd9: ;                                                // WAI: idle loop / dummy
                4'd10: begin asrc = AS_VEC; atype = BT_RD; ccset = 1'b1; end
                4'd11: begin du_thi; asrc = AS_VEC; acin = 1'b1; atype = BT_RD; nxtl = 1'b1; end
                default: begin asrc = AS_EXT; ainc = 1'b1; awb = W_PC; atype = BT_FETCH; end
              endcase
            end
          endcase
        end
        3'd4, 3'd5: begin
          // -------------------------------------------------------- $40-$5F accumulator unary
          if (step == 4'd1) begin
            da = DA_ACC; ddst = (opn == 4'hD) ? DD_NONE : DD_ACC; unary; nxtl = 1'b1;
          end else au_fetch;
        end
        default: begin
          // -------------------------------------------------------- $60-$7F memory unary / JMP
          case (step)
            4'd1: au_rdpc;
            4'd2: begin
              if (ir[4]) begin au_rdpc; du_thi; end
              else begin asrc = AS_X; aoff = AF_DIN; awb = W_T; end
              nxtl = (opn == 4'hE);
            end
            4'd3: begin
              asrc = ir[4] ? AS_EXT : AS_T;
              if (opn == 4'hE) begin ainc = 1'b1; awb = W_PC; atype = BT_FETCH; end   // JMP
              else begin awb = W_T; atype = BT_RD; end
            end
            4'd4: begin
              da = DA_DIN; unary; asrc = AS_T;
              atype = (opn == 4'hD) ? BT_NONE : BT_WR;
            end
            4'd5: nxtl = 1'b1;
            default: au_fetch;
          endcase
        end
      endcase
    end
  end

  // ------------------------------------------------------------------ interrupt decision
  // Taken at the end of the pass before an instruction's last cycle (nxtl) or at the end of
  // each WAI idle pass. TAP and CLI (with I set) hold off interrupts for one instruction.
  wire wloop = (ir == 8'h3E) && (step == 4'd9);
  wire inh   = (ir == 8'h06) || (ir == 8'h0E && fi);
  wire fi_d;                                     // I after this clock edge
  wire nmi_e = nmi & ~nmi_q;                     // NMI edge in this clock
  wire nmi_a = nmi_p | nmi_e;
  wire take  = ~inh & (nmi_a | (~fi_d & (irq1 | irq2)));
  wire [2:0] cand = nmi_a ? 3'd6 : irq1 ? 3'd4 : {1'b0, vsel};
  wire dec_e = bnd & act & (nxtl | wloop);
  wire tko   = isl & tk;                         // last cycle replaced by interrupt entry

  // ------------------------------------------------------------------ address unit
  reg as_b, ao_b;
  always @* begin
    case (asrc)
      AS_PC:  as_b = rp[0];
      AS_SP:  as_b = rs[0];
      AS_T:   as_b = rt[0];
      AS_X:   as_b = rx[0];
      AS_EXT: as_b = ph[3] ? rt[0] : din_n;
      AS_DIR: as_b = ~ph[3] & din_n;
      default: as_b = (ph == 4'd0) ? 1'b0 : (ph[3:2] == 2'b00) ? vec[ph[1:0] - 2'd1] : 1'b1;
    endcase
    case (aoff)
      AF_0:    ao_b = 1'b0;
      AF_DIN:  ao_b = ~ph[3] & din_n;
      AF_SEXT: ao_b = ph[3] ? din7 : din_n;
      default: ao_b = ~ph[3] & rb[0];
    endcase
  end
  wire ph0  = (ph == 4'd0);
  wire ca_n = ph0 ? acin : ca;
  wire s_b  = as_b ^ ao_b ^ ca_n;                 // address bit
  wire ainc_e = ainc & ~tko;
  wire cb_n = ph0 ? (ainc_e | adec) : cb;
  wire wb_b = s_b ^ cb_n;                         // write-back bit (S, S+1 or S-1)

  // ------------------------------------------------------------------ data unit
  reg xa_n, xa_l;
  always @* begin
    case (da)
      DA_ACC:  begin xa_n = accb ? rb[0] : ra[0]; xa_l = accb ? rb[1] : ra[1]; end
      DA_A:    begin xa_n = ra[0]; xa_l = ra[1]; end
      DA_B:    begin xa_n = rb[0]; xa_l = rb[1]; end
      DA_D:    begin xa_n = ph[3] ? ra[0] : rb[0]; xa_l = (ph[3] | (pl == 3'd7)) ? ra[1] : rb[1]; end
      DA_X:    begin xa_n = rx[0]; xa_l = 1'b0; end
      DA_SP:   begin xa_n = rs[0]; xa_l = 1'b0; end
      DA_PC:   begin xa_n = rp[0]; xa_l = 1'b0; end
      DA_X8:   begin xa_n = rx[8]; xa_l = 1'b0; end
      DA_PC8:  begin xa_n = rp[8]; xa_l = 1'b0; end
      DA_R16:  begin xa_n = (r16 == 2'd0) ? (ph[3] ? ra[0] : rb[0]) : (r16 == 2'd1) ? rx[0] : rs[0]; xa_l = 1'b0; end
      DA_R16L: begin xa_n = (r16 == 2'd0) ? rb[0] : (r16 == 2'd1) ? rx[8] : rs[8]; xa_l = 1'b0; end
      DA_DIN:  begin xa_n = din_n; xa_l = din_l; end
      DA_CC:   begin
        xa_l = 1'b0;
        case (pl)
          3'd0: xa_n = fc; 3'd1: xa_n = fv; 3'd2: xa_n = fz; 3'd3: xa_n = fn;
          3'd4: xa_n = fi; 3'd5: xa_n = fh; default: xa_n = 1'b1;
        endcase
      end
      default: begin xa_n = 1'b0; xa_l = 1'b0; end
    endcase
  end
  // MUL: the D operand is zero in phase 15, and its high byte is zero in the first iteration
  wire xgate = mul & ((ph == 4'd15) | (mul1 & (ph[3] | (pl == 3'd7))));
  wire xa  = ((dla ? xa_l : xa_n) & ~xgate) ^ dinva;
  reg yb_r;
  always @* begin
    case (db)
      DB_ZERO: yb_r = 1'b0;
      DB_DIN:  yb_r = din_n;
      DB_M16:  yb_r = ph[3] ? rt[0] : din_n;
      DB_RB:   yb_r = rb[0];
      DB_ONES: yb_r = 1'b1;
      DB_SELF: yb_r = xa_n;
      DB_DAA:  yb_r = ((pl == 3'd1 || pl == 3'd2) & f1) | ((pl == 3'd5 || pl == 3'd6) & f2);
      default: yb_r = (ph[3] | (pl == 3'd7)) & (ph != 4'd15) & rt[1] & f1;
    endcase
  end
  wire yb = yb_r ^ dinvb;
  wire first = ph0 | ((ph == 4'd8) & ~dw16);
  reg cinit;
  always @* begin
    case (dcin)
      DC_0: cinit = 1'b0;
      DC_1: cinit = 1'b1;
      DC_C: cinit = fc;
      default: cinit = ~fc;
    endcase
  end
  wire cn   = first ? cinit : dc;
  wire sum  = xa ^ yb ^ cn;
  wire cout = (xa & yb) | (cn & (xa ^ yb));
  reg  fill;
  always @* begin
    case (rsh)
      2'd0: fill = 1'b0;
      2'd1: fill = fc;
      default: fill = xa_n;
    endcase
  end
  reg res;
  always @* begin
    case (dfn)
      FN_AND:  res = xa & yb;
      FN_OR:   res = xa | yb;
      FN_XOR:  res = xa ^ yb;
      FN_RSH:  res = (ph == 4'd15) ? fill : xa;
      default: res = sum;
    endcase
  end
  wire dc_d = (dfn == FN_RSH) ? (first ? xa_n : dc) : cout;

  // ------------------------------------------------------------------ register writes
  wire wph  = dw16 | ph[3];                       // phases in which the DU writes
  wire dwe  = act & wph;
  wire d_a  = (ddst == DD_A) | ((ddst == DD_ACC) & ~accb) | (((ddst == DD_D) | (ddst == DD_R16 && r16 == 2'd0)) & ph[3]);
  wire d_b  = (ddst == DD_B) | ((ddst == DD_ACC) & accb) | (((ddst == DD_D) | (ddst == DD_R16 && r16 == 2'd0)) & ~ph[3]);
  wire d_x  = (ddst == DD_X) | (ddst == DD_R16 && r16 == 2'd1);
  wire d_s  = (ddst == DD_R16 && r16 == 2'd2);
  wire d_t  = (ddst == DD_T);
  wire awe  = act & (awb != W_NONE);

  wire a_in  = (dwe & d_a) ? res : ra[0];
  wire b_in  = (dwe & d_b) ? res : rb[0];
  wire x_in  = (dwe & d_x) ? res : (awe & awb == W_X)  ? wb_b : rx[0];
  wire s_in  = (dwe & d_s) ? res : (awe & awb == W_SP) ? wb_b : rs[0];
  wire t_in  = (dwe & d_t) ? res : (awe & awb == W_T)  ? wb_b : rt[0];
  wire p_in  = (awe & awb == W_PC) ? wb_b : rp[0];

  always @(posedge clk) begin
    ra <= {a_in, ra[7:1]};
    rb <= {b_in, rb[7:1]};
    rx <= {x_in, rx[15:1]};
    rs <= {s_in, rs[15:1]};
    rp <= {p_in, rp[15:1]};
    rt <= {t_in, rt[15:1]};
    dc <= dc_d;
    ca <= (as_b & ao_b) | (ca_n & (as_b ^ ao_b));
    cb <= cb_n & (s_b ^ adec);
  end

  // ------------------------------------------------------------------ condition codes
  wire p8  = (ph == 4'd8);
  reg fh_d, fi_r, fn_d, fz_d, fv_d, fc_d;
  always @* begin
    fh_d = fh; fi_r = fi; fn_d = fn; fz_d = fz; fv_d = fv; fc_d = fc;
    if (act) begin
      if (uh & (ph == 4'd11)) fh_d = cout;
      if (un & p15) fn_d = res;
      if (uz & wph) fz_d = (first | fz) & ~res;
      if (p15) begin
        case (vmode)
          V_OVF:  fv_d = cn ^ cout;
          V_ZERO: fv_d = 1'b0;
          V_RSH:  fv_d = res ^ dc;
          default: ;
        endcase
        case (cmode)
          C_ADD: fc_d = cout;
          C_SUB: fc_d = ~cout;
          C_RSH: fc_d = dc;
          C_DAA: fc_d = fc | cout;
          default: ;
        endcase
      end
      if (cmode == C_MUL && pl == 3'd7 && !ph[3]) fc_d = res;
      if (flagop & p15) begin
        case (ir[2:1])
          2'b01: fv_d = ir[0];
          2'b10: fc_d = ir[0];
          default: fi_r = ir[0];
        endcase
      end
      if (tap & p8)    {fh_d, fi_r, fn_d, fz_d, fv_d, fc_d} = ra[5:0];
      if (rti_cc & p8) {fh_d, fi_r, fn_d, fz_d, fv_d, fc_d} = dq[5:0];
      if (ccset) fi_r = 1'b1;
    end
  end
  assign fi_d = fi_r;

  always @(posedge clk) begin
    if (!rst_n) begin
      {fh, fi, fn, fz, fv, fc} <= 6'b010000;
    end else begin
      {fh, fi, fn, fz, fv, fc} <= {fh_d, fi_r, fn_d, fz_d, fv_d, fc_d};
    end
  end

  // DAA prescan of A (bits 0..7 in phases 8..15); MUL multiplier bit
  always @(posedge clk) begin
    if (act & daa_scan) begin
      case (ph)
        4'd9:  f1 <= ra[0];
        4'd10: f1 <= f1 | ra[0];
        4'd11: f1 <= f1 & ra[0];                          // low nibble > 9
        4'd12: f2 <= ra[0] & f1;
        4'd13, 4'd14: f2 <= f2 | ra[0];
        4'd15: begin f2 <= fc | (ra[0] & f2); f1 <= fh | f1; end
        default: ;
      endcase
    end
    if (act & mul & ph0) f1 <= rb[0];
  end

  // ------------------------------------------------------------------ sequencer
  // start step of a new opcode: $80-$FF by addressing mode (imm 3, dir 2, ix/ext 1; BSR 1)
  wire [3:0] start = (din[7] && din[5:4] == 2'd0 && din != 8'h8D) ? 4'd3 :
                     (din[7] && din[5:4] == 2'd1) ? 4'd2 : 4'd1;

  always @(posedge clk) begin
    if (!rst_n) begin
      ir <= 8'h3F; step <= 4'd9; isl <= 1'b0; tk <= 1'b0; vec <= 3'd7;
      nmi_q <= 1'b0; nmi_p <= 1'b0;
    end else begin
      nmi_q <= nmi;
      if (dec_e & take & nmi_a) nmi_p <= 1'b0;       // NMI taken (also a same-clock edge)
      else if (nmi_e) nmi_p <= 1'b1;
      if (dec_e) begin
        tk <= take;
        if (take) vec <= cand;
      end
      if (adv) begin
        isl <= nxtl & ~wloop;
        if (wloop) begin
          if (dec_e ? take : tk) begin ir <= 8'h3F; step <= 4'd9; end   // WAI exit: dummy, vectors
        end else if (isl) begin
          if (tk) begin ir <= 8'h3F; step <= 4'd1; end       // interrupt entry
          else begin ir <= din; step <= start; vec <= 3'd5; end
        end else step <= step + 4'd1;
      end
    end
  end

  // ------------------------------------------------------------------ outputs
  // Every output is a flip-flop launched by the FALLING clock edge in the phase it belongs to:
  // the bit of phase ph is computed in the high half of phase ph (posedge flops -> logic, a
  // half-cycle path) and appears at the pin after the falling edge, clock -> Q only. It stays
  // until the falling edge of the next phase. Phase 15's outputs (A15, D7, BT, PH15) are thus
  // on the pins while the device holds the clock low in phase 15, with the read data for the
  // next cycle captured by the rising edge that ends it.
  reg ao_q, do_q, e_q, bnd_q, lic_q;
  reg [1:0] bt_q;
  always @(negedge clk) begin
    ao_q  <= s_b;
    do_q  <= res;
    bt_q  <= (act & ~tko) ? atype : 2'd0;
    e_q   <= act & ~ph[3];
    bnd_q <= bnd;
    lic_q <= act & isl;
  end
  assign ao      = ao_q;
  assign dout    = do_q;
  assign btype   = bt_q;
  assign e_out   = e_q;
  assign bnd_out = bnd_q;
  assign lic     = lic_q;

endmodule
