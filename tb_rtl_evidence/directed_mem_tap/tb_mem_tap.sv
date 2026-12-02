`timescale 1ns/1ps
// tb_mem_tap.sv — cocotb harness for the LLD memory channel (step 2.2a).
// The DUT is the only instantiation; cocotb drives the top-level ports.
module tb_mem_tap import tile_pkg::*; (
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic                 mem_rd,
    input  logic                 mem_wr,
    input  logic [ADDR_W-1:0]    mem_addr,
    input  logic [LINE_BITS-1:0] mem_wdata,
    output logic [LINE_BITS-1:0] mem_rdata,
    output logic                 mem_ready
);
    mem_tap dut (.*);
endmodule
