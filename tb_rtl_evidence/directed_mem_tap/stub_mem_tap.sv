`timescale 1ns/1ps
// stub_mem_tap.sv — RED BASELINE ONLY. Correct LLD port list, no storage:
// writes are ignored and every read returns a wrong constant. Never used by
// the Makefile default (RTL=../../rtl/mem_tap/mem_tap.sv).
module mem_tap import tile_pkg::*; (
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic                 mem_rd,
    input  logic                 mem_wr,
    input  logic [ADDR_W-1:0]    mem_addr,
    input  logic [LINE_BITS-1:0] mem_wdata,
    output logic [LINE_BITS-1:0] mem_rdata,
    output logic                 mem_ready
);
    assign mem_rdata = 512'hBAD;
    assign mem_ready = 1'b1;
    wire _unused = &{1'b0, clk, rst_n, mem_rd, mem_wr, mem_addr, mem_wdata, 1'b0};
endmodule
