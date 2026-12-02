`timescale 1ns/1ps
// tb_l2_joint_mem.sv — step 2.2b joint harness: dir_ctrl + l2_mem_adapter +
// l2_ctrl (+ l2_bank) + mem_tap. The RTL adapter replaces the Python R3
// adapter of tb_l2_joint_direct.
//
// burst_en muxes the adapter's dir input to a TB burst driver; stall forces
// the adapter's REM ready low (and disconnects its REM outputs) so a burst can
// overflow the adapter queue without touching l2_ctrl.
module tb_l2_joint_mem import tile_pkg::*; (
    input  logic                  clk,
    input  logic                  rst_n,
    input  logic                  noc_valid,
    input  logic [FLIT_W-1:0]     noc_flit,
    output logic                  noc_rsp_valid,
    output logic [FLIT_W-1:0]     noc_rsp_flit,
    output dir_state_t            dir_state_o,
    output logic [TILE_ID_W-1:0]  dir_owner_o,
    output logic [TILE_COUNT-1:0] dir_sharers_o,
    output logic [ADDR_W-1:0]     dir_dline_o,
    output logic                  dir_valid_o,
    output logic                  dir_rxq_empty_o,
    // TB burst / stall override
    input  logic                  burst_en,
    input  logic                  burst_valid,
    input  logic [ADDR_W-1:0]     burst_addr,
    input  logic                  stall,
    // observability
    output logic                  ovf,
    output logic                  mem_rd,
    output logic                  mem_wr,
    output logic [ADDR_W-1:0]     mem_addr,
    output logic [LINE_BITS-1:0]  mem_wdata,
    output logic                  tap_req_valid,
    output logic [ADDR_W-1:0]     tap_req_addr,
    output logic                  tap_req_ready
);
    logic                     d_bank_req_valid;
    logic                     d_bank_req_is_write;
    logic                     d_bank_req_dirty;
    logic [ADDR_W-1:0]        d_bank_req_addr;
    logic [LINE_BITS-1:0]     d_bank_req_wdata;
    logic [LINE_BITS/8-1:0]   d_bank_req_wstrb;
    bank_src_e                d_bank_req_source;

    logic                     adp_dir_valid;
    logic                     adp_dir_is_write;
    logic                     adp_dir_dirty;
    logic [ADDR_W-1:0]        adp_dir_addr;
    logic [LINE_BITS-1:0]     adp_dir_wdata;
    logic [LINE_BITS/8-1:0]   adp_dir_wstrb;
    logic                     adp_rsp_valid;
    logic [LINE_BITS-1:0]     adp_rsp_rdata;
    logic                     dir_rsp_valid_w;

    logic                     adp_rem_valid;
    logic [ADDR_W-1:0]        adp_rem_addr;
    logic                     adp_rem_we;
    logic                     adp_rem_dirty;
    logic [LINE_BITS-1:0]     adp_rem_wdata;
    logic                     adp_rem_ready;
    logic                     l2_rem_ready;
    logic                     l2_rem_valid;
    logic [ADDR_W-1:0]        l2_rem_addr;
    logic                     l2_rem_we;
    logic                     l2_rem_dirty;
    logic [LINE_BITS-1:0]     l2_rem_wdata;
    logic                     l2_rem_resp_valid;
    logic                     l2_rem_resp_hit;
    logic [LINE_BITS-1:0]     l2_rem_resp_data;
    logic                     l2_rem_resp_dirty;

    logic                     adp_tap_valid;
    logic [ADDR_W-1:0]        adp_tap_addr;
    logic                     adp_tap_we;
    logic                     adp_tap_dirty;
    logic [LINE_BITS-1:0]     adp_tap_wdata;

    logic                     l2_victim_valid;
    logic                     l2_victim_dirty;
    logic [L2_ADDR_TAG_W-1:0] l2_victim_tag;
    logic [LINE_BITS-1:0]     l2_victim_data;

    logic [LINE_BITS-1:0]     mem_rdata;

    logic                     l2_l1_req_ready;
    logic                     l2_l1_resp_valid;
    logic                     l2_l1_resp_hit;
    logic [LINE_BITS-1:0]     l2_l1_resp_data;
    logic                     l2_dtr_busy;
    pending_op_t              l2_dtr_op;
    logic [ADDR_W-1:0]        l2_dtr_addr;

    // dir_ctrl R3 output -> adapter (or TB burst)
    assign adp_dir_valid    = burst_en ? burst_valid   : d_bank_req_valid;
    assign adp_dir_addr     = burst_en ? burst_addr    : d_bank_req_addr;
    assign adp_dir_is_write = burst_en ? 1'b0          : d_bank_req_is_write;
    assign adp_dir_dirty    = burst_en ? 1'b0          : d_bank_req_dirty;
    assign adp_dir_wdata    = burst_en ? '0            : d_bank_req_wdata;
    assign adp_dir_wstrb    = burst_en ? '1            : d_bank_req_wstrb;
    assign dir_rsp_valid_w  = burst_en ? 1'b0          : adp_rsp_valid;

    // adapter REM -> l2_ctrl (or stalled)
    assign l2_rem_valid = stall ? 1'b0 : adp_rem_valid;
    assign l2_rem_addr  = stall ? '0   : adp_rem_addr;
    assign l2_rem_we    = stall ? 1'b0 : adp_rem_we;
    assign l2_rem_dirty = stall ? 1'b0 : adp_rem_dirty;
    assign l2_rem_wdata = stall ? '0   : adp_rem_wdata;
    assign adp_rem_ready = stall ? 1'b0 : l2_rem_ready;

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
        .bank_rsp_valid     (dir_rsp_valid_w),
        .bank_rsp_rdata     (adp_rsp_rdata),
        .bank_rsp_rstrb     ('1),
        .bank_rsp_rlast     (dir_rsp_valid_w),
        .noc_req_valid      (noc_valid),
        .noc_req_flit       (noc_flit),
        .noc_rsp_valid      (noc_rsp_valid),
        .noc_rsp_flit       (noc_rsp_flit),
        .dir_state_o        (dir_state_o),
        .owner_o            (dir_owner_o),
        .sharers_o          (dir_sharers_o),
        .dline_o            (dir_dline_o),
        .pending_op_o       (),
        .req_tile_o         (),
        .rxq_empty_o        (dir_rxq_empty_o),
        .rx_msg_o           (),
        .rx_src_o           (),
        .rx_oflow_o         (),
        .tx_oflow_o         (),
        .dtr_busy           (),
        .valid_o            (dir_valid_o)
    );

    l2_mem_adapter u_adp (
        .clk             (clk),
        .rst_n           (rst_n),
        .dir_req_valid   (adp_dir_valid),
        .dir_req_is_write(adp_dir_is_write),
        .dir_req_dirty   (adp_dir_dirty),
        .dir_req_addr    (adp_dir_addr),
        .dir_req_wdata   (adp_dir_wdata),
        .dir_req_wstrb   (adp_dir_wstrb),
        .dir_rsp_valid   (adp_rsp_valid),
        .dir_rsp_rdata   (adp_rsp_rdata),
        .dir_rsp_rstrb   (),
        .dir_rsp_rlast   (),
        .rem_req_valid   (adp_rem_valid),
        .rem_req_addr    (adp_rem_addr),
        .rem_req_we      (adp_rem_we),
        .rem_req_dirty   (adp_rem_dirty),
        .rem_req_wdata   (adp_rem_wdata),
        .rem_req_ready   (adp_rem_ready),
        .rem_resp_valid  (l2_rem_resp_valid),
        .rem_resp_hit    (l2_rem_resp_hit),
        .rem_resp_data   (l2_rem_resp_data),
        .rem_resp_dirty  (l2_rem_resp_dirty),
        .tap_req_valid   (adp_tap_valid),
        .tap_req_addr    (adp_tap_addr),
        .tap_req_we      (adp_tap_we),
        .tap_req_dirty   (adp_tap_dirty),
        .tap_req_wdata   (adp_tap_wdata),
        .tap_req_ready   (tap_req_ready),
        .victim_valid    (l2_victim_valid),
        .victim_dirty    (l2_victim_dirty),
        .victim_tag      (l2_victim_tag),
        .victim_data     (l2_victim_data),
        .mem_rd          (mem_rd),
        .mem_wr          (mem_wr),
        .mem_addr        (mem_addr),
        .mem_wdata       (mem_wdata),
        .mem_rdata       (mem_rdata),
        .mem_ready       (1'b1),
        .ovf             (ovf)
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
        .rem_req_valid   (l2_rem_valid),
        .rem_req_addr    (l2_rem_addr),
        .rem_req_we      (l2_rem_we),
        .rem_req_dirty   (l2_rem_dirty),
        .rem_req_wdata   (l2_rem_wdata),
        .rem_req_ready   (l2_rem_ready),
        .rem_resp_valid  (l2_rem_resp_valid),
        .rem_resp_hit    (l2_rem_resp_hit),
        .rem_resp_data   (l2_rem_resp_data),
        .rem_resp_dirty  (l2_rem_resp_dirty),
        .tap_req_valid   (adp_tap_valid),
        .tap_req_addr    (adp_tap_addr),
        .tap_req_we      (adp_tap_we),
        .tap_req_dirty   (adp_tap_dirty),
        .tap_req_wdata   (adp_tap_wdata),
        .tap_req_ready   (tap_req_ready),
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

    mem_tap u_tap (
        .clk       (clk),
        .rst_n     (rst_n),
        .mem_rd    (mem_rd),
        .mem_wr    (mem_wr),
        .mem_addr  (mem_addr),
        .mem_wdata (mem_wdata),
        .mem_rdata (mem_rdata),
        .mem_ready ()
    );

    wire _unused = &{1'b0, d_bank_req_source, l2_l1_req_ready, l2_l1_resp_valid,
                     l2_l1_resp_hit, l2_l1_resp_data, l2_dtr_busy, l2_dtr_op,
                     l2_dtr_addr, 1'b0};
endmodule
