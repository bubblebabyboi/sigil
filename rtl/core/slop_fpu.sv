// Slopcore in-house core: multi-cycle IEEE-754 binary32/binary64
// FPU (F+D) for the EX stage.
//
// One operation at a time, sequenced by a small FSM; every
// arithmetic step is a function from slop_fpu_pkg with a
// register after it, so the longest path is one stage function
// (a 53x27 partial product, a 128-bit shift or add, a log-depth
// normaliser, two radix-2 div/sqrt steps, or round-and-pack).
// The vector unit runs its FP element sub-steps on this same
// instance (the core muxes its ports while the vector unit is
// busy); fp_eval chains the same functions combinationally as
// the simulation reference.
//
// Why an FSM: the in-order core holds an FP instruction in EX until
// it completes, so scalar code never has a second op in flight.
//
// Streaming (#112): the vector unit does. All elements of one vector
// instruction run the same op, format and rounding mode, so add, sub,
// mul and the FMA family can follow each other through the same stages,
// one per cycle, without two of them ever wanting the same register.
// strm_i issues one while the FSM is idle; sv_* mark the stages that
// hold one, and strm_done_o presents the results in order, with no
// back-pressure. Latency is that of the table below. Special results
// (known in EX1) travel along (sx_*). A different op may only follow
// once the stream has drained.
//
// Stage sequence (cycle 0 = the cycle the op is in EX with
// req_i high and the FPU idle; latency = cycles in EX):
//
//   fsgnj*/fmv.*                IDLE(done)                    1
//   compare/min/max/class,
//   special operands (NaN/Inf,
//   0*Inf, x/0, sqrt(-x) ...)    IDLE  EX1(done)               2
//   fcvt.int.fp                 IDLE  EX1  F2I2(done)          3
//   fcvt.fp.int                 IDLE  NORM ROUND(done)         3
//   fcvt.s.d / fcvt.d.s         IDLE  EX1  ROUND(done)         3
//   fadd/fsub                   IDLE  EX1(align) ADD NORM ROUND 5
//   fmul                        IDLE  EX1(pp) MUL2 NORM ROUND  5
//   fmadd family                IDLE  EX1(pp) MUL2 ALIGN ADD
//                               NORM ROUND                     7
//   fdiv/fsqrt                  IDLE  EX1(init) ITER x n DSFIN
//                               ROUND        n = 13 (S), 28 (D)  17 / 32
//
// IDLE unpacks the (forwarded) operands into registers, so
// later stages never see the forwarding network.
//
// EX handshake (generic multi-cycle EX unit protocol, see
// docs/CORE.md "EX-stage multi-cycle units"):
//   req_i  - level: the instruction in EX uses this unit and is
//            not already excepting. Operands are sampled when
//            the unit is idle; later changes are ignored.
//   done_o - result_o/flags_o valid this cycle (may be in the
//            issue cycle for fast ops). The core stalls EX while
//            req_i && !done_o.
//   ack_i  - EX advances this cycle and consumes the result.
//            done without ack (e.g. an older access holds MEM)
//            parks the result in HOLD until acked.
//   kill_i - squash (trap/flush); dropping req_i also squashes.
`default_nettype none
module slop_fpu import slop_fpu_pkg::*; (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         req_i,
    input  wire         strm_i,      // issue a streamed op (never with req_i)
    output wire         strm_done_o, // result_o/flags_o are a streamed op's
    input  wire         ack_i,
    input  wire         kill_i,
    input  wire  [4:0]  op_i,
    input  wire         fmt_d_i,
    input  wire  [2:0]  rm_i,        // resolved rounding mode
    input  wire  [63:0] a_i,         // rs1 (fp value or int bits)
    input  wire  [63:0] b_i,         // rs2
    input  wire  [63:0] c_i,         // rs3 (FMA addend)
    input  wire  [1:0]  aux_i,       // sgnj/min-max/cmp select, cvt int size
    output logic        done_o,
    output logic [63:0] result_o,    // fp result (boxed) or int result
    output logic [4:0]  flags_o      // NV DZ OF UF NX
);

  // Stage functions: module-local copies compiled from the same
  // source text as the package's (slop_fpu_ops.svh), so the
  // FPU and fp_eval cannot drift, and Verilator collects line
  // coverage of the arithmetic here.
  /* verilator lint_off UNUSEDSIGNAL */
  `include "slop_fpu_ops.svh"
  /* verilator lint_on UNUSEDSIGNAL */

  typedef enum logic [3:0] {
    S_IDLE, S_EX1, S_MUL2, S_ALIGN, S_ADD, S_NORM,
    S_ITER, S_DSFIN, S_F2I2, S_ROUND, S_HOLD
  } state_e;

  state_e      state_q, state_d;
  logic [4:0]  op_q;
  logic        d_q;
  logic [2:0]  rm_q;
  logic [1:0]  aux_q;
  unpacked_t   ua_q, ub_q, uc_q;
  fp_pp_t      pp_q;
  fp_align_t   al_q;
  fp_sum_t     sum_q;
  fp_rnd_t     rnd_q;
  fp_ds_t      ds_q, ds_next;
  fp_f2i_t     f2i_q;
  logic        ds_last;
  logic [63:0] res_q;
  logic [4:0]  flg_q;

  fp_special_t     sp;
  fp_eval_result_t rnd_out, f2i_out;

  assign sp      = fp_special(op_q, d_q, ua_q, ub_q, uc_q, aux_q);
  assign rnd_out = fp_round(rnd_q, d_q, rm_q);
  assign f2i_out = f2i_s2(f2i_q, aux_q);
  // Multiply stages: sign and exponent of the product and the FMA
  // addend are computed in EX1 and move with the partial products.
  /* verilator lint_off UNUSEDSIGNAL */
  fp_op_t      ph;                     // sign and exp only
  /* verilator lint_on UNUSEDSIGNAL */
  fp_op_t      c_op, prod_op, pr_q;
  logic        ph_sign_q;
  logic signed [15:0] ph_exp_q;
  fp_op_t      c1_q, c2_q;             // addend in MUL2, ALIGN
  assign ph = fop_prod(op_q, ua_q, ub_q, 106'd0);
  assign c_op = fop_unp(uc_q, fma_neg_c(op_q));
  assign prod_op = '{sign: ph_sign_q, exp: ph_exp_q, sig: fp_mul_sum(pp_q)};

  // Streamed ops: which stage holds one, and its special result.
  logic        op_add, op_mul;
  logic        sv_ex1_q, sv_mul2_q, sv_align_q, sv_add_q, sv_norm_q, sv_round_q;
  fp_special_t sx_mul2_q, sx_align_q, sx_add_q, sx_norm_q, sx_round_q;
  assign op_add = (op_q == FPU_ADD) || (op_q == FPU_SUB);
  assign op_mul = (op_q == FPU_MUL);
  assign strm_done_o = sv_round_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      {sv_ex1_q, sv_mul2_q, sv_align_q, sv_add_q, sv_norm_q, sv_round_q} <= '0;
    end else if (kill_i) begin
      {sv_ex1_q, sv_mul2_q, sv_align_q, sv_add_q, sv_norm_q, sv_round_q} <= '0;
    end else begin
      sv_ex1_q   <= strm_i;
      sv_mul2_q  <= sv_ex1_q && !op_add;
      sv_align_q <= sv_mul2_q && !op_mul;
      sv_add_q   <= sv_align_q || (sv_ex1_q && op_add);
      sv_norm_q  <= sv_add_q || (sv_mul2_q && op_mul);
      sv_round_q <= sv_norm_q;
    end
  end
  always_ff @(posedge clk_i) begin
    sx_mul2_q  <= sp;
    sx_align_q <= sx_mul2_q;
    sx_add_q   <= op_add ? sp : sx_align_q;
    sx_norm_q  <= op_mul ? sx_mul2_q : sx_add_q;
    sx_round_q <= sx_norm_q;
  end

  localparam int DsCycD = FPU_DS_N_D / FPU_DS_BITS;  // cycles in ITER
  localparam int DsCycS = FPU_DS_N_S / FPU_DS_BITS;
  // ITER cycle counter, sized for the longest (binary64) count.
  localparam int CntW = (DsCycD > 1) ? $clog2(DsCycD) : 1;
  logic [CntW-1:0] cnt_q;
  assign ds_last = (cnt_q == (d_q ? CntW'(DsCycD - 1) : CntW'(DsCycS - 1)));
  // Elaboration-time guards: the counter holds every step count
  // and the step count covers the p+2 recurrence bits.
  if ((DsCycD - 1) >= (1 << CntW) || DsCycS > DsCycD ||
      FPU_DS_N_D < 55 || FPU_DS_N_S < 26 || FPU_DS_BITS < 1) begin : gen_bad_ds_cfg
    $error("slop_fpu: bad div/sqrt iteration configuration");
  end

  always_comb begin
    ds_next = ds_q;
    for (int k = 0; k < FPU_DS_BITS; k++) ds_next = ds_step(ds_next);
  end

  // Completion and result select.
  always_comb begin
    done_o = 1'b0;
    result_o = res_q;
    flags_o = flg_q;
    unique case (state_q)
      S_IDLE: if (req_i && fp_is_fast(op_i)) begin
        done_o = 1'b1;
        result_o = fp_fastop(op_i, fmt_d_i, a_i, b_i, aux_i);
        flags_o = 5'd0;
      end
      S_EX1: if (sp.hit) begin
        done_o = 1'b1;
        result_o = sp.result;
        flags_o = sp.flags;
      end
      S_F2I2: begin
        done_o = 1'b1;
        result_o = f2i_out.result;
        flags_o = f2i_out.flags;
      end
      S_ROUND: begin
        done_o = 1'b1;
        result_o = rnd_out.result;
        flags_o = rnd_out.flags;
      end
      S_HOLD: done_o = 1'b1;
      default: ;
    endcase
    if (sv_round_q) begin
      result_o = sx_round_q.hit ? sx_round_q.result : rnd_out.result;
      flags_o = sx_round_q.hit ? sx_round_q.flags : rnd_out.flags;
    end
  end

  always_comb begin
    state_d = state_q;
    if (kill_i || ((state_q != S_IDLE) && !req_i)) begin
      state_d = S_IDLE;
    end else if (done_o) begin
      state_d = ack_i ? S_IDLE : S_HOLD;
    end else begin
      unique case (state_q)
        S_IDLE: if (req_i) state_d = (op_i == FPU_I2F) ? S_NORM : S_EX1;
        S_EX1: begin
          unique case (op_q)
            FPU_ADD, FPU_SUB:   state_d = S_ADD;
            FPU_DIV, FPU_SQRT:  state_d = S_ITER;
            FPU_F2I:            state_d = S_F2I2;
            FPU_F2F:            state_d = S_ROUND;
            default:            state_d = S_MUL2;   // MUL, FMA family
          endcase
        end
        S_MUL2:  state_d = (op_q == FPU_MUL) ? S_NORM : S_ALIGN;
        S_ALIGN: state_d = S_ADD;
        S_ADD:   state_d = S_NORM;
        S_NORM:  state_d = S_ROUND;
        S_ITER:  if (ds_last) state_d = S_DSFIN;
        S_DSFIN: state_d = S_ROUND;
        // S_F2I2/S_ROUND/S_HOLD always complete (done_o above)
        /* verilator coverage_off */
        default: state_d = S_IDLE;
        /* verilator coverage_on */
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) state_q <= S_IDLE;
    else         state_q <= state_d;
  end

  // Stage registers (no reset needed: each is written before the
  // stage that reads it). Each stage computes every cycle from the one
  // before it; an FSM op and a stream only read what is theirs.
  always_ff @(posedge clk_i) begin
    if (((state_q == S_IDLE) && req_i) || strm_i) begin
      op_q  <= op_i;
      d_q   <= fmt_d_i;
      rm_q  <= rm_i;
      aux_q <= aux_i;
      ua_q  <= unpack(a_i, (op_i == FPU_F2F) ? !fmt_d_i : fmt_d_i);
      ub_q  <= unpack(b_i, fmt_d_i);
      uc_q  <= unpack(c_i, fmt_d_i);
    end
    // EX1
    pp_q      <= fp_mul_pp(ua_q.sig, ub_q.sig);
    ph_sign_q <= ph.sign;
    ph_exp_q  <= ph.exp;
    c1_q      <= c_op;
    if (state_q == S_EX1) begin
      ds_q  <= ds_init(op_q == FPU_SQRT, ua_q, ub_q);
      cnt_q <= '0;
      f2i_q <= f2i_s1(ua_q, rm_q);
    end
    // MUL2
    pr_q <= prod_op;
    c2_q <= c1_q;
    // EX1 of an add, or ALIGN of an FMA
    al_q <= op_add ? fp_align(fop_unp(ua_q, 1'b0), fop_unp(ub_q, op_q == FPU_SUB))
                   : fp_align(pr_q, c2_q);
    // Magnitude: ADD, MUL2 of a multiply, or an integer to convert
    if ((state_q == S_IDLE) && req_i) sum_q <= i2f_sum(a_i, aux_i);
    else sum_q <= op_mul ? fop_sum(prod_op) : fp_addsub(al_q, rm_q);
    // Input of ROUND
    if (state_q == S_EX1)        rnd_q <= f2f_rnd(ua_q);
    else if (state_q == S_DSFIN) rnd_q <= ds_fin(ds_q, d_q);
    else                         rnd_q <= fp_norm(sum_q);
    if (state_q == S_ITER) begin
      ds_q  <= ds_next;
      cnt_q <= cnt_q + 1'b1;
    end
    if (done_o && !ack_i) begin
      res_q <= result_o;
      flg_q <= flags_o;
    end
  end

`ifndef SYNTHESIS
  // Simulation cross-check: every multi-cycle completion must
  // equal the combinational fp_eval chain (the reference
  // definition) on the operands sampled at issue.
  logic [4:0]  chk_op;
  logic        chk_d;
  logic [2:0]  chk_rm;
  logic [1:0]  chk_aux;
  logic [63:0] chk_a, chk_b, chk_c;
  fp_eval_result_t chk_ref;
  assign chk_ref = fp_eval(chk_op, chk_d, chk_rm, chk_a, chk_b, chk_c, chk_aux);
  // Armed by the first reset edge: before reset the state is
  // arbitrary (e.g. under +verilator+rand+reset+2).
  logic chk_armed;
  initial chk_armed = 1'b0;
  always @(posedge clk_i or negedge rst_ni) if (!rst_ni) chk_armed <= 1'b1;
  always_ff @(posedge clk_i) begin
    if ((state_q == S_IDLE) && req_i) begin
      chk_op <= op_i; chk_d <= fmt_d_i; chk_rm <= rm_i; chk_aux <= aux_i;
      chk_a <= a_i; chk_b <= b_i; chk_c <= c_i;
    end
    if (chk_armed && done_o && (state_q != S_IDLE) &&
        (state_q != S_HOLD) && !kill_i &&
        ((chk_ref.result != result_o) || (chk_ref.flags != flags_o)))
      $error("slop_fpu: op %0d d=%0d rm=%0d a=%h b=%h c=%h: got %h/%h, fp_eval %h/%h",
             chk_op, chk_d, chk_rm, chk_a, chk_b, chk_c, result_o, flags_o,
             chk_ref.result, chk_ref.flags);
  end
  // Streamed ops: the same check, in issue order.
  logic [2:0]      chk_wp, chk_rp;
  fp_eval_result_t chk_sq [8];
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      chk_wp <= 3'd0;
      chk_rp <= 3'd0;
    end else if (kill_i) begin
      chk_wp <= 3'd0;
      chk_rp <= 3'd0;
    end else begin
      if (strm_i) begin
        chk_sq[chk_wp] <= fp_eval(op_i, fmt_d_i, rm_i, a_i, b_i, c_i, aux_i);
        chk_wp <= chk_wp + 3'd1;
        if (req_i || (state_q != S_IDLE))
          $error("slop_fpu: streamed op while the FSM is in use");
        if ((op_i != op_q || fmt_d_i != d_q || rm_i != rm_q) && (chk_wp != chk_rp))
          $error("slop_fpu: stream changes its operation in flight");
      end
      if (strm_done_o) begin
        chk_rp <= chk_rp + 3'd1;
        if (chk_sq[chk_rp] != {result_o, flags_o})
          $error("slop_fpu: streamed op %0d d=%0d: got %h/%h, fp_eval %h/%h", op_q, d_q,
                 result_o, flags_o, chk_sq[chk_rp].result, chk_sq[chk_rp].flags);
      end
    end
  end
`endif

endmodule
`default_nettype wire
