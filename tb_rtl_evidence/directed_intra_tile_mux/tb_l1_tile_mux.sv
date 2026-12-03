`timescale 1ns/1ps
// tb_l1_tile_mux.sv — L1 + intra_tile_mux + dir_ctrl, with a 1-cycle bank stub.
module tb_l1_tile_mux import tile_pkg::*; (
    input  logic                  clk,
    input  logic                  rst_n,
    input  logic                  core_req_valid,
    input  logic                  core_req_is_write,
    input  logic [ADDR_W-1:0]     core_req_addr,
    input  logic [LINE_BITS-1:0]  core_req_wdata,
    output logic                  core_rsp_valid,
    output logic [LINE_BITS-1:0]  core_rsp_rdata,
    output l1_state_t             l1_state,
    output dir_state_t            dir_state_o,
    output logic                  dir_valid_o,
    output logic                  dir_noc_req_valid,
    output logic                  nic_req_valid,
    output logic [FLIT_W-1:0]     nic_req_flit,
    // the directory's per-VC mailbox occupancy (dir_ctrl.rx_vc_occ_o)
    output logic [3:0][7:0]       dir_rx_vc_occ,
    // white-box probe: the mux's VC_REQ credit counter (the messages it has
    // handed to the directory and not yet seen consumed)
    output logic [2:0]            mux_dir_credit_req,
    // the mux's sticky flags (F5/Q30: a mux test must end with ovf_* == 0)
    output logic [3:0]            ovf_l1,
    output logic [3:0]            ovf_dir,
    output logic [3:0]            ovf_nic,
    output logic [3:0]            len_mismatch,
    output logic                  rx_oflow,
    // NIC injection (a remote tile's traffic into the tile)
    input  logic                  nic_rsp_valid,
    input  logic [FLIT_W-1:0]     nic_rsp_flit
);
    logic [FLIT_W-1:0] l1_req_flit, dir_req_flit, dir_rsp_flit, l1_rsp_flit;
    logic l1_req_valid, dir_req_valid, dir_rsp_valid, l1_rsp_valid;
    logic l1_req_ready, dir_req_ready, dir_rsp_ready, l1_rsp_ready;
    logic [3:0] ovf_l1_q, ovf_dir_q, ovf_nic_q, len_mismatch_q;
    logic dir_rxq_empty, dir_rx_oflow;

    logic                  bank_req_valid;
    logic                  bank_req_is_write;
    logic                  bank_req_dirty;
    logic [ADDR_W-1:0]     bank_req_addr;
    logic [LINE_BITS-1:0]  bank_req_wdata;
    logic [LINE_BITS/8-1:0] bank_req_wstrb;
    bank_src_e             bank_req_source;
    logic                  bank_rsp_valid;
    logic [LINE_BITS-1:0]  bank_rsp_rdata;

    assign l1_req_ready  = 1'b1;
    assign dir_req_ready = 1'b1;
    assign l1_rsp_ready  = 1'b1;

    l1_mesi_ctrl u_l1 (
        .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
        .core_req_valid(core_req_valid), .core_req_is_write(core_req_is_write),
        .core_req_addr(core_req_addr), .core_req_wdata(core_req_wdata),
        .core_evict_valid(1'b0),
        .core_rsp_valid(core_rsp_valid), .core_rsp_rdata(core_rsp_rdata),
        .bank_req_valid(), .bank_req_is_write(), .bank_req_addr(),
        .bank_req_wdata(), .bank_req_wstrb(), .bank_req_source(),
        .bank_rsp_valid(1'b0), .bank_rsp_rdata('0), .bank_rsp_rstrb('0),
        .bank_rsp_rlast(1'b0),
        .noc_req_valid(l1_req_valid), .noc_req_flit(l1_req_flit),
        .noc_rsp_valid(l1_rsp_valid), .noc_rsp_flit(l1_rsp_flit),
        .mesi_state(l1_state), .line_addr(), .line_data(),
        .vic_valid_o(), .vic_state_o(), .vic_addr_o(),
        .rx_oflow_o(), .tx_oflow_o(), .dispatch_o(), .rx_msg_o(), .abort_o()
    );

    intra_tile_mux #(.TILE_ID(2'd0)) u_mux (
        .clk(clk), .rst_n(rst_n),
        .l1_req_valid(l1_req_valid), .l1_req_flit(l1_req_flit),
        .l1_req_ready(), .l1_rsp_valid(l1_rsp_valid), .l1_rsp_flit(l1_rsp_flit),
        .l1_rsp_ready(l1_rsp_ready),
        .dir_req_valid(dir_req_valid), .dir_req_flit(dir_req_flit),
        .dir_req_ready(dir_req_ready),
        .dir_rsp_valid(dir_rsp_valid), .dir_rsp_flit(dir_rsp_flit),
        .dir_rsp_ready(dir_rsp_ready),
        .dir_rx_vc_occ(dir_rx_vc_occ), .dir_rx_oflow(dir_rx_oflow),
        .nic_req_valid(nic_req_valid), .nic_req_flit(nic_req_flit),
        .nic_req_ready(1'b1), .nic_rsp_valid(nic_rsp_valid),
        .nic_rsp_flit(nic_rsp_flit), .nic_rsp_ready(),
        .ovf_l1(ovf_l1_q), .ovf_dir(ovf_dir_q), .ovf_nic(ovf_nic_q),
        .len_mismatch(len_mismatch_q), .rx_oflow(rx_oflow)
    );

    dir_ctrl u_dir (
        .clk(clk), .rst_n(rst_n), .tile_id(2'd0),
        .bank_req_valid(bank_req_valid), .bank_req_is_write(bank_req_is_write),
        .bank_req_dirty(bank_req_dirty), .bank_req_addr(bank_req_addr),
        .bank_req_wdata(bank_req_wdata), .bank_req_wstrb(bank_req_wstrb),
        .bank_req_source(bank_req_source),
        .bank_rsp_valid(bank_rsp_valid), .bank_rsp_rdata(bank_rsp_rdata),
        .bank_rsp_rstrb('1), .bank_rsp_rlast(bank_rsp_valid),
        .noc_req_valid(dir_req_valid), .noc_req_flit(dir_req_flit),
        .noc_rsp_valid(dir_rsp_valid), .noc_rsp_flit(dir_rsp_flit),
        .dir_state_o(dir_state_o), .owner_o(), .sharers_o(), .dline_o(),
        .pending_op_o(), .req_tile_o(), .rxq_empty_o(dir_rxq_empty),
        .rx_msg_o(), .rx_src_o(),
        .rx_vc_occ_o(dir_rx_vc_occ),
        .rx_oflow_o(dir_rx_oflow), .tx_oflow_o(), .dtr_busy(), .valid_o(dir_valid_o)
    );

    assign dir_noc_req_valid = dir_req_valid;

    assign mux_dir_credit_req = u_mux.dir_msg_out[0];

    assign ovf_l1       = ovf_l1_q;
    assign ovf_dir      = ovf_dir_q;
    assign ovf_nic      = ovf_nic_q;
    assign len_mismatch = len_mismatch_q;

    // One-cycle bank response: a cold read returns a non-zero pattern. The
    // pattern matters: the DATA body flits carry raw line data, so their
    // DEST field bits are garbage. A mux that routes per flit instead of
    // per packet sends those body flits to the wrong sink.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bank_rsp_valid <= 1'b0;
            bank_rsp_rdata <= '0;
        end else begin
            bank_rsp_valid <= bank_req_valid;
            bank_rsp_rdata <= {LINE_BITS{1'b1}};
        end
    end

    wire _unused = &{1'b0, bank_req_is_write, bank_req_dirty, bank_req_addr,
                     bank_req_wdata, bank_req_wstrb, bank_req_source,
                     core_req_wdata, dir_rsp_ready, dir_rxq_empty, 1'b0};
endmodule
