// l2_mem_adapter.sv — Option C memory adapter (step 2.2b).
//
// Sits between dir_ctrl's R3 bank port and l2_ctrl's REM/TAP/victim ports, and
// owns the mem_tap memory channel. No port change on dir_ctrl, l2_ctrl, l2_bank
// or tile_pkg.
//
// Read path (dir -> REM):
//   * hit, clean   : return the bank data, no tap access
//   * hit, dirty   : return the bank data AND write it to the tap (redundant WB)
//   * miss         : read the tap, install the line via tap_req_* (clean fill),
//                    then return the tap data to dir
// Write path (dir -> REM): forwarded, no dir response.
// Victim path: victim_* is valid for one cycle and is latched here; a dirty
// victim is queued to the tap. The victim address is rebuilt from victim_tag
// plus the set/home of the bank-accepted request (captured at rem_accept).
// *** ASSUMPTION: the bank presents req_ready = !busy, so exactly ONE request
//     is in flight at the bank at any time. The victim that arrives in the
//     cycle after rem_accept belongs to THAT request. If the bank latency
//     changes (e.g., registered response with >1 cycle) or the bank supports
//     multiple outstanding requests, this assumption breaks and a victim_set
//     or explicit victim_addr output from l2_bank would be required. ***
// Ordering: all pending tap writes drain before a fill read is issued, so a
// victim write to address X always precedes a fill read of X.
// Overflow: a dir request (or a WB) that does not fit raises a sticky ovf that
// only reset clears.
`ifndef L2_MEM_ADAPTER_SV
`define L2_MEM_ADAPTER_SV

