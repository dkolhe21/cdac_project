// intra_tile_mux.sv — packet-atomic intra-tile mux (step 2.3).
//
// Four per-VC lanes (VC_REQ, VC_FWD, VC_RESP, VC_INV). One flit FIFO per
// (source, VC). The lane of a packet is the class of its HEAD message
// (msg_to_vc) - the same rule the senders use to fill the header VC field
// (rtl/l1/l1_mesi_ctrl.sv:134) and the same rule dir_ctrl uses for its
// per-VC mailboxes (rtl/directory/dir_ctrl.sv:813); the body flits inherit
// the lane of their HEAD.
//
// A packet starts only at a HEAD flit. Its route is the header DEST field
// compared with this tile (home_decode): DEST != TILE_ID -> NIC, DEST ==
// TILE_ID -> the directory for a request-class message, the L1 for a
// holder-class message. The address is never decoded. The route is held by
// the output lock until the packet ends, so two packets never interleave on
// one output. Lane order: RESP > INV > FWD > REQ; the source is picked
// round-robin per lane.
//
// Packet framing: the length comes from the header LEN field - one flit when
// LEN==1, otherwise LINE_PKT_LEN - which is the rule dir_ctrl uses to
// reassemble a message (rtl/directory/dir_ctrl.sv:751). The TAIL bit is only
// meaningful in a header: the frozen senders set it exactly for one-flit
// messages (rtl/l1/l1_mesi_ctrl.sv:136) and a body flit carries raw line
// data, so its framing bits cannot be read as framing (setting or clearing
// bit 40 of a body flit would corrupt the line dir_ctrl assembles).
//
// Sticky flags: ovf_l1 / ovf_dir / ovf_nic (a source FIFO was full) and
// len_mismatch (HDR_LEN != msg_to_len(type)). The mux flags, it never
// repairs. The length check applies to packet HEADERS only (Q32): a body
// flit carries raw line data, so its bit 41 is data, not framing.
//
// Directory metering: dir_ctrl has no ready and does not export a per-VC
// ready, so the mux counts the messages it has handed over and stops a lane
// at dir_ctrl's RXQ_DEPTH (4, rtl/directory/dir_ctrl.sv:103). Step 3.1.2
// wires dir_ctrl's per-VC mailbox occupancy (rx_vc_occ_o, R-A): a lane's
// credit is released as soon as that VC's mailbox is empty, i.e. the
// directory has consumed the head message of that VC. The credit is per VC,
// not global (Q28's residual gap: the old global-empty bit held a lane whose
// own mailbox was already empty).
`ifndef INTRA_TILE_MUX_SV
`define INTRA_TILE_MUX_SV

