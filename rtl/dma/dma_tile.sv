// dma_tile.sv — the DMA device tile (WP §3.11, ruling B4).
//
// SCOPE: the two-channel copy engine, its memory-mapped register file and the
// DMA L1-lite - the coherence consumer of WP §3.11. The tile itself has no
// L2 bank, no directory and no memory tap (WP §3.11 "Structure").
//
// TWO DATA PATHS (the parameter COHERENCE_EN selects between them):
//
//   COHERENCE_EN = 0 - the step-6.2 engine core: the copy engine drives the
//     direct request/ack data path (rd_*/wr_*), which a bench wires to two
//     l2_bank instances. No NoC traffic at all.
//
//   COHERENCE_EN = 1 - the real DMA tile (Phase F1): the engine's READ is a
//     GETS issued by the L1-lite (WP §3.11 "DMA_READ is not defined: a DMA
//     read is a GETS issued by the DMA tile's L1-lite") and the engine's
//     WRITE is a MSG_DMA_WRITE with the line INLINE (a GETM with inline
//     data). The directory replies MSG_DMA_ACK and the channel completes.
//
// THE L1-LITE (WP §3.11 "DMA L1-lite"): a 2-set x 2-way x 64 B CLEAN-ONLY
// cache with the same receive path as a CPU L1: it accepts INV (replies
// INVACK), FWD_GETS/FWD_GETM (replies DATAFWD, dirty per header bit 39 - the
// L1-lite never holds dirty data, because every DMA write goes straight to
// the bank through the DMA_WRITE) and DATA (the fill). It holds at most one
// outstanding transaction per channel: the engine's round-robin data-path
// grant lets only one channel run at a time, so at most one transaction is
// in flight in the whole tile.
//
// REGISTER MAP (per channel, byte addresses):
//   0x00 SRC_LO  R/W  the 32-bit source line address
//   0x04 DST_LO  R/W  the 32-bit destination line address
//   0x08 LEN     R/W  byte length; the baseline is 64 (ONE line)
//   0x0C CTRL    R/W  [0] start, [1] abort (see below)
//   0x10 STATUS  R    [0] busy, [1] done, [2] error
//   0x14 COUNT   R    the number of lines transferred so far
//
// CHANNEL STRIDE: the white paper fixes the per-channel map but not the
// stride to channel 1. This module uses 0x20: channel 0's registers are at
// 0x00..0x14 and channel 1's at 0x20..0x34 (the SRS "DMA controller
// registers" also says "Channel 1 mirrors at +0x20 offset").
//
// LEN: WP §3.11 says "LEN 0x08 (must be 64 in baseline)". LEN is a BYTE
// length and the baseline value is 64 bytes = one cache line. The 9 of
// WP §3.8 is the PACKET flit count (1 header + 8 body flits of a line
// packet), NOT the LEN register value. A LEN that is not a multiple of 64,
// or that differs from 64, sets STATUS.error and aborts the channel.
//
// CTRL semantics: bit 0 (start) is accepted only while the channel is not
// busy; it clears done and error, sets busy and arms the channel (the copy
// runs when the shared data path is granted). Bit 1 (abort) stops the
// channel: busy and done are cleared and the transfer is abandoned (a write
// that was not acknowledged does not complete). A write with both bits set
// aborts (abort wins). STATUS and COUNT are read-only.
//
// STATUS semantics: busy is 1 from the accepted start until the write is
// acknowledged; done is 1 after the line has been written and acknowledged;
// error is 1 when the channel was aborted by an invalid LEN. A new start
// clears done and error.
//
// DATA PATH: one shared read/write port pair serves both channels, so the
// channels are serialised by a round-robin arbiter. Each channel runs its
// own FSM: read SRC (one line) -> write DST -> COUNT++ -> done, busy = 0.
//
// GATE (ruling B4): DMA_EN = 0 leaves the data path completely inactive (no
// rd_valid, no wr_valid) while the register file still answers reads.
// DMA_EN = 1 with TILE_COUNT_P != 16 (a 2x2 misuse) fires the assertion
// A_B4_NO_DMA_2X2 and makes the data path unreachable.
`ifndef DMA_TILE_SV
`define DMA_TILE_SV