module l2_mem_adapter import tile_pkg::*; (
    input  logic                     clk,
    input  logic                     rst_n,
    // Directory R3 bank port (pulse, no ready)
    input  logic                     dir_req_valid,
    input  logic                     dir_req_is_write,
    input  logic                     dir_req_dirty,
    input  logic [ADDR_W-1:0]        dir_req_addr,
    input  logic [LINE_BITS-1:0]     dir_req_wdata,
    input  logic [LINE_BITS/8-1:0]   dir_req_wstrb,
    output logic                     dir_rsp_valid,
    output logic [LINE_BITS-1:0]     dir_rsp_rdata,
    output logic [LINE_BITS/8-1:0]   dir_rsp_rstrb,
    output logic                     dir_rsp_rlast,
    // l2_ctrl REM port
    output logic                     rem_req_valid,
    output logic [ADDR_W-1:0]        rem_req_addr,
    output logic                     rem_req_we,
    output logic                     rem_req_dirty,
    output logic [LINE_BITS-1:0]     rem_req_wdata,
    input  logic                     rem_req_ready,
    input  logic                     rem_resp_valid,
    input  logic                     rem_resp_hit,
    input  logic [LINE_BITS-1:0]     rem_resp_data,
    input  logic                     rem_resp_dirty,
    // l2_ctrl TAP port (fill install into the bank)
    output logic                     tap_req_valid,
    output logic [ADDR_W-1:0]        tap_req_addr,
    output logic                     tap_req_we,
    output logic                     tap_req_dirty,
    output logic [LINE_BITS-1:0]     tap_req_wdata,
    input  logic                     tap_req_ready,
    // l2_ctrl victim (valid for exactly one cycle)
    input  logic                     victim_valid,
    input  logic                     victim_dirty,
    input  logic [L2_ADDR_TAG_W-1:0] victim_tag,
    input  logic [LINE_BITS-1:0]     victim_data,
    // mem_tap channel
    output logic                     mem_rd,
    output logic                     mem_wr,
    output logic [ADDR_W-1:0]        mem_addr,
    output logic [LINE_BITS-1:0]     mem_wdata,
    input  logic [LINE_BITS-1:0]     mem_rdata,
    input  logic                     mem_ready,
    // status
    output logic                     ovf
);

    localparam int QDEPTH = 8;                  // in-flight dir requests
    localparam int QAW    = 3;                  // $clog2(QDEPTH)
    localparam int QCW    = 4;                  // count 0..8
    localparam int WBDEPTH = 4;
    localparam int WBAW   = 2;
    localparam int WBCW   = 3;

    // ── dir input queue ──────────────────────────────────────────────────────
    logic [ADDR_W-1:0]        q_addr  [0:QDEPTH-1];
    logic [LINE_BITS-1:0]     q_wdata [0:QDEPTH-1];
    logic                     q_we    [0:QDEPTH-1];
    logic                     q_dirty [0:QDEPTH-1];
    logic [QAW-1:0]           q_wr, q_rd;
    logic [QCW-1:0]           q_cnt;

    wire q_full  = (q_cnt == QCW'(QDEPTH));
    wire q_empty = (q_cnt == '0);
    wire dir_push      = dir_req_valid && !q_full;
    wire dir_push_fail = dir_req_valid &&  q_full;

    // ── WB queue (tap writes) ───────────────────────────────────────────────
    logic [ADDR_W-1:0]    wb_addr [0:WBDEPTH-1];
    logic [LINE_BITS-1:0] wb_data [0:WBDEPTH-1];
    logic [WBAW-1:0]      wb_wr, wb_rd;
    logic [WBCW-1:0]      wb_cnt;
    logic                 wb_busy;

    wire wb_full  = (wb_cnt == WBCW'(WBDEPTH));
    wire wb_empty = (wb_cnt == '0);
    wire wb_pop   = wb_busy;

    // ── transaction engine ──────────────────────────────────────────────────
    typedef enum logic [2:0] {
        S_IDLE, S_REM_WAIT, S_MEM_RD, S_FILL_WAIT, S_INSTALL
    } state_t;
    state_t state;

    logic [ADDR_W-1:0]    cur_addr;
    logic                 cur_we;
    logic [LINE_BITS-1:0] fill_data;
    logic [ADDR_W-1:0]    last_wr_addr;
    logic [ADDR_W-1:0]    bank_accept_addr;  // context captured at bank accept (REM or TAP) for victim

    logic                 rsp_valid;
    logic [LINE_BITS-1:0] rsp_data;

    wire rem_accept  = rem_req_valid && rem_req_ready;
    wire tap_accept  = tap_req_valid && tap_req_ready;
    wire bank_accept = rem_accept | tap_accept;

    // Victim address rebuild: {addr[31:HOME_HI+1], home, set, addr[7:6], 0}
    // Use the address captured at bank accept for the victim
    // that comes in the next cycle.
    function automatic logic [ADDR_W-1:0] victim_addr_of(
        input logic [L2_ADDR_TAG_W-1:0] vtag,
        input logic [ADDR_W-1:0]        ctx
    );
        logic _unused_ctx;
        _unused_ctx = |ctx[31:13] | |ctx[7:0];
        victim_addr_of = {vtag[L2_ADDR_TAG_W-1:L1_SET_W],
                          ctx[HOME_HI:HOME_LO],
                          ctx[L2_SET_HI:L2_SET_LO],
                          vtag[L1_SET_W-1:0],
                          {OFFSET_W{1'b0}}};
    endfunction

    wire [ADDR_W-1:0] victim_addr = victim_addr_of(victim_tag, bank_accept_addr);

    // ── WB push arbitration (victim first; dirty-hit WB is redundant) ───────
    logic                 wb_push;
    logic [ADDR_W-1:0]    wb_push_addr;
    logic [LINE_BITS-1:0] wb_push_data;

    always_comb begin
        wb_push      = 1'b0;
        wb_push_addr = '0;
        wb_push_data = '0;
        if (victim_valid && victim_dirty) begin
            wb_push      = 1'b1;
            wb_push_addr = victim_addr;
            wb_push_data = victim_data;
        end else if ((state == S_REM_WAIT) && rem_resp_valid && !cur_we &&
                     rem_resp_hit && rem_resp_dirty) begin
            wb_push      = 1'b1;
            wb_push_addr = cur_addr;
            wb_push_data = rem_resp_data;
        end
    end

    wire wb_do   = wb_push && !wb_full;
    wire wb_fail = wb_push &&  wb_full;

    // ── combinational request/response outputs ──────────────────────────────
    assign rem_req_valid = (state == S_IDLE) && !q_empty;
    assign rem_req_addr  = q_addr[q_rd];
    assign rem_req_we    = q_we[q_rd];
    assign rem_req_dirty = q_dirty[q_rd];
    assign rem_req_wdata = q_wdata[q_rd];

    assign tap_req_valid = (state == S_INSTALL);
    assign tap_req_addr  = cur_addr;
    assign tap_req_we    = 1'b1;
    assign tap_req_dirty = 1'b0;
    assign tap_req_wdata = fill_data;

    assign mem_rd    = (state == S_MEM_RD);
    // mem_wr must be gated while the fill read is active: mem_addr is the fill
    // address in that cycle, so an overlapping writeback would be driven to
    // the fill's address with the victim's data.
    assign mem_wr    = !wb_empty && !wb_busy && !(state == S_MEM_RD);
    assign mem_addr  = mem_rd ? cur_addr : wb_addr[wb_rd];
    assign mem_wdata = wb_data[wb_rd];

    assign dir_rsp_valid = rsp_valid;
    assign dir_rsp_rdata = rsp_data;
    assign dir_rsp_rstrb = '1;
    assign dir_rsp_rlast = 1'b1;

    // ── sequential ──────────────────────────────────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q_wr            <= '0;
            q_rd            <= '0;
            q_cnt           <= '0;
            wb_wr           <= '0;
            wb_rd           <= '0;
            wb_cnt          <= '0;
            wb_busy         <= 1'b0;
            state           <= S_IDLE;
            cur_addr        <= '0;
            cur_we          <= 1'b0;
            fill_data       <= '0;
            last_wr_addr    <= '0;
            bank_accept_addr<= '0;
            rsp_valid       <= 1'b0;
            rsp_data        <= '0;
            ovf             <= 1'b0;
        end else begin
            rsp_valid <= 1'b0;

            // dir queue push
            if (dir_push) begin
                q_addr[q_wr]  <= dir_req_addr;
                q_wdata[q_wr] <= dir_req_wdata;
                q_we[q_wr]    <= dir_req_is_write;
                q_dirty[q_wr] <= dir_req_dirty;
                q_wr          <= q_wr + 1'b1;
            end

            // pop to REM
            if (rem_accept) begin
                cur_addr         <= q_addr[q_rd];
                cur_we           <= q_we[q_rd];
                bank_accept_addr <= q_addr[q_rd];
                q_rd             <= q_rd + 1'b1;
                state            <= S_REM_WAIT;
                if (q_we[q_rd]) last_wr_addr <= q_addr[q_rd];
            end

            // TAP accept (fill install)
            if (tap_accept) begin
                bank_accept_addr <= cur_addr;
            end
            q_cnt <= q_cnt + (dir_push ? 4'd1 : 4'd0) - (rem_accept ? 4'd1 : 4'd0);

            // WB queue push/pop
            if (wb_do) begin
                wb_addr[wb_wr] <= wb_push_addr;
                wb_data[wb_wr] <= wb_push_data;
                wb_wr          <= wb_wr + 1'b1;
            end
            if (wb_pop) wb_rd <= wb_rd + 1'b1;
            wb_cnt <= wb_cnt + (wb_do ? 3'd1 : 3'd0) - (wb_pop ? 3'd1 : 3'd0);
            // the same gate as mem_wr: wb_busy must not be set in a cycle where
            // the writeback cannot be issued, or the entry would be popped
            // unwritten on the next cycle.
            wb_busy <= !wb_empty && !wb_busy && !(state == S_MEM_RD);

            // transaction engine
            case (state)
                S_IDLE: ; // rem_accept above starts the next transaction
                S_REM_WAIT: begin
                    if (rem_resp_valid) begin
                        if (cur_we) begin
                            rsp_valid <= 1'b1;
                            rsp_data  <= '0;
                            state     <= S_IDLE;
                        end else if (rem_resp_hit) begin
                            rsp_valid <= 1'b1;
                            rsp_data  <= rem_resp_data;
                            state     <= S_IDLE;
                        end else begin
                            state <= S_MEM_RD;
                        end
                    end
                end
                S_MEM_RD: begin
                    state <= S_FILL_WAIT;
                end
                S_FILL_WAIT: begin
                    fill_data <= mem_rdata;
                    if (wb_empty && !wb_do) state <= S_INSTALL;
                end
                S_INSTALL: begin
                    if (tap_req_ready) begin
                        last_wr_addr <= cur_addr;
                        rsp_valid    <= 1'b1;
                        rsp_data     <= fill_data;
                        state        <= S_IDLE;
                    end
                end
                default: state <= S_IDLE;
            endcase

            // sticky overflow: only reset clears
            if (dir_push_fail || wb_fail) ovf <= 1'b1;
        end
    end

    wire _unused = &{1'b0, dir_req_wstrb, mem_ready, 1'b0};

endmodule
`endif
