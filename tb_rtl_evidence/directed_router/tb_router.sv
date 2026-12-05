`timescale 1ns/1ps
// tb_router.sv — the 5-port wormhole router wrapper (step 4.2).
//
// The wrapper is a pure pass-through: every router signal is exposed with the
// router's own name so the cocotb test drives and samples the real module
// (rtl/router/router.sv). The packed multi-dimensional ports stay packed, so
// cocotb sees them as flat vectors (bit p*64+63 .. p*64 of in_flit, etc.).
`ifndef TB_ROUTER_SV
`define TB_ROUTER_SV

module tb_router import tile_pkg::*; (
    input  logic clk,
    input  logic rst_n,
    input  logic [TILE_ID_W-1:0] tile_id,
    // flit input per port (LOCAL=0, N=1, S=2, E=3, W=4)
    input  logic [NUM_PORTS-1:0]       in_valid,
    output logic [NUM_PORTS-1:0]       in_ready,
    input  logic [NUM_PORTS-1:0][1:0]  in_vc,
    input  logic [NUM_PORTS-1:0][63:0] in_flit,
    // one-cycle pulse per (port, VC) when a flit leaves that input VC FIFO
    output logic [NUM_PORTS-1:0][NUM_VCS-1:0] in_credit_ret,
    // flit output per port
    output logic [NUM_PORTS-1:0]       out_valid,
    input  logic [NUM_PORTS-1:0]       out_ready,
    output logic [NUM_PORTS-1:0][63:0] out_flit,
    output logic [NUM_PORTS-1:0][1:0]  out_vc,
    // white-box probe: per output port and VC, the remaining credit count
    output logic [NUM_PORTS-1:0][NUM_VCS-1:0][CREDIT_W-1:0] out_credit
);

  router u_router (
    .clk(clk),
    .rst_n(rst_n),
    .tile_id(tile_id),
    .in_valid(in_valid),
    .in_ready(in_ready),
    .in_vc(in_vc),
    .in_flit(in_flit),
    .in_credit_ret(in_credit_ret),
    .out_valid(out_valid),
    .out_ready(out_ready),
    .out_flit(out_flit),
    .out_vc(out_vc),
    .out_credit(out_credit)
  );

endmodule
`endif
