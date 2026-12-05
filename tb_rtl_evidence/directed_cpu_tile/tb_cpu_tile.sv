`timescale 1ns/1ps
// tb_cpu_tile.sv — the cpu_tile wrapper (step 4.3).
//
// The wrapper is the PARENT of the tile: it owns the memory backing store
// (the mem_tap is simulation-only, rtl/mem_tap/mem_tap.sv:5, so it is NOT
// inside the synthesisable tile) and it exposes every tile signal with the
// tile's own name so the cocotb test drives and samples the real module
// (rtl/tile/cpu_tile.sv).
//
// The memory backdoor (tb_mem_*) lets the test preload a line before the
// transaction: the test's write wins over the tile's write when it is
// asserted. It is testbench-only and never reaches the tile.
`ifndef TB_CPU_TILE_SV
`define TB_CPU_TILE_SV

module tb_cpu_tile import tile_pkg::*; (
    input  logic                     clk,
    input  logic                     rst_n,

    // ---- the core (stimulus) interface -------------------------------------
    input  logic                     core_req_valid,
    input  logic                     core_req_is_write,
    input  logic [ADDR_W-1:0]        core_req_addr,
    input  logic [LINE_BITS-1:0]     core_req_wdata,
    input  logic                     core_evict_valid,
    output logic                     core_rsp_valid,
    output logic [LINE_BITS-1:0]     core_rsp_rdata,

    // ---- the mesh ports: 0 = N, 1 = S, 2 = E, 3 = W -------------------------
    input  logic [3:0]               mesh_in_valid,
    output logic [3:0]               mesh_in_ready,
    input  logic [3:0][1:0]          mesh_in_vc,
    input  logic [3:0][FLIT_W-1:0]   mesh_in_flit,
    output logic [3:0][NUM_VCS-1:0]  mesh_in_credit_ret,
    output logic [3:0]               mesh_out_valid,
    input  logic [3:0]               mesh_out_ready,
    output logic [3:0][FLIT_W-1:0]   mesh_out_flit,
    output logic [3:0][1:0]          mesh_out_vc,

    // ---- the memory backdoor (the testbench only) --------------------------
    input  logic                     tb_mem_we,
    input  logic [ADDR_W-1:0]        tb_mem_addr,
    input  logic [LINE_BITS-1:0]     tb_mem_wdata,

    // ---- the observability -------------------------------------------------
    output logic [NUM_VCS-1:0]       ovf_l1,
    output logic [NUM_VCS-1:0]       ovf_dir,
    output logic [NUM_VCS-1:0]       ovf_nic,
    output logic [NUM_VCS-1:0]       len_mismatch,
    output logic                     rx_oflow,
    output logic                     nic_len_mismatch,
    output logic                     nic_vc_mismatch,
    output logic [NUM_VCS-1:0][CREDIT_W-1:0] nic_credit,
    output logic [NUM_PORTS-1:0][NUM_VCS-1:0][CREDIT_W-1:0] router_credit,
    output l1_state_t                mesi_state,
    output dir_state_t               dir_state,
    output logic [TILE_ID_W-1:0]     dir_owner,
    output logic [TILE_COUNT-1:0]    dir_sharers,
    output logic                     dir_valid,
    // the tile's own memory channel (the probe: the local fill must reach it)
    output logic                     mem_rd,
    output logic                     mem_wr,
    output logic [ADDR_W-1:0]        mem_addr,
    output logic [LINE_BITS-1:0]     mem_wdata
);

    logic                     tile_mem_rd, tile_mem_wr;
    logic [ADDR_W-1:0]        tile_mem_addr;
    logic [LINE_BITS-1:0]     tile_mem_wdata;
    logic [LINE_BITS-1:0]     mem_rdata;
    logic                     mem_ready;

    cpu_tile #(.TILE_ID('0)) u_tile (
        .clk                (clk),
        .rst_n              (rst_n),
        .core_req_valid     (core_req_valid),
        .core_req_is_write  (core_req_is_write),
        .core_req_addr      (core_req_addr),
        .core_req_wdata     (core_req_wdata),
        .core_evict_valid   (core_evict_valid),
        .core_rsp_valid     (core_rsp_valid),
        .core_rsp_rdata     (core_rsp_rdata),
        .mesh_in_valid      (mesh_in_valid),
        .mesh_in_ready      (mesh_in_ready),
        .mesh_in_vc         (mesh_in_vc),
        .mesh_in_flit       (mesh_in_flit),
        .mesh_in_credit_ret (mesh_in_credit_ret),
        .mesh_out_valid     (mesh_out_valid),
        .mesh_out_ready     (mesh_out_ready),
        .mesh_out_flit      (mesh_out_flit),
        .mesh_out_vc        (mesh_out_vc),
        .mem_rd             (tile_mem_rd),
        .mem_wr             (tile_mem_wr),
        .mem_addr           (tile_mem_addr),
        .mem_wdata          (tile_mem_wdata),
        .mem_rdata          (mem_rdata),
        .mem_ready          (mem_ready),
        .ovf_l1             (ovf_l1),
        .ovf_dir            (ovf_dir),
        .ovf_nic            (ovf_nic),
        .len_mismatch       (len_mismatch),
        .rx_oflow           (rx_oflow),
        .nic_len_mismatch   (nic_len_mismatch),
        .nic_vc_mismatch    (nic_vc_mismatch),
        .nic_credit         (nic_credit),
        .router_credit      (router_credit),
        .mesi_state         (mesi_state),
        .dir_state          (dir_state),
        .dir_owner          (dir_owner),
        .dir_sharers        (dir_sharers),
        .dir_valid          (dir_valid)
    );

    // the memory channel: the tile's port, with the test's write in front
    assign mem_rd    = tile_mem_rd;
    assign mem_wr    = tile_mem_wr | tb_mem_we;
    assign mem_addr  = tb_mem_we ? tb_mem_addr  : tile_mem_addr;
    assign mem_wdata = tb_mem_we ? tb_mem_wdata : tile_mem_wdata;

    mem_tap u_tap (
        .clk      (clk),
        .rst_n    (rst_n),
        .mem_rd   (mem_rd),
        .mem_wr   (mem_wr),
        .mem_addr (mem_addr),
        .mem_wdata(mem_wdata),
        .mem_rdata(mem_rdata),
        .mem_ready(mem_ready)
    );

endmodule
`endif
