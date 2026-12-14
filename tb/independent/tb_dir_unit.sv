`timescale 1ns/1ps
// tb_dir_unit.sv - unit testbench for dir_ctrl only.
// Injects NoC messages directly and checks the internal FSM / bank behaviour.
// Tests:
//   T1  DIR_M + GETS from owner          (must forward to the owner, not serve stale bank)
//   T2  PUTM in DIR_INV_WAIT             (dirty data must be written into the bank)
//   T3  TX queue full + bank response    (the response must be held, nothing lost)
//   T4  duplicate INVACK after PUTS      (must not count for a later INV transaction)
module tb_dir_unit;
  import tile_pkg::*;

  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0;

  logic                        bank_req_valid, bank_req_is_write, bank_req_dirty;
  logic [ADDR_W-1:0]           bank_req_addr;
  logic [LINE_BITS-1:0]        bank_req_wdata;
  logic [LINE_BITS/8-1:0]      bank_req_wstrb;
  bank_src_e                   bank_req_source;
  logic                        bank_rsp_valid, bank_rsp_is_write, bank_rsp_ready;
  logic [LINE_BITS-1:0]        bank_rsp_rdata;
  logic [LINE_BITS/8-1:0]      bank_rsp_rstrb;
  logic                        bank_rsp_rlast;

  logic                        noc_req_valid;
  logic [FLIT_W-1:0]           noc_req_flit;
  logic                        noc_rsp_valid;
  logic [FLIT_W-1:0]           noc_rsp_flit;

  dir_state_t                  dir_state_o;
  logic [TILE_ID_W-1:0]        owner_o;
  logic [TILE_COUNT-1:0]       sharers_o;
  logic [ADDR_W-1:0]           dline_o;
  pending_op_t                 pending_op_o;
  logic [TILE_ID_W-1:0]        req_tile_o;
  logic                        rxq_empty_o;
  logic [NUM_VCS-1:0][7:0]     rx_vc_occ_o;
  msg_type_t                   rx_msg_o;
  logic [TILE_ID_W-1:0]        rx_src_o;
  logic                        rx_oflow_o, tx_oflow_o, dtr_busy, valid_o;

  dir_ctrl dut (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
    .bank_req_valid(bank_req_valid), .bank_req_is_write(bank_req_is_write),
    .bank_req_dirty(bank_req_dirty), .bank_req_addr(bank_req_addr),
    .bank_req_wdata(bank_req_wdata), .bank_req_wstrb(bank_req_wstrb),
    .bank_req_source(bank_req_source),
    .bank_rsp_valid(bank_rsp_valid), .bank_rsp_is_write(bank_rsp_is_write),
    .bank_rsp_ready(bank_rsp_ready), .bank_rsp_rdata(bank_rsp_rdata),
    .bank_rsp_rstrb(bank_rsp_rstrb), .bank_rsp_rlast(bank_rsp_rlast),
    .noc_req_valid(noc_req_valid), .noc_req_flit(noc_req_flit),
    .noc_rsp_valid(noc_rsp_valid), .noc_rsp_flit(noc_rsp_flit),
    .dir_state_o(dir_state_o), .owner_o(owner_o), .sharers_o(sharers_o),
    .dline_o(dline_o), .pending_op_o(pending_op_o), .req_tile_o(req_tile_o),
    .rxq_empty_o(rxq_empty_o), .rx_vc_occ_o(rx_vc_occ_o), .rx_msg_o(rx_msg_o),
    .rx_src_o(rx_src_o), .rx_oflow_o(rx_oflow_o), .tx_oflow_o(tx_oflow_o),
    .dtr_busy(dtr_busy), .valid_o(valid_o),
    .dir_probe_idx(5'd0), .dir_probe_word(), .dir_probe_tag()
  );

  // ---------------- fake bank: in-order responses, held until ready ----------------
  logic [LINE_BITS-1:0] bank [0:255];
  int                   bank_writes = 0;
  logic [LINE_BITS-1:0] last_write_data;
  logic [ADDR_W-1:0]    last_write_addr;
  logic                 rsp_pend;
  logic [LINE_BITS-1:0] rsp_data;
  logic                 rsp_is_wr;

  always_ff @(posedge clk) begin
    if (bank_req_valid && !bank_req_is_write)
      bank[bank_req_addr[13:6]] <= bank_req_wdata; // read: no state change
    if (bank_req_valid && bank_req_is_write) begin
      bank[bank_req_addr[13:6]] <= bank_req_wdata;
      bank_writes <= bank_writes + 1;
      last_write_data <= bank_req_wdata;
      last_write_addr <= bank_req_addr;
    end
    if (bank_req_valid && !rsp_pend) begin
      rsp_pend  <= 1'b1;
      rsp_data  <= bank_req_is_write ? '0 : bank[bank_req_addr[13:6]];
      rsp_is_wr <= bank_req_is_write;
    end
    if (rsp_pend && bank_rsp_ready) rsp_pend <= 1'b0;
  end
  assign bank_rsp_valid   = rsp_pend;
  assign bank_rsp_is_write = rsp_is_wr;
  assign bank_rsp_rdata   = rsp_data;
  assign bank_rsp_rstrb   = '1;
  assign bank_rsp_rlast   = 1'b1;

  // ---------------- TX monitor ----------------
  typedef struct { msg_type_t m; logic [TILE_ID_W-1:0] dst; logic [ADDR_W-1:0] addr; logic we; logic excl; } tx_t;
  tx_t txq [$];
  always @(posedge clk) begin
    if (noc_rsp_valid) begin
      if (noc_rsp_flit[HDR_HEAD])
        txq.push_back('{decode_msg(noc_rsp_flit[HDR_MSG_HI:HDR_MSG_LO]),
                        noc_rsp_flit[HDR_DEST_LO +: TILE_ID_W],
                        noc_rsp_flit[HDR_ADDR_HI:HDR_ADDR_LO],
                        noc_rsp_flit[HDR_WE], noc_rsp_flit[HDR_EXCL]});
    end
  end

  // ---------------- stimulus helpers ----------------
  function automatic logic [FLIT_W-1:0] hdr(input msg_type_t m, input logic [1:0] src,
                                           input logic [31:0] a, input logic we, input logic excl);
    hdr = '0;
    hdr[HDR_DEST_HI:HDR_DEST_LO] = {{(8-TILE_ID_W){1'b0}}, 2'd0};
    hdr[HDR_SRC_HI:HDR_SRC_LO]   = {{(8-TILE_ID_W){1'b0}}, src};
    hdr[HDR_MSG_HI:HDR_MSG_LO]   = m;
    hdr[HDR_VC_HI:HDR_VC_LO]     = msg_to_vc(m);
    hdr[HDR_HEAD]               = 1'b1;
    hdr[HDR_TAIL]               = (msg_to_len(m) == 6'd1);
    hdr[HDR_WE]                 = we;
    hdr[HDR_EXCL]               = excl;
    hdr[HDR_LEN_HI:HDR_LEN_LO]   = msg_to_len(m);
    hdr[HDR_ADDR_HI:HDR_ADDR_LO] = a;
  endfunction

  task automatic inject(input msg_type_t m, input logic [1:0] src, input logic [31:0] a,
                        input logic we, input logic excl, input logic [511:0] data);
    @(negedge clk);
    noc_req_valid = 1'b1;
    noc_req_flit  = hdr(m, src, a, we, excl);
    @(negedge clk);
    if (msg_to_len(m) > 6'd1) begin
      for (int i = 0; i < 8; i++) begin
        noc_req_flit = data[i*64 +: 64];
        @(negedge clk);
      end
    end
    noc_req_valid = 1'b0;
    noc_req_flit  = '0;
  endtask

  task automatic wait_idle();
    int g;
    g = 0;
    while ((dir_state_o != DIR_I || !rxq_empty_o) && g < 400) begin
      @(negedge clk); g++;
    end
  endtask

  logic [TILE_COUNT-1:0] last_invack_sharers_d;
  logic                  seen_invack_pop = 1'b0;
  always @(posedge clk) begin
    if (dut.pop && dut.h_msg == MSG_INVACK) begin
      last_invack_sharers_d <= dut.sharers_d;
      seen_invack_pop       <= 1'b1;
    end
  end

  int fails = 0;
  task automatic check(input string name, input bit ok);
    if (!ok) begin fails++; $display("[FAIL] %s", name); end
    else $display("[PASS] %s", name);
  endtask

  initial begin
    noc_req_valid = 0; noc_req_flit = '0;
    for (int i = 0; i < 256; i++) bank[i] = '0;
    repeat (3) @(posedge clk);
    rst_n = 1;
    repeat (3) @(posedge clk);

    // ---------------------------------------------------------------
    // T1: DIR_M + GETS from owner -> FWD_GETS to owner
    // ---------------------------------------------------------------
    force dut.state     = DIR_M;
    force dut.dline     = 32'h0000_0040;
    force dut.owner     = 2'd3;
    force dut.sharers   = 4'b1000;
    force dut.valid     = 1'b1;
    force dut.pending_op= POP_NONE;
    force dut.req_tile  = 2'd0;
    force dut.phase     = 2'd0;
    force dut.data_sent = 1'b0;
    force dut.inv_mask  = '0;
    @(negedge clk);
    inject(MSG_GETS, 2'd3, 32'h0000_0040, 1'b0, 1'b0, '0);
    repeat (20) @(negedge clk);
    begin
      bit found;
      found = 0;
      foreach (txq[i]) if (txq[i].m == MSG_FWD_GETS && txq[i].dst == 2'd3) found = 1;
      check("T1 DIR_M + GETS(owner) forwards FWD_GETS to owner", found);
    end
    release dut.state; release dut.dline; release dut.owner; release dut.sharers;
    release dut.valid; release dut.pending_op; release dut.req_tile; release dut.phase;
    release dut.data_sent; release dut.inv_mask;
    @(negedge clk);
    // put the directory back to idle for the next test
    force dut.state = DIR_I; force dut.valid = 1'b0; force dut.sharers = '0; force dut.owner = '0;
    @(negedge clk);
    release dut.state; release dut.valid; release dut.sharers; release dut.owner;
    txq.delete();
    repeat (5) @(negedge clk);

    // ---------------------------------------------------------------
    // T2: PUTM in DIR_INV_WAIT -> dirty data written into the bank
    // ---------------------------------------------------------------
    bank_writes = 0;
    force dut.state      = DIR_INV_WAIT;
    force dut.dline      = 32'h0000_0080;
    force dut.req_tile   = 2'd1;
    force dut.pending_op = POP_GETM;
    force dut.sharers    = 4'b0100;
    force dut.inv_mask   = '0;
    force dut.inv_sent_mask = 4'b0100;
    force dut.data_sent  = 1'b0;
    force dut.phase      = 2'd0;
    @(negedge clk);
    inject(MSG_PUTM, 2'd2, 32'h0000_0080, 1'b1, 1'b0, 512'hA5A5_5A5A_0123_4567);
    repeat (30) @(negedge clk);
    check("T2 PUTM in INV_WAIT writes the dirty data into the bank",
          (bank_writes > 0) && (last_write_data == 512'hA5A5_5A5A_0123_4567) &&
          (last_write_addr == 32'h0000_0080));
    release dut.state; release dut.dline; release dut.req_tile; release dut.pending_op;
    release dut.sharers; release dut.inv_mask; release dut.inv_sent_mask;
    release dut.data_sent; release dut.phase;
    force dut.state = DIR_I; force dut.valid = 1'b0; force dut.sharers = '0; force dut.owner = '0;
    @(negedge clk);
    release dut.state; release dut.valid; release dut.sharers; release dut.owner;
    txq.delete();
    repeat (5) @(negedge clk);

    // ---------------------------------------------------------------
    // T3: TX queue full while a bank response must be sent
    // ---------------------------------------------------------------
    // A DIR_I read miss: MEM_WAIT reads the bank then sends DATA.  Hold the TX
    // queue full by forcing the internal counters, then release.
    force dut.tx_cnt  = 3'd4;
    force dut.tx_busy = 1'b0;
    @(negedge clk);
    inject(MSG_GETS, 2'd2, 32'h0000_00C0, 1'b0, 1'b0, '0);
    repeat (40) @(negedge clk);
    release dut.tx_cnt;
    release dut.tx_busy;
    repeat (80) @(negedge clk);
    begin
      bit got;
      got = 0;
      foreach (txq[i]) if (txq[i].m == MSG_DATA && txq[i].addr == 32'h0000_00C0) got = 1;
      check("T3 no DATA is lost while the TX queue is full", got);
    end
    txq.delete();
    wait_idle();
    repeat (5) @(negedge clk);

    // ---------------------------------------------------------------
    // T4: duplicate INVACK after a PUTS release must not count for a
    //     later INV transaction on the same line
    // ---------------------------------------------------------------
    // Transaction A: tile 2 is a sharer, gets an INV, releases with PUTS
    // (so a duplicate INVACK may follow).
    force dut.state      = DIR_INV_WAIT;
    force dut.dline      = 32'h0000_0100;
    force dut.req_tile   = 2'd1;
    force dut.pending_op = POP_GETM;
    force dut.sharers    = 4'b0100;
    force dut.inv_mask   = 4'b0100;
    force dut.inv_sent_mask = '0;
    force dut.data_sent  = 1'b0;
    force dut.phase      = 2'd0;
    @(negedge clk);
    repeat (6) @(negedge clk);                 // INV goes out to tile 2
    inject(MSG_PUTS, 2'd2, 32'h0000_0100, 1'b0, 1'b0, '0);
    repeat (10) @(negedge clk);                // A completes
    txq.delete();
    // Transaction B on the same line: tile 2 is a sharer again and an INV was
    // sent to it, but the stale duplicate INVACK from A is still in flight.
    force dut.state         = DIR_INV_WAIT;
    force dut.sharers       = 4'b0100;
    force dut.inv_mask      = '0;
    force dut.inv_sent_mask = 4'b0100;
    force dut.data_sent     = 1'b0;
    force dut.phase         = 2'd0;
    @(negedge clk);
    seen_invack_pop = 1'b0;
    inject(MSG_INVACK, 2'd2, 32'h0000_0100, 1'b0, 1'b0, '0);
    repeat (20) @(negedge clk);
    check("T4 old INVACK never cleared the new transaction's sharer bit",
          seen_invack_pop && (last_invack_sharers_d == 4'b0100));
    release dut.state; release dut.dline; release dut.req_tile; release dut.pending_op;
    release dut.sharers; release dut.inv_mask; release dut.inv_sent_mask;
    release dut.data_sent; release dut.phase;
    force dut.state = DIR_I; force dut.valid = 1'b0; force dut.sharers = '0; force dut.owner = '0;
    @(negedge clk);
    release dut.state; release dut.valid; release dut.sharers; release dut.owner;

    $display("DIR_UNIT %s (%0d failures)", fails == 0 ? "PASSED" : "FAILED", fails);
    if (fails != 0) $fatal(1);
    $finish;
  end
endmodule
