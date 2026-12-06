`timescale 1ns/1ps
// tb_dma_write.sv — the Phase F1 bench: the DMA_WRITE coherence path
// (WP §3.11, WORK_BREAKDOWN_16 §16.11).
//
// THE BUILD: 4x4 (N = 4, the build-local tile_pkg copy - the DMA tile is the
// 16th tile of the 4x4 mesh, ruling B4). The tiles:
//   T15  the DMA tile (dma_tile, COHERENCE_EN = 1)
//   T1   a CPU tile (l1_mesi_ctrl)
//   T2   a second CPU tile (l1_mesi_ctrl)
//   T0   the home directory (dir_ctrl, DMA_EN = 1) of the tested lines
// The tested lines are homed at T0 (addr[14:11] = 0).
//
// THE TESTS:
//   T1 - a DMA write to a CLEAN line: the DMA's read is a GETS issued by the
//        L1-lite, the write is a DMA_WRITE with the line inline, the
//        directory acks with DMA_ACK and the bank holds the copied line.
//        The L1-lite is then asked to forward that line (FWD_GETS) - it must
//        answer with a DATAFWD carrying the right data.
//   T2 - a DMA write to a line held SHARED by two remote L1s: the directory
//        invalidates both (INV -> INVACK) and then commits the DMA's data.
//   T3 - a DMA write to a line held MODIFIED by a remote L1: the directory
//        forwards (FWD_GETM), the owner's write-back reaches the bank FIRST
//        and the DMA's data is the final value in the bank (WP §3.11
//        "Ordering").
//   T4 - two DMA writes to the same line in sequence: no lost update.
//
// The clock is generated here; cocotb drives rst_n and the test interface.
`ifndef TB_DMA_WRITE_SV
`define TB_DMA_WRITE_SV

module tb_dma_write;

    import tile_pkg::*;

    // ── clock ────────────────────────────────────────────────────────────────
    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic rst_n;

    // ── the test interface (driven by cocotb) ───────────────────────────────
    logic        test_valid;
    logic        test_ready;
    logic [2:0]  test_id;
    logic [31:0] test_result;
    logic        test_done;

    // ── the tile ids ────────────────────────────────────────────────────────
    localparam logic [TILE_ID_W-1:0] DMA_TID = 4'd15;   // the DMA tile
    localparam logic [TILE_ID_W-1:0] L1A_TID = 4'd1;    // the first CPU tile
    localparam logic [TILE_ID_W-1:0] L1B_TID = 4'd2;    // the second CPU tile
    localparam logic [TILE_ID_W-1:0] DIR_TID = 4'd0;    // the home directory

    // ── the tested lines (all homed at T0: addr[14:11] = 0) ─────────────────
    localparam logic [ADDR_W-1:0] LINE_A = 32'h0000_0400;  // the DMA's source
    localparam logic [ADDR_W-1:0] LINE_B = 32'h0000_0600;  // the DMA's target
    localparam logic [ADDR_W-1:0] LINE_C = 32'h0000_0200;  // the second source
    localparam logic [ADDR_W-1:0] LINE_D = 32'h0000_0000;  // the third source

    localparam logic [LINE_BITS-1:0] PAT_A = {8{64'hA5A5_5A5A_1122_3344}};
    localparam logic [LINE_BITS-1:0] PAT_B = {8{64'hB6B6_6B6B_5566_7788}};
    localparam logic [LINE_BITS-1:0] PAT_C = {8{64'hC7C7_C7C7_99AA_BBCC}};
    localparam logic [LINE_BITS-1:0] PAT_D = {8{64'hE9E9_E9E9_3344_5566}};
    localparam logic [LINE_BITS-1:0] PAT_M = {8{64'hD8D8_D8D8_DDEE_FF00}};

    // ── the DMA tile ────────────────────────────────────────────────────────
    logic        dma_reg_valid, dma_reg_ready;
    logic [15:0] dma_reg_addr;
    logic [31:0] dma_reg_wdata;
    logic        dma_reg_we;
    logic [31:0] dma_reg_rdata;
    logic [1:0][7:0]  dma_status_o;
    logic [1:0][15:0] dma_count_o;
    logic        dma_gate_fired;
    logic        dma_noc_req_valid;
    logic [FLIT_W-1:0] dma_noc_req_flit;
    logic        dma_noc_rsp_valid;
    logic [FLIT_W-1:0] dma_noc_rsp_flit;

    dma_tile u_dma (
        .clk(clk), .rst_n(rst_n), .tile_id(DMA_TID),
        .reg_valid(dma_reg_valid), .reg_ready(dma_reg_ready),
        .reg_addr(dma_reg_addr), .reg_wdata(dma_reg_wdata), .reg_we(dma_reg_we),
        .reg_rdata(dma_reg_rdata),
        .rd_valid(), .rd_ready(1'b0), .rd_addr(),
        .rd_rvalid(1'b0), .rd_rdata('0),
        .wr_valid(), .wr_ready(1'b0), .wr_addr(), .wr_data(), .wr_strb(),
        .wr_ack(1'b0),
        .noc_req_valid(dma_noc_req_valid), .noc_req_flit(dma_noc_req_flit),
        .noc_rsp_valid(dma_noc_rsp_valid), .noc_rsp_flit(dma_noc_rsp_flit),
        .status_o(dma_status_o), .count_o(dma_count_o),
        .gate_fired(dma_gate_fired)
    );
    // iverilog 13 cannot parse a parameter override list for a module whose
    // header carries an import declaration AND more than one parameter.
    defparam u_dma.DMA_EN       = 1'b1;
    defparam u_dma.TILE_COUNT_P = 16;
    defparam u_dma.COHERENCE_EN = 1'b1;

    // ── the two CPU L1s ─────────────────────────────────────────────────────
    logic        l1a_v, l1a_w, l1a_e;
    logic [ADDR_W-1:0] l1a_addr;
    logic [LINE_BITS-1:0] l1a_wdata;
    logic        l1a_rv;
    logic [LINE_BITS-1:0] l1a_rd;
    logic        l1a_req_valid;
    logic [FLIT_W-1:0] l1a_req_flit;
    logic        l1a_rsp_valid;
    logic [FLIT_W-1:0] l1a_rsp_flit;
    l1_state_t   l1a_state;

    logic        l1b_v, l1b_w, l1b_e;
    logic [ADDR_W-1:0] l1b_addr;
    logic [LINE_BITS-1:0] l1b_wdata;
    logic        l1b_rv;
    logic [LINE_BITS-1:0] l1b_rd;
    logic        l1b_req_valid;
    logic [FLIT_W-1:0] l1b_req_flit;
    logic        l1b_rsp_valid;
    logic [FLIT_W-1:0] l1b_rsp_flit;
    l1_state_t   l1b_state;

    l1_mesi_ctrl l1_0 (
        .clk(clk), .rst_n(rst_n), .tile_id(L1A_TID),
        .core_req_valid(l1a_v), .core_req_is_write(l1a_w),
        .core_req_addr(l1a_addr), .core_req_wdata(l1a_wdata),
        .core_evict_valid(l1a_e),
        .core_rsp_valid(l1a_rv), .core_rsp_rdata(l1a_rd),
        .bank_req_valid(), .bank_req_is_write(), .bank_req_addr(),
        .bank_req_wdata(), .bank_req_wstrb(), .bank_req_source(),
        .bank_rsp_valid(1'b0), .bank_rsp_rdata('0), .bank_rsp_rstrb('0),
        .bank_rsp_rlast(1'b0),
        .noc_req_valid(l1a_req_valid), .noc_req_flit(l1a_req_flit),
        .noc_rsp_valid(l1a_rsp_valid), .noc_rsp_flit(l1a_rsp_flit),
        .mesi_state(l1a_state), .line_addr(), .line_data(),
        .vic_valid_o(), .vic_state_o(), .vic_addr_o(),
        .rx_oflow_o(), .tx_oflow_o(), .dispatch_o(), .rx_msg_o(), .abort_o()
    );

    l1_mesi_ctrl l1_1 (
        .clk(clk), .rst_n(rst_n), .tile_id(L1B_TID),
        .core_req_valid(l1b_v), .core_req_is_write(l1b_w),
        .core_req_addr(l1b_addr), .core_req_wdata(l1b_wdata),
        .core_evict_valid(l1b_e),
        .core_rsp_valid(l1b_rv), .core_rsp_rdata(l1b_rd),
        .bank_req_valid(), .bank_req_is_write(), .bank_req_addr(),
        .bank_req_wdata(), .bank_req_wstrb(), .bank_req_source(),
        .bank_rsp_valid(1'b0), .bank_rsp_rdata('0), .bank_rsp_rstrb('0),
        .bank_rsp_rlast(1'b0),
        .noc_req_valid(l1b_req_valid), .noc_req_flit(l1b_req_flit),
        .noc_rsp_valid(l1b_rsp_valid), .noc_rsp_flit(l1b_rsp_flit),
        .mesi_state(l1b_state), .line_addr(), .line_data(),
        .vic_valid_o(), .vic_state_o(), .vic_addr_o(),
        .rx_oflow_o(), .tx_oflow_o(), .dispatch_o(), .rx_msg_o(), .abort_o()
    );

    // ── the L2 bank model: 32 lines, one cycle read latency ─────────────────
    logic [LINE_BITS-1:0] mem [32];
    logic        bank_req_valid, bank_req_is_write;
    logic [ADDR_W-1:0] bank_req_addr;
    logic [LINE_BITS-1:0] bank_req_wdata;
    logic        bank_rsp_valid;
    logic [LINE_BITS-1:0] bank_rsp_rdata;
    logic        bank_pending;
    logic [ADDR_W-1:0] bank_pending_addr;
    logic        bank_pending_is_write;

    integer mi;
    always @(posedge clk) begin
        if (!rst_n) for (mi = 0; mi < 32; mi = mi + 1) mem[mi] <= '0;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bank_rsp_valid <= 1'b0;
            bank_pending   <= 1'b0;
        end else begin
            bank_rsp_valid <= 1'b0;
            if (bank_req_valid && !bank_pending) begin
                bank_pending           <= 1'b1;
                bank_pending_addr      <= bank_req_addr;
                bank_pending_is_write  <= bank_req_is_write;
            end else if (bank_pending) begin
                if (!bank_pending_is_write) begin
                    bank_rsp_valid <= 1'b1;
                    bank_rsp_rdata <= mem[bank_pending_addr[10:6]];
                end
                bank_pending <= 1'b0;
            end
            if (bank_req_valid && bank_req_is_write)
                mem[bank_req_addr[10:6]] <= bank_req_wdata;
        end
    end

    // ── the directory ───────────────────────────────────────────────────────
    logic        dir_rsp_valid;
    logic [FLIT_W-1:0] dir_rsp_flit;
    logic        dir_req_valid;              // the merge -> the directory
    logic [FLIT_W-1:0] dir_req_flit;
    dir_state_t  dir_state;
    logic [TILE_ID_W-1:0] dir_owner, dir_req_tile;
    logic [TILE_COUNT-1:0] dir_sharers;
    logic [ADDR_W-1:0] dir_dline;
    pending_op_t dir_pending_op;
    logic        dir_rxq_empty;
    msg_type_t   dir_rx_msg;
    logic        dir_oflow;

    dir_ctrl u_dir (
        .clk(clk), .rst_n(rst_n), .tile_id(DIR_TID),
        .bank_req_valid(bank_req_valid), .bank_req_is_write(bank_req_is_write),
        .bank_req_dirty(), .bank_req_addr(bank_req_addr),
        .bank_req_wdata(bank_req_wdata), .bank_req_wstrb(), .bank_req_source(),
        .bank_rsp_valid(bank_rsp_valid), .bank_rsp_rdata(bank_rsp_rdata),
        .bank_rsp_rstrb('0), .bank_rsp_rlast(bank_rsp_valid),
        .noc_req_valid(dir_req_valid), .noc_req_flit(dir_req_flit),
        .noc_rsp_valid(dir_rsp_valid), .noc_rsp_flit(dir_rsp_flit),
        .dir_state_o(dir_state), .owner_o(dir_owner), .sharers_o(dir_sharers),
        .dline_o(dir_dline), .pending_op_o(dir_pending_op),
        .req_tile_o(dir_req_tile), .rxq_empty_o(dir_rxq_empty),
        .rx_msg_o(dir_rx_msg), .rx_src_o(), .rx_oflow_o(dir_oflow),
        .tx_oflow_o(), .dtr_busy(), .valid_o(),
        .dir_probe_idx('0), .dir_probe_word(), .dir_probe_tag()
    );
    defparam u_dir.DMA_EN = 1'b1;

    // ── the tile -> directory packet-atomic merge (3 sources) ───────────────
    // A multi-flit packet (the DMA_WRITE is 9 flits) must reach the directory
    // contiguously: the directory's RX reassembly counts body flits, so a
    // second source interleaving mid-packet would corrupt it. The merge
    // latches the source for the whole packet and tracks the remaining flit
    // count from the head flit's LEN field.
    localparam int MF_DEPTH = 64;
    logic [FLIT_W-1:0] mf0 [MF_DEPTH];
    logic [FLIT_W-1:0] mf1 [MF_DEPTH];
    logic [FLIT_W-1:0] mf2 [MF_DEPTH];
    logic [5:0] mf0_wr, mf0_rd;
    logic [5:0] mf1_wr, mf1_rd;
    logic [5:0] mf2_wr, mf2_rd;
    logic [6:0] mf0_cnt, mf1_cnt, mf2_cnt;
    logic mf_lock;
    logic [1:0] mf_sel;
    logic [6:0] mf_rem;
    logic drain0, drain1, drain2;

    always_comb begin
        drain0 = 1'b0;
        drain1 = 1'b0;
        drain2 = 1'b0;
        if (mf_lock) begin
            // inside a packet: only the locked source may drain, so the
            // packet reaches the directory contiguously
            case (mf_sel)
                2'd0: drain0 = (mf0_cnt != 0);
                2'd1: drain1 = (mf1_cnt != 0);
                default: drain2 = (mf2_cnt != 0);
            endcase
        end else begin
            // fixed priority 0 > 1 > 2
            if      (mf0_cnt != 0) drain0 = 1'b1;
            else if (mf1_cnt != 0) drain1 = 1'b1;
            else if (mf2_cnt != 0) drain2 = 1'b1;
        end
    end

    wire [FLIT_W-1:0] mf0_head = mf0[mf0_rd];
    wire [FLIT_W-1:0] mf1_head = mf1[mf1_rd];
    wire [FLIT_W-1:0] mf2_head = mf2[mf2_rd];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mf0_wr <= '0; mf0_rd <= '0; mf0_cnt <= '0;
            mf1_wr <= '0; mf1_rd <= '0; mf1_cnt <= '0;
            mf2_wr <= '0; mf2_rd <= '0; mf2_cnt <= '0;
            mf_lock <= 1'b0; mf_sel <= 2'd0; mf_rem <= 7'd0;
            dir_req_valid <= 1'b0; dir_req_flit <= '0;
        end else begin
            if (l1a_req_valid) begin
                mf0[mf0_wr] <= l1a_req_flit;
                mf0_wr <= mf0_wr + 1'b1;
            end
            if (l1b_req_valid) begin
                mf1[mf1_wr] <= l1b_req_flit;
                mf1_wr <= mf1_wr + 1'b1;
            end
            if (dma_noc_req_valid) begin
                mf2[mf2_wr] <= dma_noc_req_flit;
                mf2_wr <= mf2_wr + 1'b1;
            end

            if (drain0) begin
                dir_req_valid <= 1'b1;
                dir_req_flit  <= mf0_head;
                mf0_rd <= mf0_rd + 1'b1;
            end else if (drain1) begin
                dir_req_valid <= 1'b1;
                dir_req_flit  <= mf1_head;
                mf1_rd <= mf1_rd + 1'b1;
            end else if (drain2) begin
                dir_req_valid <= 1'b1;
                dir_req_flit  <= mf2_head;
                mf2_rd <= mf2_rd + 1'b1;
            end else begin
                dir_req_valid <= 1'b0;
                dir_req_flit  <= '0;
            end

            mf0_cnt <= mf0_cnt + (l1a_req_valid ? 7'd1 : 7'd0)
                             - (drain0 ? 7'd1 : 7'd0);
            mf1_cnt <= mf1_cnt + (l1b_req_valid ? 7'd1 : 7'd0)
                             - (drain1 ? 7'd1 : 7'd0);
            mf2_cnt <= mf2_cnt + (dma_noc_req_valid ? 7'd1 : 7'd0)
                             - (drain2 ? 7'd1 : 7'd0);

            // The packet lock. A drained flit is a HEAD only when no packet is
            // open: inside a packet every flit is body data and its bit 41
            // (HDR_HEAD) is arbitrary payload, so the head bit must NOT be
            // inspected there.
            if (mf_lock) begin
                // the last body flit of the packet closes it
                mf_rem  <= mf_rem - 7'd1;
                mf_lock <= (mf_rem != 7'd1);
            end else if (drain0) begin
                mf_sel  <= 2'd0;
                mf_rem  <= mf0_head[HDR_LEN_HI:HDR_LEN_LO] - 7'd1;
                mf_lock <= (mf0_head[HDR_LEN_HI:HDR_LEN_LO] != 7'd1);
            end else if (drain1) begin
                mf_sel  <= 2'd1;
                mf_rem  <= mf1_head[HDR_LEN_HI:HDR_LEN_LO] - 7'd1;
                mf_lock <= (mf1_head[HDR_LEN_HI:HDR_LEN_LO] != 7'd1);
            end else if (drain2) begin
                mf_sel  <= 2'd2;
                mf_rem  <= mf2_head[HDR_LEN_HI:HDR_LEN_LO] - 7'd1;
                mf_lock <= (mf2_head[HDR_LEN_HI:HDR_LEN_LO] != 7'd1);
            end
        end
    end

    // ── the directory -> tile demux (the dest is valid only on the head) ───
    logic dmux_active;
    logic [3:0] dmux_flt;
    logic [TILE_ID_W-1:0] dmux_dst;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dmux_active <= 1'b0; dmux_flt <= 4'd0; dmux_dst <= '0;
        end else if (dir_rsp_valid) begin
            if (!dmux_active) begin
                if (dir_rsp_flit[HDR_HEAD]) begin
                    dmux_dst <= dir_rsp_flit[HDR_DEST_LO +: TILE_ID_W];
                    dmux_flt <= 4'd0;
                    dmux_active <= (dir_rsp_flit[HDR_LEN_HI:HDR_LEN_LO] != 6'd1);
                end
            end else if (dmux_flt == 4'd7) begin
                dmux_active <= 1'b0; dmux_flt <= 4'd0;
            end else begin
                dmux_flt <= dmux_flt + 4'd1;
            end
        end
    end

    wire [TILE_ID_W-1:0] dmux_dst_cur =
        dmux_active ? dmux_dst : dir_rsp_flit[HDR_DEST_LO +: TILE_ID_W];

    assign l1a_rsp_valid = dir_rsp_valid && (dmux_dst_cur == L1A_TID);
    assign l1a_rsp_flit  = dir_rsp_flit;
    assign l1b_rsp_valid = dir_rsp_valid && (dmux_dst_cur == L1B_TID);
    assign l1b_rsp_flit  = dir_rsp_flit;
    assign dma_noc_rsp_valid = dir_rsp_valid && (dmux_dst_cur == DMA_TID);
    assign dma_noc_rsp_flit  = dir_rsp_flit;

    // ── the DMA register map (channel 0) ────────────────────────────────────
    localparam logic [15:0] DMA_CH0_SRC = 16'h0000;
    localparam logic [15:0] DMA_CH0_DST = 16'h0004;
    localparam logic [15:0] DMA_CH0_LEN = 16'h0008;
    localparam logic [15:0] DMA_CH0_CTRL = 16'h000C;
    localparam logic [15:0] DMA_CH0_STATUS = 16'h0010;
    localparam logic [15:0] DMA_CH0_COUNT = 16'h0014;

    // ── the test state machine ──────────────────────────────────────────────
    typedef enum logic [5:0] {
        IDLE,
        T1_SETUP, T1_DMA_CFG, T1_DMA_WAIT, T1_FWD_SETTLE, T1_FWD_REQ,
        T1_FWD_WAIT, T1_CHECK,
        T2_SETUP, T2_L1A_SETTLE, T2_L1A_REQ, T2_L1A_WAIT, T2_L1A_DONE,
        T2_L1B_SETTLE, T2_L1B_REQ, T2_L1B_WAIT, T2_L1B_DONE,
        T2_DMA_CFG, T2_DMA_WAIT, T2_CHECK,
        T3_SETUP, T3_L1A_SETTLE, T3_L1A_REQ, T3_L1A_WAIT, T3_L1A_DONE,
        T3_DMA_CFG, T3_DMA_WAIT, T3_CHECK,
        T4_SETUP, T5_SETUP, SEQ_CFG, SEQ_ARM, SEQ_WAIT, SEQ_CHECK,
        DONE
    } test_state_t;

    test_state_t state;
    test_state_t cfg_next;
    logic [2:0]  cfg_idx;
    logic [ADDR_W-1:0] cfg_src, cfg_dst;
    logic [31:0] global_timeout;
    logic [7:0]  settle;
    logic        test_pass;
    logic [15:0] dma_count_seen;

    // the sequential-write test (T4: two writes, T5: three writes): the
    // sources of the writes and their patterns. All the source lines are in
    // the SAME L1-lite set (addr[7] = 0), so the third write of T5 evicts a
    // victim from the 2-way L1-lite.
    localparam int SEQ_MAX = 3;
    logic [ADDR_W-1:0]  seq_src [SEQ_MAX];
    logic [LINE_BITS-1:0] seq_pat [SEQ_MAX];
    logic [2:0] seq_idx;      // the write in progress
    logic [2:0] seq_count;   // the number of writes this test performs

    task automatic dma_cfg_write(input logic [2:0] idx);
        dma_reg_valid <= 1'b1;
        dma_reg_we    <= 1'b1;
        case (idx)
            3'd0: begin dma_reg_addr <= DMA_CH0_SRC;  dma_reg_wdata <= cfg_src[31:0]; end
            3'd1: begin dma_reg_addr <= DMA_CH0_DST;  dma_reg_wdata <= cfg_dst[31:0]; end
            3'd2: begin dma_reg_addr <= DMA_CH0_LEN;  dma_reg_wdata <= 32'd64;   end
            default: begin dma_reg_addr <= DMA_CH0_CTRL; dma_reg_wdata <= 32'd1; end
        endcase
    endtask

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state         <= IDLE;
            global_timeout <= 0;
            settle        <= 0;
            test_pass     <= 1'b0;
            test_ready    <= 1'b1;
            test_done     <= 1'b0;
            test_result   <= 0;
            cfg_idx       <= 3'd0;
            cfg_next      <= DONE;
            cfg_src       <= '0;
            cfg_dst       <= '0;
            dma_reg_valid <= 1'b0;
            dma_reg_we    <= 1'b0;
            dma_reg_addr  <= '0;
            dma_reg_wdata <= '0;
            l1a_v <= 1'b0; l1a_w <= 1'b0; l1a_e <= 1'b0;
            l1a_addr <= '0; l1a_wdata <= '0;
            l1b_v <= 1'b0; l1b_w <= 1'b0; l1b_e <= 1'b0;
            l1b_addr <= '0; l1b_wdata <= '0;
            dma_count_seen <= 16'd0;
            seq_idx   <= 3'd0;
            seq_count <= 3'd0;
        end else begin
            dma_reg_valid <= 1'b0;
            dma_reg_we    <= 1'b0;
            l1a_v <= 1'b0; l1a_w <= 1'b0;
            l1b_v <= 1'b0; l1b_w <= 1'b0;

            if (test_valid && test_ready) begin
                test_ready    <= 1'b0;
                settle        <= 0;
                cfg_idx       <= 3'd0;
                dma_count_seen <= 16'd0;
                case (test_id)
                    3'd0: begin state <= T1_SETUP; global_timeout <= 20000; end
                    3'd1: begin state <= T2_SETUP; global_timeout <= 20000; end
                    3'd2: begin state <= T3_SETUP; global_timeout <= 20000; end
                    3'd3: begin state <= T4_SETUP; global_timeout <= 20000; end
                    3'd4: begin state <= T5_SETUP; global_timeout <= 20000; end
                    default: state <= DONE;
                endcase
            end

            if (global_timeout > 0) global_timeout <= global_timeout - 1;
            if (global_timeout == 0 && state != IDLE && state != DONE) begin
                test_result <= 32'hDEADBEEF;      // the timeout
                state <= DONE;
            end
            if (settle > 0) settle <= settle - 1;

            case (state)
                // ── T1: a DMA write to a clean line ─────────────────────────
                T1_SETUP: begin
                    mem[LINE_A[10:6]] <= PAT_A;
                    mem[LINE_B[10:6]] <= PAT_B;
                    cfg_src <= LINE_A;
                    cfg_dst <= LINE_B;
                    cfg_next <= T1_DMA_WAIT;
                    state <= T1_DMA_CFG;
                end
                T1_DMA_CFG: begin
                    dma_cfg_write(cfg_idx);
                    if (cfg_idx == 3'd3) begin
                        cfg_idx <= 3'd0;
                        state  <= cfg_next;
                    end else begin
                        cfg_idx <= cfg_idx + 1'b1;
                    end
                end
                T1_DMA_WAIT: begin
                    if (dma_status_o[0][1]) begin
                        // the DMA is done: now the L1-lite must forward the
                        // line it holds (FWD_GETS -> DATAFWD)
                        settle <= 8'd8;
                        state  <= T1_FWD_SETTLE;
                    end
                end
                T1_FWD_SETTLE: begin
                    if (settle == 0) begin
                        l1a_v    <= 1'b1;
                        l1a_w    <= 1'b0;
                        l1a_addr <= LINE_A;
                        state    <= T1_FWD_REQ;
                    end
                end
                T1_FWD_REQ: begin
                    if (l1a_rv) state <= T1_FWD_WAIT;
                end
                T1_FWD_WAIT: begin
                    // the L1 got the forwarded data
                    if (l1a_rd == PAT_A) begin
                        state <= T1_CHECK;
                    end
                end
                T1_CHECK: begin
                    if (mem[LINE_B[10:6]] == PAT_A &&
                        dma_count_o[0] == 16'd1) test_pass <= 1'b1;
                    state <= DONE;
                end

                // ── T2: a DMA write to a line held SHARED by two L1s ────────
                T2_SETUP: begin
                    mem[LINE_A[10:6]] <= PAT_A;
                    mem[LINE_B[10:6]] <= PAT_B;
                    cfg_src <= LINE_A;
                    cfg_dst <= LINE_B;
                    cfg_next <= T2_DMA_WAIT;
                    settle <= 8'd8;
                    state <= T2_L1A_SETTLE;
                end
                T2_L1A_SETTLE: begin
                    if (settle == 0) begin
                        l1a_v    <= 1'b1;
                        l1a_w    <= 1'b0;
                        l1a_addr <= LINE_B;
                        state    <= T2_L1A_REQ;
                    end
                end
                T2_L1A_REQ: begin
                    if (l1a_rv) begin
                        settle <= 8'd8;
                        state  <= T2_L1A_WAIT;
                    end
                end
                T2_L1A_WAIT: begin
                    if (settle == 0) begin
                        l1b_v    <= 1'b1;
                        l1b_w    <= 1'b0;
                        l1b_addr <= LINE_B;
                        state    <= T2_L1B_REQ;
                    end
                end
                T2_L1B_REQ: begin
                    if (l1b_rv) begin
                        settle <= 8'd8;
                        state  <= T2_L1B_WAIT;
                    end
                end
                T2_L1B_WAIT: begin
                    if (settle == 0) begin
                        // both L1s hold the line: the directory says DIR_S
                        if (dir_state == DIR_S &&
                            dir_sharers[TILE_ID_W'(L1A_TID)] &&
                            dir_sharers[TILE_ID_W'(L1B_TID)]) begin
                            state <= T2_DMA_CFG;
                        end
                    end
                end
                T2_DMA_CFG: begin
                    dma_cfg_write(cfg_idx);
                    if (cfg_idx == 3'd3) begin
                        cfg_idx <= 3'd0;
                        state  <= cfg_next;
                    end else begin
                        cfg_idx <= cfg_idx + 1'b1;
                    end
                end
                T2_DMA_WAIT: begin
                    if (dma_status_o[0][1]) state <= T2_CHECK;
                end
                T2_CHECK: begin
                    // the DMA's data is in the bank and both L1s were invalidated
                    if (mem[LINE_B[10:6]] == PAT_A &&
                        dma_count_o[0] == 16'd1 &&
                        l1a_state == L1_I && l1b_state == L1_I)
                        test_pass <= 1'b1;
                    state <= DONE;
                end

                // ── T3: a DMA write to a line held MODIFIED by an L1 ─────────
                T3_SETUP: begin
                    mem[LINE_A[10:6]] <= PAT_A;
                    mem[LINE_B[10:6]] <= PAT_B;
                    cfg_src <= LINE_A;
                    cfg_dst <= LINE_B;
                    cfg_next <= T3_DMA_WAIT;
                    settle <= 8'd8;
                    state <= T3_L1A_SETTLE;
                end
                T3_L1A_SETTLE: begin
                    if (settle == 0) begin
                        l1a_v     <= 1'b1;
                        l1a_w     <= 1'b1;          // a GETM: the L1 takes M
                        l1a_addr  <= LINE_B;
                        l1a_wdata <= PAT_M;
                        state     <= T3_L1A_REQ;
                    end
                end
                T3_L1A_REQ: begin
                    if (l1a_rv) begin
                        settle <= 8'd8;
                        state  <= T3_L1A_WAIT;
                    end
                end
                T3_L1A_WAIT: begin
                    if (settle == 0) begin
                        // the L1 owns the line in M
                        if (l1a_state == L1_M && dir_state == DIR_M) begin
                            state <= T3_DMA_CFG;
                        end
                    end
                end
                T3_DMA_CFG: begin
                    dma_cfg_write(cfg_idx);
                    if (cfg_idx == 3'd3) begin
                        cfg_idx <= 3'd0;
                        state  <= cfg_next;
                    end else begin
                        cfg_idx <= cfg_idx + 1'b1;
                    end
                end
                T3_DMA_WAIT: begin
                    if (dma_status_o[0][1]) state <= T3_CHECK;
                end
                T3_CHECK: begin
                    // the owner's write-back reached the bank FIRST, so the
                    // DMA's data is the final value (WP §3.11 "Ordering")
                    if (mem[LINE_B[10:6]] == PAT_A &&
                        dma_count_o[0] == 16'd1 &&
                        l1a_state == L1_I)
                        test_pass <= 1'b1;
                    state <= DONE;
                end

                // ── T4: two DMA writes to the same line in sequence ──────────
                T4_SETUP: begin
                    mem[LINE_A[10:6]] <= PAT_A;
                    mem[LINE_C[10:6]] <= PAT_C;
                    mem[LINE_B[10:6]] <= PAT_B;
                    // two sequential writes to the SAME target, from two
                    // different sources: no lost update
                    seq_src[0]  <= LINE_A;
                    seq_pat[0]  <= PAT_A;
                    seq_src[1]  <= LINE_C;
                    seq_pat[1]  <= PAT_C;
                    seq_count   <= 3'd2;
                    seq_idx     <= 3'd0;
                    cfg_src <= LINE_A;
                    cfg_dst <= LINE_B;
                    state  <= SEQ_CFG;
                end
                T5_SETUP: begin
                    mem[LINE_A[10:6]] <= PAT_A;
                    mem[LINE_C[10:6]] <= PAT_C;
                    mem[LINE_D[10:6]] <= PAT_D;
                    mem[LINE_B[10:6]] <= PAT_B;
                    // three sequential writes to the SAME target, from three
                    // different sources in the SAME L1-lite set: the third
                    // fill evicts a victim from the 2-way L1-lite
                    seq_src[0]  <= LINE_A;
                    seq_pat[0]  <= PAT_A;
                    seq_src[1]  <= LINE_C;
                    seq_pat[1]  <= PAT_C;
                    seq_src[2]  <= LINE_D;
                    seq_pat[2]  <= PAT_D;
                    seq_count   <= 3'd3;
                    seq_idx     <= 3'd0;
                    cfg_src <= LINE_A;
                    cfg_dst <= LINE_B;
                    state  <= SEQ_CFG;
                end
                SEQ_CFG: begin
                    dma_cfg_write(cfg_idx);
                    if (cfg_idx == 3'd3) begin
                        cfg_idx <= 3'd0;
                        state  <= SEQ_ARM;
                    end else begin
                        cfg_idx <= cfg_idx + 1'b1;
                    end
                end
                SEQ_ARM: begin
                    // the start clears done and sets busy: wait for the new
                    // transfer to be running before watching done
                    if (dma_status_o[0][0]) state <= SEQ_WAIT;
                end
                SEQ_WAIT: begin
                    if (dma_status_o[0][1]) begin
                        seq_idx <= seq_idx + 3'd1;
                        if (seq_idx + 3'd1 < seq_count) begin
                            // the next write: a different source, the same target
                            cfg_src <= seq_src[seq_idx + 3'd1];
                            state  <= SEQ_CFG;
                        end else begin
                            state <= SEQ_CHECK;
                        end
                    end
                end
                SEQ_CHECK: begin
                    // no lost update: the last write is the value in the bank
                    if (mem[LINE_B[10:6]] == seq_pat[seq_count - 3'd1] &&
                        dma_count_o[0] == {13'b0, seq_count})
                        test_pass <= 1'b1;
                    state <= DONE;
                end

                DONE: begin
                    test_done   <= 1'b1;
                    test_result <= test_pass ? 32'hCAFEBABE : 32'hDEADBEEF;
                    test_ready  <= 1'b1;
                end

                default: ;
            endcase
        end
    end

endmodule
`endif
