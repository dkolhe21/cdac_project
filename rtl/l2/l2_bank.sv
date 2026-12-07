// l2_bank.sv — L2 bank: 8 sets x 4 ways, per-way {valid, tag, dirty} plus a
// 512-bit data line, tree-PLRU victim selection.
//
// Frozen port list (the bank port standard that must match dir_ctrl's usage):
//   req:  valid, ready, addr[ADDR_W-1:0], we, dirty, wdata[511:0]
//   rsp:  hit, rdata[511:0], dirty, tag[L2_ADDR_TAG_W-1:0]
//   victim: data[511:0], dirty, tag[L2_ADDR_TAG_W-1:0], valid
//
// Bank contract (what l2_ctrl is written against):
//   * accept on req_valid && req_ready; req_ready does NOT depend on req_valid
//   * the response for an accepted request is REGISTERED: it is presented in the
//     cycle after the accept edge and is held until the next accept
//   * one request in flight: req_ready is low while a response is outstanding
//   * a write (req_we=1) installs the line; req_dirty is authoritative (N3a)
//   * a write that hits an installed line updates it in place (no eviction);
//     a write that misses takes an invalid way, else it evicts the PLRU victim
//   * victim_* reports the evicted line (victim_valid=1) or "no eviction" (=0);
//     the victim registers are cleared by every request that evicts nothing
//   * the victim registers are valid for EXACTLY ONE cycle: the next request
//     that evicts nothing clears them (P2 must sample them in that cycle)
//   * the L2 tag is non-contiguous: {addr[31:HOME_HI+1], addr[7:6]}
//
// Pending (later work orders): DIR_EVICT -> Valid=0, WRITE_BACK clearing dirty.
`ifndef L2_BANK_SV
`define L2_BANK_SV

