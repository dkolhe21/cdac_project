`timescale 1ns/1ps
// tb_mem_adapter.sv — step 2.2b unit harness: l2_mem_adapter + mock L2 + real
// mem_tap. The TB memory preload port muxes onto the tap write channel so a
// test can put a known line in the backing store before a fill.
module tb_mem_adapter import tile_pkg::*; (
    input  logic                    clk,
    input  logic                    rst_n,
    // directory R3 request (cocotb drives)
    input  logic                    dir_req_valid,
    input  logic                    dir_req_is_write,
    input  logic                    dir_req_dirty,
    input  logic [ADDR_W-1:0]       dir_req_addr,
    input  logic [LINE_BITS-1:0]    dir_req_wdata,
    input  logic [LINE_BITS/8-1:0]  dir_req_wstrb,
    output logic                    dir_rsp_valid,
    output logic [LINE_BITS-1:0]    dir_rsp_rdata,
    // mock L2 controls
    input  logic                    cfg_hit,
    input  logic                    cfg_dirty,
    input  logic [LINE_BITS-1:0]    cfg_rdata,
    input  logic [3:0]              cfg_delay,
    input  logic                    stall,
    // victim drive (one-cycle, like l2_ctrl)
    input  logic                    victim_valid,
    input  logic                    victim_dirty,
    input  logic [L2_ADDR_TAG_W-1:0] victim_tag,
    input  logic [LINE_BITS-1:0]    victim_data,
    // TB memory preload
    input  logic                    tb_mem_wr,
    input  logic [ADDR_W-1:0]       tb_mem_addr,
    input  logic [LINE_BITS-1:0]    tb_mem_wdata,
    // observation
    output logic                    ovf,
    output logic                    tap_req_valid,
    output logic [ADDR_W-1:0]       tap_req_addr,
    output logic                    tap_req_ready,
    output logic [LINE_BITS-1:0]    tap_req_wdata,
    output logic                    mem_rd,
    output logic                    mem_wr,
    output logic [ADDR_W-1:0]       mem_addr,
    output logic [LINE_BITS-1:0]    mem_wdata,
    output logic                    rem_req_valid,
    output logic [ADDR_W-1:0]       rem_req_addr,
    output logic                    rem_req_we,
    output logic                    rem_req_ready,
    output logic                    rem_resp_valid_obs
);
    logic                    adp_rem_ready;
    logic                    adp_rem_resp_valid;
    logic                    adp_rem_resp_hit;
    logic [LINE_BITS-1:0]    adp_rem_resp_data;
    logic                    adp_rem_resp_dirty;
    logic                    adp_tap_ready;
    logic [LINE_BITS-1:0]    tap_rdata;

    assign tap_req_ready = adp_tap_ready;
    assign rem_resp_valid_obs = adp_rem_resp_valid;

    // One write driver for the tap: TB preload wins, otherwise the adapter WB.
    wire                    tap_wr    = tb_mem_wr | mem_wr;
    wire [ADDR_W-1:0]       tap_addr  = tb_mem_wr ? tb_mem_addr  : mem_addr;
    wire [LINE_BITS-1:0]    tap_wdata = tb_mem_wr ? tb_mem_wdata : mem_wdata;

    l2_mem_adapter dut (
        .clk             (clk),
        .rst_n           (rst_n),
        .dir_req_valid   (dir_req_valid),
        .dir_req_is_write(dir_req_is_write),
        .dir_req_dirty   (dir_req_dirty),
        .dir_req_addr    (dir_req_addr),
        .dir_req_wdata   (dir_req_wdata),
        .dir_req_wstrb   (dir_req_wstrb),
        .dir_rsp_valid   (dir_rsp_valid),
        .dir_rsp_rdata   (dir_rsp_rdata),
        .dir_rsp_rstrb   (),
        .dir_rsp_rlast   (),
        .rem_req_valid   (rem_req_valid),
        .rem_req_addr    (rem_req_addr),
        .rem_req_we      (rem_req_we),
        .rem_req_dirty   (),
        .rem_req_wdata   (),
        .rem_req_ready   (adp_rem_ready),
        .rem_resp_valid  (adp_rem_resp_valid),
        .rem_resp_hit    (adp_rem_resp_hit),
        .rem_resp_data   (adp_rem_resp_data),
        .rem_resp_dirty  (adp_rem_resp_dirty),
        .tap_req_valid   (tap_req_valid),
        .tap_req_addr    (tap_req_addr),
        .tap_req_we      (),
        .tap_req_dirty   (),
        .tap_req_wdata   (tap_req_wdata),
        .tap_req_ready   (adp_tap_ready),
        .victim_valid    (victim_valid),
        .victim_dirty    (victim_dirty),
        .victim_tag      (victim_tag),
        .victim_data     (victim_data),
        .mem_rd          (mem_rd),
        .mem_wr          (mem_wr),
        .mem_addr        (mem_addr),
        .mem_wdata       (mem_wdata),
        .mem_rdata       (tap_rdata),
        .mem_ready       (1'b1),
        .ovf             (ovf)
    );

    mock_l2_rem u_mock (
        .clk            (clk),
        .rst_n          (rst_n),
        .req_valid      (rem_req_valid),
        .req_addr       (rem_req_addr),
        .req_we         (rem_req_we),
        .req_dirty      (1'b0),
        .req_wdata      ('0),
        .req_ready      (adp_rem_ready),
        .resp_valid     (adp_rem_resp_valid),
        .resp_hit       (adp_rem_resp_hit),
        .resp_data      (adp_rem_resp_data),
        .resp_dirty     (adp_rem_resp_dirty),
        .cfg_hit        (cfg_hit),
        .cfg_dirty      (cfg_dirty),
        .cfg_rdata      (cfg_rdata),
        .cfg_delay      (cfg_delay),
        .stall          (stall),
        .tap_req_valid  (tap_req_valid),
        .tap_req_addr   (tap_req_addr),
        .tap_req_we     (1'b1),
        .tap_req_dirty  (1'b0),
        .tap_req_wdata  (tap_req_wdata),
        .tap_req_ready  (adp_tap_ready)
    );

    mem_tap u_tap (
        .clk       (clk),
        .rst_n     (rst_n),
        .mem_rd    (mem_rd),
        .mem_wr    (tap_wr),
        .mem_addr  (tap_addr),
        .mem_wdata (tap_wdata),
        .mem_rdata (tap_rdata),
        .mem_ready ()
    );
endmodule
