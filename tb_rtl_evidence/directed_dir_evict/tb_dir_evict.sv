`timescale 1ns/1ps
// Directed testbench for the DIR_EVICT path (step 2.1 scaffold, step 3.2
// array-full trigger).
// Drives dir_ctrl only through the frozen NoC flit port and observes the
// internal eviction state hierarchically (cocotb reads u_dir.evict_sub etc.).
// The array itself is read through the white-box probe (step 3.2).
//
// The generate block lets the same bench compile against a dir_ctrl WITHOUT
// the step-3.2 probe ports (PROBE_PRESENT=0): that is the red-first baseline
// (the pre-3.2 single-entry dir_ctrl).
//
// T1 evict_none           clean LRU entry, the 33rd fill -> EVICT_NONE
// T2 evict_write_back     dirty LRU entry, the 33rd fill -> EVICT_WRITE_BACK
// T3 evict_recall_owner   DIR_E owner LRU entry -> EVICT_RECALL_OWNER
// T4 evict_no_false       a tracked-line GETS must not enter DIR_EVICT
// T5 b10_guard            DIR_E owner PUTM keeps Valid=1, no eviction
module tb_dir_evict import tile_pkg::*; #(
    parameter bit PROBE_PRESENT = 1'b1
) (
    input  logic clk,
    input  logic rst_n,
    input  logic                  noc_valid,
    input  logic [FLIT_W-1:0]     noc_flit,
    output dir_state_t            dir_state_o,
    output logic                  dir_valid_o,
    output logic [TILE_COUNT-1:0] dir_sharers_o,
    output logic [TILE_ID_W-1:0]  dir_owner_o,
    output logic [ADDR_W-1:0]     dir_dline_o,
    output logic                  noc_rsp_valid,
    output logic [FLIT_W-1:0]     noc_rsp_flit,
    output logic                  bank_req_valid_o,
    output logic                  bank_req_is_write_o,
    output logic                  bank_req_dirty_o,
    output logic [ADDR_W-1:0]     bank_req_addr_o,
    output logic [LINE_BITS-1:0]  bank_data_o,
    output logic                  bank_dirty_o,
    input  logic [4:0]            probe_idx,
    output logic [31:0]           probe_word,
    output logic [31:0]           probe_tag
);

  pending_op_t dir_pending_op;
  logic [TILE_ID_W-1:0] dir_req_tile, dir_rx_src;
  logic dir_rxq_empty, dir_rx_oflow, dir_tx_oflow;
  msg_type_t dir_rx_msg;
  logic dir_dtr_busy;

  logic bank_req_valid, bank_req_is_write, bank_req_dirty;
  logic [ADDR_W-1:0]      bank_req_addr;
  logic [LINE_BITS-1:0]   bank_req_wdata;
  logic [LINE_BITS/8-1:0] bank_req_wstrb;
  bank_src_e              bank_req_source;
  logic bank_rsp_valid;
  logic [LINE_BITS-1:0]   bank_rsp_rdata;

  generate
    if (PROBE_PRESENT) begin : g_dir
      dir_ctrl u_dir (
        .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
        .bank_req_valid(bank_req_valid), .bank_req_is_write(bank_req_is_write),
        .bank_req_dirty(bank_req_dirty),
        .bank_req_addr(bank_req_addr), .bank_req_wdata(bank_req_wdata),
        .bank_req_wstrb(bank_req_wstrb), .bank_req_source(bank_req_source),
        .bank_rsp_valid(bank_rsp_valid), .bank_rsp_rdata(bank_rsp_rdata),
        .bank_rsp_rstrb('0), .bank_rsp_rlast(bank_rsp_valid),
        .noc_req_valid(noc_valid), .noc_req_flit(noc_flit),
        .noc_rsp_valid(noc_rsp_valid), .noc_rsp_flit(noc_rsp_flit),
        .dir_state_o(dir_state_o), .owner_o(dir_owner_o),
        .sharers_o(dir_sharers_o), .dline_o(dir_dline_o),
        .pending_op_o(dir_pending_op), .req_tile_o(dir_req_tile),
        .rxq_empty_o(dir_rxq_empty), .rx_msg_o(dir_rx_msg), .rx_src_o(dir_rx_src),
        .rx_oflow_o(dir_rx_oflow), .tx_oflow_o(dir_tx_oflow), .dtr_busy(dir_dtr_busy),
        .valid_o(dir_valid_o),
        .dir_probe_idx(probe_idx), .dir_probe_word(probe_word),
        .dir_probe_tag(probe_tag)
      );
    end else begin : g_dir_noprobe
      dir_ctrl u_dir (
        .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
        .bank_req_valid(bank_req_valid), .bank_req_is_write(bank_req_is_write),
        .bank_req_dirty(bank_req_dirty),
        .bank_req_addr(bank_req_addr), .bank_req_wdata(bank_req_wdata),
        .bank_req_wstrb(bank_req_wstrb), .bank_req_source(bank_req_source),
        .bank_rsp_valid(bank_rsp_valid), .bank_rsp_rdata(bank_rsp_rdata),
        .bank_rsp_rstrb('0), .bank_rsp_rlast(bank_rsp_valid),
        .noc_req_valid(noc_valid), .noc_req_flit(noc_flit),
        .noc_rsp_valid(noc_rsp_valid), .noc_rsp_flit(noc_rsp_flit),
        .dir_state_o(dir_state_o), .owner_o(dir_owner_o),
        .sharers_o(dir_sharers_o), .dline_o(dir_dline_o),
        .pending_op_o(dir_pending_op), .req_tile_o(dir_req_tile),
        .rxq_empty_o(dir_rxq_empty), .rx_msg_o(dir_rx_msg), .rx_src_o(dir_rx_src),
        .rx_oflow_o(dir_rx_oflow), .tx_oflow_o(dir_tx_oflow), .dtr_busy(dir_dtr_busy),
        .valid_o(dir_valid_o)
      );
      assign probe_word = '0;
      assign probe_tag  = '0;
    end
  endgenerate

  // ---- single-line bank model: registered read, sticky dirty -------------
  logic [LINE_BITS-1:0] bank_data;
  logic                 bank_dirty;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      bank_data      <= '0;
      bank_dirty     <= 1'b0;
      bank_rsp_valid <= 1'b0;
      bank_rsp_rdata <= '0;
    end else begin
      bank_rsp_valid <= bank_req_valid && !bank_req_is_write;
      if (bank_req_valid && !bank_req_is_write)
        bank_rsp_rdata <= bank_data;
      if (bank_req_valid && bank_req_is_write) begin
        bank_data  <= bank_req_wdata;
        bank_dirty <= bank_req_dirty;
      end
    end
  end

  assign bank_req_valid_o    = bank_req_valid;
  assign bank_req_is_write_o = bank_req_is_write;
  assign bank_req_dirty_o    = bank_req_dirty;
  assign bank_req_addr_o     = bank_req_addr;
  assign bank_data_o         = bank_data;
  assign bank_dirty_o        = bank_dirty;

endmodule