module l2_bank import tile_pkg::*; (
    input  logic                      clk,
    input  logic                      rst_n,
    // Request port
    input  logic                      req_valid,
    output logic                      req_ready,
    input  logic [ADDR_W-1:0]         req_addr,
    input  logic                      req_we,
    input  logic                      req_dirty,
    input  logic [LINE_BITS-1:0]      req_wdata,
    // Response port
    output logic                      resp_hit,
    output logic [LINE_BITS-1:0]      resp_rdata,
    output logic                      resp_dirty,
    output logic [L2_ADDR_TAG_W-1:0]  resp_tag,
    // Victim info
    output logic [LINE_BITS-1:0]      victim_data,
    output logic                      victim_dirty,
    output logic [L2_ADDR_TAG_W-1:0]  victim_tag,
    output logic                      victim_valid
);

    localparam int WAY_W = $clog2(L2_WAYS);   // 2
    localparam int TAG_W = L2_ADDR_TAG_W;     // 21

    // Storage. Parallel arrays, not an array of structs: iverilog 13
    // mis-elaborates struct arrays (house pattern, dir_ctrl.sv:62).
    logic                 way_valid [L2_SETS][L2_WAYS];
    logic [TAG_W-1:0]     way_tag   [L2_SETS][L2_WAYS];
    logic                 way_dirty [L2_SETS][L2_WAYS];
    (* ram_style = "block" *) logic [LINE_BITS-1:0] way_data  [L2_SETS][L2_WAYS];
    logic [PLRU_BITS-1:0] plru      [L2_SETS];

    logic busy;   // a response is outstanding

    // ── request decode ──────────────────────────────────────────────────────
    logic [L2_SET_W-1:0] req_set;
    logic [TAG_W-1:0]     req_tag;
    assign req_set = req_addr[L2_SET_HI:L2_SET_LO];
    assign req_tag = {req_addr[ADDR_W-1:HOME_HI+1], req_addr[L1_SET_HI:L1_SET_LO]};

    // ── lookup: lowest matching way wins, valid/dirty do not take part ──────
    logic             hit;
    logic [WAY_W-1:0] hit_way;
    always_comb begin
        hit     = 1'b0;
        hit_way = '0;
        for (int w = 0; w < L2_WAYS; w++) begin
            if (!hit && way_valid[req_set][w] && (way_tag[req_set][w] == req_tag)) begin
                hit     = 1'b1;
                hit_way = WAY_W'(w);
            end
        end
    end

    // ── tree-PLRU ────────────────────────────────────────────────────────────
    // Encoding (3 bits/set): bit2 = root, bit1 = {0,1} child, bit0 = {2,3} child.
    // root 1 -> the LRU subtree is {2,3}; root 0 -> the LRU subtree is {0,1}.
    // child 1 -> the higher-numbered way is LRU; child 0 -> the lower one is.
    logic [WAY_W-1:0] plru_victim;
    always_comb begin
        if (plru[req_set][PLRU_BITS-1])
            plru_victim = plru[req_set][0] ? WAY_W'(3) : WAY_W'(2);
        else
            plru_victim = plru[req_set][1] ? WAY_W'(1) : WAY_W'(0);
    end

    // Make `way` the MRU way: its subtree becomes MRU, the other subtree LRU.
    function automatic logic [PLRU_BITS-1:0] plru_mru(
        input logic [PLRU_BITS-1:0] cur, input logic [WAY_W-1:0] way);
        plru_mru = cur;
        case (way)
            WAY_W'(0): begin
                plru_mru[PLRU_BITS-1] = 1'b1;   // LRU subtree {2,3}
                plru_mru[1]           = 1'b1;   // way 1 LRU inside {0,1}
            end
            WAY_W'(1): begin
                plru_mru[PLRU_BITS-1] = 1'b1;
                plru_mru[1]           = 1'b0;   // way 0 LRU inside {0,1}
            end
            WAY_W'(2): begin
                plru_mru[PLRU_BITS-1] = 1'b0;   // LRU subtree {0,1}
                plru_mru[0]           = 1'b1;   // way 3 LRU inside {2,3}
            end
            default: begin
                plru_mru[PLRU_BITS-1] = 1'b0;
                plru_mru[0]           = 1'b0;   // way 2 LRU inside {2,3}
            end
        endcase
    endfunction

    // ── install-way selection (write only) ──────────────────────────────────
    logic             found_free;
    logic [WAY_W-1:0] wr_way;
    logic             wr_evict;
    always_comb begin
        found_free = 1'b0;
        wr_way     = '0;
        wr_evict   = 1'b0;
        if (hit) begin
            wr_way = hit_way;                       // update in place
        end else begin
            for (int w = 0; w < L2_WAYS; w++) begin
                if (!found_free && !way_valid[req_set][w]) begin
                    wr_way     = WAY_W'(w);
                    found_free = 1'b1;
                end
            end
            if (!found_free) begin
                wr_way   = plru_victim;
                wr_evict = 1'b1;
            end
        end
    end

    // ── state ────────────────────────────────────────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy         <= 1'b0;
            resp_hit     <= 1'b0;
            resp_rdata   <= '0;
            resp_dirty   <= 1'b0;
            resp_tag     <= '0;
            victim_data  <= '0;
            victim_dirty <= 1'b0;
            victim_tag   <= '0;
            victim_valid <= 1'b0;
            for (int s = 0; s < L2_SETS; s++) begin
                plru[s] <= '0;
                for (int w = 0; w < L2_WAYS; w++) begin
                    way_valid[s][w] <= 1'b0;
                    way_tag[s][w]   <= '0;
                    way_dirty[s][w] <= 1'b0;
                    way_data[s][w]  <= '0;
                end
            end
        end else begin
            busy <= 1'b0;
            if (req_valid && req_ready) begin
                busy       <= 1'b1;
                resp_hit   <= hit;
                resp_rdata <= hit ? way_data[req_set][hit_way] : '0;
                resp_dirty <= hit ? way_dirty[req_set][hit_way] : 1'b0;
                resp_tag   <= req_tag;
                if (req_we) begin
                    way_valid[req_set][wr_way] <= 1'b1;
                    way_tag[req_set][wr_way]   <= req_tag;
                    way_dirty[req_set][wr_way] <= req_dirty;   // N3a: authoritative
                    way_data[req_set][wr_way]  <= req_wdata;
                    plru[req_set] <= plru_mru(plru[req_set], wr_way);
                    if (wr_evict) begin
                        victim_valid <= 1'b1;
                        victim_data  <= way_data[req_set][wr_way];
                        victim_dirty <= way_dirty[req_set][wr_way];
                        victim_tag   <= way_tag[req_set][wr_way];
                    end else begin
                        victim_valid <= 1'b0;
                        victim_data  <= '0;
                        victim_dirty <= 1'b0;
                        victim_tag   <= '0;
                    end
                end else begin
                    if (hit) plru[req_set] <= plru_mru(plru[req_set], hit_way);
                    victim_valid <= 1'b0;
                    victim_data  <= '0;
                    victim_dirty <= 1'b0;
                    victim_tag   <= '0;
                end
            end
        end
    end

    assign req_ready = !busy;

    // the home field (addr[HOME_HI:L2_SET_HI+1]) and the byte offset
    // (addr[L1_SET_LO-1:0]) are not part of the L2 line address
    wire _unused_ok = &{1'b0, req_addr[HOME_HI:L2_SET_HI+1], req_addr[L1_SET_LO-1:0], 1'b0};

endmodule
`endif
