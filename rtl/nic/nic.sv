// nic.sv — the tile's Network Interface Controller (WP §3.5, §3.8).
//
// Packetisation (TX), reassembly (RX), the message-class -> VC mapping and the
// per-VC credit counters.
//
// DEVIATIONS FROM THE STEP TEXT (resolved in favour of the white paper and the
// frozen tile_pkg — see the task note):
//   (a) A GETS is a ONE-flit control message (LEN=1, HEAD=1, TAIL=1). The
//       nine-flit packet (LEN=9, header + 8 body) belongs to the cache-line
//       class (PUTM/DATA/DATAFWD). tile_pkg::msg_to_len() is the single source
//       of truth for both, and a GETS with LEN=9 would trip the mux's length
//       check (rtl/tile/intra_tile_mux.sv:150).
//   (b) The TAIL bit is set ONLY on a single-flit packet (§3.8: "Set only on
//       single-flit packets (head = tail = 1)"). A body flit is pure payload:
//       the last body flit carries NO tail bit; the header's LEN field
//       delimits the packet.
//
// Contract:
//   * VC: the VC index is assigned here, from the message class
//     (tile_pkg::msg_to_vc), and no router changes it (§3.5). The header's VC
//     field is a CHECKED field (§3.8): it is compared with the class and a
//     mismatch sets vc_mismatch_o.
//   * Credits: one 4-bit counter per VC, reset to 4 (the downstream FIFO
//     depth), decremented on every flit actually transmitted on that VC,
//     incremented by a credit-return pulse (saturating at 4). A flit is only
//     transmitted when that VC's credit is non-zero (§3.5).
//   * TX/RX FIFOs: 4 flits per VC (§3.5).
//   * TX output arbitration: class priority RESP > INV > FWD > REQ (§3.5),
//     the same order the router uses.
//   * RX: the reassembled message is presented for ONE cycle (the local-tile
//     side has no msg_ready, so it cannot be held).
//   * The sticky flags len_mismatch_o / vc_mismatch_o report a protocol
//     violation; the offending packet is dropped, never repaired.
`ifndef NIC_SV
`define NIC_SV

