`timescale 1ns/1ps
// Directed testbench for ruling R-B (Q29): the duplicate-DATAFWD check.
//
// Q29 (interim) = reject-with-error: a second DATAFWD for the same line from
// the same requester, while the first is still in flight, is a protocol
// violation. The directory must CONSUME it but NOT apply it (no bank write, no
// DATA) and must report it with the A_DATAFWD_SINGLE $error
// (rtl/directory/dir_ctrl.sv:861).
//
// Flow: GETS(tile0) -> DIR_E (owner=0); GETS(tile1) -> DIR_FWD_WAIT;
//       DATAFWD(tile0) -> accepted (1 bank write);
//       DATAFWD(tile0) again -> dropped, A_DATAFWD_SINGLE fires, still 1 write.
//
// The TB drives dir_ctrl through the NoC flit port and exposes:
//   bank_writes_o - the number of bank writes the directory issued
//   dup_fired_o   - sticky: the A_DATAFWD_SINGLE trigger (u_dir.dfw_dup) was
//                   seen, i.e. the $error fired
module tb_dfw_dup import tile_pkg::*; (
    input  logic clk,
    input  logic rst_n,
    // flit injection interface
    input  logic                  noc_valid,
    input  logic [FLIT_W-1:0]     noc_flit,
    // observable outputs
    output dir_state_t            dir_state_o,
    output logic [TILE_ID_W-1:0]  dir_owner_o,
    output logic [31:0]           bank_writes_o,
    output logic                  dup_fired_o
);

  logic dir_rsp_valid;
  logic [FLIT_W-1:0] dir_rsp_flit;
  pending_op_t dir_pending_op;
  logic [TILE_ID_W-1:0] dir_req_tile, dir_rx_src;
  logic [ADDR_W-1:0]    dir_dline;
  logic dir_rxq_empty, dir_rx_oflow, dir_tx_oflow;
  msg_type_t dir_rx_msg;
  logic [3:0][7:0] dir_rx_vc_occ;
  logic dir_dtr_busy;
  logic dir_valid_o;
  logic [TILE_COUNT-1:0] dir_sharers;

  logic bank_req_valid, bank_req_is_write, bank_req_dirty;
  logic [ADDR_W-1:0]      bank_req_addr;
  logic [LINE_BITS-1:0]   bank_req_wdata;
  logic [LINE_BITS/8-1:0] bank_req_wstrb;
  bank_src_e              bank_req_source;
  logic bank_rsp_valid;
  logic [LINE_BITS-1:0]   bank_rsp_rdata;

  dir_ctrl u_dir (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
    .bank_req_valid(bank_req_valid), .bank_req_is_write(bank_req_is_write),
    .bank_req_dirty(bank_req_dirty),
    .bank_req_addr(bank_req_addr), .bank_req_wdata(bank_req_wdata),
    .bank_req_wstrb(bank_req_wstrb), .bank_req_source(bank_req_source),
    .bank_rsp_valid(bank_rsp_valid), .bank_rsp_rdata(bank_rsp_rdata),
    .bank_rsp_rstrb('0), .bank_rsp_rlast(bank_rsp_valid),
    .noc_req_valid(noc_valid), .noc_req_flit(noc_flit),
    .noc_rsp_valid(dir_rsp_valid), .noc_rsp_flit(dir_rsp_flit),
    .dir_state_o(dir_state_o), .owner_o(dir_owner_o),
    .sharers_o(dir_sharers), .dline_o(dir_dline),
    .pending_op_o(dir_pending_op), .req_tile_o(dir_req_tile),
    .rxq_empty_o(dir_rxq_empty), .rx_vc_occ_o(dir_rx_vc_occ),
    .rx_msg_o(dir_rx_msg), .rx_src_o(dir_rx_src),
    .rx_oflow_o(dir_rx_oflow), .tx_oflow_o(dir_tx_oflow), .dtr_busy(dir_dtr_busy),
    .valid_o(dir_valid_o)
  );

  // ---- bank model: one-cycle read response + write counter ----------------
  logic [31:0] bank_writes;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      bank_writes    <= '0;
      bank_rsp_valid <= 1'b0;
      bank_rsp_rdata <= '0;
    end else begin
      bank_rsp_valid <= bank_req_valid && !bank_req_is_write;
      if (bank_req_valid && !bank_req_is_write)
        bank_rsp_rdata <= {LINE_BITS{1'b1}};
      if (bank_req_valid && bank_req_is_write)
        bank_writes <= bank_writes + 32'd1;
    end
  end

  assign bank_writes_o = bank_writes;

  // ---- A_DATAFWD_SINGLE trigger monitor -----------------------------------
  // dir_ctrl sets dfw_dup (blocking assignment) in the cycle the duplicate is
  // detected and clears it on the next clock edge; sample on the negedge so
  // the value is stable and there is no race with the always_ff that clears it.
  always_ff @(negedge clk or negedge rst_n) begin
    if (!rst_n) dup_fired_o <= 1'b0;
    else if (u_dir.dfw_dup) dup_fired_o <= 1'b1;
  end

endmodule
