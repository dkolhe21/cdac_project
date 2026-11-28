// l2_ctrl.sv — L2 bank controller + Directory Transaction Record (DTR)
// resp routing assumes same-cycle bank response. Re-check when l2_bank has latency.
// §16.3 (N3a, N13): bank access port and arbitration
// §3.7: DTR — one outstanding transaction per bank, 5 pending_op codes
// WP §3.2: "single serialized access port; service order not fixed"
// Spec: WP §3.2, §3.7, WORK_BREAKDOWN_16.md §16.3, §16.5
// WP ruling B9: three per-source FIFO queues (depth 4), fair rotation across sources.
// B8 is closed (ruling AJ): an aborted access re-issues as a NEW request at the back of the
// directory's per-line VC0 queue (invariant I4); the oldest pending request completes.
// Combined with ruling B9 (per-source FIFO + round-robin at the bank), each source's request
// order is preserved and cross-source ordering is not required by B8. The bank satisfies
// both rulings without additional same-line ordering logic.

`include "tile_pkg.sv"

module l2_ctrl
  import tile_pkg::*;
(
  input  logic                        clk,
  input  logic                        rst_n,

  // ── Requests from three sources (all go through the serialized bank port) ──
  // 1. Local L1 fill request (from l1_mesi_ctrl)
  input  logic                        l1_req_valid,
  input  logic [ADDR_W-1:0]           l1_req_addr,
  input  logic                        l1_req_we,       // 1 = write-back from L1
  input  logic                        l1_req_dirty,
  input  logic [LINE_BITS-1:0]        l1_req_wdata,
  output logic                        l1_req_ready,
  // Fill data returned to L1 on a hit
  output logic                        l1_resp_hit,
  output logic [LINE_BITS-1:0]        l1_resp_data,

  // 2. Remote (NoC) fill request (from NIC, decoded by dir_ctrl)
  input  logic                        rem_req_valid,
  input  logic [ADDR_W-1:0]           rem_req_addr,
  input  logic                        rem_req_we,
  input  logic                        rem_req_dirty,
  input  logic [LINE_BITS-1:0]        rem_req_wdata,
  output logic                        rem_req_ready,
  output logic                        rem_resp_hit,
  output logic [LINE_BITS-1:0]        rem_resp_data,
  output logic                        rem_resp_dirty, // current dirty bit

  // 3. Memory-tap fill/write-back (from mem_tap)
  input  logic                        tap_req_valid,
  input  logic [ADDR_W-1:0]           tap_req_addr,
  input  logic                        tap_req_we,
  input  logic                        tap_req_dirty,
  input  logic [LINE_BITS-1:0]        tap_req_wdata,
  output logic                        tap_req_ready,

  // ── DTR interface (to dir_ctrl) ───────────────────────────────────────────
  output logic                        dtr_busy,       // 1 = transaction in flight
  output pending_op_t                 dtr_pending_op, // current pending op code
  output logic [ADDR_W-1:0]           dtr_addr,       // address of pending transaction
  input  logic                        dtr_set_valid,  // dir_ctrl sets DTR
  input  pending_op_t                 dtr_set_op,
  input  logic [ADDR_W-1:0]           dtr_set_addr,
  input  logic                        dtr_clear,      // dir_ctrl clears DTR on UNBLOCK

  // ── Victim info (to dir_ctrl, to decide write-back) ──────────────────────
  output logic                        victim_valid,
  output logic                        victim_dirty,
  output logic [L2_ADDR_TAG_W-1:0]   victim_tag,
  output logic [LINE_BITS-1:0]        victim_data
);

  // ─── Arbitration — three per-source FIFO queues, fair rotation (WP ruling B9) ──
  // Depth 4 transactions each. Round-robin grant across non-empty queues.
  // B8 is closed (ruling AJ): an aborted access re-issues as a NEW request at the back of the
  // directory's per-line VC0 queue (invariant I4); the oldest pending request completes.
  // Combined with ruling B9 (per-source FIFO + round-robin at the bank), each source's request
  // order is preserved and cross-source ordering is not required by B8. The bank satisfies
  // both rulings without additional same-line ordering logic.
  localparam int ARB_DEPTH = 4;
  localparam int ARB_PTR_W = $clog2(ARB_DEPTH);

  typedef enum logic [1:0] {
    ARB_L1   = 2'd0,
    ARB_REM  = 2'd1,
    ARB_TAP  = 2'd2
  } src_t;

  // Per-source request queues
  logic [ADDR_W-1:0]         req_q_addr  [3][ARB_DEPTH];
  logic                      req_q_we    [3][ARB_DEPTH];
  logic                      req_q_dirty [3][ARB_DEPTH];
  logic [LINE_BITS-1:0]      req_q_wdata [3][ARB_DEPTH];
  logic [ARB_PTR_W-1:0]      req_q_wr    [3];
  logic [ARB_PTR_W-1:0]      req_q_rd    [3];
  logic [ARB_PTR_W:0]        req_q_cnt   [3];

  // Round-robin arbiter state
  logic [1:0] rr_ptr;  // next source to try: 0=L1, 1=REM, 2=TAP
  logic [1:0] granted_src;
  logic       grant_valid;

  // Bank wiring
  logic                      bank_req_valid;
  logic [ADDR_W-1:0]         bank_req_addr;
  logic                      bank_req_we;
  logic                      bank_req_dirty;
  logic [LINE_BITS-1:0]      bank_req_wdata;
  logic                      bank_req_ready;
  logic                      bank_resp_hit;
  logic [LINE_BITS-1:0]      bank_resp_data;
  logic                      bank_resp_dirty;
  logic [L2_ADDR_TAG_W-1:0]  bank_resp_tag;

  // push/release helpers (single driver for req_q_cnt / req_q_wr / req_q_rd)
  wire push_l1  = l1_req_valid  && l1_req_ready;
  wire push_rem = rem_req_valid && rem_req_ready;
  wire push_tap = tap_req_valid && tap_req_ready;
  wire pop_l1   = bank_req_valid && (granted_src == ARB_L1);
  wire pop_rem  = bank_req_valid && (granted_src == ARB_REM);
  wire pop_tap  = bank_req_valid && (granted_src == ARB_TAP);

  // Source ready depends ONLY on own queue not full (not grant_valid, not bank_req_ready)
  assign l1_req_ready  = (req_q_cnt[ARB_L1]  != (ARB_PTR_W + 1)'(ARB_DEPTH));
  assign rem_req_ready = (req_q_cnt[ARB_REM] != (ARB_PTR_W + 1)'(ARB_DEPTH));
  assign tap_req_ready = (req_q_cnt[ARB_TAP] != (ARB_PTR_W + 1)'(ARB_DEPTH));

  // ONE always_ff drives req_q_wr, req_q_rd, req_q_cnt (no multi-driver)
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      req_q_wr[ARB_L1]  <= '0; req_q_rd[ARB_L1]  <= '0; req_q_cnt[ARB_L1]  <= '0;
      req_q_wr[ARB_REM] <= '0; req_q_rd[ARB_REM] <= '0; req_q_cnt[ARB_REM] <= '0;
      req_q_wr[ARB_TAP] <= '0; req_q_rd[ARB_TAP] <= '0; req_q_cnt[ARB_TAP] <= '0;
    end else begin
      // push payload + write pointer
      if (push_l1) begin
        req_q_addr[ARB_L1][req_q_wr[ARB_L1]]   <= l1_req_addr;
        req_q_we[ARB_L1][req_q_wr[ARB_L1]]     <= l1_req_we;
        req_q_dirty[ARB_L1][req_q_wr[ARB_L1]]  <= l1_req_dirty;
        req_q_wdata[ARB_L1][req_q_wr[ARB_L1]]  <= l1_req_wdata;
        req_q_wr[ARB_L1] <= req_q_wr[ARB_L1] + 1'b1;
      end
      if (push_rem) begin
        req_q_addr[ARB_REM][req_q_wr[ARB_REM]]  <= rem_req_addr;
        req_q_we[ARB_REM][req_q_wr[ARB_REM]]    <= rem_req_we;
        req_q_dirty[ARB_REM][req_q_wr[ARB_REM]] <= rem_req_dirty;
        req_q_wdata[ARB_REM][req_q_wr[ARB_REM]] <= rem_req_wdata;
        req_q_wr[ARB_REM] <= req_q_wr[ARB_REM] + 1'b1;
      end
      if (push_tap) begin
        req_q_addr[ARB_TAP][req_q_wr[ARB_TAP]]  <= tap_req_addr;
        req_q_we[ARB_TAP][req_q_wr[ARB_TAP]]    <= tap_req_we;
        req_q_dirty[ARB_TAP][req_q_wr[ARB_TAP]] <= tap_req_dirty;
        req_q_wdata[ARB_TAP][req_q_wr[ARB_TAP]] <= tap_req_wdata;
        req_q_wr[ARB_TAP] <= req_q_wr[ARB_TAP] + 1'b1;
      end
      // pop read pointer
      if (pop_l1)  req_q_rd[ARB_L1]  <= req_q_rd[ARB_L1]  + 1'b1;
      if (pop_rem) req_q_rd[ARB_REM] <= req_q_rd[ARB_REM] + 1'b1;
      if (pop_tap) req_q_rd[ARB_TAP] <= req_q_rd[ARB_TAP] + 1'b1;
      // occupancy: single assignment per source; same-cycle push+pop nets out
      req_q_cnt[ARB_L1]  <= req_q_cnt[ARB_L1]  + (push_l1  ? 3'd1 : 3'd0) - (pop_l1  ? 3'd1 : 3'd0);
      req_q_cnt[ARB_REM] <= req_q_cnt[ARB_REM] + (push_rem ? 3'd1 : 3'd0) - (pop_rem ? 3'd1 : 3'd0);
      req_q_cnt[ARB_TAP] <= req_q_cnt[ARB_TAP] + (push_tap ? 3'd1 : 3'd0) - (pop_tap ? 3'd1 : 3'd0);
    end
  end

  // round-robin pointer; wrap source 2 (ARB_TAP) back to source 0
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) rr_ptr <= 2'd0;
    else if (bank_req_valid)
      rr_ptr <= (granted_src == ARB_TAP) ? 2'd0 : granted_src + 2'd1;
  end

  // Combinational: find next non-empty queue in round-robin order
  always_comb begin
    grant_valid = 1'b0;
    granted_src = ARB_L1;
    case (rr_ptr)
      2'd0: begin
        if (req_q_cnt[ARB_L1]  != 0) begin grant_valid = 1'b1; granted_src = ARB_L1;  end
        else if (req_q_cnt[ARB_REM] != 0) begin grant_valid = 1'b1; granted_src = ARB_REM; end
        else if (req_q_cnt[ARB_TAP] != 0) begin grant_valid = 1'b1; granted_src = ARB_TAP; end
      end
      2'd1: begin
        if (req_q_cnt[ARB_REM] != 0) begin grant_valid = 1'b1; granted_src = ARB_REM; end
        else if (req_q_cnt[ARB_TAP] != 0) begin grant_valid = 1'b1; granted_src = ARB_TAP; end
        else if (req_q_cnt[ARB_L1]  != 0) begin grant_valid = 1'b1; granted_src = ARB_L1;  end
      end
      default: begin // 2'd2
        if (req_q_cnt[ARB_TAP] != 0) begin grant_valid = 1'b1; granted_src = ARB_TAP; end
        else if (req_q_cnt[ARB_L1]  != 0) begin grant_valid = 1'b1; granted_src = ARB_L1;  end
        else if (req_q_cnt[ARB_REM] != 0) begin grant_valid = 1'b1; granted_src = ARB_REM; end
      end
    endcase
  end

  // Mux granted request to bank; issue grant from the queue head when bank_req_ready = 1
  always_comb begin
    case (granted_src)
      ARB_TAP: begin
        bank_req_valid = grant_valid && bank_req_ready;
        bank_req_addr  = req_q_addr[ARB_TAP][req_q_rd[ARB_TAP]];
        bank_req_we    = req_q_we[ARB_TAP][req_q_rd[ARB_TAP]];
        bank_req_dirty = req_q_dirty[ARB_TAP][req_q_rd[ARB_TAP]];
        bank_req_wdata = req_q_wdata[ARB_TAP][req_q_rd[ARB_TAP]];
      end
      ARB_REM: begin
        bank_req_valid = grant_valid && bank_req_ready;
        bank_req_addr  = req_q_addr[ARB_REM][req_q_rd[ARB_REM]];
        bank_req_we    = req_q_we[ARB_REM][req_q_rd[ARB_REM]];
        bank_req_dirty = req_q_dirty[ARB_REM][req_q_rd[ARB_REM]];
        bank_req_wdata = req_q_wdata[ARB_REM][req_q_rd[ARB_REM]];
      end
      default: begin // ARB_L1
        bank_req_valid = grant_valid && bank_req_ready;
        bank_req_addr  = req_q_addr[ARB_L1][req_q_rd[ARB_L1]];
        bank_req_we    = req_q_we[ARB_L1][req_q_rd[ARB_L1]];
        bank_req_dirty = req_q_dirty[ARB_L1][req_q_rd[ARB_L1]];
        bank_req_wdata = req_q_wdata[ARB_L1][req_q_rd[ARB_L1]];
      end
    endcase
  end

  // ─── Bank instance ────────────────────────────────────────────────────────
  l2_bank u_bank (
    .clk          (clk),
    .rst_n        (rst_n),
    .req_valid    (bank_req_valid),
    .req_ready    (bank_req_ready),
    .req_addr     (bank_req_addr),
    .req_we       (bank_req_we),
    .req_dirty    (bank_req_dirty),
    .req_wdata    (bank_req_wdata),
    .resp_hit     (bank_resp_hit),
    .resp_rdata   (bank_resp_data),
    .resp_dirty   (bank_resp_dirty),
    .resp_tag     (bank_resp_tag),
    .victim_data  (victim_data),
    .victim_dirty (victim_dirty),
    .victim_tag   (victim_tag),
    .victim_valid (victim_valid)
  );

  // ─── Route bank hit response to the right source ──────────────────────────
  assign l1_resp_hit   = bank_resp_hit && grant_valid && (granted_src == ARB_L1);
  assign l1_resp_data  = bank_resp_data;
  assign rem_resp_hit  = bank_resp_hit && grant_valid && (granted_src == ARB_REM);
  assign rem_resp_data = bank_resp_data;
  assign rem_resp_dirty = bank_resp_dirty;

  // ─── DTR — one outstanding transaction per bank (§3.7) ───────────────────
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dtr_busy        <= 1'b0;
      dtr_pending_op  <= POP_NONE;
      dtr_addr        <= '0;
    end else begin
      if (dtr_clear) begin
        dtr_busy       <= 1'b0;
        dtr_pending_op <= POP_NONE;
        dtr_addr       <= '0;
      end else if (dtr_set_valid && !dtr_busy) begin
        dtr_busy       <= 1'b1;
        dtr_pending_op <= dtr_set_op;
        dtr_addr       <= dtr_set_addr;
      end
    end
  end

  // R3 frozen bank port outputs reserved until tag-compare logic lands in l2_ctrl
  logic _unused_ok;
  assign _unused_ok = &{1'b0, bank_resp_tag, 1'b0};

endmodule
