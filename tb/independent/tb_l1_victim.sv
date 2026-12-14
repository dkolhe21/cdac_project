`timescale 1ns/1ps
// tb_l1_victim.sv - unit testbench for l1_mesi_ctrl.
// Fills one L1 set with four M lines, then starts a fifth miss whose PLRU
// victim is dirty (deferred eviction).  An INV for that victim must make the
// L1 re-issue the deferred miss instead of waiting forever for a PUTACK.
module tb_l1_victim;
  import tile_pkg::*;

  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0;

  logic                  core_req_valid, core_req_ready;
  core_req_e             core_req_type;
  logic                  core_req_is_write;
  logic [ADDR_W-1:0]     core_req_addr;
  logic [LINE_BITS-1:0]  core_req_wdata;
  logic                  core_evict_valid;
  logic                  core_rsp_valid;
  logic [LINE_BITS-1:0]  core_rsp_rdata;
  logic                  core_rsp_hit, core_rsp_ack;
  logic                  bank_req_valid, bank_req_is_write;
  logic [ADDR_W-1:0]     bank_req_addr;
  logic [LINE_BITS-1:0]  bank_req_wdata;
  logic [LINE_BITS/8-1:0] bank_req_wstrb;
  bank_src_e             bank_req_source;
  logic                  noc_req_valid, noc_req_ready;
  logic [FLIT_W-1:0]     noc_req_flit;
  logic                  noc_rsp_valid;
  logic [FLIT_W-1:0]     noc_rsp_flit;

  l1_mesi_ctrl dut (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
    .core_req_valid(core_req_valid), .core_req_ready(core_req_ready),
    .core_req_type(core_req_type), .core_req_is_write(core_req_is_write),
    .core_req_addr(core_req_addr), .core_req_wdata(core_req_wdata),
    .core_evict_valid(core_evict_valid),
    .core_rsp_valid(core_rsp_valid), .core_rsp_rdata(core_rsp_rdata),
    .core_rsp_hit(core_rsp_hit), .core_rsp_ack(core_rsp_ack),
    .bank_req_valid(), .bank_req_is_write(), .bank_req_addr(), .bank_req_wdata(),
    .bank_req_wstrb(), .bank_req_source(),
    .bank_rsp_valid(1'b0), .bank_rsp_rdata('0), .bank_rsp_rstrb('0), .bank_rsp_rlast(1'b0),
    .noc_req_valid(noc_req_valid), .noc_req_flit(noc_req_flit), .noc_req_ready(noc_req_ready),
    .noc_rsp_valid(noc_rsp_valid), .noc_rsp_flit(noc_rsp_flit),
    .mesi_state(), .line_addr(), .line_data(), .vic_valid_o(), .vic_state_o(),
    .vic_addr_o(), .rx_oflow_o(), .tx_oflow_o(), .dispatch_o(), .rx_msg_o(), .abort_o()
  );

  assign noc_req_ready = 1'b1;

  // ---------------- message capture on the L1 request port ----------------
  typedef struct { msg_type_t m; logic [31:0] addr; } sent_t;
  sent_t sentq [$];
  always @(posedge clk) begin
    if (noc_req_valid && noc_req_flit[HDR_HEAD])
      sentq.push_back('{decode_msg(noc_req_flit[HDR_MSG_HI:HDR_MSG_LO]), noc_req_flit[HDR_ADDR_HI:HDR_ADDR_LO]});
  end

  // ---------------- inject a DATA packet into the L1 response port ----------------
  task automatic inject_data(input logic [31:0] a, input logic excl);
    @(negedge clk);
    noc_rsp_valid = 1'b1;
    noc_rsp_flit  = '0;
    noc_rsp_flit[HDR_DEST_HI:HDR_DEST_LO] = 8'd0;
    noc_rsp_flit[HDR_MSG_HI:HDR_MSG_LO]   = MSG_DATA;
    noc_rsp_flit[HDR_VC_HI:HDR_VC_LO]     = VC_RESP;
    noc_rsp_flit[HDR_HEAD]               = 1'b1;
    noc_rsp_flit[HDR_WE]                 = 1'b0;
    noc_rsp_flit[HDR_EXCL]               = excl;
    noc_rsp_flit[HDR_LEN_HI:HDR_LEN_LO]  = 6'd9;
    noc_rsp_flit[HDR_ADDR_HI:HDR_ADDR_LO] = a;
    @(negedge clk);
    for (int i = 0; i < 8; i++) begin
      noc_rsp_flit = 64'h1111_0000_0000_0000 | 64'(i);
      @(negedge clk);
    end
    noc_rsp_valid = 1'b0;
    noc_rsp_flit  = '0;
  endtask

  // ---------------- inject a control packet (INV / PUTACK / ...) ----------------
  task automatic inject_ctrl(input msg_type_t m, input logic [31:0] a);
    @(negedge clk);
    noc_rsp_valid = 1'b1;
    noc_rsp_flit  = '0;
    noc_rsp_flit[HDR_DEST_HI:HDR_DEST_LO] = 8'd0;
    noc_rsp_flit[HDR_MSG_HI:HDR_MSG_LO]   = m;
    noc_rsp_flit[HDR_VC_HI:HDR_VC_LO]     = msg_to_vc(m);
    noc_rsp_flit[HDR_HEAD]               = 1'b1;
    noc_rsp_flit[HDR_TAIL]               = 1'b1;
    noc_rsp_flit[HDR_LEN_HI:HDR_LEN_LO]  = 6'd1;
    noc_rsp_flit[HDR_ADDR_HI:HDR_ADDR_LO] = a;
    @(negedge clk);
    noc_rsp_valid = 1'b0;
    noc_rsp_flit  = '0;
  endtask

  // ---------------- one core store, completed from the L1 side ----------------
  task automatic store_fill(input logic [31:0] a);
    int g;
    // issue the store
    @(negedge clk);
    core_req_valid    = 1'b1;
    core_req_type     = CORE_STORE;
    core_req_is_write = 1'b1;
    core_req_addr     = a;
    core_req_wdata    = {8{64'hCAFE_0000_0000_0000}};
    @(negedge clk);
    core_req_valid = 1'b0;
    // wait for GETM on the NoC request port
    g = 0;
    while (sentq.size() == 0 && g < 200) begin @(negedge clk); g++; end
    if (sentq.size() == 0 || sentq[0].m != MSG_GETM) $fatal(1, "no GETM for %08h", a);
    sentq.pop_front();
    // deliver DATA (exclusive) and consume the UNBLOCK that follows
    inject_data(a, 1'b1);
    g = 0;
    while ((sentq.size() == 0 || sentq[0].m != MSG_UNBLOCK) && g < 200) begin @(negedge clk); g++; end
    if (sentq.size() > 0 && sentq[0].m == MSG_UNBLOCK) sentq.pop_front();
    repeat (2) @(negedge clk);
  endtask

  int fails = 0;
  task automatic check(input string name, input bit ok);
    if (!ok) begin fails++; $display("[FAIL] %s", name); end
    else $display("[PASS] %s", name);
  endtask

  initial begin
    core_req_valid = 0; core_req_type = CORE_LOAD; core_req_is_write = 0;
    core_req_addr = '0; core_req_wdata = '0; core_evict_valid = 0;
    noc_rsp_valid = 0; noc_rsp_flit = '0;
    repeat (3) @(posedge clk);
    rst_n = 1;

    // four M lines in L1 set 0
    store_fill(32'h0000_0000);
    store_fill(32'h0000_0100);
    store_fill(32'h0000_0200);
    store_fill(32'h0000_0300);

    // fifth miss: the PLRU victim (way 0, addr 0) is dirty -> deferred
    @(negedge clk);
    core_req_valid    = 1'b1;
    core_req_type     = CORE_LOAD;
    core_req_is_write = 1'b0;
    core_req_addr     = 32'h0000_0400;
    @(negedge clk);
    core_req_valid = 1'b0;
    begin
      int g;
      g = 0;
      while ((sentq.size() == 0 || sentq[0].m != MSG_PUTM) && g < 200) begin @(negedge clk); g++; end
      check("conflict victim released with PUTM", sentq.size() > 0 && sentq[0].m == MSG_PUTM);
      if (sentq.size() > 0) sentq.pop_front();
    end

    // INV for the victim: the deferred GETS must be re-issued
    inject_ctrl(MSG_INV, 32'h0000_0000);
    begin
      int g;
      bit got;
      got = 0;
      g = 0;
      while (!got && g < 300) begin
        @(negedge clk); g++;
        foreach (sentq[i]) if (sentq[i].m == MSG_GETS && sentq[i].addr == 32'h0000_0400) got = 1;
      end
      check("deferred miss re-issued after INV on the victim", got);
    end

    $display("L1_VICTIM %s (%0d failures)", fails == 0 ? "PASSED" : "FAILED", fails);
    if (fails != 0) $fatal(1);
    $finish;
  end
endmodule
