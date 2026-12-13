`timescale 1ns/1ps
// tb_router_age.sv - unit test: age-escape must grant the OLDEST aged VC
// (ruling B1), not merely the highest class priority.
module tb_router_age;
  import tile_pkg::*;

  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0;

  logic [NUM_PORTS-1:0]              in_valid, in_ready;
  logic [NUM_PORTS-1:0][1:0]         in_vc;
  logic [NUM_PORTS-1:0][FLIT_W-1:0]  in_flit;
  logic [NUM_PORTS-1:0][NUM_VCS-1:0] in_credit_ret;
  logic [NUM_PORTS-1:0]              out_valid, out_ready;
  logic [NUM_PORTS-1:0][FLIT_W-1:0]  out_flit;
  logic [NUM_PORTS-1:0][1:0]         out_vc;
  logic [NUM_PORTS-1:0][NUM_VCS-1:0][CREDIT_W-1:0] out_credit;

  router dut (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
    .in_valid(in_valid), .in_ready(in_ready), .in_vc(in_vc), .in_flit(in_flit),
    .in_credit_ret(in_credit_ret),
    .out_valid(out_valid), .out_ready(out_ready), .out_flit(out_flit),
    .out_vc(out_vc), .out_credit(out_credit)
  );

  function automatic logic [FLIT_W-1:0] hdr(input logic [3:0] msg, input logic [1:0] dst, input logic [1:0] vc);
    hdr = '0;
    hdr[HDR_DEST_HI:HDR_DEST_LO] = {{(8-TILE_ID_W){1'b0}}, dst};
    hdr[HDR_MSG_HI:HDR_MSG_LO]   = msg;
    hdr[HDR_VC_HI:HDR_VC_LO]     = vc;
    hdr[HDR_HEAD]               = 1'b1;
    hdr[HDR_TAIL]               = 1'b1;
    hdr[HDR_LEN_HI:HDR_LEN_LO]   = 6'd1;
  endfunction

  task automatic push(input logic [1:0] vc, input logic [3:0] msg);
    @(negedge clk);
    in_valid[0] = 1'b1;
    in_vc[0]    = vc;
    in_flit[0]  = hdr(msg, 2'd2, vc); // destination tile 2 -> output EAST (port 3)
    @(posedge clk);
    while (!in_ready[0]) @(posedge clk);
    @(negedge clk);
    in_valid[0] = 1'b0;
  endtask

  initial begin
    in_valid = '0; in_vc = '0; in_flit = '0; out_ready = '0;
    repeat (4) @(posedge clk);
    rst_n = 1;
    repeat (2) @(posedge clk);

    // Block the EAST output register so both flits queue before any grant.
    force dut.out_vld_q[3] = 1'b1;
    push(VC_RESP, MSG_INVACK);
    push(VC_REQ,  MSG_GETS);

    // Two aged VCs: REQ is older (7) than RESP (5). Oldest must win.
    @(negedge clk);
    force dut.age[0][VC_REQ]  = 3'd7;
    force dut.age[0][VC_RESP] = 3'd5;
    out_ready[3] = 1'b1;   // consume the blocked slot; next grant is the priority winner

    @(negedge clk);       // exactly one arbitration edge
    if (out_vc[3] !== VC_REQ) begin
      $display("ROUTER_AGE FAIL: granted VC%0d, expected oldest VC%0d (REQ)", out_vc[3], VC_REQ);
      $fatal(1);
    end
    $display("ROUTER_AGE PASS: oldest aged VC (REQ, age 7) granted over RESP (age 5).");
    release dut.age[0][VC_REQ];
    release dut.age[0][VC_RESP];
    release dut.out_vld_q[3];
    $finish;
  end
endmodule
