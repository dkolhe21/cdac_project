// dma_tile.sv — the DMA device tile's engine core (WP §3.11, ruling B4).
//
// SCOPE (step 6.2): the DMA ENGINE CORE only - the two-channel copy engine
// and its memory-mapped register file. The NoC / coherence wrapper is NOT
// part of this step: WP §3.11 "Coherence" (DMA_WRITE serviced as a GETM,
// DMA_ACK, the DMA L1-lite) is a later work order. This module is a plain
// line-granular copy engine over an explicit request/ack port; the bench
// wires that port to two l2_bank instances. The tile itself has no L2 bank,
// no directory and no memory tap (WP §3.11 "Structure").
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
    parameter int TILE_COUNT_P = TILE_COUNT
) (
    input  logic clk,
    input  logic rst_n,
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
    // status
    output logic [1:0][7:0]  status_o,
    output logic [1:0][15:0] count_o,
    output logic             gate_fired
);

    // ── the register map ─────────────────────────────────────────────────────
    localparam int NCH        = 2;
    localparam int CH_STRIDE  = 32'h20;    // channel 1 base (see the header)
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
        if (engine_on && owner_valid) begin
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
        end else begin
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
                        CH_RD_REQ:  if (rd_valid && rd_ready)
                                        ch_state[c] <= CH_RD_WAIT;
                        CH_RD_WAIT: if (rd_rvalid) begin
                                        line_buf    <= rd_rdata;
                                        ch_state[c] <= CH_WR_REQ;
                                    end
                        CH_WR_REQ:  if (wr_valid && wr_ready)
                                        ch_state[c] <= CH_WR_WAIT;
                        CH_WR_WAIT: if (wr_ack) begin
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
