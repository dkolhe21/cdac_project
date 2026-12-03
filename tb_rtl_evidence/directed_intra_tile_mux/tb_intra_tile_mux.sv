`timescale 1ns/1ps
// tb_intra_tile_mux.sv — test harness for intra_tile_mux + home_decode.
//
// One top, parameterised by the tile id: the 2x2 build uses TILE=0, the 4x4
// build (N=4, see the Makefile) overrides it with -P to TILE=3.
module tb_intra_tile_mux import tile_pkg::*; #(
    parameter bit [TILE_ID_W-1:0] TILE = '0
) (
    input  logic                  clk,
    input  logic                  rst_n,
    // L1 side
    input  logic                  l1_req_valid,
    input  logic [FLIT_W-1:0]     l1_req_flit,
    output logic                  l1_req_ready,
    output logic                  l1_rsp_valid,
    output logic [FLIT_W-1:0]     l1_rsp_flit,
    input  logic                  l1_rsp_ready,
    // Dir side
    output logic                  dir_req_valid,
    output logic [FLIT_W-1:0]     dir_req_flit,
    input  logic                  dir_req_ready,
    input  logic                  dir_rsp_valid,
    input  logic [FLIT_W-1:0]     dir_rsp_flit,
    output logic                  dir_rsp_ready,
    input  logic [3:0][7:0]        dir_rx_vc_occ,   // dir_ctrl.rx_vc_occ_o
    input  logic                  dir_rx_oflow,    // dir_ctrl.rx_oflow_o
    // NIC side
    output logic                  nic_req_valid,
    output logic [FLIT_W-1:0]     nic_req_flit,
    input  logic                  nic_req_ready,
    input  logic                  nic_rsp_valid,
    input  logic [FLIT_W-1:0]     nic_rsp_flit,
    output logic                  nic_rsp_ready,
    // Status
    output logic [3:0]            ovf_l1,
    output logic [3:0]            ovf_dir,
    output logic [3:0]            ovf_nic,
    output logic [3:0]            len_mismatch,
    output logic                  rx_oflow
);

    intra_tile_mux #(
        .TILE_ID(TILE)
    ) dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .l1_req_valid  (l1_req_valid),
        .l1_req_flit   (l1_req_flit),
        .l1_req_ready  (l1_req_ready),
        .l1_rsp_valid  (l1_rsp_valid),
        .l1_rsp_flit   (l1_rsp_flit),
        .l1_rsp_ready  (l1_rsp_ready),
        .dir_req_valid (dir_req_valid),
        .dir_req_flit  (dir_req_flit),
        .dir_req_ready (dir_req_ready),
        .dir_rsp_valid (dir_rsp_valid),
        .dir_rsp_flit  (dir_rsp_flit),
        .dir_rsp_ready (dir_rsp_ready),
        .dir_rx_vc_occ (dir_rx_vc_occ),
        .dir_rx_oflow  (dir_rx_oflow),
        .nic_req_valid (nic_req_valid),
        .nic_req_flit  (nic_req_flit),
        .nic_req_ready (nic_req_ready),
        .nic_rsp_valid (nic_rsp_valid),
        .nic_rsp_flit  (nic_rsp_flit),
        .nic_rsp_ready (nic_rsp_ready),
        .ovf_l1        (ovf_l1),
        .ovf_dir       (ovf_dir),
        .ovf_nic       (ovf_nic),
        .len_mismatch  (len_mismatch),
        .rx_oflow      (rx_oflow)
    );

endmodule
