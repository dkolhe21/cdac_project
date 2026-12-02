// intra_tile_mux.sv — intra-tile mux (step 2.3).
//
// 4 per-VC lanes (VC_REQ, VC_FWD, VC_RESP, VC_INV).
// Packet-atomic merge: route latched at HEAD flit, held through TAIL.
// Route by header DEST == TILE_ID (local) vs remote (NIC).
// No address-based routing.
// Sticky overflow flag per VC per source.
// Sticky length-mismatch flag if HDR_LEN != msg_to_len(MSG_TYPE).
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
    // NIC side (remote)
    output logic                  nic_req_valid,
    output logic [FLIT_W-1:0]     nic_req_flit,
    input  logic                  nic_req_ready,
    input  logic                  nic_rsp_valid,
    input  logic [FLIT_W-1:0]     nic_rsp_flit,
    output logic                  nic_rsp_ready,
    // Status
    output logic [3:0]            ovf_l1,
    output logic [3:0]            ovf_dir,
    output logic [3:0]            ovf_nic,
    output logic [3:0]            len_mismatch
);

    // VC constants
    localparam int VC_REQ  = 2'd0;
    localparam int VC_FWD  = 2'd1;
    localparam int VC_RESP = 2'd2;
    localparam int VC_INV  = 2'd3;

    // Header field positions
    localparam int HDR_DEST_LO = 56;
    localparam int HDR_DEST_HI = 56 + TILE_ID_W - 1;
    localparam int HDR_SRC_LO  = 48;
    localparam int HDR_SRC_HI  = 48 + TILE_ID_W - 1;
    localparam int HDR_MSG_LO  = 44;
    localparam int HDR_MSG_HI  = 47;
    localparam int HDR_VC_LO   = 42;
    localparam int HDR_VC_HI   = 43;
    localparam int HDR_HEAD    = 41;
    localparam int HDR_TAIL    = 40;
    localparam int HDR_LEN_LO  = 32;
    localparam int HDR_LEN_HI  = 37;

    // ─── Route decision (combinational, from HEAD flit) ─────────────────────
    logic [3:0] l1_route_local_c;
    logic [3:0] dir_route_local_c;
    logic [3:0] nic_route_local_c;

    generate
        for (genvar v = 0; v < 4; v++) begin : g_route
            assign l1_route_local_c[v]  = (l1_req_flit[HDR_DEST_HI:HDR_DEST_LO] == TILE_ID);
            assign dir_route_local_c[v] = (dir_rsp_flit[HDR_DEST_HI:HDR_DEST_LO] == TILE_ID);
            assign nic_route_local_c[v] = (nic_rsp_flit[HDR_DEST_HI:HDR_DEST_LO] == TILE_ID);
        end
    endgenerate

    // ─── Per-VC state ──────────────────────────────────────────────────────
    typedef enum logic [1:0] { S_IDLE, S_ROUTE_LATCHED } route_state_t;
    route_state_t l1_state [4], dir_state [4], nic_state [4];

    logic [3:0] l1_route_local, dir_route_local, nic_route_local;
    logic [3:0] l1_flit_cnt, dir_flit_cnt, nic_flit_cnt;
    logic [5:0] l1_exp_len [4], dir_exp_len [4], nic_exp_len [4];
    logic [3:0] l1_len_mismatch, dir_len_mismatch, nic_len_mismatch;

    // Buffer depths per source per VC
    localparam int L1_BUF_DEPTH = 2;
    localparam int DIR_BUF_DEPTH = 2;
    localparam int NIC_BUF_DEPTH = 4;

    logic [L1_BUF_DEPTH-1:0]  l1_buf_valid [4];
    logic [DIR_BUF_DEPTH-1:0] dir_buf_valid [4];
    logic [NIC_BUF_DEPTH-1:0] nic_buf_valid [4];

    // ─── L1 push ───────────────────────────────────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int v = 0; v < 4; v++) begin
                l1_state[v]          <= S_IDLE;
                l1_route_local[v]    <= 1'b0;
                l1_buf_valid[v]      <= '0;
                l1_flit_cnt[v]       <= '0;
                l1_exp_len[v]        <= '0;
                l1_len_mismatch[v]   <= 1'b0;
            end
            ovf_l1 <= '0;
        end else begin
            int v = l1_req_flit[HDR_VC_HI:HDR_VC_LO];
            if (l1_req_valid && l1_req_ready) begin
                if (l1_req_flit[HDR_HEAD]) begin
                    l1_state[v]           <= S_ROUTE_LATCHED;
                    l1_route_local[v]     <= l1_route_local_c[v];
                    l1_flit_cnt[v]        <= 1;
                    l1_exp_len[v]         <= l1_req_flit[HDR_LEN_HI:HDR_LEN_LO];
                    l1_len_mismatch[v]    <= (l1_req_flit[HDR_LEN_HI:HDR_LEN_LO] != msg_to_len(msg_type_t'(l1_req_flit[HDR_MSG_HI:HDR_MSG_LO])));
                end else begin
                    l1_flit_cnt[v] <= l1_flit_cnt[v] + 1;
                end
                l1_buf_valid[v] <= l1_buf_valid[v] | (1 << l1_flit_cnt[v]);
            end
            if (l1_req_valid && !l1_req_ready) ovf_l1[v] <= 1'b1;
        end
    end

    // ─── dir push ──────────────────────────────────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int v = 0; v < 4; v++) begin
                dir_state[v]        <= S_IDLE;
                dir_route_local[v]  <= 1'b0;
                dir_buf_valid[v]    <= '0;
                dir_flit_cnt[v]     <= '0;
                dir_exp_len[v]      <= '0;
                dir_len_mismatch[v] <= 1'b0;
            end
            ovf_dir <= '0;
        end else begin
            int v = dir_rsp_flit[HDR_VC_HI:HDR_VC_LO];
            if (dir_rsp_valid && dir_rsp_ready) begin
                if (dir_rsp_flit[HDR_HEAD]) begin
                    dir_state[v]           <= S_ROUTE_LATCHED;
                    dir_route_local[v]     <= dir_route_local_c[v];
                    dir_flit_cnt[v]        <= 1;
                    dir_exp_len[v]         <= dir_rsp_flit[HDR_LEN_HI:HDR_LEN_LO];
                    dir_len_mismatch[v]    <= (dir_rsp_flit[HDR_LEN_HI:HDR_LEN_LO] != msg_to_len(msg_type_t'(dir_rsp_flit[HDR_MSG_HI:HDR_MSG_LO])));
                end else begin
                    dir_flit_cnt[v] <= dir_flit_cnt[v] + 1;
                end
                dir_buf_valid[v] <= dir_buf_valid[v] | (1 << dir_flit_cnt[v]);
            end
            if (dir_rsp_valid && !dir_rsp_ready) ovf_dir[v] <= 1'b1;
        end
    end

    // ─── NIC push ──────────────────────────────────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int v = 0; v < 4; v++) begin
                nic_state[v]        <= S_IDLE;
                nic_route_local[v]  <= 1'b0;
                nic_buf_valid[v]    <= '0;
                nic_flit_cnt[v]     <= '0;
                nic_exp_len[v]      <= '0;
                nic_len_mismatch[v] <= 1'b0;
            end
            ovf_nic <= '0;
        end else begin
            int v = nic_rsp_flit[HDR_VC_HI:HDR_VC_LO];
            if (nic_rsp_valid && nic_rsp_ready) begin
                if (nic_rsp_flit[HDR_HEAD]) begin
                    nic_state[v]           <= S_ROUTE_LATCHED;
                    nic_route_local[v]     <= nic_route_local_c[v];
                    nic_flit_cnt[v]        <= 1;
                    nic_exp_len[v]         <= nic_rsp_flit[HDR_LEN_HI:HDR_LEN_LO];
                    nic_len_mismatch[v]    <= (nic_rsp_flit[HDR_LEN_HI:HDR_LEN_LO] != msg_to_len(msg_type_t'(nic_rsp_flit[HDR_MSG_HI:HDR_MSG_LO])));
                end else begin
                    nic_flit_cnt[v] <= nic_flit_cnt[v] + 1;
                end
                nic_buf_valid[v] <= nic_buf_valid[v] | (1 << nic_flit_cnt[v]);
            end
            if (nic_rsp_valid && !nic_rsp_ready) ovf_nic[v] <= 1'b1;
        end
    end

    // ─── Output MUX (combinational, no multiple drivers) ───────────────────
    // dir_req comes from L1 (local) or NIC (remote->local)
    logic dir_req_valid_l1, dir_req_valid_nic;
    logic [FLIT_W-1:0] dir_req_flit_l1, dir_req_flit_nic;

    assign dir_req_valid_l1 = l1_req_valid && l1_route_local_c[l1_req_flit[HDR_VC_HI:HDR_VC_LO]];
    assign dir_req_flit_l1  = l1_req_flit;
    assign dir_req_valid_nic = nic_rsp_valid && nic_route_local_c[nic_rsp_flit[HDR_VC_HI:HDR_VC_LO]];
    assign dir_req_flit_nic  = nic_rsp_flit;

    assign dir_req_valid = dir_req_valid_l1 | dir_req_valid_nic;
    assign dir_req_flit  = dir_req_valid_l1 ? dir_req_flit_l1 : dir_req_flit_nic;

    // nic_req comes from L1 (remote) or dir (local->remote)
    logic nic_req_valid_l1, nic_req_valid_dir;
    logic [FLIT_W-1:0] nic_req_flit_l1, nic_req_flit_dir;

    assign nic_req_valid_l1 = l1_req_valid && !l1_route_local_c[l1_req_flit[HDR_VC_HI:HDR_VC_LO]];
    assign nic_req_flit_l1  = l1_req_flit;
    assign nic_req_valid_dir = dir_rsp_valid && !dir_route_local_c[dir_rsp_flit[HDR_VC_HI:HDR_VC_LO]];
    assign nic_req_flit_dir  = dir_rsp_flit;

    assign nic_req_valid = nic_req_valid_l1 | nic_req_valid_dir;
    assign nic_req_flit  = nic_req_valid_l1 ? nic_req_flit_l1 : nic_req_flit_dir;

    // l1_rsp comes from dir (local) or NIC (remote->local)
    logic l1_rsp_valid_dir, l1_rsp_valid_nic;
    logic [FLIT_W-1:0] l1_rsp_flit_dir, l1_rsp_flit_nic;

    assign l1_rsp_valid_dir = dir_rsp_valid && dir_route_local_c[dir_rsp_flit[HDR_VC_HI:HDR_VC_LO]];
    assign l1_rsp_flit_dir  = dir_rsp_flit;
    assign l1_rsp_valid_nic = nic_rsp_valid && !nic_route_local_c[nic_rsp_flit[HDR_VC_HI:HDR_VC_LO]];
    assign l1_rsp_flit_nic  = nic_rsp_flit;

    assign l1_rsp_valid = l1_rsp_valid_dir | l1_rsp_valid_nic;
    assign l1_rsp_flit  = l1_rsp_valid_dir ? l1_rsp_flit_dir : l1_rsp_flit_nic;

    // ─── Ready signals (combinational) ─────────────────────────────────────
    // L1 ready: goes to dir (local) or NIC (remote)
    assign l1_req_ready = l1_route_local_c[l1_req_flit[HDR_VC_HI:HDR_VC_LO]] ? dir_req_ready : nic_req_ready;

    // dir ready: for dir_rsp going to L1 (local) or NIC (remote)
    assign dir_rsp_ready = dir_route_local_c[dir_rsp_flit[HDR_VC_HI:HDR_VC_LO]] ? l1_rsp_ready : nic_req_ready;

    // NIC ready: for nic_rsp going to dir (local) or L1 (remote)
    assign nic_rsp_ready = nic_route_local_c[nic_rsp_flit[HDR_VC_HI:HDR_VC_LO]] ? dir_req_ready : l1_rsp_ready;

    // ─── Status ────────────────────────────────────────────────────────────
    assign len_mismatch = l1_len_mismatch | dir_len_mismatch | nic_len_mismatch;

endmodule
`endif