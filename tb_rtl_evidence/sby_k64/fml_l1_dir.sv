// fml_l1_dir.sv — formal harness for the F1-F8 forward slice (2 L1s + dir + bank).
//
// Slice model: ONE line (all traffic on LINE), matching the co-landed one-entry
// directory. The merge FIFO / demux stand in for the router+NIC until §16.4:
// they are environment, not RTL under proof. Depth 64 cannot overflow because a
// source can queue at most 4 messages x 9 flits while the other source holds the
// packet-atomic drain.
`ifndef FML_L1_DIR_SV
`define FML_L1_DIR_SV

module fml_l1_dir import tile_pkg::*; (
    input logic clk,
    // Free core stimulus. Top-level inputs are free in BMC; keeping them as
    // module inputs (not undriven nets) makes every reader see the same value.
    input logic c0v, c0w, c0e, c1v, c1w, c1e,
    input logic [LINE_BITS-1:0] c0d, c1d
);

  localparam logic [ADDR_W-1:0] LINE = 32'h40;

  // Two-cycle reset, then free-running.
  logic [1:0] rst_cnt = 2'd0;
  always_ff @(posedge clk) if (rst_cnt != 2'd2) rst_cnt <= rst_cnt + 2'd1;
  wire rst_n = (rst_cnt == 2'd2);

  logic c0rv, c1rv;
  logic [LINE_BITS-1:0] c0rd, c1rd;

  // ── L1 #0 ─────────────────────────────────────────────────────────────────
  logic l1_0_req_valid, l1_1_req_valid;
  logic [FLIT_W-1:0] l1_0_req_flit, l1_1_req_flit;
  logic l1_0_rsp_valid, l1_1_rsp_valid;
  logic [FLIT_W-1:0] l1_0_rsp_flit, l1_1_rsp_flit;
  l1_state_t l1_0_state, l1_1_state;
  logic l1_0_dispatch, l1_1_dispatch;
  msg_type_t l1_0_rx_msg, l1_1_rx_msg;

  l1_mesi_ctrl l1_0 (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
    .core_req_valid(c0v), .core_req_is_write(c0w), .core_req_addr(LINE),
    .core_req_wdata(c0d), .core_evict_valid(c0e),
    .core_rsp_valid(c0rv), .core_rsp_rdata(c0rd),
    .bank_req_valid(), .bank_req_is_write(), .bank_req_addr(),
    .bank_req_wdata(), .bank_req_wstrb(), .bank_req_source(),
    .bank_rsp_valid(1'b0), .bank_rsp_rdata('0), .bank_rsp_rstrb('0), .bank_rsp_rlast(1'b0),
    .noc_req_valid(l1_0_req_valid), .noc_req_flit(l1_0_req_flit),
    .noc_rsp_valid(l1_0_rsp_valid), .noc_rsp_flit(l1_0_rsp_flit),
    .mesi_state(l1_0_state), .line_addr(), .line_data(),
    .vic_valid_o(), .vic_state_o(), .vic_addr_o(),
    .rx_oflow_o(), .tx_oflow_o(),
    .dispatch_o(l1_0_dispatch), .rx_msg_o(l1_0_rx_msg)
  );

  // ── L1 #1 ─────────────────────────────────────────────────────────────────
  l1_mesi_ctrl l1_1 (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd1),
    .core_req_valid(c1v), .core_req_is_write(c1w), .core_req_addr(LINE),
    .core_req_wdata(c1d), .core_evict_valid(c1e),
    .core_rsp_valid(c1rv), .core_rsp_rdata(c1rd),
    .bank_req_valid(), .bank_req_is_write(), .bank_req_addr(),
    .bank_req_wdata(), .bank_req_wstrb(), .bank_req_source(),
    .bank_rsp_valid(1'b0), .bank_rsp_rdata('0), .bank_rsp_rstrb('0), .bank_rsp_rlast(1'b0),
    .noc_req_valid(l1_1_req_valid), .noc_req_flit(l1_1_req_flit),
    .noc_rsp_valid(l1_1_rsp_valid), .noc_rsp_flit(l1_1_rsp_flit),
    .mesi_state(l1_1_state), .line_addr(), .line_data(),
    .vic_valid_o(), .vic_state_o(), .vic_addr_o(),
    .rx_oflow_o(), .tx_oflow_o(),
    .dispatch_o(l1_1_dispatch), .rx_msg_o(l1_1_rx_msg)
  );

  // ── L1 -> directory packet-atomic merge (64 flits per source) ─────────────
  localparam int MF_DEPTH = 64;
  logic [FLIT_W-1:0] mf0 [MF_DEPTH];
  logic [FLIT_W-1:0] mf1 [MF_DEPTH];
  logic [5:0] mf0_wr, mf0_rd;      // the array index (MF_DEPTH = 64)
  logic [5:0] mf1_wr, mf1_rd;
  logic [6:0] mf0_cnt;
  logic [6:0] mf1_cnt;
  logic mf_rr;                       // the round robin between the messages
  logic dir_req_valid;
  logic [FLIT_W-1:0] dir_req_flit;
  logic drain0, drain1, ovf;

  // ── the per-VC credit (WP §3.5) ─────────────────────────────────────────
  // The downstream of the L1 traffic is the directory's RX mailbox: 4 entries
  // per VC (RXQ_DEPTH). dir_ctrl exports its per-VC occupancy (the Q28 R-A
  // observability rx_vc_occ_o), so the credit is exact:
  //
  //   cred[v] = 4 - (the mailbox occupancy) - (the message in flight)
  //
  // A message entering the directory reserves one credit (at its head flit);
  // a credit returns when the directory pops the message (the mailbox shrinks).
  // This is the NIC's credit logic (rtl/nic/nic.sv:195-213, §3.5: "a flit is
  // transmitted only when a credit is available; a credit returns when the
  // downstream FIFO advances") mirrored in the harness, and it REPLACES the
  // provisional `assume(!dir_oflow)` of R5: the mailbox can no longer overrun,
  // so the overrun is an ASSERT now (env_no_dir_oflow).
  logic [7:0]           dir_rx_vc_occ   [NUM_VCS];  // the mailbox occupancy
  logic [7:0]           dir_rx_vc_occ_q [NUM_VCS];  // the previous value
  logic [CREDIT_W-1:0]  cred            [NUM_VCS];  // the per-VC credit
  logic [CREDIT_W-1:0]  cred_n          [NUM_VCS];
  logic                 mf_next_head;                // the flit out starts a message
  logic [1:0]           mf_next_vc;                  // its VC
  logic [1:0]           mf0_vc, mf1_vc;              // the next header's VC
  logic                 mf0_cred_ok, mf1_cred_ok;    // that VC has a credit

  // ── the message in progress (the merge is packet-atomic) ────────────────
  // The merge drains ONE message at a time: the source that sent the header
  // keeps the drain until the message's last body flit has gone out, so the
  // directory's single RX reassembler never sees two sources inside one
  // message. The length comes from the LEN in the HEADER - the HEAD bit of a
  // BODY flit is line data (the Q32 class of bug), so it is never read.
  logic        mf_msg_active;   // a message is in progress
  logic        mf_msg_src;      // its source (0 or 1)
  logic [5:0]  mf_msg_left;     // the body flits still to come

  always_comb begin
    // the next flit of a source is always a HEADER (the merge consumes a
    // source's flits in order and a message is complete before the next one
    // starts), so its VC field may be read
    mf0_vc = '0;
    mf1_vc = '0;
    if (mf0_cnt != 0) mf0_vc = mf0[mf0_rd][HDR_VC_HI:HDR_VC_LO];
    if (mf1_cnt != 0) mf1_vc = mf1[mf1_rd][HDR_VC_HI:HDR_VC_LO];
    mf0_cred_ok = (mf0_cnt == 0) || (cred[mf0_vc] != '0);
    mf1_cred_ok = (mf1_cnt == 0) || (cred[mf1_vc] != '0);

    drain0 = 1'b0;
    drain1 = 1'b0;
    if (mf_msg_active) begin
      // the message in progress owns the drain
      if (mf_msg_src == 1'b0) drain0 = (mf0_cnt != 0);
      else                    drain1 = (mf1_cnt != 0);
    end else if (mf0_cnt != 0 && mf0_cred_ok &&
                 (mf_rr == 1'b0 || mf1_cnt == 0 || !mf1_cred_ok)) begin
      drain0 = 1'b1;
    end else if (mf1_cnt != 0 && mf1_cred_ok) begin
      drain1 = 1'b1;
    end

    // the next flit starts a message iff no message is in progress; its VC
    // comes from the header (never from a body flit)
    mf_next_head = !mf_msg_active && (drain0 || drain1);
    mf_next_vc   = drain0 ? mf0_vc : mf1_vc;
  end

  // the credit counters: a pop returns one credit, a message entering takes one
  always_comb begin
    for (int v = 0; v < NUM_VCS; v++) begin
      cred_n[v] = cred[v];
      if (dir_rx_vc_occ[v] < dir_rx_vc_occ_q[v]) cred_n[v] = cred_n[v] + 1'b1;
    end
    if ((drain0 || drain1) && mf_next_head)
      cred_n[mf_next_vc] = cred_n[mf_next_vc] - 1'b1;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int v = 0; v < NUM_VCS; v++) begin
        cred[v]            <= CREDIT_W'(VC_DEPTH);
        dir_rx_vc_occ_q[v] <= 8'd0;
      end
    end else begin
      for (int v = 0; v < NUM_VCS; v++) begin
        cred[v]            <= cred_n[v];
        dir_rx_vc_occ_q[v] <= dir_rx_vc_occ[v];
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mf0_wr <= '0; mf0_rd <= '0; mf0_cnt <= '0;
      mf1_wr <= '0; mf1_rd <= '0; mf1_cnt <= '0;
      mf_rr <= 1'b0; mf_msg_active <= 1'b0; mf_msg_src <= 1'b0; mf_msg_left <= '0;
      dir_req_valid <= 1'b0; dir_req_flit <= '0; ovf <= 1'b0;
    end else begin
      if (l1_0_req_valid) begin
        mf0[mf0_wr] <= l1_0_req_flit;
        mf0_wr <= mf0_wr + 1'b1;
        if (mf0_cnt >= MF_DEPTH - 1) ovf <= 1'b1;
      end
      if (l1_1_req_valid) begin
        mf1[mf1_wr] <= l1_1_req_flit;
        mf1_wr <= mf1_wr + 1'b1;
        if (mf1_cnt >= MF_DEPTH - 1) ovf <= 1'b1;
      end

      if (drain0 || drain1) begin
        dir_req_valid <= 1'b1;
        dir_req_flit  <= drain0 ? mf0[mf0_rd] : mf1[mf1_rd];
        if (drain0) mf0_rd <= mf0_rd + 1'b1;
        else        mf1_rd <= mf1_rd + 1'b1;
        if (mf_msg_active) begin
          // a body flit of the message in progress
          mf_msg_left <= mf_msg_left - 1'b1;
          if (mf_msg_left == 6'd1) begin
            mf_msg_active <= 1'b0;      // the message is complete
            mf_rr <= ~mf_msg_src;       // the other source goes next
          end
        end else begin
          // a header: the LEN says how many body flits follow it
          mf_msg_src    <= drain0 ? 1'b0 : 1'b1;
          mf_msg_left   <= (drain0 ? mf0[mf0_rd][HDR_LEN_HI:HDR_LEN_LO]
                                   : mf1[mf1_rd][HDR_LEN_HI:HDR_LEN_LO]) - 6'd1;
          mf_msg_active <= ((drain0 ? mf0[mf0_rd][HDR_LEN_HI:HDR_LEN_LO]
                                    : mf1[mf1_rd][HDR_LEN_HI:HDR_LEN_LO]) != 6'd1);
        end
      end else begin
        dir_req_valid <= 1'b0;
        dir_req_flit  <= '0;
      end

      mf0_cnt <= mf0_cnt + (l1_0_req_valid ? 7'd1 : 7'd0)
                          - (drain0 ? 7'd1 : 7'd0);
      mf1_cnt <= mf1_cnt + (l1_1_req_valid ? 7'd1 : 7'd0)
                          - (drain1 ? 7'd1 : 7'd0);
    end
  end

  // ── Directory ─────────────────────────────────────────────────────────────
  logic dir_rsp_valid;
  logic [FLIT_W-1:0] dir_rsp_flit;
  dir_state_t dir_state;
  logic [TILE_ID_W-1:0] dir_owner, dir_req_tile, dir_rx_src;
  logic [TILE_COUNT-1:0] dir_sharers;
  logic [ADDR_W-1:0] dir_dline;
  pending_op_t dir_pending_op;
  logic dir_rxq_empty;
  msg_type_t dir_rx_msg;
  logic dir_dtr_busy;
  logic dir_oflow;      // sticky: directory mailbox overrun

  logic bank_req_valid, bank_req_is_write;
  logic [ADDR_W-1:0] bank_req_addr;
  logic [LINE_BITS-1:0] bank_req_wdata;
  logic [LINE_BITS/8-1:0] bank_req_wstrb;
  bank_src_e bank_req_source;
  logic bank_rsp_valid;
  logic [LINE_BITS-1:0] bank_rsp_rdata;
  logic dtr_busy;

  dir_ctrl dir_0 (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
    .bank_req_valid(bank_req_valid), .bank_req_is_write(bank_req_is_write),
    .bank_req_addr(bank_req_addr), .bank_req_wdata(bank_req_wdata),
    .bank_req_wstrb(bank_req_wstrb), .bank_req_source(bank_req_source),
    .bank_rsp_valid(bank_rsp_valid), .bank_rsp_rdata(bank_rsp_rdata),
    .bank_rsp_rstrb('0), .bank_rsp_rlast(bank_rsp_valid),
    .noc_req_valid(dir_req_valid), .noc_req_flit(dir_req_flit),
    .noc_rsp_valid(dir_rsp_valid), .noc_rsp_flit(dir_rsp_flit),
    .dir_state_o(dir_state), .owner_o(dir_owner),
    .sharers_o(dir_sharers), .dline_o(dir_dline),
    .pending_op_o(dir_pending_op), .req_tile_o(dir_req_tile),
    .rxq_empty_o(dir_rxq_empty), .rx_msg_o(dir_rx_msg), .rx_src_o(dir_rx_src),
    .rx_vc_occ_o({dir_rx_vc_occ[3], dir_rx_vc_occ[2], dir_rx_vc_occ[1], dir_rx_vc_occ[0]}),
    .rx_oflow_o(dir_oflow), .tx_oflow_o(), .dtr_busy(dtr_busy)
  );

  // ── Directory -> L1 demux (dest is valid only on the head flit) ──────────
  logic dmux_active;
  logic [3:0] dmux_flt;
  logic [TILE_ID_W-1:0] dmux_dst;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dmux_active <= 1'b0; dmux_flt <= 4'd0; dmux_dst <= '0;
    end else if (dir_rsp_valid) begin
      if (!dmux_active) begin
        if (dir_rsp_flit[HDR_HEAD]) begin
          dmux_dst <= dir_rsp_flit[HDR_DEST_LO +: TILE_ID_W];
          dmux_flt <= 4'd0;
          dmux_active <= (dir_rsp_flit[HDR_LEN_HI:HDR_LEN_LO] != 6'd1);
        end
      end else if (dmux_flt == 4'd7) begin
        dmux_active <= 1'b0; dmux_flt <= 4'd0;
      end else begin
        dmux_flt <= dmux_flt + 4'd1;
      end
    end
  end

  wire [TILE_ID_W-1:0] dmux_dst_cur =
      dmux_active ? dmux_dst : dir_rsp_flit[HDR_DEST_LO +: TILE_ID_W];

  assign l1_0_rsp_valid = dir_rsp_valid && (dmux_dst_cur == 2'd0);
  assign l1_0_rsp_flit  = dir_rsp_flit;
  assign l1_1_rsp_valid = dir_rsp_valid && (dmux_dst_cur == 2'd1);
  assign l1_1_rsp_flit  = dir_rsp_flit;

  // ── L2 bank model: one line, 1-cycle read, writes update the line ───────
  logic [LINE_BITS-1:0] bank_data, bank_rsp_rdata_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      bank_data <= '0;
      bank_rsp_valid <= 1'b0;
      bank_rsp_rdata_q <= '0;
    end else begin
      bank_rsp_valid <= bank_req_valid && !bank_req_is_write;
      if (bank_req_valid && !bank_req_is_write)
        bank_rsp_rdata_q <= bank_data;
      if (bank_req_valid && bank_req_is_write)
        bank_data <= bank_req_wdata;
    end
  end
  assign bank_rsp_rdata = bank_rsp_rdata_q;

  // ── Assertions (direct instantiation: Yosys has no bind) ─────────────────
  sva_l1_dir u_sva (
    .clk(clk), .rst_n(rst_n),
    .l1_0_state(l1_0_state), .l1_1_state(l1_1_state),
    .dir_state(dir_state), .dir_sharers(dir_sharers), .dir_owner(dir_owner),
    .dir_pending_op(dir_pending_op), .dir_req_tile(dir_req_tile),
    .dir_rsp_valid(dir_rsp_valid), .dir_rsp_flit(dir_rsp_flit),
    .dir_rxq_empty(dir_rxq_empty), .dir_rx_msg(dir_rx_msg), .dir_rx_src(dir_rx_src),
    .l1_0_dispatch(l1_0_dispatch), .l1_0_rx_msg(l1_0_rx_msg),
    .l1_1_dispatch(l1_1_dispatch), .l1_1_rx_msg(l1_1_rx_msg),
    .l1_0_req_valid(l1_0_req_valid), .l1_0_req_flit(l1_0_req_flit),
    .l1_1_req_valid(l1_1_req_valid), .l1_1_req_flit(l1_1_req_flit)
  );

  // History flag: DATA received for the current transaction at each L1 (no L1 state used).
  logic [1:0] data_rcvd;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      data_rcvd <= 2'b00;
    end else begin
      if (dir_req_valid && dir_req_flit[HDR_HEAD] &&
          dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == MSG_UNBLOCK) begin
        data_rcvd[dir_req_flit[HDR_SRC_LO]] <= 1'b0;
      end
      if (l1_0_dispatch && l1_0_rx_msg == MSG_DATA) data_rcvd[0] <= 1'b1;
      if (l1_1_dispatch && l1_1_rx_msg == MSG_DATA) data_rcvd[1] <= 1'b1;
    end
  end

  // ── the Q29 tracker: a DATAFWD in flight, per requester ──────────────────
  // Q29 (interim, reject-with-error): at most one DATAFWD may be in flight
  // per line per requester. The RTL drops a duplicate with an $error
  // (A_DATAFWD_SINGLE in rtl/directory/dir_ctrl.sv) and the SVA states the
  // property (sva_l1_dir.sv: A_DATAFWD_SINGLE). The environment side - the
  // assume that a requester never issues the second DATAFWD - was deferred to
  // the college machine (QUESTIONS.md, Q29) and is HERE now; the formal
  // re-run is deferred to the college machine.
  // The slice carries ONE line, so "per line" is implied (the same scope as
  // the SVA's counter). The flag is set when the requester issues the DATAFWD
  // and cleared when the directory consumes it - the directory takes the head
  // of its RX mailbox only in DIR_FWD_WAIT (rtl/directory/dir_ctrl.sv:295),
  // which is the observation the SVA's `dfw_pop` uses.
  logic [1:0] dfw_inflight;     // per requester: a DATAFWD is in flight
  logic       l1_0_sends_dfw, l1_1_sends_dfw;

  // ── the L1 flit streams: a header is a header ────────────────────────────
  // The L1 emits a message as a header followed by (LEN-1) body flits; the
  // HEAD bit of a BODY flit is line data (the Q32 class of bug), so the
  // harness counts the flits of the message instead of trusting the HEAD bit.
  // (The same discipline as the merge above.)
  logic [5:0] l1_0_msg_left, l1_1_msg_left;
  logic       l1_0_is_hdr, l1_1_is_hdr;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      l1_0_msg_left <= 6'd0;
      l1_1_msg_left <= 6'd0;
    end else begin
      if (l1_0_req_valid) begin
        if (l1_0_msg_left == 6'd0)
          l1_0_msg_left <= l1_0_req_flit[HDR_LEN_HI:HDR_LEN_LO] - 6'd1;
        else
          l1_0_msg_left <= l1_0_msg_left - 6'd1;
      end
      if (l1_1_req_valid) begin
        if (l1_1_msg_left == 6'd0)
          l1_1_msg_left <= l1_1_req_flit[HDR_LEN_HI:HDR_LEN_LO] - 6'd1;
        else
          l1_1_msg_left <= l1_1_msg_left - 6'd1;
      end
    end
  end

  assign l1_0_is_hdr = l1_0_req_valid && (l1_0_msg_left == 6'd0);
  assign l1_1_is_hdr = l1_1_req_valid && (l1_1_msg_left == 6'd0);

  always_comb begin
    l1_0_sends_dfw = l1_0_is_hdr && (l1_0_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd10);
    l1_1_sends_dfw = l1_1_is_hdr && (l1_1_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd10);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dfw_inflight <= 2'b00;
    end else begin
      // the directory consumed the DATAFWD: that requester's episode is over
      if (dir_state == DIR_FWD_WAIT && !dir_rxq_empty && dir_rx_msg == MSG_DATAFWD) begin
        if (dir_rx_src == 2'd0) dfw_inflight[0] <= 1'b0;
        else                   dfw_inflight[1] <= 1'b0;
      end
      // a requester issues a DATAFWD
      if (l1_0_sends_dfw) dfw_inflight[0] <= 1'b1;
      if (l1_1_sends_dfw) dfw_inflight[1] <= 1'b1;
    end
  end

  // Environment sanity: the stand-in interconnect must not drop flits.
  always_ff @(posedge clk) if (rst_n) begin
    env_no_ovf: assert (!ovf);
    // The directory's mailbox can no longer overrun: the harness's per-VC
    // credit (§3.5, above) gates every message that enters the directory, so
    // the provisional R5 stand-in `assume(!dir_oflow)` is no longer an
    // assumption - the overrun is a CHECKED property of the harness now.
    env_no_dir_oflow: assert (!dir_oflow);
    // Directory RX only receives valid L1-to-directory message types.
    // Valid: GETS(0), GETM(1), PUTS(2), PUTM(3), INVACK(6), UNBLOCK(4), DATAFWD(10)
    // FWD_GETS(8), FWD_GETM(9), INV(5), DATA(7), PUTACK(11) are directory-to-L1, never to directory.
    if (dir_req_valid && dir_req_flit[HDR_HEAD]) begin
      env_dir_rx_msg: assume (dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd0 ||  // GETS
                              dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd1 ||  // GETM
                              dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd2 ||  // PUTS
                              dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd3 ||  // PUTM
                              dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd6 ||  // INVACK
                              dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd4 ||  // UNBLOCK
                              dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == 4'd10);  // DATAFWD
    end
    // Directory destination must be a valid tile (0 or 1 for 2-tile slice)
    if (dir_rsp_valid && dir_rsp_flit[HDR_HEAD]) begin
      env_dir_dst: assume (dir_rsp_flit[HDR_DEST_LO +: TILE_ID_W] < 2);
    end
    // Ruling D2: UNBLOCK is sent only after DATA was received for that transaction
    // (history flag data_rcvd; does not constrain current L1 state).
    if (dir_req_valid && dir_req_flit[HDR_HEAD] &&
        dir_req_flit[HDR_MSG_HI:HDR_MSG_LO] == MSG_UNBLOCK &&
        dir_req_flit[HDR_SRC_HI:HDR_SRC_LO] == dir_req_tile) begin
      env_unblk_after_data: assume (data_rcvd[dir_req_tile[0]]);
    end
    // Q29 (interim, reject-with-error): at most one DATAFWD may be in flight
    // per line per requester. The RTL drops a duplicate with an $error
    // (A_DATAFWD_SINGLE in rtl/directory/dir_ctrl.sv) and the SVA states the
    // property (sva_l1_dir.sv: A_DATAFWD_SINGLE). The environment side - the
    // assume that a requester never issues the second DATAFWD - was deferred to
    // the college machine (QUESTIONS.md, Q29) and is HERE now; the formal
    // re-run is deferred to the college machine.
    if (l1_0_sends_dfw) env_q29_dfw_single_0: assume (!dfw_inflight[0]);
    if (l1_1_sends_dfw) env_q29_dfw_single_1: assume (!dfw_inflight[1]);
  end
endmodule
`endif
