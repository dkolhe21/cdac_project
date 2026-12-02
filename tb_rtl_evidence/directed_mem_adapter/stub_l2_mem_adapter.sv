`timescale 1ns/1ps
// stub_l2_mem_adapter.sv — RED BASELINE ONLY. Pass-through REM adapter with no
// tap/victim handling, no queue and no overflow flag. Never used by the
// Makefile default (ADAPTER=../../rtl/l2/l2_mem_adapter.sv).
module l2_mem_adapter import tile_pkg::*; (
    input  logic                     clk,
    input  logic                     rst_n,
    input  logic                     dir_req_valid,
    input  logic                     dir_req_is_write,
    input  logic                     dir_req_dirty,
    input  logic [ADDR_W-1:0]        dir_req_addr,
    input  logic [LINE_BITS-1:0]     dir_req_wdata,
    input  logic [LINE_BITS/8-1:0]   dir_req_wstrb,
    output logic                     dir_rsp_valid,
    output logic [LINE_BITS-1:0]     dir_rsp_rdata,
    output logic [LINE_BITS/8-1:0]   dir_rsp_rstrb,
    output logic                     dir_rsp_rlast,
    output logic                     rem_req_valid,
    output logic [ADDR_W-1:0]        rem_req_addr,
    output logic                     rem_req_we,
    output logic                     rem_req_dirty,
    output logic [LINE_BITS-1:0]     rem_req_wdata,
    input  logic                     rem_req_ready,
    input  logic                     rem_resp_valid,
    input  logic                     rem_resp_hit,
    input  logic [LINE_BITS-1:0]     rem_resp_data,
    input  logic                     rem_resp_dirty,
    output logic                     tap_req_valid,
    output logic [ADDR_W-1:0]        tap_req_addr,
    output logic                     tap_req_we,
    output logic                     tap_req_dirty,
    output logic [LINE_BITS-1:0]     tap_req_wdata,
    input  logic                     tap_req_ready,
    input  logic                     victim_valid,
    input  logic                     victim_dirty,
    input  logic [L2_ADDR_TAG_W-1:0] victim_tag,
    input  logic [LINE_BITS-1:0]     victim_data,
    output logic                     mem_rd,
    output logic                     mem_wr,
    output logic [ADDR_W-1:0]        mem_addr,
    output logic [LINE_BITS-1:0]     mem_wdata,
    input  logic [LINE_BITS-1:0]     mem_rdata,
    input  logic                     mem_ready,
    output logic                     ovf
);
    assign rem_req_valid  = dir_req_valid;
    assign rem_req_addr   = dir_req_addr;
    assign rem_req_we     = dir_req_is_write;
    assign rem_req_dirty  = dir_req_dirty;
    assign rem_req_wdata  = dir_req_wdata;
    assign dir_rsp_valid  = rem_resp_valid;
    assign dir_rsp_rdata  = rem_resp_data;
    assign dir_rsp_rstrb  = '1;
    assign dir_rsp_rlast  = 1'b1;
    assign tap_req_valid  = 1'b0;
    assign tap_req_addr   = '0;
    assign tap_req_we     = 1'b0;
    assign tap_req_dirty  = 1'b0;
    assign tap_req_wdata  = '0;
    assign mem_rd         = 1'b0;
    assign mem_wr         = 1'b0;
    assign mem_addr       = '0;
    assign mem_wdata      = '0;
    assign ovf            = 1'b0;

    wire _unused = &{1'b0, clk, rst_n, dir_req_wstrb, rem_req_ready,
                     rem_resp_hit, rem_resp_dirty, tap_req_ready,
                     victim_valid, victim_dirty, victim_tag, victim_data,
                     mem_rdata, mem_ready, 1'b0};
endmodule
