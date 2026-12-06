// tb_stale_unblock.sv — Stale UNBLOCK testbench for dir_ctrl (Phase D).
//
// THE WART (WP §3.5 pop arbitration, fixed class priority RESP > INV > FWD >
// REQ): a MSG_UNBLOCK that the directory cannot act on (a "stale" UNBLOCK)
// was ENQUEUED in VC_RESP and never popped. Because VC_RESP has the highest
// pop priority, the stale UNBLOCK sat at the head of the mailbox and starved
// every other VC - a GETS in VC_REQ could never be served.
//
// THE FIX UNDER TEST (supervisor ruling, option (a)): drop on arrival - a
// stale UNBLOCK is never enqueued.
//
// Tests:
//   T1 - DIR_E with a stale UNBLOCK in VC_RESP: a GETS for a different line
//        must still complete.
//   T2 - DIR_MEM_WAIT with a stale UNBLOCK: the requester's matching UNBLOCK
//        must still reach the state machine (and the grant must complete).
//   T3 - the stale UNBLOCK is drained without side effects: no state change,
//        no bank write, no outgoing message, VC_RESP empty again.
//   T4 - two remote transactions through one home directory with a stale
//        UNBLOCK in between: both must complete.
//
// PROTOCOL NOTE: a GETM/GETS is only granted after the requester answers the
// DATA with a matching UNBLOCK. Every flow below therefore sends the
// requester's UNBLOCK (same source tile, same line) after the directory has
// accepted the request; the "stale" UNBLOCK comes from a DIFFERENT tile.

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

    initial begin
        for (int i = 0; i < 1024; i++) mem[i] = '0;
        bank_pending          = 1'b0;
        bank_pending_addr     = '0;
        bank_pending_is_write = 1'b0;
    end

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

    // ── test state machine ────────────────────────────────────────────────────
    typedef enum logic [4:0] {
        IDLE,
        T1_SEND_GETS,
        T1_WAIT_MEM,
        T1_SEND_ACK,
        T1_WAIT_E,
        T1_SEND_STALE,
        T1_SETTLE,
        T1_SEND_GETS2,
        T1_WAIT_MEM2,
        T1_SEND_ACK2,
        T1_WAIT_E2,
        T2_SEND_GETM,
        T2_WAIT_MEM,
        T2_SEND_STALE,
        T2_SETTLE,
        T2_SEND_ACK,
        T2_WAIT_M,
        T3_SEND_UNBLOCK,
        T3_SETTLE,
        T4_SEND_GETS1,
        T4_WAIT_MEM1,
        T4_SEND_ACK1,
        T4_WAIT_E1,
        T4_SEND_STALE,
        T4_SETTLE,
        T4_SEND_GETS2,
        T4_WAIT_MEM2,
        T4_SEND_ACK2,
        T4_WAIT_E2,
        DONE
    } test_state_t;

    test_state_t state;
    logic [31:0] global_timeout;
    logic [7:0]  settle;
    logic        test_pass;
    logic        saw_bank_req;   // sticky: any bank request seen
    logic        saw_tx;         // sticky: any outgoing message seen
    logic [ADDR_W-1:0] test_addr1, test_addr2;

    assign test_addr1 = 32'h0000_0100;  // line in tile 0's home
    assign test_addr2 = 32'h0000_0200;  // different line, same home

    // send one request flit to the directory (one cycle)
    task automatic send_msg(input msg_type_t m,
                            input logic [TILE_ID_W-1:0] src,
                            input logic [ADDR_W-1:0] addr);
        noc_req_valid <= 1'b1;
        noc_req_flit  <= mk_msg(m, src, 2'd0, addr, 1'b0, 1'b0);
    endtask

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
            global_timeout <= 0;
            settle <= 0;
            test_pass <= 1'b0;
            noc_req_valid <= 1'b0;
            noc_req_flit <= '0;
            test_ready <= 1'b1;
            test_done <= 1'b0;
            test_result <= 0;
            bank_rsp_rdata <= '0;
            bank_rsp_rstrb <= '0;
            bank_rsp_rlast <= 1'b0;
            saw_bank_req <= 1'b0;
            saw_tx <= 1'b0;
        end else begin
            noc_req_valid <= 1'b0;  // default
            if (bank_req_valid) saw_bank_req <= 1'b1;
            if (noc_rsp_valid)  saw_tx        <= 1'b1;

            if (test_valid && test_ready) begin
                test_ready   <= 1'b0;
                saw_bank_req <= 1'b0;
                saw_tx       <= 1'b0;
                settle       <= 0;
                case (test_id)
                    2'd0: begin state <= T1_SEND_GETS;     global_timeout <= 5000; end
                    2'd1: begin state <= T2_SEND_GETM;     global_timeout <= 5000; end
                    2'd2: begin state <= T3_SEND_UNBLOCK;  global_timeout <= 1000; end
                    2'd3: begin state <= T4_SEND_GETS1;    global_timeout <= 5000; end
                    default: state <= DONE;
                endcase
            end

            if (global_timeout > 0) global_timeout <= global_timeout - 1;
            if (global_timeout == 0 && state != IDLE && state != DONE) begin
                test_result <= 32'hDEADBEEF;  // state_timeout
                state <= DONE;
            end

            if (settle > 0) settle <= settle - 1;

            case (state)
                // ── T1: DIR_E + stale UNBLOCK, then a different-line GETS ──────
                T1_SEND_GETS: begin
                    send_msg(MSG_GETS, 2'd1, test_addr1);
                    state <= T1_WAIT_MEM;
                end
                T1_WAIT_MEM: begin
                    // the request was accepted: the directory fills the line
                    if (dir_state_o == DIR_MEM_WAIT && dline_o == test_addr1) begin
                        send_msg(MSG_UNBLOCK, 2'd1, test_addr1);  // the grant ack
                        state <= T1_WAIT_E;
                    end
                end
                T1_WAIT_E: begin
                    if (dir_state_o == DIR_E && dline_o == test_addr1 &&
                        owner_o == 2'd1) begin
                        send_msg(MSG_UNBLOCK, 2'd2, test_addr1);  // stale (tile 2)
                        settle <= 8'd4;
                        state <= T1_SETTLE;
                    end
                end
                T1_SETTLE: begin
                    if (settle == 0) begin
                        send_msg(MSG_GETS, 2'd3, test_addr2);   // a different line
                        state <= T1_WAIT_MEM2;
                    end
                end
                T1_WAIT_MEM2: begin
                    if (dir_state_o == DIR_MEM_WAIT && dline_o == test_addr2) begin
                        send_msg(MSG_UNBLOCK, 2'd3, test_addr2);  // the grant ack
                        state <= T1_WAIT_E2;
                    end
                end
                T1_WAIT_E2: begin
                    if (dir_state_o == DIR_E && dline_o == test_addr2 &&
                        owner_o == 2'd3) begin
                        test_pass <= 1'b1;
                        state <= DONE;
                    end
                end

                // ── T2: DIR_MEM_WAIT + stale UNBLOCK, the matching one must reach ─
                T2_SEND_GETM: begin
                    send_msg(MSG_GETM, 2'd1, test_addr1);
                    state <= T2_WAIT_MEM;
                end
                T2_WAIT_MEM: begin
                    if (dir_state_o == DIR_MEM_WAIT && dline_o == test_addr1) begin
                        send_msg(MSG_UNBLOCK, 2'd2, test_addr1);  // stale (tile 2)
                        settle <= 8'd4;
                        state <= T2_SETTLE;
                    end
                end
                T2_SETTLE: begin
                    if (settle == 0) begin
                        send_msg(MSG_UNBLOCK, 2'd1, test_addr1);  // the matching ack
                        state <= T2_WAIT_M;
                    end
                end
                T2_WAIT_M: begin
                    if (dir_state_o == DIR_M && dline_o == test_addr1 &&
                        owner_o == 2'd1) begin
                        test_pass <= 1'b1;
                        state <= DONE;
                    end
                end

                // ── T3: the stale UNBLOCK is drained without side effects ───────
                T3_SEND_UNBLOCK: begin
                    send_msg(MSG_UNBLOCK, 2'd1, test_addr1);
                    settle <= 8'd20;
                    state <= T3_SETTLE;
                end
                T3_SETTLE: begin
                    if (settle == 0) begin
                        if (dir_state_o == DIR_I && !saw_bank_req && !saw_tx &&
                            rx_vc_occ_o[2] == 8'd0) begin   // VC_RESP empty again
                            test_pass <= 1'b1;
                        end
                        state <= DONE;
                    end
                end

                // ── T4: two remote transactions, a stale UNBLOCK in between ─────
                T4_SEND_GETS1: begin
                    send_msg(MSG_GETS, 2'd1, test_addr1);
                    state <= T4_WAIT_MEM1;
                end
                T4_WAIT_MEM1: begin
                    if (dir_state_o == DIR_MEM_WAIT && dline_o == test_addr1) begin
                        send_msg(MSG_UNBLOCK, 2'd1, test_addr1);  // the grant ack
                        state <= T4_WAIT_E1;
                    end
                end
                T4_WAIT_E1: begin
                    if (dir_state_o == DIR_E && dline_o == test_addr1 &&
                        owner_o == 2'd1) begin
                        send_msg(MSG_UNBLOCK, 2'd2, test_addr1);  // stale (tile 2)
                        settle <= 8'd4;
                        state <= T4_SETTLE;
                    end
                end
                T4_SETTLE: begin
                    if (settle == 0) begin
                        send_msg(MSG_GETS, 2'd3, test_addr2);
                        state <= T4_WAIT_MEM2;
                    end
                end
                T4_WAIT_MEM2: begin
                    if (dir_state_o == DIR_MEM_WAIT && dline_o == test_addr2) begin
                        send_msg(MSG_UNBLOCK, 2'd3, test_addr2);  // the grant ack
                        state <= T4_WAIT_E2;
                    end
                end
                T4_WAIT_E2: begin
                    if (dir_state_o == DIR_E && dline_o == test_addr2 &&
                        owner_o == 2'd3) begin
                        test_pass <= 1'b1;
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
