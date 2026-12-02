`timescale 1ns/1ps
// tb_l2_joint_direct.sv — step 1.4: joint dir_ctrl + l2_ctrl + l2_bank.
// THREE explicit instantiations (u_dir, u_l2, u_l2.u_bank). NO generated wrapper,
// NO Makefile templating: the R3 adapter lives in PYTHON (tb_l2_joint_direct.py),
// a list with push/pop, breakpoint-able and inspectable in isolation.
//
// dir_ctrl has NO ready and pulses bank_req_valid for exactly one cycle:
//   u_dir.bank_req_*  -> Python adapter (queue)
//   Python adapter    -> u_l2.rem_req_*
//   u_l2.rem_resp_*   -> Python adapter -> u_dir.bank_rsp_*
//
// Every dir_ctrl bank_* signal is exposed as a top-level port so the adapter in
// Python can see and drive it directly.
module tb_l2_joint_direct import tile_pkg::*; (
    input  logic                  clk,
    input  logic                  rst_n,
    // NoC flit injection into dir_ctrl
    input  logic                  noc_valid,
    input  logic [FLIT_W-1:0]     noc_flit,
    // NoC flits from dir_ctrl
    output logic                  noc_rsp_valid,
    output logic [FLIT_W-1:0]     noc_rsp_flit,
    // directory observability
    output dir_state_t            dir_state_o,
    output logic [TILE_ID_W-1:0]  dir_owner_o,
    output logic [TILE_COUNT-1:0] dir_sharers_o,
    output logic [ADDR_W-1:0]     dir_dline_o,
    output logic                  dir_valid_o,
    output logic                  dir_rxq_empty_o,
    // dir_ctrl R3 request (observed by the Python adapter)
    output logic                  d_bank_req_valid,
    output logic                  d_bank_req_is_write,
    output logic                  d_bank_req_dirty,
    output logic [ADDR_W-1:0]     d_bank_req_addr,
    output logic [LINE_BITS-1:0]  d_bank_req_wdata,
    output logic [LINE_BITS/8-1:0] d_bank_req_wstrb,
    output bank_src_e             d_bank_req_source,
    // dir_ctrl R3 response (driven by the Python adapter)
    input  logic                  d_bank_rsp_valid,
    input  logic [LINE_BITS-1:0]  d_bank_rsp_rdata,
    // l2_ctrl REM request (driven by the Python adapter)
    input  logic                  l2_rem_req_valid,
    input  logic [ADDR_W-1:0]     l2_rem_req_addr,
    input  logic                  l2_rem_req_we,
    input  logic                  l2_rem_req_dirty,
    input  logic [LINE_BITS-1:0]  l2_rem_req_wdata,
    // l2_ctrl REM handshake (observed by the Python adapter)
    output logic                  l2_rem_req_ready,
    // l2_ctrl REM response (observed by the Python adapter)
    output logic                  l2_rem_resp_valid,
    output logic                  l2_rem_resp_hit,
    output logic [LINE_BITS-1:0]  l2_rem_resp_data,
    output logic                  l2_rem_resp_dirty
);

  logic                      d_pending_op_unused;
  pending_op_t               d_pending_op;
  logic [TILE_ID_W-1:0]      d_req_tile;
  logic [TILE_ID_W-1:0]      d_rx_src;
  msg_type_t                 d_rx_msg;
  logic                      d_rx_oflow;
  logic                      d_tx_oflow;
  logic                      d_dtr_busy;

  logic                      l2_l1_req_ready;
  logic                      l2_l1_resp_valid;
  logic                      l2_l1_resp_hit;
  logic [LINE_BITS-1:0]      l2_l1_resp_data;
  logic                      l2_tap_req_ready;
  logic                      l2_dtr_busy;
  pending_op_t               l2_dtr_op;
  logic [ADDR_W-1:0]         l2_dtr_addr;
  logic                      l2_victim_valid;
  logic                      l2_victim_dirty;
  logic [L2_ADDR_TAG_W-1:0]  l2_victim_tag;
  logic [LINE_BITS-1:0]      l2_victim_data;

  dir_ctrl u_dir (
    .clk                (clk),
    .rst_n              (rst_n),
    .tile_id            (2'd0),
    .bank_req_valid     (d_bank_req_valid),
    .bank_req_is_write  (d_bank_req_is_write),
    .bank_req_dirty     (d_bank_req_dirty),
    .bank_req_addr      (d_bank_req_addr),
    .bank_req_wdata     (d_bank_req_wdata),
    .bank_req_wstrb     (d_bank_req_wstrb),
    .bank_req_source    (d_bank_req_source),
    .bank_rsp_valid     (d_bank_rsp_valid),
    .bank_rsp_rdata     (d_bank_rsp_rdata),
    .bank_rsp_rstrb     ('0),
    .bank_rsp_rlast     (d_bank_rsp_valid),
    .noc_req_valid      (noc_valid),
    .noc_req_flit       (noc_flit),
    .noc_rsp_valid      (noc_rsp_valid),
    .noc_rsp_flit       (noc_rsp_flit),
    .dir_state_o        (dir_state_o),
    .owner_o            (dir_owner_o),
    .sharers_o          (dir_sharers_o),
    .dline_o            (dir_dline_o),
    .pending_op_o       (d_pending_op),
    .req_tile_o         (d_req_tile),
    .rxq_empty_o        (dir_rxq_empty_o),
    .rx_msg_o           (d_rx_msg),
    .rx_src_o           (d_rx_src),
    .rx_oflow_o         (d_rx_oflow),
    .tx_oflow_o         (d_tx_oflow),
    .dtr_busy           (d_dtr_busy),
    .valid_o            (dir_valid_o)
  );

  l2_ctrl u_l2 (
    .clk             (clk),
    .rst_n           (rst_n),
    .l1_req_valid    (1'b0),
    .l1_req_addr     ('0),
    .l1_req_we       (1'b0),
    .l1_req_dirty    (1'b0),
    .l1_req_wdata    ('0),
    .l1_req_ready    (l2_l1_req_ready),
    .l1_resp_valid   (l2_l1_resp_valid),
    .l1_resp_hit     (l2_l1_resp_hit),
    .l1_resp_data    (l2_l1_resp_data),
    .rem_req_valid   (l2_rem_req_valid),
    .rem_req_addr    (l2_rem_req_addr),
    .rem_req_we      (l2_rem_req_we),
    .rem_req_dirty   (l2_rem_req_dirty),
    .rem_req_wdata   (l2_rem_req_wdata),
    .rem_req_ready   (l2_rem_req_ready),
    .rem_resp_valid  (l2_rem_resp_valid),
    .rem_resp_hit    (l2_rem_resp_hit),
    .rem_resp_data   (l2_rem_resp_data),
    .rem_resp_dirty  (l2_rem_resp_dirty),
    .tap_req_valid   (1'b0),
    .tap_req_addr    ('0),
    .tap_req_we      (1'b0),
    .tap_req_dirty   (1'b0),
    .tap_req_wdata   ('0),
    .tap_req_ready   (l2_tap_req_ready),
    .dtr_busy        (l2_dtr_busy),
    .dtr_pending_op  (l2_dtr_op),
    .dtr_addr        (l2_dtr_addr),
    .dtr_set_valid   (1'b0),
    .dtr_set_op      (pending_op_t'(POP_NONE)),
    .dtr_set_addr    ('0),
    .dtr_clear       (1'b0),
    .victim_valid    (l2_victim_valid),
    .victim_dirty    (l2_victim_dirty),
    .victim_tag      (l2_victim_tag),
    .victim_data     (l2_victim_data)
  );

endmodule