module dma_tile import tile_pkg::*; #(
    parameter bit DMA_EN = 1'b0,
    parameter int TILE_COUNT_P = TILE_COUNT,
    // Phase F1: the coherence path (WP §3.11). 0 = the step-6.2 engine core
    // over the direct request/ack port; 1 = the real DMA tile (GETS read,
    // DMA_WRITE write, DMA_ACK completion) over the NoC.
    parameter bit COHERENCE_EN = 1'b0
) (
    input  logic clk,
    input  logic rst_n,
    input  logic [TILE_ID_W-1:0] tile_id,   // the flit source id (WP §5)
    // register interface (byte addresses, see the map above)
    input  logic        reg_valid,
    output logic        reg_ready,
    input  logic [15:0] reg_addr,
    input  logic [31:0] reg_wdata,
    input  logic        reg_we,
    output logic [31:0] reg_rdata,
    // data path (see above)
    output logic        rd_valid,
    input  logic        rd_ready,
    output logic [ADDR_W-1:0] rd_addr,
    input  logic        rd_rvalid,
    input  logic [LINE_BITS-1:0] rd_rdata,
    output logic        wr_valid,
    input  logic        wr_ready,
    output logic [ADDR_W-1:0] wr_addr,
    output logic [LINE_BITS-1:0] wr_data,
    output logic [LINE_BITS/8-1:0] wr_strb,
    input  logic        wr_ack,
    // the NoC interface (the coherence path, WP §3.11)
    output logic        noc_req_valid,
    output logic [FLIT_W-1:0] noc_req_flit,
    input  logic        noc_rsp_valid,
    input  logic [FLIT_W-1:0] noc_rsp_flit,
    // status
    output logic [1:0][7:0]  status_o,
    output logic [1:0][15:0] count_o,
    output logic             gate_fired
);

    // ── the register map ─────────────────────────────────────────────────────
    localparam int NCH        = 2;
    localparam logic [2:0] REG_SRC_LO = 3'd0;
    localparam logic [2:0] REG_DST_LO = 3'd1;
    localparam logic [2:0] REG_LEN    = 3'd2;
    localparam logic [2:0] REG_CTRL   = 3'd3;
    localparam logic [2:0] REG_STATUS = 3'd4;
    localparam logic [2:0] REG_COUNT  = 3'd5;

    // ── the per-channel FSM states ───────────────────────────────────────────
    localparam logic [2:0] CH_IDLE    = 3'd0;
    localparam logic [2:0] CH_PEND    = 3'd1;   // armed, waiting for the path
    localparam logic [2:0] CH_RD_REQ  = 3'd2;
    localparam logic [2:0] CH_RD_WAIT = 3'd3;
    localparam logic [2:0] CH_WR_REQ  = 3'd4;
    localparam logic [2:0] CH_WR_WAIT = 3'd5;

    // ── the state ────────────────────────────────────────────────────────────
    logic [ADDR_W-1:0]    ch_src   [NCH];
    logic [ADDR_W-1:0]    ch_dst   [NCH];
    logic [31:0]          ch_len   [NCH];
    logic [31:0]          ch_ctrl  [NCH];
    logic [15:0]          ch_count [NCH];
    logic                 ch_busy  [NCH];
    logic                 ch_done  [NCH];
    logic                 ch_error [NCH];
    logic [2:0]           ch_state [NCH];
    logic [LINE_BITS-1:0] line_buf;

    logic owner_valid;     // the data path is owned by owner_ch
    logic owner_ch;
    logic path_rr;         // the round-robin pointer of the grant

    // ── the address decode ───────────────────────────────────────────────────
    logic       reg_sel_ok;       // only 0x00..0x3f is mapped
    logic       ch_sel;           // reg_addr[5]: channel 1 at +0x20
    logic [2:0] reg_sel;          // reg_addr[4:2]: the register in the channel

    assign reg_sel_ok = (reg_addr[15:6] == 10'b0);
    assign ch_sel     = reg_addr[5];
    assign reg_sel    = reg_addr[4:2];

    // ── the B4 gate ──────────────────────────────────────────────────────────
    logic engine_on;               // the data path may run
    logic b4_violation;            // DMA_EN in a build that is not 4x4

    assign engine_on    = DMA_EN && (TILE_COUNT_P == 16);
    assign b4_violation = DMA_EN && (TILE_COUNT_P != 16);

    // ── the grant: one channel owns the shared data path ─────────────────────
    logic grant_valid;
    logic grant_ch;
    logic [NCH-1:0] is_owner;

    always_comb begin
        grant_valid = 1'b0;
        grant_ch    = 1'b0;
        if (!owner_valid) begin
            if (path_rr) begin
                if (ch_state[1] == CH_PEND) begin
                    grant_valid = 1'b1;
                    grant_ch    = 1'b1;
                end else if (ch_state[0] == CH_PEND) begin
                    grant_valid = 1'b1;
                    grant_ch    = 1'b0;
                end
            end else begin
                if (ch_state[0] == CH_PEND) begin
                    grant_valid = 1'b1;
                    grant_ch    = 1'b0;
                end else if (ch_state[1] == CH_PEND) begin
                    grant_valid = 1'b1;
                    grant_ch    = 1'b1;
                end
            end
        end
    end

    always_comb begin
        is_owner = '0;
        if (owner_valid) is_owner[owner_ch] = 1'b1;
    end

    // ── the length check: only 64 bytes (one line) is legal ─────────────────
    logic [NCH-1:0] len_bad;
    always_comb begin
        len_bad = '0;
        for (int c = 0; c < NCH; c++) len_bad[c] = (ch_len[c] != LINE_BYTES);
    end

    // ── the data path: the owner drives it ───────────────────────────────────
    always_comb begin
        rd_valid = 1'b0;
        rd_addr  = '0;
        wr_valid = 1'b0;
        wr_addr  = '0;
        wr_data  = '0;
        wr_strb  = '0;
        if (engine_on && !COHERENCE_EN && owner_valid) begin
            if (ch_state[owner_ch] == CH_RD_REQ) begin
                rd_valid = 1'b1;
                rd_addr  = ch_src[owner_ch];
            end
            if (ch_state[owner_ch] == CH_WR_REQ) begin
                wr_valid = 1'b1;
                wr_addr  = ch_dst[owner_ch];
                wr_data  = line_buf;
                wr_strb  = '1;
            end
        end
    end

    // ── the register read mux ────────────────────────────────────────────────
    always_comb begin
        reg_rdata = '0;
        if (reg_sel_ok) begin
            case (reg_sel)
                REG_SRC_LO: reg_rdata = ch_src[ch_sel];
                REG_DST_LO: reg_rdata = ch_dst[ch_sel];
                REG_LEN:    reg_rdata = ch_len[ch_sel];
                REG_CTRL:   reg_rdata = ch_ctrl[ch_sel];
                REG_STATUS: reg_rdata = {29'b0, ch_error[ch_sel], ch_done[ch_sel], ch_busy[ch_sel]};
                REG_COUNT:  reg_rdata = {16'b0, ch_count[ch_sel]};
                default:    reg_rdata = '0;
            endcase
        end
    end

    assign reg_ready = 1'b1;

    // ═════════════════════════════════════════════════════════════════════════
    // The coherence path (Phase F1, WP §3.11)
    // ═════════════════════════════════════════════════════════════════════════

    // ── the TX engine: a 4-deep message queue + the 9-flit serializer ───────
    localparam int TX_DEPTH = 4;
    logic [3:0]           txq_msg  [TX_DEPTH];
    logic [ADDR_W-1:0]    txq_addr [TX_DEPTH];
    logic [LINE_BITS-1:0] txq_data [TX_DEPTH];
    logic                 txq_we   [TX_DEPTH];
    logic                 txq_excl [TX_DEPTH];
    logic [$clog2(TX_DEPTH)-1:0] tx_wr, tx_rd;
    logic [2:0] tx_cnt;
    logic tx_busy;
    logic [3:0] tx_flt;
    logic [5:0] tx_len;
    logic [3:0]           tx_cur_msg;
    logic [ADDR_W-1:0]    tx_cur_addr;
    logic [LINE_BITS-1:0] tx_cur_data;
    logic                 tx_cur_we, tx_cur_excl;

    // the issue stage: two slots, the L1-lite's response first
    logic [3:0]           iss0_msg,  iss1_msg;
    logic [ADDR_W-1:0]    iss0_addr, iss1_addr;
    logic [LINE_BITS-1:0] iss0_data, iss1_data;
    logic                 iss0_we,   iss1_we,   iss0_excl, iss1_excl;
    logic [1:0]           iss_n;

    // ── the RX engine: the 9-flit reassembly + the single-buffered dispatch ─
    logic rx_active;
    logic [3:0] rx_flt;
    msg_type_t rx_hdr_msg;
    logic [ADDR_W-1:0] rx_hdr_addr;
    logic rx_hdr_we, rx_hdr_excl;
    logic [447:0] rx_data;                 // the 7 body words before the last
    logic rx_pending;                // a complete message awaiting dispatch
    logic rx_publish;                // a message completes this cycle
    msg_type_t rx_msg;
    logic [ADDR_W-1:0] rx_addr;
    logic rx_we, rx_excl;
    logic [LINE_BITS-1:0] rx_line;

    // ── the L1-lite: 2 sets x 2 ways, clean only ────────────────────────────
    localparam int LITE_SETS = 2;
    localparam int LITE_WAYS = 2;
    localparam int LITE_WAY_W = $clog2(LITE_WAYS);
    logic                 lite_valid [LITE_SETS][LITE_WAYS];
    logic [ADDR_W-1:0]    lite_tag   [LITE_SETS][LITE_WAYS];
    logic [LINE_BITS-1:0] lite_data  [LITE_SETS][LITE_WAYS];
    logic [LITE_WAY_W-1:0] lite_rr [LITE_SETS];  // the replacement pointer per set

    // ── the helpers ──────────────────────────────────────────────────────────
    function automatic logic [ADDR_W-1:0] line_of(input logic [ADDR_W-1:0] a);
        line_of = a & ~((1 << OFFSET_W) - 1);
    endfunction

    // the L1-lite has 2 sets: the high bit of the L1 set index selects them
    function automatic logic lite_set_of(input logic [ADDR_W-1:0] a);
        lite_set_of = a[L1_SET_HI];
    endfunction

    function automatic logic [FLIT_W-1:0] mk_hdr(
        input msg_type_t m, input logic [ADDR_W-1:0] a,
        input logic we, input logic excl);
        mk_hdr = '0;
        mk_hdr[HDR_DEST_HI:HDR_DEST_LO] = {{(8-TILE_ID_W){1'b0}}, a[HOME_HI:HOME_LO]};
        mk_hdr[HDR_SRC_HI:HDR_SRC_LO]   = {{(8-TILE_ID_W){1'b0}}, tile_id};
        mk_hdr[HDR_MSG_HI:HDR_MSG_LO]   = m;
        mk_hdr[HDR_VC_HI:HDR_VC_LO]     = msg_to_vc(m);
        mk_hdr[HDR_HEAD]                = 1'b1;
        mk_hdr[HDR_TAIL]                = (msg_to_len(m) == 6'd1);
        mk_hdr[HDR_WE]                  = we;
        mk_hdr[HDR_EXCL]                = excl;
        mk_hdr[HDR_LEN_HI:HDR_LEN_LO]   = msg_to_len(m);
        mk_hdr[HDR_ADDR_HI:HDR_ADDR_LO] = a;
    endfunction

    // issue one message (comb-only; two slots: the L1-lite's response and the
    // engine's request can both be issued in one cycle)
    task automatic send(input msg_type_t m, input logic [ADDR_W-1:0] a,
                        input logic [LINE_BITS-1:0] d,
                        input logic we, input logic excl);
        if (iss_n == 2'd0) begin
            iss0_msg = m; iss0_addr = a; iss0_data = d;
            iss0_we = we; iss0_excl = excl;
            iss_n = 2'd1;
        end else begin
            iss1_msg = m; iss1_addr = a; iss1_data = d;
            iss1_we = we; iss1_excl = excl;
            iss_n = 2'd2;
        end
    endtask

    // ── the L1-lite lookup ───────────────────────────────────────────────────
    logic               lite_hit;
    logic [LITE_WAY_W-1:0] lite_hit_way;
    logic [LINE_BITS-1:0] lite_hit_data;

    always_comb begin
        lite_hit     = 1'b0;
        lite_hit_way = '0;
        lite_hit_data = '0;
        for (int w = 0; w < LITE_WAYS; w++) begin
            if (!lite_hit && lite_valid[lite_set_of(rx_addr)][w] &&
                lite_tag[lite_set_of(rx_addr)][w] == rx_addr) begin
                lite_hit      = 1'b1;
                lite_hit_way  = LITE_WAY_W'(w);
                lite_hit_data = lite_data[lite_set_of(rx_addr)][w];
            end
        end
    end

    // the install way: a free way, else the round-robin victim. The L1-lite
    // is clean-only, so a victim never needs a write-back.
    logic               lite_free_found;
    logic [LITE_WAY_W-1:0] lite_install_way;

    always_comb begin
        lite_free_found  = 1'b0;
        lite_install_way = lite_rr[lite_set_of(rx_addr)];
        for (int w = 0; w < LITE_WAYS; w++) begin
            if (!lite_free_found && !lite_valid[lite_set_of(rx_addr)][w]) begin
                lite_free_found  = 1'b1;
                lite_install_way = LITE_WAY_W'(w);
            end
        end
    end

    // ── the dispatch decisions ───────────────────────────────────────────────
    logic dispatch;       // a complete message is dispatched this cycle
    logic data_hit;       // the DATA completes the owner's read
    logic ack_hit;        // the DMA_ACK completes the owner's write

    assign dispatch = rx_pending;

    always_comb begin
        data_hit = 1'b0;
        ack_hit  = 1'b0;
        if (dispatch && owner_valid) begin
            if (rx_msg == MSG_DATA &&
                ch_state[owner_ch] == CH_RD_WAIT &&
                rx_addr == line_of(ch_src[owner_ch]))
                data_hit = 1'b1;
            if (rx_msg == MSG_DMA_ACK &&
                ch_state[owner_ch] == CH_WR_WAIT &&
                rx_addr == line_of(ch_dst[owner_ch]))
                ack_hit = 1'b1;
        end
    end

    // ── the eviction release ─────────────────────────────────────────────────
    // The directory tracks the DMA tile's copy (WP §3.11: "the DMA tile's
    // copy is tracked by its sharer bit"), so a line the L1-lite drops must be
    // released like a CPU L1's clean eviction: a PUTS. Without it the
    // directory keeps forwarding to a tile that no longer holds the line.
    logic               lite_evict_valid;
    logic [ADDR_W-1:0] lite_evict_addr;

    always_comb begin
        lite_evict_valid = 1'b0;
        lite_evict_addr  = '0;
        if (data_hit && !lite_hit &&
            lite_valid[lite_set_of(rx_addr)][lite_install_way]) begin
            lite_evict_valid = 1'b1;
            lite_evict_addr  = lite_tag[lite_set_of(rx_addr)][lite_install_way];
        end
    end

    // ── the issue stage ──────────────────────────────────────────────────────
    logic                 lite_issue;      // the L1-lite must answer
    logic                 lite_fwd;        // ... with a DATAFWD (not an INVACK)
    logic [ADDR_W-1:0]    lite_fwd_addr;
    logic [LINE_BITS-1:0] lite_fwd_data;
    logic                 eng_issue;       // the engine must send a request
    logic                 eng_gets;        // ... a GETS (not a DMA_WRITE)
    logic                 slot0_taken;     // something else took the first slot

    // the coherence path is on only in an enabled 4x4 build. It is a SIGNAL
    // (not a parameter reference) so that the always_comb sensitivity list
    // below is never empty: iverilog folds a constant-false parameter guard
    // away and would then leave the block without a sensitivity.
    logic coh_on;
    assign coh_on = COHERENCE_EN && engine_on;

    always_comb begin
        iss0_msg = MSG_RSVD0; iss0_addr = '0; iss0_data = '0;
        iss0_we = 1'b0; iss0_excl = 1'b0;
        iss1_msg = MSG_RSVD0; iss1_addr = '0; iss1_data = '0;
        iss1_we = 1'b0; iss1_excl = 1'b0;
        iss_n = 2'd0;
        lite_issue = 1'b0; lite_fwd = 1'b0;
        lite_fwd_addr = '0; lite_fwd_data = '0;
        eng_issue = 1'b0; eng_gets = 1'b0;
        slot0_taken = 1'b0;

        if (coh_on) begin
            // ---- the L1-lite's answer (the first issue slot) ----
            if (dispatch) begin
                case (rx_msg)
                    MSG_INV: begin
                        lite_issue = 1'b1; lite_fwd = 1'b0;
                        lite_fwd_addr = rx_addr;
                    end
                    MSG_FWD_GETS, MSG_FWD_GETM: begin
                        lite_issue = 1'b1; lite_fwd_addr = rx_addr;
                        lite_fwd = lite_hit;
                        if (lite_hit) lite_fwd_data = lite_hit_data;
                    end
                    default: ;
                endcase
            end
            if (lite_issue) begin
                if (lite_fwd)
                    send(MSG_DATAFWD, lite_fwd_addr, lite_fwd_data, 1'b0, 1'b0);
                else
                    send(MSG_INVACK, lite_fwd_addr, '0, 1'b0, 1'b0);
                slot0_taken = 1'b1;
            end
            // ---- the grant ack after the DATA fill ----
            if (data_hit) begin
                send(MSG_UNBLOCK, rx_addr, '0, 1'b0, 1'b0);
                slot0_taken = 1'b1;
                // the evicted line is released in the same cycle (the second
                // issue slot): the engine makes no request while it waits for
                // the DATA
                if (lite_evict_valid)
                    send(MSG_PUTS, lite_evict_addr, '0, 1'b0, 1'b0);
            end
            // ---- the engine's request (the second issue slot) ----
            if (owner_valid) begin
                case (ch_state[owner_ch])
                    CH_RD_REQ: begin eng_issue = 1'b1; eng_gets = 1'b1; end
                    CH_WR_REQ: begin eng_issue = 1'b1; eng_gets = 1'b0; end
                    default: ;
                endcase
            end
            if (eng_issue) begin
                if (eng_gets)
                    send(MSG_GETS, line_of(ch_src[owner_ch]), '0, 1'b0, 1'b0);
                else
                    send(MSG_DMA_WRITE, line_of(ch_dst[owner_ch]), line_buf,
                         1'b0, 1'b0);
            end
        end
    end

    // ── the TX capacity + retire ────────────────────────────────────────────
    logic [2:0] tx_free;
    logic       tx_push0, tx_push1;
    logic       tx_pop;

    assign tx_pop     = tx_busy && ({2'b00, tx_flt} == (tx_len - 6'd1));
    assign tx_free    = 3'd4 - tx_cnt + (tx_pop ? 3'd1 : 3'd0);
    // each slot is pushed on its own: the L1-lite's answer must not be
    // dropped because the engine also had something to say.
    // shortcut: the queue cannot overflow (at most one engine message and one
    // L1-lite answer are in flight), so there is no overflow flag; add one if
    // the engine ever gets more than one outstanding transaction.
    assign tx_push0   = (iss_n >= 2'd1) && (tx_free >= 3'd1);
    assign tx_push1   = (iss_n >= 2'd2) && (tx_free >= 3'd2);

    // the engine's message was queued (it retries until it was)
    logic eng_pushed;
    assign eng_pushed = eng_issue && (slot0_taken ? tx_push1 : tx_push0);

    // ── the RX publish detector ──────────────────────────────────────────────
    always_comb begin
        rx_publish = 1'b0;
        if (noc_rsp_valid) begin
            if (!rx_active)
                rx_publish = noc_rsp_flit[HDR_HEAD] &&
                             (noc_rsp_flit[HDR_LEN_HI:HDR_LEN_LO] == 6'd1);
            else
                rx_publish = (rx_flt == 4'd8);
        end
    end

    // ── the TX flit output ───────────────────────────────────────────────────
    always_comb begin
        noc_req_valid = tx_busy;
        noc_req_flit  = '0;
        if (tx_busy) begin
            if (tx_flt == 4'd0) begin
                noc_req_flit = mk_hdr(msg_type_t'(tx_cur_msg), tx_cur_addr,
                                      tx_cur_we, tx_cur_excl);
            end else begin
                case (tx_flt)
                    4'd1: noc_req_flit = tx_cur_data[ 63:  0];
                    4'd2: noc_req_flit = tx_cur_data[127: 64];
                    4'd3: noc_req_flit = tx_cur_data[191:128];
                    4'd4: noc_req_flit = tx_cur_data[255:192];
                    4'd5: noc_req_flit = tx_cur_data[319:256];
                    4'd6: noc_req_flit = tx_cur_data[383:320];
                    4'd7: noc_req_flit = tx_cur_data[447:384];
                    4'd8: noc_req_flit = tx_cur_data[511:448];
                    default: ;
                endcase
            end
        end
    end

    // ── the register writes and the channel FSMs ─────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            line_buf    <= '0;
            owner_valid <= 1'b0;
            owner_ch    <= 1'b0;
            path_rr     <= 1'b0;
            for (int c = 0; c < NCH; c++) begin
                ch_src[c]   <= '0;
                ch_dst[c]   <= '0;
                ch_len[c]   <= '0;
                ch_ctrl[c]  <= '0;
                ch_count[c] <= '0;
                ch_busy[c]  <= 1'b0;
                ch_done[c]  <= 1'b0;
                ch_error[c] <= 1'b0;
                ch_state[c] <= CH_IDLE;
            end
            // the TX engine
            tx_wr <= '0; tx_rd <= '0; tx_cnt <= '0;
            tx_busy <= 1'b0; tx_flt <= '0; tx_len <= '0;
            tx_cur_msg <= MSG_RSVD0; tx_cur_addr <= '0; tx_cur_data <= '0;
            tx_cur_we <= 1'b0; tx_cur_excl <= 1'b0;
            // the RX engine
            rx_active <= 1'b0; rx_flt <= '0; rx_pending <= 1'b0;
            rx_hdr_msg <= MSG_RSVD0; rx_hdr_addr <= '0;
            rx_hdr_we <= 1'b0; rx_hdr_excl <= 1'b0; rx_data <= '0;
            rx_msg <= MSG_RSVD0; rx_addr <= '0;
            rx_we <= 1'b0; rx_excl <= 1'b0; rx_line <= '0;
            // the L1-lite
            for (int ls = 0; ls < LITE_SETS; ls = ls + 1) begin
                lite_rr[ls] <= '0;
                for (int lw = 0; lw < LITE_WAYS; lw = lw + 1) begin
                    lite_valid[ls][lw] <= 1'b0;
                    lite_tag[ls][lw]   <= '0;
                    lite_data[ls][lw]  <= '0;
                end
            end
        end else begin
            // ── the TX queue + the serializer ──
            if (tx_push0) begin
                txq_msg[tx_wr]  <= iss0_msg;   txq_addr[tx_wr]  <= iss0_addr;
                txq_data[tx_wr] <= iss0_data;  txq_we[tx_wr]    <= iss0_we;
                txq_excl[tx_wr] <= iss0_excl;
                tx_wr <= tx_wr + 1'b1;
            end
            if (tx_push1) begin
                txq_msg[tx_wr + 1'b1]  <= iss1_msg;
                txq_addr[tx_wr + 1'b1] <= iss1_addr;
                txq_data[tx_wr + 1'b1] <= iss1_data;
                txq_we[tx_wr + 1'b1]   <= iss1_we;
                txq_excl[tx_wr + 1'b1] <= iss1_excl;
                // two entries were written: the pointer advances by TWO.
                // (2'b1 is the value 1 - the pointer is 2 bits wide, so
                // tx_wr + 2'b1 would advance by one and overwrite slot 0.)
                tx_wr <= tx_wr + 2'd2;
            end
            if (tx_pop) tx_rd <= tx_rd + 1'b1;
            tx_cnt <= tx_cnt + (tx_push0 ? 3'd1 : 3'd0)
                             + (tx_push1 ? 3'd1 : 3'd0)
                             - (tx_pop  ? 3'd1 : 3'd0);

            if (!tx_busy) begin
                if (tx_cnt > 3'd0) begin
                    tx_busy <= 1'b1;
                    tx_flt  <= 4'd0;
                    tx_cur_msg  <= txq_msg[tx_rd];
                    tx_cur_addr <= txq_addr[tx_rd];
                    tx_cur_data <= txq_data[tx_rd];
                    tx_cur_we   <= txq_we[tx_rd];
                    tx_cur_excl <= txq_excl[tx_rd];
                    tx_len      <= msg_to_len(msg_type_t'(txq_msg[tx_rd]));
                end
            end else if (tx_pop) begin
                tx_busy <= 1'b0;
                tx_flt  <= 4'd0;
            end else begin
                tx_flt <= tx_flt + 4'd1;
            end

            // ── the RX reassembly ──
            if (noc_rsp_valid) begin
                if (!rx_active) begin
                    if (noc_rsp_flit[HDR_HEAD]) begin
                        rx_hdr_msg  <= msg_type_t'(noc_rsp_flit[HDR_MSG_HI:HDR_MSG_LO]);
                        rx_hdr_addr <= noc_rsp_flit[HDR_ADDR_HI:HDR_ADDR_LO];
                        rx_hdr_we   <= noc_rsp_flit[HDR_WE];
                        rx_hdr_excl <= noc_rsp_flit[HDR_EXCL];
                        if (noc_rsp_flit[HDR_LEN_HI:HDR_LEN_LO] == 6'd1) begin
                            rx_msg  <= msg_type_t'(noc_rsp_flit[HDR_MSG_HI:HDR_MSG_LO]);
                            rx_addr <= noc_rsp_flit[HDR_ADDR_HI:HDR_ADDR_LO];
                            rx_we   <= noc_rsp_flit[HDR_WE];
                            rx_excl <= noc_rsp_flit[HDR_EXCL];
                            rx_line <= '0;
                        end else begin
                            rx_active <= 1'b1;
                            rx_flt    <= 4'd1;
                        end
                    end
                end else begin
                    if (rx_flt == 4'd8) begin
                        rx_active <= 1'b0;
                        rx_msg  <= rx_hdr_msg;
                        rx_addr <= rx_hdr_addr;
                        rx_we   <= rx_hdr_we;
                        rx_excl <= rx_hdr_excl;
                        rx_line <= {noc_rsp_flit[63:0], rx_data[447:0]};
                    end else begin
                        case (rx_flt)
                            4'd1: rx_data[ 63:  0] <= noc_rsp_flit[63:0];
                            4'd2: rx_data[127: 64] <= noc_rsp_flit[63:0];
                            4'd3: rx_data[191:128] <= noc_rsp_flit[63:0];
                            4'd4: rx_data[255:192] <= noc_rsp_flit[63:0];
                            4'd5: rx_data[319:256] <= noc_rsp_flit[63:0];
                            4'd6: rx_data[383:320] <= noc_rsp_flit[63:0];
                            4'd7: rx_data[447:384] <= noc_rsp_flit[63:0];
                            default: ;
                        endcase
                        rx_flt <= rx_flt + 4'd1;
                    end
                end
            end
            if (rx_publish) begin
                rx_pending <= 1'b1;
            end else if (dispatch) begin
                rx_pending <= 1'b0;
            end

            // ── the L1-lite array ──
            if (dispatch) begin
                case (rx_msg)
                    MSG_DATA: if (data_hit) begin
                        if (lite_hit) begin
                            // the line is already resident: refresh it
                            lite_data[lite_set_of(rx_addr)][lite_hit_way] <= rx_line;
                        end else begin
                            // the fill: the line becomes resident (clean)
                            lite_valid[lite_set_of(rx_addr)][lite_install_way] <= 1'b1;
                            lite_tag[lite_set_of(rx_addr)][lite_install_way]   <= rx_addr;
                            lite_data[lite_set_of(rx_addr)][lite_install_way]  <= rx_line;
                            // the next victim is the OTHER way (the older one)
                            lite_rr[lite_set_of(rx_addr)] <= ~lite_install_way;
                        end
                    end
                    MSG_INV: if (lite_hit) begin
                        // the copy is invalidated
                        lite_valid[lite_set_of(rx_addr)][lite_hit_way] <= 1'b0;
                    end
                    default: ;
                endcase
            end
            if (ack_hit && lite_hit) begin
                // the DMA wrote the line: its L1-lite copy is stale
                lite_valid[lite_set_of(rx_addr)][lite_hit_way] <= 1'b0;
            end

            // ── the register writes ──
            if (reg_valid && reg_ready && reg_we && reg_sel_ok) begin
                case (reg_sel)
                    REG_SRC_LO: ch_src[ch_sel] <= reg_wdata;
                    REG_DST_LO: ch_dst[ch_sel] <= reg_wdata;
                    REG_LEN:    ch_len[ch_sel] <= reg_wdata;
                    REG_CTRL:   begin
                        ch_ctrl[ch_sel] <= reg_wdata;
                        if (reg_wdata[1]) begin
                            // abort: stop the channel where it is
                            ch_busy[ch_sel]  <= 1'b0;
                            ch_done[ch_sel]  <= 1'b0;
                            ch_state[ch_sel] <= CH_IDLE;
                            if (owner_valid && (owner_ch == ch_sel)) owner_valid <= 1'b0;
                        end else if (reg_wdata[0] && !ch_busy[ch_sel]) begin
                            // start
                            if (!engine_on) begin
                                // gated off: the start is ignored
                            end else if (len_bad[ch_sel]) begin
                                ch_error[ch_sel] <= 1'b1;
                                ch_done[ch_sel]  <= 1'b0;
                                ch_busy[ch_sel]  <= 1'b0;
                                ch_state[ch_sel] <= CH_IDLE;
                            end else begin
                                ch_busy[ch_sel]  <= 1'b1;
                                ch_done[ch_sel]  <= 1'b0;
                                ch_error[ch_sel] <= 1'b0;
                                ch_state[ch_sel] <= CH_PEND;
                            end
                        end
                    end
                    default: ;    // STATUS and COUNT are read-only
                endcase
            end

            // ── the grant of the shared data path ──
            if (grant_valid) begin
                owner_valid         <= 1'b1;
                owner_ch            <= grant_ch;
                path_rr             <= ~grant_ch;
                ch_state[grant_ch]  <= CH_RD_REQ;
            end

            // ── the owner's FSM ──
            for (int c = 0; c < NCH; c++) begin
                if (is_owner[c]) begin
                    case (ch_state[c])
                        CH_RD_REQ:  if (COHERENCE_EN ? eng_pushed
                                                     : (rd_valid && rd_ready))
                                        ch_state[c] <= CH_RD_WAIT;
                        CH_RD_WAIT: if (COHERENCE_EN ? data_hit : rd_rvalid) begin
                                        line_buf    <= COHERENCE_EN ? rx_line : rd_rdata;
                                        ch_state[c] <= CH_WR_REQ;
                                    end
                        CH_WR_REQ:  if (COHERENCE_EN ? eng_pushed
                                                     : (wr_valid && wr_ready))
                                        ch_state[c] <= CH_WR_WAIT;
                        CH_WR_WAIT: if (COHERENCE_EN ? ack_hit : wr_ack) begin
                                        ch_count[c] <= ch_count[c] + 16'd1;
                                        ch_done[c]  <= 1'b1;
                                        ch_busy[c]  <= 1'b0;
                                        ch_state[c] <= CH_IDLE;
                                        owner_valid <= 1'b0;
                                    end
                        default: ;
                    endcase
                end
            end
        end
    end

    // ── the status outputs ───────────────────────────────────────────────────
    assign status_o[0] = {5'b0, ch_error[0], ch_done[0], ch_busy[0]};
    assign status_o[1] = {5'b0, ch_error[1], ch_done[1], ch_busy[1]};
    assign count_o[0]  = ch_count[0];
    assign count_o[1]  = ch_count[1];

`ifndef SYNTHESIS
    // ── Assertion A_B4_NO_DMA_2X2 ───────────────────────────────────────────
    // B4: the DMA tile is the 16th tile of a 4x4 mesh, so a DMA engine that
    // is enabled in a 2x2 build (TILE_COUNT_P != 16) is a ruling violation.
    // Assertion ID: A_B4_NO_DMA_2X2
    logic b4_fired;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            b4_fired   <= 1'b0;
            gate_fired <= 1'b0;
        end else begin
            if (b4_violation && !b4_fired) begin
                b4_fired   <= 1'b1;
                gate_fired <= 1'b1;
                assert (!b4_violation)
                    else $error("[A_B4_NO_DMA_2X2] DMA enabled with TILE_COUNT_P=%0d (not 16) - ruling B4 violation",
                                TILE_COUNT_P);
            end
        end
    end
`else
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            gate_fired <= 1'b0;
        end else if (b4_violation) begin
            gate_fired <= 1'b1;
        end
    end
`endif

endmodule
`endif
