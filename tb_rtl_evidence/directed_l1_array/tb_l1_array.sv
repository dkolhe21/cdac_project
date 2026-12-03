`timescale 1ns/1ps
// tb_l1_array.sv — the L1 tag array (step 3.1.1): 4 sets x 4 ways, tree-PLRU.
//
// Two NoC modes:
//   noc_mode = 0: the L1 talks to the real dir_ctrl and the bank model — the
//                write-back path is end to end and the bank tap proves it.
//   noc_mode = 1: the test acts as the directory: it watches the L1's TX
//                (l1_tx_*) and injects the responses (l1_rx_*). The multi-line
//                tests need this: dir_ctrl holds one entry, so it evicts the
//                L1's other lines (DIR_EVICT) and a 4-way array could never be
//                observed through it.
`ifndef TB_L1_ARRAY_SV
`define TB_L1_ARRAY_SV

module tb_l1_array import tile_pkg::*; (
    input  logic        clk,
    input  logic        rst_n,
    // core interface
    input  logic        core_req_valid,
    input  logic        core_req_is_write,
    input  logic [ADDR_W-1:0] core_req_addr,
    input  logic [LINE_BITS-1:0] core_req_wdata,
    input  logic        core_evict_valid,
    output logic        core_rsp_valid,
    output logic [LINE_BITS-1:0] core_rsp_rdata,
    // NoC tap / injection (noc_mode = 1)
    output logic        l1_tx_valid,
    output logic [FLIT_W-1:0] l1_tx_flit,
    input  logic        l1_rx_valid,
    input  logic [FLIT_W-1:0] l1_rx_flit,
    input  logic        noc_mode,
    // directory + bank taps
    output dir_state_t  dir_state_o,
    output logic        bank_req_valid,
    output logic        bank_req_is_write,
    output logic [ADDR_W-1:0]  bank_req_addr,
    output logic [LINE_BITS-1:0] bank_req_wdata,
    // L1 observability
    output l1_state_t   l1_state,
    output logic [ADDR_W-1:0] line_addr,
    output logic [LINE_BITS-1:0] line_data
);

  // ── L1 ─────────────────────────────────────────────────────────────────────
  logic l1_tx_int_valid;
  logic [FLIT_W-1:0] l1_tx_int_flit;
  logic l1_rx_int_valid;
  logic [FLIT_W-1:0] l1_rx_int_flit;

  l1_mesi_ctrl u_l1 (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
    .core_req_valid(core_req_valid), .core_req_is_write(core_req_is_write),
    .core_req_addr(core_req_addr), .core_req_wdata(core_req_wdata),
    .core_evict_valid(core_evict_valid),
    .core_rsp_valid(core_rsp_valid), .core_rsp_rdata(core_rsp_rdata),
    .bank_req_valid(), .bank_req_is_write(), .bank_req_addr(),
    .bank_req_wdata(), .bank_req_wstrb(), .bank_req_source(),
    .bank_rsp_valid(1'b0), .bank_rsp_rdata('0), .bank_rsp_rstrb('0),
    .bank_rsp_rlast(1'b0),
    .noc_req_valid(l1_tx_int_valid), .noc_req_flit(l1_tx_int_flit),
    .noc_rsp_valid(l1_rx_int_valid), .noc_rsp_flit(l1_rx_int_flit),
    .mesi_state(l1_state), .line_addr(line_addr), .line_data(line_data),
    .vic_valid_o(), .vic_state_o(), .vic_addr_o(),
    .rx_oflow_o(), .tx_oflow_o(), .dispatch_o(), .rx_msg_o(), .abort_o()
  );

  // ── directory + bank model ────────────────────────────────────────────────
  logic dir_rx_valid;
  logic [FLIT_W-1:0] dir_rx_flit;
  logic dir_tx_valid;
  logic [FLIT_W-1:0] dir_tx_flit;
  logic bank_req_valid_i, bank_req_is_write_i, bank_req_dirty_i;
  logic [ADDR_W-1:0] bank_req_addr_i;
  logic [LINE_BITS-1:0] bank_req_wdata_i;
  logic [LINE_BITS/8-1:0] bank_req_wstrb_i;
  bank_src_e bank_req_source_i;
  logic bank_rsp_valid_i;
  logic [LINE_BITS-1:0] bank_rsp_rdata_i;

  dir_ctrl u_dir (
    .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
    .bank_req_valid(bank_req_valid_i), .bank_req_is_write(bank_req_is_write_i),
    .bank_req_dirty(bank_req_dirty_i), .bank_req_addr(bank_req_addr_i),
    .bank_req_wdata(bank_req_wdata_i), .bank_req_wstrb(bank_req_wstrb_i),
    .bank_req_source(bank_req_source_i),
    .bank_rsp_valid(bank_rsp_valid_i), .bank_rsp_rdata(bank_rsp_rdata_i),
    .bank_rsp_rstrb('0), .bank_rsp_rlast(1'b0),
    .noc_req_valid(dir_rx_valid), .noc_req_flit(dir_rx_flit),
    .noc_rsp_valid(dir_tx_valid), .noc_rsp_flit(dir_tx_flit),
    .dir_state_o(dir_state_o), .owner_o(), .sharers_o(), .dline_o(),
    .rx_oflow_o(), .tx_oflow_o(), .dtr_busy()
  );

  // L2 bank model: 8-entry CAM, 1-cycle read latency (same model as the
  // F1-F8 bench, tb_self_test/l1_dir/tb_l1_dir.sv:235-293).
  localparam int BM_ENTRIES = 8;
  logic [ADDR_W-1:0]    bm_tag   [BM_ENTRIES];
  logic [LINE_BITS-1:0] bm_data  [BM_ENTRIES];
  logic                 bm_valid [BM_ENTRIES];
  logic                 bm_dirty [BM_ENTRIES];

  integer bi;
  integer bj;
  integer bslot;
  logic   bfound;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      bank_rsp_valid_i <= 1'b0;
      bank_rsp_rdata_i <= '0;
      for (bi = 0; bi < BM_ENTRIES; bi = bi + 1) begin
        bm_valid[bi] <= 1'b0;
        bm_tag[bi]   <= '0;
        bm_data[bi]  <= '0;
        bm_dirty[bi] <= 1'b0;
      end
    end else begin
      bank_rsp_valid_i <= 1'b0;
      if (bank_req_valid_i) begin
        if (bank_req_is_write_i) begin
          bfound = 1'b0;
          bslot  = 0;
          for (bj = 0; bj < BM_ENTRIES; bj = bj + 1) begin
            if (bm_valid[bj] && bm_tag[bj] == bank_req_addr_i) begin
              bfound = 1'b1;
              bslot  = bj;
            end else if (!bm_valid[bj] && !bfound) begin
              bslot = bj;
            end
          end
          bm_valid[bslot] <= 1'b1;
          bm_tag[bslot]   <= bank_req_addr_i;
          bm_data[bslot]  <= bank_req_wdata_i;
          bm_dirty[bslot] <= 1'b1;
        end else begin
          bank_rsp_rdata_i <= '0;
          for (bi = 0; bi < BM_ENTRIES; bi = bi + 1) begin
            if (bm_valid[bi] && bm_tag[bi] == bank_req_addr_i)
              bank_rsp_rdata_i <= bm_data[bi];
          end
          bank_rsp_valid_i <= 1'b1;
        end
      end
    end
  end

  // ── NoC mode switch ───────────────────────────────────────────────────────
  // mode 0: L1 <-> dir_ctrl. mode 1: L1 <-> the test (the test is the dir).
  assign dir_rx_valid = l1_tx_int_valid & ~noc_mode;
  assign dir_rx_flit  = l1_tx_int_flit;

  assign l1_rx_int_valid = noc_mode ? l1_rx_valid : dir_tx_valid;
  assign l1_rx_int_flit  = noc_mode ? l1_rx_flit  : dir_tx_flit;

  assign l1_tx_valid = l1_tx_int_valid;
  assign l1_tx_flit  = l1_tx_int_flit;

  // ── bank taps ─────────────────────────────────────────────────────────────
  assign bank_req_valid     = bank_req_valid_i;
  assign bank_req_is_write  = bank_req_is_write_i;
  assign bank_req_addr      = bank_req_addr_i;
  assign bank_req_wdata     = bank_req_wdata_i;

endmodule
`endif