module intra_tile_mux import tile_pkg::*; #(
    parameter bit [TILE_ID_W-1:0] TILE_ID = '0
) (
    input  logic                  clk,
    input  logic                  rst_n,
    // L1 side (source for requests, sink for responses)
    input  logic                  l1_req_valid,
    input  logic [FLIT_W-1:0]     l1_req_flit,
    output logic                  l1_req_ready,
    output logic                  l1_rsp_valid,
    output logic [FLIT_W-1:0]     l1_rsp_flit,
    input  logic                  l1_rsp_ready,
    // Directory side (sink for local requests, source for responses)
    output logic                  dir_req_valid,
    output logic [FLIT_W-1:0]     dir_req_flit,
    input  logic                  dir_req_ready,
    input  logic                  dir_rsp_valid,
    input  logic [FLIT_W-1:0]     dir_rsp_flit,
    output logic                  dir_rsp_ready,
    input  logic [NUM_VCS-1:0][7:0] dir_rx_vc_occ,   // dir_ctrl.rx_vc_occ_o (R-A)
    input  logic                  dir_rx_oflow,    // dir_ctrl.rx_oflow_o
    // NIC side (remote)
    output logic                  nic_req_valid,
    output logic [FLIT_W-1:0]     nic_req_flit,
    input  logic                  nic_req_ready,
    input  logic                  nic_rsp_valid,
    input  logic [FLIT_W-1:0]     nic_rsp_flit,
    output logic                  nic_rsp_ready,
    // Status
    output logic [NUM_VCS-1:0]    ovf_l1,
    output logic [NUM_VCS-1:0]    ovf_dir,
    output logic [NUM_VCS-1:0]    ovf_nic,
    output logic [NUM_VCS-1:0]    len_mismatch,
    output logic                  rx_oflow          // dir flag passed through
);

    // The header DEST field is the package's 8-bit field (tile_pkg.sv:124); the
    // routing compares only its low TILE_ID_W bits (ruling AA: the high bits
    // are zero). All other header positions come from the package directly.

    // ---- sources ----------------------------------------------------------
    // MSRC_* (not SRC_*): the package already defines bank_src_e's SRC_L1.
    localparam logic [1:0] MSRC_L1  = 2'd0;
    localparam logic [1:0] MSRC_DIR = 2'd1;
    localparam logic [1:0] MSRC_NIC = 2'd2;
    localparam int NSRC     = 3;

    // One FIFO per (source, VC): four packets of nine flits.
    localparam int QDEPTH = 4 * LINE_PKT_LEN;   // 36 flits
    localparam int QAW    = $clog2(QDEPTH);     // 6: pointer runs 0..35
    localparam int DIR_RXQ_DEPTH = 4;           // dir_ctrl RXQ_DEPTH (dir_ctrl.sv:103)

    logic [FLIT_W-1:0] q_flit [NSRC][NUM_VCS][QDEPTH];
    logic              q_start[NSRC][NUM_VCS][QDEPTH];   // entry starts a packet
    logic [QAW-1:0]    q_wr   [NSRC][NUM_VCS];
    logic [QAW-1:0]    q_rd   [NSRC][NUM_VCS];
    logic [QAW:0]      q_cnt  [NSRC][NUM_VCS];

    localparam logic [QAW:0] QDEPTH_VAL = (QAW+1)'(QDEPTH);   // QDEPTH at counter width
    localparam logic [2:0]  DIR_RXQ_VAL = 3'(DIR_RXQ_DEPTH);

    // input framing state, per source
    logic       src_active [NSRC];             // a packet is being received
    logic [3:0] src_rem    [NSRC];             // flits still to come
    logic [1:0] src_lane   [NSRC];             // lane of that packet

    logic [NUM_VCS-1:0] ovf_l1_q, ovf_dir_q, ovf_nic_q, len_mismatch_q;

    logic [1:0] rr_src [NUM_VCS];              // round-robin source start per lane
    logic [2:0] dir_msg_out [NUM_VCS];         // messages handed to dir_ctrl per lane
    logic [NUM_VCS-1:0] dir_credit_ok;

    logic lock_dir, lock_nic, lock_l1;
    logic [1:0] lock_dir_vc, lock_nic_vc, lock_l1_vc;
    logic [1:0] lock_dir_src, lock_nic_src, lock_l1_src;
    logic [3:0] lock_dir_len, lock_nic_len, lock_l1_len;   // flits in the packet
    logic [3:0] lock_dir_cnt, lock_nic_cnt, lock_l1_cnt;   // flits sent so far

    logic sel_dir_valid, sel_nic_valid, sel_l1_valid;
    logic [1:0] sel_dir_vc, sel_nic_vc, sel_l1_vc;
    logic [1:0] sel_dir_src, sel_nic_src, sel_l1_src;
    logic [FLIT_W-1:0] sel_dir_flit, sel_nic_flit, sel_l1_flit;

    // A packet HEADER is the first flit of a packet: no packet from that
    // source is in flight and the flit carries the HEAD bit. A BODY flit is
    // raw line data (WP §3.8): its bit 41 is DATA, not framing, so the
    // length check must not read it (Q32). The mux already tracks "a packet
    // is being received" per source (src_active), so this is the same
    // predicate the queue uses to mark a packet start (q_start).
    logic hdr_l1, hdr_dir, hdr_nic;
    assign hdr_l1  = !src_active[MSRC_L1]  && l1_req_flit[HDR_HEAD];
    assign hdr_dir = !src_active[MSRC_DIR] && dir_rsp_flit[HDR_HEAD];
    assign hdr_nic = !src_active[MSRC_NIC] && nic_rsp_flit[HDR_HEAD];

    logic push_l1, push_dir, push_nic;
    logic pop_dir, pop_nic, pop_l1;
    logic [1:0] lane_l1, lane_dir, lane_nic;

    typedef enum logic [1:0] { T_DIR = 0, T_NIC = 1, T_L1 = 2 } target_t;

    // ---- helpers ----------------------------------------------------------
    function automatic msg_type_t msg_of(input logic [FLIT_W-1:0] f);
        msg_of = msg_type_t'(f[HDR_MSG_HI:HDR_MSG_LO]);
    endfunction

    // LLD-2: GETS, GETM, PUTS, PUTM, UNBLOCK, INVACK, DATAFWD, DMA_WRITE are
    // home-directory messages; INV, FWD_GETS, FWD_GETM, DATA, PUTACK, DMA_ACK
    // are holder messages.
    function automatic logic is_dir_msg(input msg_type_t m);
        case (m)
            MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM, MSG_UNBLOCK,
            MSG_INVACK, MSG_DATAFWD, MSG_DMA_WRITE: return 1'b1;
            default: return 1'b0;
        endcase
    endfunction

    function automatic logic [1:0] lane_of(input logic [FLIT_W-1:0] f);
        lane_of = msg_to_vc(msg_of(f));
    endfunction

    function automatic logic len_bad(input logic [FLIT_W-1:0] f);
        len_bad = (f[HDR_LEN_HI:HDR_LEN_LO] != msg_to_len(msg_of(f)));
    endfunction

    // packet length in flits: LEN==1 is a one-flit message, anything else is
    // a full line packet (dir_ctrl.sv:751)
    function automatic logic [3:0] pkt_len_of(input logic [FLIT_W-1:0] f);
        pkt_len_of = (f[HDR_LEN_HI:HDR_LEN_LO] == 6'd1) ? 4'd1 : 4'(LINE_PKT_LEN);
    endfunction

    function automatic logic [QAW-1:0] inc_ptr(input logic [QAW-1:0] p);
        inc_ptr = (p == QAW'(QDEPTH-1)) ? '0 : p + 1'b1;
    endfunction

    // round-robin over the three sources: 0 -> 1 -> 2 -> 0
    function automatic logic [1:0] next_src(input logic [1:0] s);
        next_src = (s == 2'd2) ? 2'd0 : s + 2'd1;
    endfunction

    function automatic target_t route_of(input logic [FLIT_W-1:0] f,
                                        input logic is_local);
        if (!is_local) return T_NIC;
        else if (is_dir_msg(msg_of(f))) return T_DIR;
        else return T_L1;
    endfunction

    // ---- queue heads and the home decode ----------------------------------
    logic [FLIT_W-1:0] head_flit [NSRC][NUM_VCS];
    logic              head_local[NSRC][NUM_VCS];

    generate
        for (genvar s = 0; s < NSRC; s++) begin : g_head
            for (genvar v = 0; v < NUM_VCS; v++) begin : g_head_vc
                assign head_flit[s][v] = q_flit[s][v][q_rd[s][v]];
                home_decode #(.TILE_ID(TILE_ID)) u_home (
                    .flit     (head_flit[s][v]),
                    .is_local (head_local[s][v]));
            end
        end
    endgenerate

    // ---- input side: lane assignment and latching -------------------------
    always_comb begin
        lane_l1  = (!src_active[MSRC_L1]  && l1_req_flit[HDR_HEAD])  ? lane_of(l1_req_flit)  : src_lane[MSRC_L1];
        lane_dir = (!src_active[MSRC_DIR] && dir_rsp_flit[HDR_HEAD]) ? lane_of(dir_rsp_flit) : src_lane[MSRC_DIR];
        lane_nic = (!src_active[MSRC_NIC] && nic_rsp_flit[HDR_HEAD]) ? lane_of(nic_rsp_flit) : src_lane[MSRC_NIC];
        push_l1  = l1_req_valid  && (q_cnt[MSRC_L1][lane_l1]  != QDEPTH_VAL);
        push_dir = dir_rsp_valid && (q_cnt[MSRC_DIR][lane_dir] != QDEPTH_VAL);
        push_nic = nic_rsp_valid && (q_cnt[MSRC_NIC][lane_nic] != QDEPTH_VAL);
    end

    assign l1_req_ready  = (q_cnt[MSRC_L1][lane_l1]  != QDEPTH_VAL);
    assign dir_rsp_ready = (q_cnt[MSRC_DIR][lane_dir] != QDEPTH_VAL);
    assign nic_rsp_ready = (q_cnt[MSRC_NIC][lane_nic] != QDEPTH_VAL);

    // ---- output side: lane priority and source round-robin ----------------
    // lane order: RESP > INV > FWD > REQ
    localparam logic [7:0] VC_PRIO = {VC_RESP, VC_INV, VC_FWD, VC_REQ};

    always_comb begin
        sel_dir_valid = 1'b0; sel_dir_vc = '0; sel_dir_src = '0; sel_dir_flit = '0;
        sel_nic_valid = 1'b0; sel_nic_vc = '0; sel_nic_src = '0; sel_nic_flit = '0;
        sel_l1_valid  = 1'b0; sel_l1_vc  = '0; sel_l1_src  = '0; sel_l1_flit  = '0;

        // a locked output keeps the packet it started
        if (lock_dir) begin
            sel_dir_valid = (q_cnt[lock_dir_src][lock_dir_vc] != 0);
            sel_dir_vc    = lock_dir_vc;
            sel_dir_src   = lock_dir_src;
            sel_dir_flit  = head_flit[lock_dir_src][lock_dir_vc];
        end
        if (lock_nic) begin
            sel_nic_valid = (q_cnt[lock_nic_src][lock_nic_vc] != 0);
            sel_nic_vc    = lock_nic_vc;
            sel_nic_src   = lock_nic_src;
            sel_nic_flit  = head_flit[lock_nic_src][lock_nic_vc];
        end
        if (lock_l1) begin
            sel_l1_valid = (q_cnt[lock_l1_src][lock_l1_vc] != 0);
            sel_l1_vc    = lock_l1_vc;
            sel_l1_src   = lock_l1_src;
            sel_l1_flit  = head_flit[lock_l1_src][lock_l1_vc];
        end

        for (int k = 0; k < NUM_VCS; k++) begin
            logic [1:0] vc;
            vc = VC_PRIO[2*k +: 2];
            for (int i = 0; i < NSRC; i++) begin
                int src;
                target_t rt;
                src = (int'(rr_src[vc]) + i) % NSRC;
                rt  = T_NIC;
                if (q_cnt[src][vc] != 0 && q_start[src][vc][q_rd[src][vc]]) begin
                    rt = route_of(head_flit[src][vc], head_local[src][vc]);
                    if (rt == T_DIR) begin
                        if (!lock_dir && !sel_dir_valid && dir_credit_ok[vc]) begin
                            sel_dir_valid = 1'b1;
                            sel_dir_src   = src[1:0];
                            sel_dir_vc    = vc[1:0];
                            sel_dir_flit  = head_flit[src][vc];
                        end
                    end else if (rt == T_NIC) begin
                        if (!lock_nic && !sel_nic_valid) begin
                            sel_nic_valid = 1'b1;
                            sel_nic_src   = src[1:0];
                            sel_nic_vc    = vc[1:0];
                            sel_nic_flit  = head_flit[src][vc];
                        end
                    end else begin
                        if (!lock_l1 && !sel_l1_valid) begin
                            sel_l1_valid = 1'b1;
                            sel_l1_src   = src[1:0];
                            sel_l1_vc    = vc[1:0];
                            sel_l1_flit  = head_flit[src][vc];
                        end
                    end
                end
            end
        end
    end

    always_comb begin
        for (int v = 0; v < NUM_VCS; v++)
            dir_credit_ok[v] = (dir_msg_out[v] < DIR_RXQ_VAL);
    end

    assign dir_req_valid = sel_dir_valid;
    assign dir_req_flit  = sel_dir_flit;
    assign nic_req_valid = sel_nic_valid;
    assign nic_req_flit  = sel_nic_flit;
    assign l1_rsp_valid  = sel_l1_valid;
    assign l1_rsp_flit   = sel_l1_flit;

    assign pop_dir = dir_req_valid && dir_req_ready;
    assign pop_nic = nic_req_valid && nic_req_ready;
    assign pop_l1  = l1_rsp_valid && l1_rsp_ready;

    assign ovf_l1       = ovf_l1_q;
    assign ovf_dir      = ovf_dir_q;
    assign ovf_nic      = ovf_nic_q;
    assign len_mismatch = len_mismatch_q;
    // the directory's sticky flag passes through; the mux's own sticky flags
    // are OR-ed into the same tile-level indication
    assign rx_oflow = dir_rx_oflow | (|ovf_l1_q) | (|ovf_dir_q) | (|ovf_nic_q);

    // ---- state ------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ovf_l1_q <= '0; ovf_dir_q <= '0; ovf_nic_q <= '0; len_mismatch_q <= '0;
            lock_dir <= 1'b0; lock_nic <= 1'b0; lock_l1 <= 1'b0;
            lock_dir_vc <= '0; lock_nic_vc <= '0; lock_l1_vc <= '0;
            lock_dir_src <= '0; lock_nic_src <= '0; lock_l1_src <= '0;
            lock_dir_len <= '0; lock_nic_len <= '0; lock_l1_len <= '0;
            lock_dir_cnt <= '0; lock_nic_cnt <= '0; lock_l1_cnt <= '0;
            for (int v = 0; v < NUM_VCS; v++) begin
                rr_src[v]      <= '0;
                dir_msg_out[v] <= '0;
            end
            for (int s = 0; s < NSRC; s++) begin
                src_active[s] <= 1'b0;
                src_rem[s]    <= '0;
                src_lane[s]   <= '0;
                for (int v = 0; v < NUM_VCS; v++) begin
                    q_wr[s][v] <= '0;
                    q_rd[s][v] <= '0;
                    q_cnt[s][v] <= '0;
                end
            end
        end else begin
            // ---- sticky flags ----
            if (l1_req_valid && !push_l1)  ovf_l1_q[lane_l1]  <= 1'b1;
            if (dir_rsp_valid && !push_dir) ovf_dir_q[lane_dir] <= 1'b1;
            if (nic_rsp_valid && !push_nic) ovf_nic_q[lane_nic] <= 1'b1;
            if (push_l1  && hdr_l1  && len_bad(l1_req_flit))
                len_mismatch_q[lane_l1] <= 1'b1;
            if (push_dir && hdr_dir && len_bad(dir_rsp_flit))
                len_mismatch_q[lane_dir] <= 1'b1;
            if (push_nic && hdr_nic && len_bad(nic_rsp_flit))
                len_mismatch_q[lane_nic] <= 1'b1;

            // ---- input latching: the lane of a packet is fixed by its HEAD --
            if (push_l1) begin
                q_flit[MSRC_L1][lane_l1][q_wr[MSRC_L1][lane_l1]] <= l1_req_flit;
                q_start[MSRC_L1][lane_l1][q_wr[MSRC_L1][lane_l1]] <=
                    !src_active[MSRC_L1] && l1_req_flit[HDR_HEAD];
                q_wr[MSRC_L1][lane_l1] <= inc_ptr(q_wr[MSRC_L1][lane_l1]);
                if (!src_active[MSRC_L1]) begin
                    src_active[MSRC_L1] <= (pkt_len_of(l1_req_flit) != 4'd1);
                    src_lane[MSRC_L1]   <= lane_l1;
                    src_rem[MSRC_L1]    <= pkt_len_of(l1_req_flit) - 4'd1;
                end else if (src_rem[MSRC_L1] <= 4'd1) begin
                    src_active[MSRC_L1] <= 1'b0;
                end else begin
                    src_rem[MSRC_L1] <= src_rem[MSRC_L1] - 4'd1;
                end
            end
            if (push_dir) begin
                q_flit[MSRC_DIR][lane_dir][q_wr[MSRC_DIR][lane_dir]] <= dir_rsp_flit;
                q_start[MSRC_DIR][lane_dir][q_wr[MSRC_DIR][lane_dir]] <=
                    !src_active[MSRC_DIR] && dir_rsp_flit[HDR_HEAD];
                q_wr[MSRC_DIR][lane_dir] <= inc_ptr(q_wr[MSRC_DIR][lane_dir]);
                if (!src_active[MSRC_DIR]) begin
                    src_active[MSRC_DIR] <= (pkt_len_of(dir_rsp_flit) != 4'd1);
                    src_lane[MSRC_DIR]   <= lane_dir;
                    src_rem[MSRC_DIR]    <= pkt_len_of(dir_rsp_flit) - 4'd1;
                end else if (src_rem[MSRC_DIR] <= 4'd1) begin
                    src_active[MSRC_DIR] <= 1'b0;
                end else begin
                    src_rem[MSRC_DIR] <= src_rem[MSRC_DIR] - 4'd1;
                end
            end
            if (push_nic) begin
                q_flit[MSRC_NIC][lane_nic][q_wr[MSRC_NIC][lane_nic]] <= nic_rsp_flit;
                q_start[MSRC_NIC][lane_nic][q_wr[MSRC_NIC][lane_nic]] <=
                    !src_active[MSRC_NIC] && nic_rsp_flit[HDR_HEAD];
                q_wr[MSRC_NIC][lane_nic] <= inc_ptr(q_wr[MSRC_NIC][lane_nic]);
                if (!src_active[MSRC_NIC]) begin
                    src_active[MSRC_NIC] <= (pkt_len_of(nic_rsp_flit) != 4'd1);
                    src_lane[MSRC_NIC]   <= lane_nic;
                    src_rem[MSRC_NIC]    <= pkt_len_of(nic_rsp_flit) - 4'd1;
                end else if (src_rem[MSRC_NIC] <= 4'd1) begin
                    src_active[MSRC_NIC] <= 1'b0;
                end else begin
                    src_rem[MSRC_NIC] <= src_rem[MSRC_NIC] - 4'd1;
                end
            end

            // ---- queue occupancy ----
            for (int v = 0; v < NUM_VCS; v++) begin
                q_cnt[MSRC_L1][v] <= q_cnt[MSRC_L1][v]
                    + ((push_l1  && lane_l1  == v[1:0]) ? 1 : 0)
                    - ((pop_dir && sel_dir_src == MSRC_L1 && sel_dir_vc == v[1:0]) ? 1 : 0)
                    - ((pop_nic && sel_nic_src == MSRC_L1 && sel_nic_vc == v[1:0]) ? 1 : 0)
                    - ((pop_l1  && sel_l1_src  == MSRC_L1 && sel_l1_vc  == v[1:0]) ? 1 : 0);
                q_cnt[MSRC_DIR][v] <= q_cnt[MSRC_DIR][v]
                    + ((push_dir && lane_dir == v[1:0]) ? 1 : 0)
                    - ((pop_dir && sel_dir_src == MSRC_DIR && sel_dir_vc == v[1:0]) ? 1 : 0)
                    - ((pop_nic && sel_nic_src == MSRC_DIR && sel_nic_vc == v[1:0]) ? 1 : 0)
                    - ((pop_l1  && sel_l1_src  == MSRC_DIR && sel_l1_vc  == v[1:0]) ? 1 : 0);
                q_cnt[MSRC_NIC][v] <= q_cnt[MSRC_NIC][v]
                    + ((push_nic && lane_nic == v[1:0]) ? 1 : 0)
                    - ((pop_dir && sel_dir_src == MSRC_NIC && sel_dir_vc == v[1:0]) ? 1 : 0)
                    - ((pop_nic && sel_nic_src == MSRC_NIC && sel_nic_vc == v[1:0]) ? 1 : 0)
                    - ((pop_l1  && sel_l1_src  == MSRC_NIC && sel_l1_vc  == v[1:0]) ? 1 : 0);
            end

            if (pop_dir && sel_dir_src == MSRC_L1)  q_rd[MSRC_L1][sel_dir_vc]  <= inc_ptr(q_rd[MSRC_L1][sel_dir_vc]);
            if (pop_nic && sel_nic_src == MSRC_L1)  q_rd[MSRC_L1][sel_nic_vc]  <= inc_ptr(q_rd[MSRC_L1][sel_nic_vc]);
            if (pop_l1  && sel_l1_src  == MSRC_L1)  q_rd[MSRC_L1][sel_l1_vc]   <= inc_ptr(q_rd[MSRC_L1][sel_l1_vc]);
            if (pop_dir && sel_dir_src == MSRC_DIR) q_rd[MSRC_DIR][sel_dir_vc] <= inc_ptr(q_rd[MSRC_DIR][sel_dir_vc]);
            if (pop_nic && sel_nic_src == MSRC_DIR) q_rd[MSRC_DIR][sel_nic_vc] <= inc_ptr(q_rd[MSRC_DIR][sel_nic_vc]);
            if (pop_l1  && sel_l1_src  == MSRC_DIR) q_rd[MSRC_DIR][sel_l1_vc]  <= inc_ptr(q_rd[MSRC_DIR][sel_l1_vc]);
            if (pop_dir && sel_dir_src == MSRC_NIC) q_rd[MSRC_NIC][sel_dir_vc] <= inc_ptr(q_rd[MSRC_NIC][sel_dir_vc]);
            if (pop_nic && sel_nic_src == MSRC_NIC) q_rd[MSRC_NIC][sel_nic_vc] <= inc_ptr(q_rd[MSRC_NIC][sel_nic_vc]);
            if (pop_l1  && sel_l1_src  == MSRC_NIC) q_rd[MSRC_NIC][sel_l1_vc]  <= inc_ptr(q_rd[MSRC_NIC][sel_l1_vc]);

            // ---- the directory's per-VC mailbox is empty: release the credit --
            // The head message of that VC has been consumed by the directory
            // (its mailbox holds nothing), so that lane may hand over again.
            for (int v = 0; v < NUM_VCS; v++)
                if (dir_rx_vc_occ[v] == 8'd0) dir_msg_out[v] <= '0;

            // ---- output locks, round-robin and the directory credit --------
            // A packet ends when its flit count reaches the length latched from
            // its header; a one-flit message ends at its HEAD.
            if (pop_dir) begin
                if (lock_dir) begin
                    lock_dir_cnt <= lock_dir_cnt + 4'd1;
                    if (lock_dir_cnt + 4'd1 >= lock_dir_len) begin
                        lock_dir <= 1'b0;
                        rr_src[sel_dir_vc] <= next_src(sel_dir_src);
                        // the message now occupies one dir_ctrl mailbox slot
                        dir_msg_out[sel_dir_vc] <= dir_msg_out[sel_dir_vc] + 3'd1;
                    end
                end else begin
                    lock_dir_vc  <= sel_dir_vc;
                    lock_dir_src <= sel_dir_src;
                    lock_dir_len <= pkt_len_of(sel_dir_flit);
                    lock_dir_cnt <= 4'd1;
                    lock_dir     <= (pkt_len_of(sel_dir_flit) != 4'd1);
                    if (pkt_len_of(sel_dir_flit) == 4'd1) begin
                        rr_src[sel_dir_vc] <= next_src(sel_dir_src);
                        dir_msg_out[sel_dir_vc] <= dir_msg_out[sel_dir_vc] + 3'd1;
                    end
                end
            end
            if (pop_nic) begin
                if (lock_nic) begin
                    lock_nic_cnt <= lock_nic_cnt + 4'd1;
                    if (lock_nic_cnt + 4'd1 >= lock_nic_len) begin
                        lock_nic <= 1'b0;
                        rr_src[sel_nic_vc] <= next_src(sel_nic_src);
                    end
                end else begin
                    lock_nic_vc  <= sel_nic_vc;
                    lock_nic_src <= sel_nic_src;
                    lock_nic_len <= pkt_len_of(sel_nic_flit);
                    lock_nic_cnt <= 4'd1;
                    lock_nic     <= (pkt_len_of(sel_nic_flit) != 4'd1);
                    if (pkt_len_of(sel_nic_flit) == 4'd1) begin
                        rr_src[sel_nic_vc] <= next_src(sel_nic_src);
                    end
                end
            end
            if (pop_l1) begin
                if (lock_l1) begin
                    lock_l1_cnt <= lock_l1_cnt + 4'd1;
                    if (lock_l1_cnt + 4'd1 >= lock_l1_len) begin
                        lock_l1 <= 1'b0;
                        rr_src[sel_l1_vc] <= next_src(sel_l1_src);
                    end
                end else begin
                    lock_l1_vc  <= sel_l1_vc;
                    lock_l1_src <= sel_l1_src;
                    lock_l1_len <= pkt_len_of(sel_l1_flit);
                    lock_l1_cnt <= 4'd1;
                    lock_l1     <= (pkt_len_of(sel_l1_flit) != 4'd1);
                    if (pkt_len_of(sel_l1_flit) == 4'd1) begin
                        rr_src[sel_l1_vc] <= next_src(sel_l1_src);
                    end
                end
            end
        end
    end

endmodule
`endif
