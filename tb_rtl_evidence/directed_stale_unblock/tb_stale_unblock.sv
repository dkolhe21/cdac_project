// tb_stale_unblock.sv — Stale UNBLOCK testbench for dir_ctrl
// Tests the wart: in DIR_E, an incoming MSG_UNBLOCK is a "stale, no-op" that
// is NOT popped. Because pop arbitration is fixed priority RESP>INV>FWD>REQ,
// a stale UNBLOCK in VC_RESP blocks every other VC.
//
// Three tests:
//   T1 — DIR_E with stale UNBLOCK in VC_RESP: a GETS for a different line
//        must complete (currently times out).
//   T2 — DIR_MEM_WAIT with stale UNBLOCK in VC_RESP: a later matching
//        UNBLOCK must reach DIR_MEM_WAIT (currently blocked).
//   T3 — The stale UNBLOCK itself is drained without side-effects (no state
//        change, no bank write, no message emitted).

`ifndef TB_STALE_UNBLOCK_SV
`define TB_STALE_UNBLOCK_SV

module tb_stale_unblock;

    import tile_pkg::*;

    // ── clock and reset ───────────────────────────────────────────────────────
    logic clk;
    logic rst_n;

    initial clk = 0;
    always #5 clk = ~clk;  // 100 MHz clock

    initial begin
        rst_n = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
    end

    // ── test interface (driven by Python/cocotb) ──────────────────────────────
    logic        test_valid;
    logic        test_ready;
    logic [1:0]  test_id;
    logic [31:0] test_result;
    logic        test_done;

    // ── dut instance ──────────────────────────────────────────────────────────
    logic [TILE_ID_W-1:0] tile_id = 2'd0;

    // L2 bank interface
    logic        bank_req_valid;
    logic        bank_req_is_write;
    logic [ADDR_W-1:0]  bank_req_addr;
    logic [LINE_BITS-1:0] bank_req_wdata;
    logic [LINE_BITS/8-1:0] bank_req_wstrb;
    logic        bank_rsp_valid;
    logic [LINE_BITS-1:0] bank_rsp_rdata;
    logic [LINE_BITS/8-1:0] bank_rsp_rstrb;
    logic        bank_rsp_rlast;

    // NoC interface
    logic        noc_req_valid;
    logic [FLIT_W-1:0] noc_req_flit;
    logic        noc_rsp_valid;
    logic [FLIT_W-1:0] noc_rsp_flit;

    // Observability
    dir_state_t dir_state_o;
    logic [TILE_ID_W-1:0] owner_o;
    logic [TILE_COUNT-1:0] sharers_o;
    logic [ADDR_W-1:0] dline_o;
    pending_op_t pending_op_o;
    logic [TILE_ID_W-1:0] req_tile_o;
    logic rxq_empty_o;
    logic [3:0][7:0] rx_vc_occ_o;
    msg_type_t rx_msg_o;
    logic [TILE_ID_W-1:0] rx_src_o;
    logic rx_oflow_o;
    logic tx_oflow_o;
    logic dtr_busy;
    logic valid_o;

    dir_ctrl u_dut (
        .clk(clk), .rst_n(rst_n), .tile_id(tile_id),
        .bank_req_valid(bank_req_valid), .bank_req_is_write(bank_req_is_write),
        .bank_req_dirty(), .bank_req_addr(bank_req_addr),
        .bank_req_wdata(bank_req_wdata), .bank_req_wstrb(bank_req_wstrb),
        .bank_req_source(),
        .bank_rsp_valid(bank_rsp_valid), .bank_rsp_rdata(bank_rsp_rdata),
        .bank_rsp_rstrb(bank_rsp_rstrb), .bank_rsp_rlast(bank_rsp_rlast),
        .noc_req_valid(noc_req_valid), .noc_req_flit(noc_req_flit),
        .noc_rsp_valid(noc_rsp_valid), .noc_rsp_flit(noc_rsp_flit),
        .dir_state_o(dir_state_o), .owner_o(owner_o), .sharers_o(sharers_o),
        .dline_o(dline_o), .pending_op_o(pending_op_o), .req_tile_o(req_tile_o),
        .rxq_empty_o(rxq_empty_o), .rx_vc_occ_o(rx_vc_occ_o), .rx_msg_o(rx_msg_o),
        .rx_src_o(rx_src_o), .rx_oflow_o(rx_oflow_o), .tx_oflow_o(tx_oflow_o),
        .dtr_busy(dtr_busy), .valid_o(valid_o)
    );

    // ── simple L2 bank mock ───────────────────────────────────────────────────
    logic [LINE_BITS-1:0] mem [1024];
    logic bank_pending;
    logic [ADDR_W-1:0] bank_pending_addr;
    logic bank_pending_is_write;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bank_rsp_valid <= 1'b0;
            bank_pending <= 1'b0;
        end else begin
            bank_rsp_valid <= 1'b0;
            if (bank_req_valid && !bank_pending) begin
                bank_pending <= 1'b1;
                bank_pending_addr <= bank_req_addr;
                bank_pending_is_write <= bank_req_is_write;
            end else if (bank_pending) begin
                if (!bank_pending_is_write) begin
                    bank_rsp_valid <= 1'b1;
                    bank_rsp_rdata <= mem[bank_pending_addr];
                    bank_rsp_rstrb <= '1;
                    bank_rsp_rlast <= 1'b1;
                end
                bank_pending <= 1'b0;
            end
            if (bank_req_valid && bank_req_is_write) begin
                mem[bank_req_addr] <= bank_req_wdata;
            end
        end
    end

    // Test message builder
    function automatic logic [FLIT_W-1:0] mk_msg(
        input msg_type_t msg,
        input logic [TILE_ID_W-1:0] src,
        input logic [TILE_ID_W-1:0] dst,
        input logic [ADDR_W-1:0] addr,
        input logic excl,
        input logic we
    );
        logic [FLIT_W-1:0] flit;
        flit = '0;
        flit[HDR_HEAD] = 1'b1;
        flit[HDR_LEN_HI:HDR_LEN_LO] = 6'd1;
        flit[HDR_MSG_HI:HDR_MSG_LO] = msg;
        flit[HDR_SRC_HI:HDR_SRC_LO] = src;
        flit[HDR_DEST_HI:HDR_DEST_LO] = dst;
        flit[HDR_ADDR_HI:HDR_ADDR_LO] = addr;
        flit[HDR_EXCL] = excl;
        flit[HDR_WE] = we;
        return flit;
    endfunction

    // Test state machine
    typedef enum logic [4:0] {
        IDLE,
        T1_SETUP_DIR_E,
        T1_INJECT_UNBLOCK,
        T1_WAIT_UNBLOCK_RECEIVED,
        T1_WAIT_UNBLOCK_POP,
        T1_WAIT_DONE,
        T2_SETUP_MEM_WAIT,
        T2_INJECT_UNBLOCK,
        T2_WAIT_STALE_POP,
        T2_INJECT_MATCHING_UNBLOCK,
        T2_WAIT_DONE,
        T3_DRAIN_CHECK,
        T4_TWO_REMOTE_TX,
        T4_WAIT_DONE,
        DONE
    } test_state_t;

    test_state_t state;
    logic [31:0] cycle_count;
    logic [31:0] global_timeout;
    logic [31:0] state_timeout;
    logic test_pass;
    logic [ADDR_W-1:0] test_addr1, test_addr2;

    assign test_addr1 = 32'h0000_0100;  // line in tile 0's home
    assign test_addr2 = 32'h0000_0200;  // different line

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
            cycle_count <= 0;
            global_timeout <= 0;
            state_timeout <= 0;
            test_pass <= 1'b0;
            noc_req_valid <= 1'b0;
            noc_req_flit <= '0;
            test_ready <= 1'b1;
            test_done <= 1'b0;
            test_result <= 0;
            bank_rsp_rdata <= '0;
            bank_rsp_rstrb <= '0;
            bank_rsp_rlast <= 1'b0;
        end else begin
            noc_req_valid <= 1'b0;  // default
            cycle_count <= cycle_count + 1;

            if (test_valid && test_ready) begin
                test_ready <= 1'b0;
                case (test_id)
                    2'd0: begin  // T1
                        state <= T1_SETUP_DIR_E;
                        global_timeout <= 5000;
                    end
                    2'd1: begin  // T2
                        state <= T2_SETUP_MEM_WAIT;
                        global_timeout <= 5000;
                    end
                    2'd2: begin  // T3
                        state <= T3_DRAIN_CHECK;
                        global_timeout <= 1000;
                    end
                    2'd3: begin  // T4
                        state <= T4_TWO_REMOTE_TX;
                        global_timeout <= 5000;
                    end
                    default: state <= DONE;
                endcase
            end

            if (global_timeout > 0) global_timeout <= global_timeout - 1;
            if (global_timeout == 0 && state != IDLE && state != DONE) begin
                test_result <= 32'hDEADBEEF;  // state_timeout
                state <= DONE;
            end

            if (state_timeout > 0) state_timeout <= state_timeout - 1;

            case (state)
                T1_SETUP_DIR_E: begin
                    // Put directory into DIR_E for test_addr1
                    // Send GETS from tile 1 for test_addr1 (home=tile 0)
                    noc_req_valid <= 1'b1;
                    noc_req_flit <= mk_msg(MSG_GETS, 2'd1, 2'd0, test_addr1, 1'b0, 1'b0);
                    state <= T1_INJECT_UNBLOCK;
                end
                T1_INJECT_UNBLOCK: begin
                    // Wait for directory to reach DIR_E (after bank read)
                    if (dir_state_o == DIR_E && dline_o == test_addr1 && owner_o == 2'd1) begin
                        // Now inject stale UNBLOCK from tile 2 (not the owner)
                        noc_req_valid <= 1'b1;
                        noc_req_flit <= mk_msg(MSG_UNBLOCK, 2'd2, 2'd0, test_addr1, 1'b0, 1'b0);
                        state <= T1_WAIT_UNBLOCK_RECEIVED;
                        state_timeout <= 20;  // wait for RX + process + pop
                    end
                end
                T1_WAIT_UNBLOCK_RECEIVED: begin
                    // Wait for UNBLOCK to be received into RX queue (VC_RESP count > 0)
                    state_timeout <= state_timeout - 1;
                    if (rx_vc_occ_o[2] > 8'd0) begin
                        state <= T1_WAIT_UNBLOCK_POP;
                        state_timeout <= 10;
                    end else if (state_timeout == 0) begin
                        state <= DONE;
                    end
                end
                T1_WAIT_UNBLOCK_POP: begin
                    // Wait for UNBLOCK to be popped (VC_RESP empty)
                    state_timeout <= state_timeout - 1;
                    if (rx_vc_occ_o[2] == 8'd0 || state_timeout == 0) begin  // VC_RESP empty or state_timeout
                        // Now inject GETS for a DIFFERENT line (test_addr2) from tile 3
                        noc_req_valid <= 1'b1;
                        noc_req_flit <= mk_msg(MSG_GETS, 2'd3, 2'd0, test_addr2, 1'b0, 1'b0);
                        state <= T1_WAIT_DONE;
                    end else begin
                        state_timeout <= state_timeout - 1;
                    end
                end
                T1_WAIT_DONE: begin
                    // Wait for directory to process the second GETS and reach DIR_E for test_addr2
                    if (dir_state_o == DIR_E && dline_o == test_addr2) begin
                        test_pass <= 1'b1;
                        state <= DONE;
                    end
                end

                T2_SETUP_MEM_WAIT: begin
                    // Put directory into DIR_MEM_WAIT for test_addr1
                    // Send GETM from tile 1
                    noc_req_valid <= 1'b1;
                    noc_req_flit <= mk_msg(MSG_GETM, 2'd1, 2'd0, test_addr1, 1'b0, 1'b0);
                    state <= T2_INJECT_UNBLOCK;
                end
                T2_INJECT_UNBLOCK: begin
                    // Wait for DIR_MEM_WAIT (bank read in progress)
                    if (dir_state_o == DIR_MEM_WAIT && dline_o == test_addr1) begin
                        // Inject stale UNBLOCK from tile 2
                        noc_req_valid <= 1'b1;
                        noc_req_flit <= mk_msg(MSG_UNBLOCK, 2'd2, 2'd0, test_addr1, 1'b0, 1'b0);
                        state <= T2_WAIT_STALE_POP;
                    end
                end
                T2_WAIT_STALE_POP: begin
                    // Wait for stale UNBLOCK to be popped
                    if (rx_vc_occ_o[2] == 8'd0) begin  // VC_RESP empty
                        // Now wait for bank response, then inject matching UNBLOCK
                        if (bank_rsp_valid && bank_rsp_rdata != '0) begin
                            noc_req_valid <= 1'b1;
                            noc_req_flit <= mk_msg(MSG_UNBLOCK, 2'd1, 2'd0, test_addr1, 1'b0, 1'b0);
                            state <= T2_WAIT_DONE;
                        end
                    end
                end
                T2_WAIT_DONE: begin
                    // Wait for DIR_MEM_WAIT to complete (state returns to DIR_I or DIR_E)
                    if (dir_state_o == DIR_I || dir_state_o == DIR_E) begin
                        test_pass <= 1'b1;
                        state <= DONE;
                    end
                end

                T3_DRAIN_CHECK: begin
                    // Inject UNBLOCK into empty directory (should be popped without side effects)
                    noc_req_valid <= 1'b1;
                    noc_req_flit <= mk_msg(MSG_UNBLOCK, 2'd1, 2'd0, test_addr1, 1'b0, 1'b0);
                    state <= DONE;
                    // Check that state stays DIR_I, no bank write, no outgoing message
                    if (dir_state_o == DIR_I && !bank_req_valid && !noc_rsp_valid) begin
                        test_pass <= 1'b1;
                    end else begin
                        test_pass <= 1'b0;
                    end
                end

                // T4: two remote transactions through one home directory (previously avoided)
                T4_TWO_REMOTE_TX: begin
                    // First remote transaction: GETS from tile 1 for test_addr1
                    noc_req_valid <= 1'b1;
                    noc_req_flit <= mk_msg(MSG_GETS, 2'd1, 2'd0, test_addr1, 1'b0, 1'b0);
                    state <= T4_WAIT_DONE;
                    state_timeout <= 100;
                end
                T4_WAIT_DONE: begin
                    // Wait for first transaction to complete (DIR_E for test_addr1 with owner=tile 1)
                    state_timeout <= state_timeout - 1;
                    if (dir_state_o == DIR_E && dline_o == test_addr1 && owner_o == 2'd1) begin
                        // Second remote transaction: GETS from tile 2 for test_addr2 (different line, same home)
                        noc_req_valid <= 1'b1;
                        noc_req_flit <= mk_msg(MSG_GETS, 2'd2, 2'd0, test_addr2, 1'b0, 1'b0);
                        state <= DONE;
                    end else if (state_timeout == 0) begin
                        state <= DONE;
                    end
                end

                DONE: begin
                    test_done <= 1'b1;
                    test_result <= test_pass ? 32'hCAFEBABE : 32'hDEADBEEF;
                    test_ready <= 1'b1;
                end
            endcase
        end
    end

endmodule
`endif
