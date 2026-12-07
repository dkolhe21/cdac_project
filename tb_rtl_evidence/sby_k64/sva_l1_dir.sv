// sva_l1_dir.sv — A1/A2/A3/A7 slice assertions for the co-landed L1 MESI + dir_ctrl.
//
// Slice model: ONE line (all traffic is on the single directory entry). The
// §16.3 per-line arrays and the 4x4 set are out of scope.
//
// Yosys 0.70 has no `bind`, so the .sby harness instantiates this checker and
// wires the observability ports. A bind-capable simulator (xsim) can attach the
// same checker non-invasively with:
//     bind fml_l1_dir sva_l1_dir u_sva (.*);
//
// A2.5 ("Owner is only consulted in DIR_E/DIR_M") is a coding-style property,
// not an SVA-expressible one; it is recorded as R5 in 01_DECISION_LOG.md.
`ifndef SVA_L1_DIR_SV
`define SVA_L1_DIR_SV

module sva_l1_dir import tile_pkg::*; (
    input logic                  clk,
    input logic                  rst_n,
    input l1_state_t             l1_0_state,
    input l1_state_t             l1_1_state,
    input dir_state_t            dir_state,
    input logic [TILE_COUNT-1:0] dir_sharers,
    input logic [TILE_ID_W-1:0]  dir_owner,
    input pending_op_t           dir_pending_op,
    input logic [TILE_ID_W-1:0]  dir_req_tile,
    input logic                  dir_rsp_valid,
    input logic [FLIT_W-1:0]     dir_rsp_flit,
    input logic                  dir_rxq_empty,
    input msg_type_t             dir_rx_msg,
    input logic [TILE_ID_W-1:0]  dir_rx_src,
    input logic                  l1_0_dispatch,
    input msg_type_t             l1_0_rx_msg,
    input logic                  l1_1_dispatch,
    input msg_type_t             l1_1_rx_msg,
    input logic                  l1_0_req_valid,
    input logic [FLIT_W-1:0]     l1_0_req_flit,
    input logic                  l1_1_req_valid,
    input logic [FLIT_W-1:0]     l1_1_req_flit
);

  localparam int NT = 2;   // L1 controllers instantiated in the formal harness

  function automatic logic is_held(input l1_state_t s);
    return (s == L1_S) || (s == L1_E) || (s == L1_M);
  endfunction
  function automatic logic is_excl(input l1_state_t s);
    return (s == L1_E) || (s == L1_M);
  endfunction
  function automatic logic is_wait(input dir_state_t s);
    return (s == DIR_MEM_WAIT) || (s == DIR_FWD_WAIT) || (s == DIR_INV_WAIT);
  endfunction

  logic holder0, holder1, s0, s1, own0, own1;
  assign holder0 = is_excl(l1_0_state);
  assign holder1 = is_excl(l1_1_state);
  assign s0      = (l1_0_state == L1_S);
  assign s1      = (l1_1_state == L1_S);
  // The owner may already be in its release transient while PUTS/PUTM is in flight.
  assign own0    = (l1_0_state == L1_E) || (l1_0_state == L1_M) ||
                   (l1_0_state == L1_EI_A) || (l1_0_state == L1_MI_A);
  assign own1    = (l1_1_state == L1_E) || (l1_1_state == L1_M) ||
                   (l1_1_state == L1_EI_A) || (l1_1_state == L1_MI_A);

  // ── Ruling B5: track in-flight PUTS/PUTM per tile ─────────────────────────
  logic [1:0] puts_inflight;
  logic [6:0] puts_timer [2];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      puts_inflight <= 2'b00;
      puts_timer[0] <= 7'd0;
      puts_timer[1] <= 7'd0;
    end else begin
      // Tile 0
      if (!dir_rxq_empty && (dir_rx_msg == MSG_PUTS || dir_rx_msg == MSG_PUTM) &&
          dir_rx_src == 2'd0) begin
        puts_inflight[0] <= 1'b0;
        puts_timer[0]    <= 7'd0;
      end else if (l1_0_req_valid && l1_0_req_flit[HDR_HEAD] &&
                   (msg_type_t'(l1_0_req_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_PUTS ||
                    msg_type_t'(l1_0_req_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_PUTM)) begin
        puts_inflight[0] <= 1'b1;
        puts_timer[0]    <= 7'd0;
      end else if (puts_inflight[0] && puts_timer[0] != 7'd127) begin
        puts_timer[0] <= puts_timer[0] + 7'd1;
      end

      // Tile 1
      if (!dir_rxq_empty && (dir_rx_msg == MSG_PUTS || dir_rx_msg == MSG_PUTM) &&
          dir_rx_src == 2'd1) begin
        puts_inflight[1] <= 1'b0;
        puts_timer[1]    <= 7'd0;
      end else if (l1_1_req_valid && l1_1_req_flit[HDR_HEAD] &&
                   (msg_type_t'(l1_1_req_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_PUTS ||
                    msg_type_t'(l1_1_req_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_PUTM)) begin
        puts_inflight[1] <= 1'b1;
        puts_timer[1]    <= 7'd0;
      end else if (puts_inflight[1] && puts_timer[1] != 7'd127) begin
        puts_timer[1] <= puts_timer[1] + 7'd1;
      end
    end
  end

  always_ff @(posedge clk) if (rst_n) begin

    // ── A1 — MESI invariants ────────────────────────────────────────────────
    a1_1: assert (!(l1_0_state == L1_M && l1_1_state == L1_M));
    a1_2: assert (!(l1_0_state == L1_E && l1_1_state == L1_E));
    a1_3: assert (!((s0 && (holder1)) || (s1 && (holder0))));
    a1_4a: assert (!(l1_0_state == L1_M && is_held(l1_1_state)));
    a1_4b: assert (!(l1_1_state == L1_M && is_held(l1_0_state)));

    // ── A2 — directory invariants ───────────────────────────────────────────
    // A2.1 DIR_I iff no stable L1 holds the line.
    a2_1: assert (!(dir_state == DIR_I &&
                    (is_held(l1_0_state) || is_held(l1_1_state))));
    // A2.2 (Ruling B5): A2.2a strict missing bit (S, E, or M has bit set),
    // A2.2b bounded extra bit (allowed only while puts_inflight[tile] == 1, <= 64 cycles).
    a2_2: assert (dir_state != DIR_S || (
                  (!is_held(l1_0_state) || dir_sharers[0]) &&
                  (!is_held(l1_1_state) || dir_sharers[1]) &&
                  (!dir_sharers[0] || is_held(l1_0_state) ||
                   (puts_inflight[0] && puts_timer[0] <= 7'd64)) &&
                  (!dir_sharers[1] || is_held(l1_1_state) ||
                   (puts_inflight[1] && puts_timer[1] <= 7'd64))));
    c_stale_bit_0: cover (puts_inflight[0] && !is_held(l1_0_state) && dir_sharers[0]);
    c_stale_bit_1: cover (puts_inflight[1] && !is_held(l1_1_state) && dir_sharers[1]);
    // A2.3 DIR_E/M => the only holder is Owner (a release transient still counts).
    a2_3: assert (!((dir_state == DIR_E || dir_state == DIR_M) &&
                    !((dir_owner == 0 && own0 && !is_held(l1_1_state)) ||
                      (dir_owner == 1 && own1 && !is_held(l1_0_state)))));
    // A2.4 DIR_I => Owner and sharers cleared (valid is encoded by state != DIR_I).
    a2_4: assert (dir_state != DIR_I || (dir_sharers == '0 && dir_owner == '0));
    // A2.6 DIR_E/M => Owner < NT and sharers == {Owner}.
    a2_6: assert (!((dir_state == DIR_E || dir_state == DIR_M) &&
                    ((dir_owner >= NT) || (dir_sharers != (1 << dir_owner)))));
    // No sharer bit may name a tile that is not in this instance.
    a2_6b: assert ((dir_sharers >> NT) == '0);
    // A2.7 every transient has a pending operation (valid is implied by state).
    a2_7: assert (!is_wait(dir_state) || dir_pending_op != POP_NONE);

    // ── A3 — message protocol (safety half) ─────────────────────────────────
    // No DATA without a pending request, and always to the requesting tile.
    if (dir_rsp_valid && dir_rsp_flit[HDR_HEAD]) begin
      if (msg_type_t'(dir_rsp_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_DATA) begin
        a3_1_data: assert (dir_pending_op != POP_NONE);
        a3_1_dst:  assert (dir_rsp_flit[HDR_DEST_LO +: TILE_ID_W] == dir_req_tile);
      end
      // A forward exists only while an owner exists and goes to that owner.
      if (msg_type_t'(dir_rsp_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_FWD_GETS ||
          msg_type_t'(dir_rsp_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_FWD_GETM) begin
        a3_1_fwd_state: assert (dir_state == DIR_E || dir_state == DIR_M ||
                                dir_state == DIR_FWD_WAIT);
        a3_1_fwd_dst:   assert (dir_rsp_flit[HDR_DEST_LO +: TILE_ID_W] == dir_owner);
      end
    end

    // ── A7 — directory FSM legality ─────────────────────────────────────────
    // Each *_WAIT exits only on UNBLOCK from the pending requester.
    if ($past(rst_n) && is_wait($past(dir_state)) &&
        dir_state != $past(dir_state)) begin
      a7_dir_exit: assert (!$past(dir_rxq_empty) &&
                           $past(dir_rx_msg) == MSG_UNBLOCK &&
                           $past(dir_rx_src) == $past(dir_req_tile));
    end

    // ── A7 — L1 FSM legality (both tiles) ───────────────────────────────────
    if ($past(rst_n)) begin
      case ($past(l1_0_state))
        L1_IS_D: a7_0_isd: assert (l1_0_state == L1_IS_D ||
                                   l1_0_state == L1_S || l1_0_state == L1_E);
        L1_IM_D: a7_0_imd: assert (l1_0_state == L1_IM_D ||
                                   l1_0_state == L1_M || l1_0_state == L1_S);
        L1_SM_D: a7_0_smd: assert (l1_0_state == L1_SM_D ||
                                   l1_0_state == L1_M || l1_0_state == L1_S);
        L1_EI_A: a7_0_eia: assert (l1_0_state == L1_EI_A || l1_0_state == L1_I);
        L1_MI_A: a7_0_mia: assert (l1_0_state == L1_MI_A || l1_0_state == L1_I);
        default: ;
      endcase
      case ($past(l1_1_state))
        L1_IS_D: a7_1_isd: assert (l1_1_state == L1_IS_D ||
                                   l1_1_state == L1_S || l1_1_state == L1_E);
        L1_IM_D: a7_1_imd: assert (l1_1_state == L1_IM_D ||
                                   l1_1_state == L1_M || l1_1_state == L1_S);
        L1_SM_D: a7_1_smd: assert (l1_1_state == L1_SM_D ||
                                   l1_1_state == L1_M || l1_1_state == L1_S);
        L1_EI_A: a7_1_eia: assert (l1_1_state == L1_EI_A || l1_1_state == L1_I);
        L1_MI_A: a7_1_mia: assert (l1_1_state == L1_MI_A || l1_1_state == L1_I);
        default: ;
      endcase

      // A transient leaves only via its defined event.
      if ($past(l1_0_state) == L1_IS_D || $past(l1_0_state) == L1_IM_D ||
          $past(l1_0_state) == L1_SM_D)
        a7_0_data: assert (l1_0_state == $past(l1_0_state) ||
                           ($past(l1_0_dispatch) && $past(l1_0_rx_msg) == MSG_DATA));
      if ($past(l1_1_state) == L1_IS_D || $past(l1_1_state) == L1_IM_D ||
          $past(l1_1_state) == L1_SM_D)
        a7_1_data: assert (l1_1_state == $past(l1_1_state) ||
                           ($past(l1_1_dispatch) && $past(l1_1_rx_msg) == MSG_DATA));
      if ($past(l1_0_state) == L1_EI_A || $past(l1_0_state) == L1_MI_A)
        a7_0_ack: assert (l1_0_state == $past(l1_0_state) ||
                          ($past(l1_0_dispatch) && $past(l1_0_rx_msg) == MSG_PUTACK));
      if ($past(l1_1_state) == L1_EI_A || $past(l1_1_state) == L1_MI_A)
        a7_1_ack: assert (l1_1_state == $past(l1_1_state) ||
                          ($past(l1_1_dispatch) && $past(l1_1_rx_msg) == MSG_PUTACK));
    end
  end

  // ── Ruling D2: UNBLOCK for tx N leaves L1 before any request for tx N+1 ──
  logic [1:0] unblk_pending;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      unblk_pending <= 2'b00;
    end else begin
      if (l1_0_req_valid && l1_0_req_flit[HDR_HEAD] &&
          msg_type_t'(l1_0_req_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_UNBLOCK)
        unblk_pending[0] <= 1'b0;
      else if (l1_0_dispatch && l1_0_rx_msg == MSG_DATA &&
               (l1_0_state == L1_IS_D || l1_0_state == L1_IM_D || l1_0_state == L1_SM_D))
        unblk_pending[0] <= 1'b1;

      if (l1_1_req_valid && l1_1_req_flit[HDR_HEAD] &&
          msg_type_t'(l1_1_req_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_UNBLOCK)
        unblk_pending[1] <= 1'b0;
      else if (l1_1_dispatch && l1_1_rx_msg == MSG_DATA &&
               (l1_1_state == L1_IS_D || l1_1_state == L1_IM_D || l1_1_state == L1_SM_D))
        unblk_pending[1] <= 1'b1;

      if (unblk_pending[0] && l1_0_req_valid && l1_0_req_flit[HDR_HEAD]) begin
        a_d2_unblk_before_req_0: assert (
            msg_type_t'(l1_0_req_flit[HDR_MSG_HI:HDR_MSG_LO]) != MSG_GETS &&
            msg_type_t'(l1_0_req_flit[HDR_MSG_HI:HDR_MSG_LO]) != MSG_GETM &&
            msg_type_t'(l1_0_req_flit[HDR_MSG_HI:HDR_MSG_LO]) != MSG_PUTM &&
            msg_type_t'(l1_0_req_flit[HDR_MSG_HI:HDR_MSG_LO]) != MSG_PUTS);
      end
      if (unblk_pending[1] && l1_1_req_valid && l1_1_req_flit[HDR_HEAD]) begin
        a_d2_unblk_before_req_1: assert (
            msg_type_t'(l1_1_req_flit[HDR_MSG_HI:HDR_MSG_LO]) != MSG_GETS &&
            msg_type_t'(l1_1_req_flit[HDR_MSG_HI:HDR_MSG_LO]) != MSG_GETM &&
            msg_type_t'(l1_1_req_flit[HDR_MSG_HI:HDR_MSG_LO]) != MSG_PUTM &&
            msg_type_t'(l1_1_req_flit[HDR_MSG_HI:HDR_MSG_LO]) != MSG_PUTS);
      end
    end
  end

  // ── A_DATAFWD_SINGLE (Q29 interim ruling) ─────────────────────────────────
  // At most one DATAFWD may be in flight per line per requester.
  //
  // Observation: the directory consumes the head of its RX mailbox only in
  // DIR_FWD_WAIT (rtl/directory/dir_ctrl.sv:295), so a cycle in which the
  // mailbox head is a MSG_DATAFWD from requester X while the directory is in
  // DIR_FWD_WAIT is one DATAFWD of X being accepted. This slice carries ONE
  // directory line (see the file header), so "per line" is implied and the
  // count is kept per requester.
  //
  // The environment assume - a requester never issues a second DATAFWD for
  // the same line - is DEFERRED to the college machine (Q29 interim ruling).
  // The RTL rejects such a duplicate with an $error (A_DATAFWD_SINGLE in
  // rtl/directory/dir_ctrl.sv); this checker states the property the
  // environment must not break.
  logic [1:0] dfw_pops_0, dfw_pops_1;
  logic dfw_pop_0, dfw_pop_1;
  assign dfw_pop_0 = (dir_state == DIR_FWD_WAIT) && !dir_rxq_empty &&
                     (dir_rx_msg == MSG_DATAFWD) && (dir_rx_src == 2'd0);
  assign dfw_pop_1 = (dir_state == DIR_FWD_WAIT) && !dir_rxq_empty &&
                     (dir_rx_msg == MSG_DATAFWD) && (dir_rx_src == 2'd1);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dfw_pops_0 <= 2'd0;
      dfw_pops_1 <= 2'd0;
    end else begin
      if (dfw_pop_0) dfw_pops_0 <= dfw_pops_0 + 2'd1;
      else if (dir_state != DIR_FWD_WAIT) dfw_pops_0 <= 2'd0;
      if (dfw_pop_1) dfw_pops_1 <= dfw_pops_1 + 2'd1;
      else if (dir_state != DIR_FWD_WAIT) dfw_pops_1 <= 2'd0;
    end
  end

  always_ff @(posedge clk) if (rst_n) begin
    // ── A_DATAFWD_SINGLE (Q29): at most one DATAFWD in flight per requester ──
    a_datafwd_single_0: assert (dfw_pops_0 <= 2'd1);
    a_datafwd_single_1: assert (dfw_pops_1 <= 2'd1);
  end
endmodule
`endif
