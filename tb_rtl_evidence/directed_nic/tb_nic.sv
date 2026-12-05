`timescale 1ns/1ps
// tb_nic.sv — the NIC wrapper for the directed test (step 4.1).
//
// A thin shell around rtl/nic/nic.sv: every NIC port is exposed as a top-level
// port so the cocotb test can drive the message input, the flit links, the
// credit returns and observe the reassembled message and the status flags.
`ifndef TB_NIC_SV
`define TB_NIC_SV

module tb_nic import tile_pkg::*; (
    input  logic clk,
    input  logic rst_n,
    input  logic [TILE_ID_W-1:0] tile_id,
    // ---- message input from the local tile ----
    input  logic        in_valid,
    output logic        in_ready,
    input  logic [3:0]  in_msg,
    input  logic [TILE_ID_W-1:0] in_dst,
    input  logic [ADDR_W-1:0] in_addr,
    input  logic [LINE_BITS-1:0] in_data,
    input  logic        in_we,
    input  logic        in_excl,
    // ---- flit output to the router's LOCAL port ----
    output logic        tx_valid,
    input  logic        tx_ready,
    output logic [FLIT_W-1:0] tx_flit,
    output logic [1:0]  tx_vc,
    // ---- credit returns from the router ----
    input  logic [NUM_VCS-1:0] credit_ret,
    // ---- flit input from the router's LOCAL output ----
    input  logic        rx_valid,
    output logic        rx_ready,
    input  logic [FLIT_W-1:0] rx_flit,
    input  logic [1:0]  rx_vc,
    // ---- reassembled message to the local tile ----
    output logic        msg_valid,
    output logic [3:0]  msg_msg,
    output logic [TILE_ID_W-1:0] msg_src,
    output logic [ADDR_W-1:0] msg_addr,
    output logic [LINE_BITS-1:0] msg_data,
    output logic        msg_we,
    output logic        msg_excl,
    // ---- status ----
    output logic [NUM_VCS-1:0][CREDIT_W-1:0] credit_o,
    output logic        len_mismatch_o,
    output logic        vc_mismatch_o
);

    nic u_nic (
        .clk(clk), .rst_n(rst_n), .tile_id(tile_id),
        .in_valid(in_valid), .in_ready(in_ready), .in_msg(in_msg),
        .in_dst(in_dst), .in_addr(in_addr), .in_data(in_data),
        .in_we(in_we), .in_excl(in_excl),
        .tx_valid(tx_valid), .tx_ready(tx_ready), .tx_flit(tx_flit),
        .tx_vc(tx_vc),
        .credit_ret(credit_ret),
        .rx_valid(rx_valid), .rx_ready(rx_ready), .rx_flit(rx_flit),
        .rx_vc(rx_vc),
        .msg_valid(msg_valid), .msg_msg(msg_msg), .msg_src(msg_src),
        .msg_addr(msg_addr), .msg_data(msg_data), .msg_we(msg_we),
        .msg_excl(msg_excl),
        .credit_o(credit_o), .len_mismatch_o(len_mismatch_o),
        .vc_mismatch_o(vc_mismatch_o)
    );

endmodule
`endif