module nic import tile_pkg::*; (
    input  logic clk,
    input  logic rst_n,
    input  logic [TILE_ID_W-1:0] tile_id,
    // ---- message input from the local tile (the L1 / the mux) ----
    input  logic        in_valid,
    output logic        in_ready,
    input  logic [3:0]  in_msg,
    input  logic [TILE_ID_W-1:0] in_dst,
    input  logic [ADDR_W-1:0] in_addr,
    input  logic [LINE_BITS-1:0] in_data,
    input  logic        in_we,
    input  logic        in_excl,
    // ---- flit output to the router's LOCAL port ----
    output logic        tx_valid,
    input  logic        tx_ready,
    output logic [FLIT_W-1:0] tx_flit,
    output logic [1:0]  tx_vc,
    // a credit returned by the router (a flit left the router's input FIFO)
    input  logic [NUM_VCS-1:0] credit_ret,
    // ---- flit input from the router's LOCAL output ----
    input  logic        rx_valid,
    output logic        rx_ready,
    input  logic [FLIT_W-1:0] rx_flit,
    input  logic [1:0]  rx_vc,
    // ---- reassembled message to the local tile ----
    output logic        msg_valid,
    output logic [3:0]  msg_msg,
    output logic [TILE_ID_W-1:0] msg_src,
    output logic [ADDR_W-1:0] msg_addr,
    output logic [LINE_BITS-1:0] msg_data,
    output logic        msg_we,
    output logic        msg_excl,
    // ---- status ----
    output logic [NUM_VCS-1:0][CREDIT_W-1:0] credit_o,
    output logic        len_mismatch_o,
    output logic        vc_mismatch_o
);

    // ── helpers ─────────────────────────────────────────────────────────────
    function automatic msg_type_t msg_of(input logic [FLIT_W-1:0] f);
        msg_of = msg_type_t'(f[HDR_MSG_HI:HDR_MSG_LO]);
    endfunction

    // The header flit of a packet. The VC field and the LEN field come from
    // tile_pkg: the class mapping and the packet length are never re-encoded
    // here (§3.5, §3.8).
    function automatic logic [FLIT_W-1:0] mk_hdr(
        input logic [3:0]          m,
        input logic [TILE_ID_W-1:0] dst,
        input logic [TILE_ID_W-1:0] src,
        input logic [ADDR_W-1:0]    a,
        input logic                 we,
        input logic                 excl);
        logic [1:0] vc;
        logic [5:0] len;
        vc  = msg_to_vc(msg_type_t'(m));
        len = msg_to_len(msg_type_t'(m));
        mk_hdr = '0;
        mk_hdr[HDR_DEST_HI:HDR_DEST_LO] = {{(8-TILE_ID_W){1'b0}}, dst};
        mk_hdr[HDR_SRC_HI:HDR_SRC_LO]   = {{(8-TILE_ID_W){1'b0}}, src};
        mk_hdr[HDR_MSG_HI:HDR_MSG_LO]   = m;
        mk_hdr[HDR_VC_HI:HDR_VC_LO]     = vc;
        mk_hdr[HDR_HEAD]                = 1'b1;
        mk_hdr[HDR_TAIL]                = (len == 6'd1);   // only a 1-flit packet
        mk_hdr[HDR_WE]                  = we;
        mk_hdr[HDR_EXCL]                = excl;
        mk_hdr[HDR_LEN_HI:HDR_LEN_LO]   = len;
        mk_hdr[HDR_ADDR_HI:HDR_ADDR_LO] = a;
    endfunction

    // ── TX: one 4-flit FIFO per VC + a single packet serialiser ────────────
    localparam int TXD = VC_DEPTH;          // 4 flits per VC FIFO (§3.5)

    logic [FLIT_W-1:0] txf [NUM_VCS][TXD];
    logic [1:0]        tx_wr [NUM_VCS];
    logic [1:0]        tx_rd [NUM_VCS];
    logic [2:0]        tx_cnt [NUM_VCS];

    logic              tx_busy;              // a message is being serialised
    logic [3:0]        tx_msg;
    logic [TILE_ID_W-1:0] tx_dst;
    logic [ADDR_W-1:0] tx_addr;
    logic [LINE_BITS-1:0] tx_data;
    logic              tx_we, tx_excl;
    logic [1:0]        tx_cur_vc;            // the class VC of that message
    logic [5:0]        tx_len;               // its packet length in flits
    logic [5:0]        tx_idx;               // next flit: 0 = header, 1..8 body

    logic [FLIT_W-1:0] tx_push_flit;
    logic              tx_push;              // the serialiser pushes a flit
    logic              tx_fire;              // a flit left the NIC

    // ── credits (one 4-bit counter per VC) ─────────────────────────────────
    logic [NUM_VCS-1:0][CREDIT_W-1:0] credit;
    logic [NUM_VCS-1:0][CREDIT_W-1:0] credit_next;

    // ── RX: one 4-flit FIFO per VC + one packet reassembler ─────────────────
    localparam int RXD = VC_DEPTH;          // 4 flits per VC FIFO (§3.5)
    localparam int ACC_W = LINE_BITS - 64;  // 448: the words received so far

    logic [FLIT_W-1:0] rxf [NUM_VCS][RXD];
    logic [1:0]        rx_wr [NUM_VCS];
    logic [1:0]        rx_rd [NUM_VCS];
    logic [2:0]        rx_cnt [NUM_VCS];

    logic              rx_active;            // a packet is being reassembled
    logic              rx_drop;              // ... or dropped (bad header)
    logic [1:0]        rx_cur_vc;            // the VC of that packet
    logic [5:0]        rx_rem;               // body flits still expected
    logic [3:0]        rx_msg;
    logic [TILE_ID_W-1:0] rx_src;
    logic [ADDR_W-1:0] rx_addr;
    logic              rx_we, rx_excl;
    logic [ACC_W-1:0]   rx_acc;              // the line being assembled

    logic [1:0]        rx_pop_vc;
    logic              rx_pop;
    logic [FLIT_W-1:0] rx_pop_flit;

    logic              tx_vc_bad_q;          // sticky: the TX header's VC field
    logic              rx_vc_bad_q;          // sticky: the RX VC mismatch

    // ── TX flit generation ──────────────────────────────────────────────────
    // Body flits are pure payload: no framing bits at all (§3.8). Body flit 1
    // carries data[63:0] ... body flit 8 carries data[511:448].
    always_comb begin
        tx_push_flit = '0;
        if (tx_idx == 6'd0) begin
            tx_push_flit = mk_hdr(tx_msg, tx_dst, tile_id, tx_addr,
                                  tx_we, tx_excl);
        end else begin
            case (tx_idx)
                6'd1: tx_push_flit = tx_data[ 63:  0];
                6'd2: tx_push_flit = tx_data[127: 64];
                6'd3: tx_push_flit = tx_data[191:128];
                6'd4: tx_push_flit = tx_data[255:192];
                6'd5: tx_push_flit = tx_data[319:256];
                6'd6: tx_push_flit = tx_data[383:320];
                6'd7: tx_push_flit = tx_data[447:384];
                6'd8: tx_push_flit = tx_data[511:448];
                default: ;
            endcase
        end
    end

    // A flit is pushed into its VC FIFO only when that FIFO has room.
    assign tx_push = tx_busy && (tx_cnt[tx_cur_vc] < 3'd4);

    // ── TX output: the head of the selected VC's FIFO ───────────────────────
    // Class priority RESP > INV > FWD > REQ (§3.5).
    always_comb begin
        if      (tx_cnt[VC_RESP] != 3'd0) tx_vc = VC_RESP;
        else if (tx_cnt[VC_INV]  != 3'd0) tx_vc = VC_INV;
        else if (tx_cnt[VC_FWD]  != 3'd0) tx_vc = VC_FWD;
        else                               tx_vc = VC_REQ;
    end
    assign tx_flit  = txf[tx_vc][tx_rd[tx_vc]];
    // A flit is transmitted only when a credit is available (§3.5).
    assign tx_valid = (tx_cnt[tx_vc] != 3'd0) && (credit[tx_vc] != CREDIT_W'(0));
    assign tx_fire  = tx_valid && tx_ready;

    assign in_ready = !tx_busy;

    // ── credits ─────────────────────────────────────────────────────────────
    // Decrement on a transmission, increment on a credit-return pulse,
    // saturating at the downstream FIFO depth (4).
    always_comb begin
        for (int v = 0; v < NUM_VCS; v++) begin
            credit_next[v] = credit[v];
            if (tx_fire && (tx_vc == 2'(v)))
                credit_next[v] = credit_next[v] - CREDIT_W'(1);
            if (credit_ret[v] && (credit_next[v] < CREDIT_W'(VC_DEPTH)))
                credit_next[v] = credit_next[v] + CREDIT_W'(1);
        end
    end
    assign credit_o = credit;

    // ── RX input ────────────────────────────────────────────────────────────
    assign rx_ready = (rx_cnt[rx_vc] < 3'd4);

    // The reassembler pops one flit per cycle. A packet is contiguous on its
    // VC, so a packet in progress pins the reassembler to that VC; when the
    // reassembler is idle it starts the highest-priority VC that has data.
    always_comb begin
        rx_pop_vc = VC_REQ;
        rx_pop    = 1'b0;
        if (rx_active || rx_drop) begin
            if (rx_cnt[rx_cur_vc] != 3'd0) begin
                rx_pop_vc = rx_cur_vc;
                rx_pop    = 1'b1;
            end
        end else begin
            if      (rx_cnt[VC_RESP] != 3'd0) begin rx_pop_vc = VC_RESP; rx_pop = 1'b1; end
            else if (rx_cnt[VC_INV]  != 3'd0) begin rx_pop_vc = VC_INV;  rx_pop = 1'b1; end
            else if (rx_cnt[VC_FWD]  != 3'd0) begin rx_pop_vc = VC_FWD;  rx_pop = 1'b1; end
            else if (rx_cnt[VC_REQ]  != 3'd0) begin rx_pop_vc = VC_REQ;  rx_pop = 1'b1; end
        end
    end
    assign rx_pop_flit = rxf[rx_pop_vc][rx_rd[rx_pop_vc]];

    // ── TX state ────────────────────────────────────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_busy   <= 1'b0;
            tx_msg    <= '0;
            tx_dst    <= '0;
            tx_addr   <= '0;
            tx_data   <= '0;
            tx_we     <= 1'b0;
            tx_excl   <= 1'b0;
            tx_cur_vc <= VC_REQ;
            tx_len    <= 6'd1;
            tx_idx    <= 6'd0;
            tx_vc_bad_q <= 1'b0;
            for (int v = 0; v < NUM_VCS; v++) begin
                tx_wr[v] <= '0;
                tx_rd[v] <= '0;
                tx_cnt[v] <= '0;
                credit[v] <= CREDIT_W'(VC_DEPTH);
            end
        end else begin
            // ---- accept a message and packetise it ----
            if (in_valid && in_ready) begin
                tx_busy   <= 1'b1;
                tx_msg    <= in_msg;
                tx_dst    <= in_dst;
                tx_addr   <= in_addr;
                tx_data   <= in_data;
                tx_we     <= in_we;
                tx_excl   <= in_excl;
                tx_cur_vc <= msg_to_vc(msg_type_t'(in_msg));
                tx_len    <= msg_to_len(msg_type_t'(in_msg));
                tx_idx    <= 6'd0;
            end else if (tx_push) begin
                txf[tx_cur_vc][tx_wr[tx_cur_vc]] <= tx_push_flit;
                tx_wr[tx_cur_vc] <= tx_wr[tx_cur_vc] + 1'b1;
                // the VC field of the header is a checked field (§3.8): it must
                // equal the class of the message it carries
                if (tx_idx == 6'd0 &&
                    (tx_push_flit[HDR_VC_HI:HDR_VC_LO] !=
                     msg_to_vc(msg_type_t'(tx_push_flit[HDR_MSG_HI:HDR_MSG_LO]))))
                    tx_vc_bad_q <= 1'b1;
                if (tx_idx + 6'd1 >= tx_len) begin
                    tx_busy <= 1'b0;
                end else begin
                    tx_idx <= tx_idx + 6'd1;
                end
            end

            // ---- the FIFO counts: a push and a pop may hit the same VC ----
            for (int v = 0; v < NUM_VCS; v++) begin
                tx_cnt[v] <= tx_cnt[v]
                           + ((tx_push && (tx_cur_vc == 2'(v))) ? 3'd1 : 3'd0)
                           - ((tx_fire && (tx_vc == 2'(v)))     ? 3'd1 : 3'd0);
            end
            if (tx_fire) tx_rd[tx_vc] <= tx_rd[tx_vc] + 1'b1;

            // ---- the credits ----
            for (int v = 0; v < NUM_VCS; v++) credit[v] <= credit_next[v];
        end
    end

    // ── RX state ────────────────────────────────────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_active  <= 1'b0;
            rx_drop    <= 1'b0;
            rx_cur_vc  <= VC_REQ;
            rx_rem     <= 6'd0;
            rx_msg     <= '0;
            rx_src     <= '0;
            rx_addr    <= '0;
            rx_we      <= 1'b0;
            rx_excl    <= 1'b0;
            rx_acc     <= '0;
            rx_vc_bad_q <= 1'b0;
            len_mismatch_o <= 1'b0;
            msg_valid  <= 1'b0;
            msg_msg    <= '0;
            msg_src    <= '0;
            msg_addr   <= '0;
            msg_data   <= '0;
            msg_we     <= 1'b0;
            msg_excl   <= 1'b0;
            for (int v = 0; v < NUM_VCS; v++) begin
                rx_wr[v]  <= '0;
                rx_rd[v]  <= '0;
                rx_cnt[v] <= '0;
            end
        end else begin
            msg_valid <= 1'b0;

            // ---- the RX FIFO ----
            if (rx_valid && rx_ready) begin
                rxf[rx_vc][rx_wr[rx_vc]] <= rx_flit;
                rx_wr[rx_vc] <= rx_wr[rx_vc] + 1'b1;
            end
            for (int v = 0; v < NUM_VCS; v++) begin
                rx_cnt[v] <= rx_cnt[v]
                           + ((rx_valid && rx_ready && (rx_vc == 2'(v))) ? 3'd1 : 3'd0)
                           - ((rx_pop && (rx_pop_vc == 2'(v)))             ? 3'd1 : 3'd0);
            end
            if (rx_pop) rx_rd[rx_pop_vc] <= rx_rd[rx_pop_vc] + 1'b1;

            // ---- the reassembler ----
            if (rx_pop) begin
                if (!rx_active && !rx_drop) begin
                    // a packet starts at a HEAD flit
                    if (rx_pop_flit[HDR_HEAD]) begin
                        if ((rx_pop_vc != msg_to_vc(msg_of(rx_pop_flit))) ||
                            (rx_pop_flit[HDR_VC_HI:HDR_VC_LO] !=
                             msg_to_vc(msg_of(rx_pop_flit)))) begin
                            // the VC sideband or the header's VC field does not
                            // match the class: drop the packet (§3.8)
                            rx_vc_bad_q <= 1'b1;
                            rx_drop     <= 1'b1;
                            rx_cur_vc   <= rx_pop_vc;
                            rx_rem      <= (rx_pop_flit[HDR_LEN_HI:HDR_LEN_LO] > 6'd1)
                                          ? (rx_pop_flit[HDR_LEN_HI:HDR_LEN_LO] - 6'd1)
                                          : 6'd0;
                        end else if (rx_pop_flit[HDR_LEN_HI:HDR_LEN_LO] !=
                                     msg_to_len(msg_of(rx_pop_flit))) begin
                            // the length does not match the message class: drop
                            // the packet (§3.8)
                            len_mismatch_o <= 1'b1;
                            rx_drop        <= 1'b1;
                            rx_cur_vc      <= rx_pop_vc;
                            rx_rem         <= (rx_pop_flit[HDR_LEN_HI:HDR_LEN_LO] > 6'd1)
                                           ? (rx_pop_flit[HDR_LEN_HI:HDR_LEN_LO] - 6'd1)
                                           : 6'd0;
                        end else if (rx_pop_flit[HDR_LEN_HI:HDR_LEN_LO] == 6'd1) begin
                            // a one-flit message: deliver it now
                            msg_valid <= 1'b1;
                            msg_msg   <= msg_of(rx_pop_flit);
                            msg_src   <= rx_pop_flit[HDR_SRC_LO +: TILE_ID_W];
                            msg_addr  <= rx_pop_flit[HDR_ADDR_HI:HDR_ADDR_LO];
                            msg_data  <= '0;
                            msg_we    <= rx_pop_flit[HDR_WE];
                            msg_excl  <= rx_pop_flit[HDR_EXCL];
                        end else begin
                            // a line packet: collect its body flits. The body
                            // flits are pure payload; their bit 41 may be set,
                            // so they are never re-examined for a HEAD bit.
                            rx_active <= 1'b1;
                            rx_cur_vc <= rx_pop_vc;
                            rx_rem    <= rx_pop_flit[HDR_LEN_HI:HDR_LEN_LO] - 6'd1;
                            rx_msg    <= msg_of(rx_pop_flit);
                            rx_src    <= rx_pop_flit[HDR_SRC_LO +: TILE_ID_W];
                            rx_addr   <= rx_pop_flit[HDR_ADDR_HI:HDR_ADDR_LO];
                            rx_we     <= rx_pop_flit[HDR_WE];
                            rx_excl   <= rx_pop_flit[HDR_EXCL];
                            rx_acc    <= '0;
                        end
                    end
                    // a flit without a HEAD bit and without a packet in
                    // progress is not part of any packet: ignore it
                end else if (rx_active) begin
                    if (rx_rem <= 6'd1) begin
                        // the last body flit: the line is complete
                        msg_valid <= 1'b1;
                        msg_msg   <= rx_msg;
                        msg_src   <= rx_src;
                        msg_addr  <= rx_addr;
                        msg_data  <= {rx_pop_flit[63:0], rx_acc};
                        msg_we    <= rx_we;
                        msg_excl  <= rx_excl;
                        rx_active <= 1'b0;
                    end else begin
                        rx_acc <= {rx_pop_flit[63:0], rx_acc[ACC_W-1:64]};
                        rx_rem <= rx_rem - 6'd1;
                    end
                end else begin
                    // dropping a bad packet: consume its remaining flits so
                    // the reassembler stays in sync with the wire
                    if (rx_rem <= 6'd1) rx_drop <= 1'b0;
                    else               rx_rem <= rx_rem - 6'd1;
                end
            end
        end
    end

    // the sticky VC-mismatch flags of both directions
    assign vc_mismatch_o = tx_vc_bad_q | rx_vc_bad_q;

endmodule
`endif
