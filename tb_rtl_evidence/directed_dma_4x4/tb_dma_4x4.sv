`timescale 1ns/1ps
// tb_dma_4x4.sv — the DMA device tile's engine core (step 6.2, WP §3.11).
//
// Three dma_tile instances and two l2_bank instances:
//
//   u_dma       DMA_EN=1, TILE_COUNT_P=16 - the working 4x4 engine
//   u_dma_off   DMA_EN=0 (the default)    - the gated-off control: the data
//                                            path must stay dead while the
//                                            registers still answer reads
//   u_dma_bad   DMA_EN=1, TILE_COUNT_P=4  - the 2x2 misuse: A_B4_NO_DMA_2X2
//                                            must fire and the data path must
//                                            be unreachable
//   u_src_bank  the source line (the test writes it, the DMA reads it)
//   u_dst_bank  the destination line (the DMA writes it, the test reads it)
//
// The direct test access (dbg_*) has priority over the DMA's request on the
// selected bank, but only while the DMA is idle: the bank has one request in
// flight and a registered response, so a mixed access would be ambiguous.
`ifndef TB_DMA_4X4_SV
`define TB_DMA_4X4_SV

module tb_dma_4x4 import tile_pkg::*; (
    input  logic        clk,
    input  logic        rst_n,
    // the working DMA tile's register interface
    input  logic        reg_valid,
    output logic        reg_ready,
    input  logic [15:0] reg_addr,
    input  logic [31:0] reg_wdata,
    input  logic        reg_we,
    output logic [31:0] reg_rdata,
    // the gated-off tile's register interface (it must still answer reads)
    input  logic        off_reg_valid,
    output logic        off_reg_ready,
    input  logic [15:0] off_reg_addr,
    input  logic [31:0] off_reg_wdata,
    input  logic        off_reg_we,
    output logic [31:0] off_reg_rdata,
    // the misuse instance's register interface (the test starts it: the data
    // path must stay unreachable even when the registers are driven)
    input  logic        bad_reg_valid,
    output logic        bad_reg_ready,
    input  logic [15:0] bad_reg_addr,
    input  logic [31:0] bad_reg_wdata,
    input  logic        bad_reg_we,
    output logic [31:0] bad_reg_rdata,
    // direct access to the two banks
    input  logic        dbg_valid,
    output logic        dbg_ready,
    input  logic        dbg_bank_sel,       // 0 = source bank, 1 = destination bank
    input  logic        dbg_we,
    input  logic [ADDR_W-1:0]       dbg_addr,
    input  logic [LINE_BITS-1:0]    dbg_wdata,
    output logic        dbg_rvalid,
    output logic [LINE_BITS-1:0]    dbg_rdata,
    // observability
    output logic [1:0][7:0]  dma_status_o,
    output logic [1:0][15:0] dma_count_o,
    output logic        dma_gate_fired,
    output logic        dma_rd_valid,
    output logic        dma_wr_valid,
    output logic        off_gate_fired,
    output logic        off_rd_valid,
    output logic        off_wr_valid,
    output logic        bad_gate_fired,
    output logic        bad_rd_valid,
    output logic        bad_wr_valid
);

    // ── the DMA data path ────────────────────────────────────────────────────
    logic                     rd_valid, wr_valid;
    logic [ADDR_W-1:0]        rd_addr, wr_addr;
    logic [LINE_BITS-1:0]     wr_data;
    logic [LINE_BITS/8-1:0]   wr_strb;

    // ── the two bank ports ───────────────────────────────────────────────────
    logic                     src_req_valid, src_req_ready, src_req_we, src_req_dirty;
    logic [ADDR_W-1:0]        src_req_addr;
    logic [LINE_BITS-1:0]     src_req_wdata;
    logic                     src_resp_hit, src_resp_dirty;
    logic [LINE_BITS-1:0]     src_resp_rdata;
    logic [L2_ADDR_TAG_W-1:0] src_resp_tag;

    logic                     dst_req_valid, dst_req_ready, dst_req_we, dst_req_dirty;
    logic [ADDR_W-1:0]        dst_req_addr;
    logic [LINE_BITS-1:0]     dst_req_wdata;
    logic                     dst_resp_hit, dst_resp_dirty;
    logic [LINE_BITS-1:0]     dst_resp_rdata;
    logic [L2_ADDR_TAG_W-1:0] dst_resp_tag;

    logic src_accept, dst_accept, dbg_accept;
    logic src_rsp_pending, dst_rsp_pending;
    logic dbg_go, dma_idle;

    // the unused write data of the two gated tiles
    logic [LINE_BITS-1:0]   off_wdata, bad_wdata;
    logic [LINE_BITS/8-1:0] off_wstrb, bad_wstrb;

    // the direct access is allowed only while no channel is busy
    assign dma_idle = !(dma_status_o[0][0] || dma_status_o[1][0]);
    assign dbg_go   = dbg_valid && dma_idle;

    assign dma_rd_valid = rd_valid;
    assign dma_wr_valid = wr_valid;

    // ── the working DMA tile (4x4: 16 tiles) ─────────────────────────────────
    // The Phase F1 coherence ports (tile_id + the NoC) are tied off here: this
    // bench exercises the step-6.2 engine core over the direct request/ack
    // data path (COHERENCE_EN = 0, the default).
    dma_tile u_dma (
        .clk(clk), .rst_n(rst_n), .tile_id(4'd15),
        .reg_valid(reg_valid), .reg_ready(reg_ready),
        .reg_addr(reg_addr), .reg_wdata(reg_wdata), .reg_we(reg_we),
        .reg_rdata(reg_rdata),
        .rd_valid(rd_valid), .rd_ready(src_req_ready), .rd_addr(rd_addr),
        .rd_rvalid(src_rsp_pending), .rd_rdata(src_resp_rdata),
        .wr_valid(wr_valid), .wr_ready(dst_req_ready), .wr_addr(wr_addr),
        .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(dst_rsp_pending),
        .noc_req_valid(), .noc_req_flit(),
        .noc_rsp_valid(1'b0), .noc_rsp_flit('0),
        .status_o(dma_status_o), .count_o(dma_count_o),
        .gate_fired(dma_gate_fired)
    );

    // ── the gated-off tile (DMA_EN = 0): the registers still answer ──────────
    dma_tile u_dma_off (
        .clk(clk), .rst_n(rst_n), .tile_id(4'd0),
        .reg_valid(off_reg_valid), .reg_ready(off_reg_ready),
        .reg_addr(off_reg_addr), .reg_wdata(off_reg_wdata), .reg_we(off_reg_we),
        .reg_rdata(off_reg_rdata),
        .rd_valid(off_rd_valid), .rd_ready(1'b1), .rd_addr(),
        .rd_rvalid(1'b0), .rd_rdata('0),
        .wr_valid(off_wr_valid), .wr_ready(1'b1), .wr_addr(),
        .wr_data(off_wdata), .wr_strb(off_wstrb), .wr_ack(1'b0),
        .noc_req_valid(), .noc_req_flit(),
        .noc_rsp_valid(1'b0), .noc_rsp_flit('0),
        .status_o(), .count_o(),
        .gate_fired(off_gate_fired)
    );

    // ── the 2x2 misuse (DMA_EN = 1, TILE_COUNT_P = 4): the gate must fire ────
    dma_tile u_dma_bad (
        .clk(clk), .rst_n(rst_n), .tile_id(4'd0),
        .reg_valid(bad_reg_valid), .reg_ready(bad_reg_ready),
        .reg_addr(bad_reg_addr), .reg_wdata(bad_reg_wdata), .reg_we(bad_reg_we),
        .reg_rdata(bad_reg_rdata),
        .rd_valid(bad_rd_valid), .rd_ready(1'b1), .rd_addr(),
        .rd_rvalid(1'b0), .rd_rdata('0),
        .wr_valid(bad_wr_valid), .wr_ready(1'b1), .wr_addr(),
        .wr_data(bad_wdata), .wr_strb(bad_wstrb), .wr_ack(1'b0),
        .noc_req_valid(), .noc_req_flit(),
        .noc_rsp_valid(1'b0), .noc_rsp_flit('0),
        .status_o(), .count_o(),
        .gate_fired(bad_gate_fired)
    );

    // The two parameterised instances. Icarus 13 cannot parse a parameter
    // override list for a module whose header carries an import declaration
    // AND more than one parameter (dma_tile has two), so the parameters are
    // set with defparam, which iverilog accepts.
    defparam u_dma.DMA_EN = 1'b1;
    defparam u_dma.TILE_COUNT_P = 16;
    defparam u_dma_bad.DMA_EN = 1'b1;
    defparam u_dma_bad.TILE_COUNT_P = 4;

    // ── the source bank: the DMA reads it, the test writes it ───────────────
    assign src_req_valid = (dbg_go && !dbg_bank_sel) ? 1'b1 : rd_valid;
    assign src_req_addr  = (dbg_go && !dbg_bank_sel) ? dbg_addr : rd_addr;
    assign src_req_we    = (dbg_go && !dbg_bank_sel) ? dbg_we : 1'b0;
    assign src_req_dirty = (dbg_go && !dbg_bank_sel) ? dbg_we : 1'b0;
    assign src_req_wdata = (dbg_go && !dbg_bank_sel) ? dbg_wdata : '0;

    l2_bank u_src_bank (
        .clk(clk), .rst_n(rst_n),
        .req_valid(src_req_valid), .req_ready(src_req_ready),
        .req_addr(src_req_addr), .req_we(src_req_we),
        .req_dirty(src_req_dirty), .req_wdata(src_req_wdata),
        .resp_hit(src_resp_hit), .resp_rdata(src_resp_rdata),
        .resp_dirty(src_resp_dirty), .resp_tag(src_resp_tag),
        .victim_data(), .victim_dirty(), .victim_tag(), .victim_valid()
    );

    // ── the destination bank: the DMA writes it, the test reads it ───────────
    assign dst_req_valid = (dbg_go && dbg_bank_sel) ? 1'b1 : wr_valid;
    assign dst_req_addr  = (dbg_go && dbg_bank_sel) ? dbg_addr : wr_addr;
    assign dst_req_we    = (dbg_go && dbg_bank_sel) ? dbg_we : 1'b1;
    assign dst_req_dirty = 1'b1;                       // a copied line is dirty
    assign dst_req_wdata = (dbg_go && dbg_bank_sel) ? dbg_wdata : wr_data;

    l2_bank u_dst_bank (
        .clk(clk), .rst_n(rst_n),
        .req_valid(dst_req_valid), .req_ready(dst_req_ready),
        .req_addr(dst_req_addr), .req_we(dst_req_we),
        .req_dirty(dst_req_dirty), .req_wdata(dst_req_wdata),
        .resp_hit(dst_resp_hit), .resp_rdata(dst_resp_rdata),
        .resp_dirty(dst_resp_dirty), .resp_tag(dst_resp_tag),
        .victim_data(), .victim_dirty(), .victim_tag(), .victim_valid()
    );

    // ── the bank's registered response: one cycle after the accept ───────────
    assign src_accept = src_req_valid && src_req_ready;
    assign dst_accept = dst_req_valid && dst_req_ready;
    assign dbg_ready  = dbg_go ? (dbg_bank_sel ? dst_req_ready : src_req_ready) : 1'b0;
    assign dbg_accept = dbg_go && dbg_ready;
    assign dbg_rdata  = dbg_bank_sel ? dst_resp_rdata : src_resp_rdata;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            src_rsp_pending <= 1'b0;
            dst_rsp_pending <= 1'b0;
            dbg_rvalid      <= 1'b0;
        end else begin
            src_rsp_pending <= src_accept;
            dst_rsp_pending <= dst_accept;
            dbg_rvalid      <= dbg_accept;
        end
    end

endmodule
`endif
