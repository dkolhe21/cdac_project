// mock_l2_bank.sv — test scaffold for l2_ctrl arbitration tests.
// Always-ready stub standing in for l2_bank (NOT the repo l2_bank.sv; do not compile both).
// req_ready = 1 always; no memory, no hit, no victim. Not synthesizable RTL; lint rules do not apply.
`timescale 1ns/1ns
module l2_bank import tile_pkg::*; (
    input  logic                      clk,
    input  logic                      rst_n,
    input  logic                      req_valid,
    output logic                      req_ready,
    input  logic [ADDR_W-1:0]         req_addr,
    input  logic                      req_we,
    input  logic                      req_dirty,
    input  logic [LINE_BITS-1:0]      req_wdata,
    output logic                      resp_hit,
    output logic [LINE_BITS-1:0]      resp_rdata,
    output logic                      resp_dirty,
    output logic [L2_ADDR_TAG_W-1:0]  resp_tag,
    output logic [LINE_BITS-1:0]      victim_data,
    output logic                      victim_dirty,
    output logic [L2_ADDR_TAG_W-1:0]  victim_tag,
    output logic                      victim_valid
);
    assign req_ready    = 1'b1;   // always ready
    assign resp_hit     = 1'b0;
    assign resp_rdata   = '0;
    assign resp_dirty   = 1'b0;
    assign resp_tag     = '0;
    assign victim_data  = '0;
    assign victim_dirty = 1'b0;
    assign victim_tag   = '0;
    assign victim_valid = 1'b0;
endmodule
