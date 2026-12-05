// router.sv — the 5-port wormhole router (step 4.2).
//
// SPEC (white_papers/final/FINAL_whitepaper_v3.0.md §3.5, normative — quoted):
//   "Routing. XY deterministic: X first, then Y. The VC index is assigned at
//    the source NIC from the message class and is never changed by any
//    router."
//   "Flow control. Credit-based per VC: 4-bit credit counter initialised to
//    the downstream FIFO depth of 4. ... A flit is transmitted only when a
//    credit is available; a credit returns when the downstream FIFO advances."
//   "Switching. Wormhole: the header flit reserves the output path; body
//    flits follow; the path is released when the packet's final flit is
//    transmitted, determined by counting against the header's length field
//    (§3.8)."
//   "Pipeline. Four stages — RC (route compute), VA (VC allocation), SA
//    (switch arbitration), ST (switch traversal) — giving 4 cycles of hop
//    latency. Per-router buffering: 5 ports × 4 VCs × 4 flits × 64 b."
//   "1. VC arbitration per input port: fixed priority by class — RESP > INV >
//    FWD > REQ — so protocol-critical responses and invalidations are never
//    queued behind request traffic."
//   "2. Starvation escape (Premise F): ... an arbiter age counter overrides
//    the fixed order: a VC that has waited ≥ 5 arbitration rounds is granted
//    next. The age counter is per (input port, VC) and increments once per
//    round while that VC has a flit at the head of its VC FIFO and is not
//    granted; when several VCs qualify, the oldest counter is granted first,
//    ties broken by the fixed class priority. ... (a) the output switch arbiter
//    must be port-granular; a VC-aware output arbiter (round-robin over
//    input-port × VC pairs, 20 candidates) would make the second term 20 and
//    void the bound — and would contradict the wormhole model, in which the
//    header flit reserves the output path. (b) the age counter must be per
//    (input port, VC) and the oldest-first tie-break must be implemented."
//   "3. Switch arbitration per output port: round-robin across input ports,
//    preventing input starvation."
//
// STRUCTURE (parallel arrays, not arrays of structs — iverilog 13
// mis-elaborates struct arrays; the house pattern of rtl/l2/l2_bank.sv):
//   * per (input port, VC): a 4-deep flit FIFO, the age counter, the
//     wormhole route register, the packet-in-progress flag and the
//     packet-length counter;
//   * per (input port, VC): the three pipeline registers s1 (RC), s2 (VA)
//     and s3 (SA);
//   * per (output port, VC): a 4-deep flit FIFO, the 4-bit credit counter and
//     the wormhole reservation (the owning input port and the number of flits
//     still to be transmitted).
//
// THE FOUR STAGES (§3.5 "RC, VA, SA, ST"):
//   RC  the capture: the input-port VC arbitration picks the VC to serve (the
//       class order with the age escape) and the route of a header is
//       computed; the flit enters s1.
//   VA  the flit becomes a request on its output VC (the route and the
//       header flag travel with it); the flit enters s2.
//   SA  the switch arbitration: the output port's round robin over the five
//       input ports picks the (port, VC) to grant; the flit enters s3 and the
//       header reserves the output path.
//   ST  the switch traversal: the granted flit enters the output VC FIFO if
//       the credit and the buffer allow it.
//
// THE TWO READINGS THE WHITE PAPER LEAVES OPEN (spelled out here):
//   * the age counter tracks the age of the OLDEST pending flit of its
//     (port, VC) — the head of the input VC FIFO or the flit already inside
//     the pipeline. It is cleared when that VC is served (captured at the
//     input or granted at the switch). The escape (age >= AGE_THRESH)
//     overrides the class order at BOTH arbitration levels, otherwise a VC
//     whose pipeline is stalled behind a higher-class VC would starve for
//     ever and Premise F would be void;
//   * the wormhole path is reserved per (output port, VC): the header's grant
//     reserves it and the reservation is released when the packet's final
//     flit is TRANSMITTED (§3.5 "the path is released when the packet's final
//     flit is transmitted"), counted against the header's LEN field. While
//     the path is reserved only the owning input port may send on that VC,
//     so two packets of one VC can never interleave.
//
// DEVIATION (one, and it is on the link, not on the switch):
//   the output link drains ONE VC at a time (packet atomic). The per-VC
//   output FIFOs and the per-VC credits are unchanged, so the VC separation
//   of the buffers is preserved; but the receiver (rtl/nic/nic.sv) has ONE
//   reassembler, so two packets of different VCs must not be interleaved on
//   the wire.
//
// THE HEADER/BODY DISTINCTION IS NEVER TAKEN FROM THE HEAD BIT: a body flit
// carries raw line data, so its bit 41 is data, not framing (this is the
// Q32 class of bug). The router knows a flit is a body because a packet is
// already in progress on that (input port, VC).
`ifndef ROUTER_SV
`define ROUTER_SV

module router import tile_pkg::*; (
    input  logic clk,
    input  logic rst_n,
    input  logic [TILE_ID_W-1:0] tile_id,
    // ---- the flit input per port (LOCAL=0, N=1, S=2, E=3, W=4) ----
    input  logic [NUM_PORTS-1:0]             in_valid,
    output logic [NUM_PORTS-1:0]             in_ready,
    input  logic [NUM_PORTS-1:0][1:0]        in_vc,
    input  logic [NUM_PORTS-1:0][FLIT_W-1:0] in_flit,
    // ---- a one-cycle credit return per (port, VC) ----
    output logic [NUM_PORTS-1:0][NUM_VCS-1:0] in_credit_ret,
    // ---- the flit output per port ----
    output logic [NUM_PORTS-1:0]             out_valid,
    input  logic [NUM_PORTS-1:0]             out_ready,
    output logic [NUM_PORTS-1:0][FLIT_W-1:0] out_flit,
    output logic [NUM_PORTS-1:0][1:0]        out_vc,
    // ---- the probe: the credit counter per (output port, VC) ----
    output logic [NUM_PORTS-1:0][NUM_VCS-1:0][CREDIT_W-1:0] out_credit
);

  localparam int PTR_W   = $clog2(VC_DEPTH);       // 2
  localparam int CNT_W   = $clog2(VC_DEPTH + 1);   // 3
  localparam int ROUTE_W = 3;                      // port_id_t
  localparam int LEN_W   = 6;                      // the header's LEN field
  localparam int VC_W    = $clog2(NUM_VCS);        // 2
  localparam int COORD_W = $clog2(N);              // the mesh coordinate width

  // ── the input side: one 4-deep flit FIFO per (port, VC) ─────────────────
  logic [FLIT_W-1:0]  in_fifo  [NUM_PORTS][NUM_VCS][VC_DEPTH];
  logic [PTR_W-1:0]   in_wr    [NUM_PORTS][NUM_VCS];
  logic [PTR_W-1:0]   in_rd    [NUM_PORTS][NUM_VCS];
  logic [CNT_W-1:0]   in_cnt   [NUM_PORTS][NUM_VCS];
  logic [FLIT_W-1:0]  in_head  [NUM_PORTS][NUM_VCS];
  logic [AGE_W-1:0]   age      [NUM_PORTS][NUM_VCS];
  logic [ROUTE_W-1:0] route    [NUM_PORTS][NUM_VCS];  // the path the packet took
  logic               pkt_vld  [NUM_PORTS][NUM_VCS];  // a packet is in progress
  logic [LEN_W-1:0]   rem      [NUM_PORTS][NUM_VCS];  // the flits left in it

  // ── the pipeline: RC -> s1, VA -> s2, SA -> s3, ST -> the output FIFO ───
  logic               s1_vld   [NUM_PORTS][NUM_VCS];
  logic               s1_hdr   [NUM_PORTS][NUM_VCS];
  logic [FLIT_W-1:0]  s1_flit  [NUM_PORTS][NUM_VCS];
  logic [ROUTE_W-1:0] s1_route [NUM_PORTS][NUM_VCS];
  logic               s2_vld   [NUM_PORTS][NUM_VCS];
  logic               s2_hdr   [NUM_PORTS][NUM_VCS];
  logic [FLIT_W-1:0]  s2_flit  [NUM_PORTS][NUM_VCS];
  logic [ROUTE_W-1:0] s2_route [NUM_PORTS][NUM_VCS];
  logic               s3_vld   [NUM_PORTS][NUM_VCS];
  logic [FLIT_W-1:0]  s3_flit  [NUM_PORTS][NUM_VCS];
  logic [ROUTE_W-1:0] s3_route [NUM_PORTS][NUM_VCS];

  // ── the output side: one 4-deep flit FIFO + a credit counter per VC ─────
  logic [FLIT_W-1:0]   out_fifo  [NUM_PORTS][NUM_VCS][VC_DEPTH];
  logic [PTR_W-1:0]    out_wr    [NUM_PORTS][NUM_VCS];
  logic [PTR_W-1:0]    out_rd    [NUM_PORTS][NUM_VCS];
  logic [CNT_W-1:0]    out_cnt   [NUM_PORTS][NUM_VCS];
  logic [FLIT_W-1:0]   out_head  [NUM_PORTS][NUM_VCS];
  logic [CREDIT_W-1:0] credit    [NUM_PORTS][NUM_VCS];
  logic                res_vld   [NUM_PORTS][NUM_VCS];  // the path is reserved
  logic [ROUTE_W-1:0]  res_p     [NUM_PORTS][NUM_VCS];  // by this input port
  logic [LEN_W-1:0]    res_rem   [NUM_PORTS][NUM_VCS];  // the flits left to send
  logic [VC_W-1:0]     link_vc   [NUM_PORTS];           // the VC the link drains
  logic                link_act  [NUM_PORTS];           // the link drains one VC
  logic [ROUTE_W-1:0]  sa_rr_p   [NUM_PORTS];           // the switch's pointer
  logic [VC_W-1:0]     link_rr   [NUM_PORTS];           // the link's VC pointer

  // ── the combinational control ───────────────────────────────────────────
  logic                in_push   [NUM_PORTS][NUM_VCS];
  logic                capture   [NUM_PORTS][NUM_VCS];
  logic [ROUTE_W-1:0]  cap_route [NUM_PORTS][NUM_VCS];
  logic                s1_move   [NUM_PORTS][NUM_VCS];
  logic                s2_move   [NUM_PORTS][NUM_VCS];
  logic                s3_move   [NUM_PORTS][NUM_VCS];
  logic                cap_ok    [NUM_PORTS][NUM_VCS];
  logic                sa_elig   [NUM_PORTS][NUM_PORTS][NUM_VCS];
  logic                sa_hit    [NUM_PORTS];
  logic [ROUTE_W-1:0]  sa_p      [NUM_PORTS];
  logic [VC_W-1:0]     sa_v      [NUM_PORTS];
  logic                sa_grant  [NUM_PORTS][NUM_VCS];
  logic                st_push   [NUM_PORTS][NUM_VCS];
  logic [ROUTE_W-1:0]  st_p      [NUM_PORTS][NUM_VCS];
  logic                out_pop   [NUM_PORTS][NUM_VCS];
  logic                link_pick [NUM_PORTS];
  logic [VC_W-1:0]     link_pick_vc [NUM_PORTS];
  logic [VC_W-1:0]     link_served  [NUM_PORTS];
  logic [NUM_PORTS-1:0][NUM_VCS-1:0] cr_next;

  // the tile's coordinates: TILE_ID = 2^COORD_W * X + Y (§3.6)
  logic [COORD_W-1:0]  tile_x;
  logic [COORD_W-1:0]  tile_y;
  assign tile_x = tile_id[COORD_W +: COORD_W];
  assign tile_y = tile_id[0 +: COORD_W];

  // the FIFO heads (a continuous assign re-evaluates on every index change)
  for (genvar gp = 0; gp < NUM_PORTS; gp++) begin : g_head_in
    for (genvar gv = 0; gv < NUM_VCS; gv++) begin : g_head_vc
      assign in_head[gp][gv] = in_fifo[gp][gv][in_rd[gp][gv]];
    end
  end
  for (genvar gp = 0; gp < NUM_PORTS; gp++) begin : g_head_out
    for (genvar gv = 0; gv < NUM_VCS; gv++) begin : g_head_vc
      assign out_head[gp][gv] = out_fifo[gp][gv][out_rd[gp][gv]];
    end
  end
  for (genvar gp = 0; gp < NUM_PORTS; gp++) begin : g_credit
    for (genvar gv = 0; gv < NUM_VCS; gv++) begin : g_credit_vc
      assign out_credit[gp][gv] = credit[gp][gv];
      assign cr_next[gp][gv]   = capture[gp][gv];
    end
  end

  // ── the class order of the four VCs: RESP > INV > FWD > REQ (§3.5) ─────
  function automatic logic [2:0] vc_rank(input logic [VC_W-1:0] vc);
    case (vc)
      2'd2:    vc_rank = 3'd0;   // VC_RESP
      2'd3:    vc_rank = 3'd1;   // VC_INV
      2'd1:    vc_rank = 3'd2;   // VC_FWD
      default: vc_rank = 3'd3;   // VC_REQ
    endcase
  endfunction

  // ── XY routing: X first, then Y (TILE_ID = 2^COORD_W * X + Y) ───────────
  function automatic logic [ROUTE_W-1:0] xy_route(
      input logic [FLIT_W-1:0] f,
      input logic [COORD_W-1:0] tx,
      input logic [COORD_W-1:0] ty);
    logic [7:0]           dest;
    logic [COORD_W-1:0]   dx;
    logic [COORD_W-1:0]   dy;
    begin
      dest = f[HDR_DEST_HI:HDR_DEST_LO];
      dx   = dest[COORD_W +: COORD_W];
      dy   = dest[0 +: COORD_W];
      if (dx != tx)      xy_route = (dx > tx) ? PORT_E : PORT_W;   // X first
      else if (dy != ty) xy_route = (dy > ty) ? PORT_N : PORT_S;   // then Y
      else               xy_route = PORT_LOCAL;
    end
  endfunction

  // ── RC + VA: the input-port VC arbitration and the route computation ────
  always_comb begin : comb_in
    int p, v, best;
    logic found, qual;
    logic [2:0]         best_rank;
    logic [AGE_W-1:0]   best_age;

    for (p = 0; p < NUM_PORTS; p++) begin
      in_ready[p] = 1'b0;
      for (v = 0; v < NUM_VCS; v++) begin
        in_push[p][v]   = 1'b0;
        capture[p][v]   = 1'b0;
        cap_route[p][v] = '0;
        if (in_vc[p] == v[VC_W-1:0]) in_ready[p] = (in_cnt[p][v] != CNT_W'(VC_DEPTH));
      end
      for (v = 0; v < NUM_VCS; v++)
        in_push[p][v] = in_valid[p] && in_ready[p] && (in_vc[p] == v[VC_W-1:0]);

      // the class order, overridden by the age escape
      qual = 1'b0;
      for (v = 0; v < NUM_VCS; v++)
        if ((in_cnt[p][v] != '0) && cap_ok[p][v] &&
            (age[p][v] >= AGE_W'(AGE_THRESH))) qual = 1'b1;
      found     = 1'b0;
      best      = 0;
      best_rank = 3'd4;
      best_age  = '0;
      for (v = 0; v < NUM_VCS; v++) begin
        if ((in_cnt[p][v] != '0) && cap_ok[p][v] &&
            (!qual || (age[p][v] >= AGE_W'(AGE_THRESH)))) begin
          if (!found ||
              (qual ? ((age[p][v] > best_age) ||
                       ((age[p][v] == best_age) && (vc_rank(v[VC_W-1:0]) < best_rank)))
                   : (vc_rank(v[VC_W-1:0]) < best_rank))) begin
            found     = 1'b1;
            best      = v;
            best_rank = vc_rank(v[VC_W-1:0]);
            best_age  = age[p][v];
          end
        end
      end
      for (v = 0; v < NUM_VCS; v++) capture[p][v] = found && (best == v);

      // the route: a header computes it, a body follows its packet's path
      for (v = 0; v < NUM_VCS; v++)
        if (capture[p][v]) begin
          if (pkt_vld[p][v]) cap_route[p][v] = route[p][v];
          else              cap_route[p][v] = xy_route(in_head[p][v], tile_x, tile_y);
        end
    end
  end

  // ── SA: the port-granular round robin over the five input ports ─────────
  always_comb begin : comb_sa
    int o, k, pp, v, best;
    logic port_found, vc_found, qual;
    logic [2:0]         best_rank;
    logic [AGE_W-1:0]   best_age;

    // the eligibility of every (output, input, VC)
    for (o = 0; o < NUM_PORTS; o++)
      for (int p = 0; p < NUM_PORTS; p++)
        for (v = 0; v < NUM_VCS; v++)
          sa_elig[o][p][v] = s2_vld[p][v] && (!s3_vld[p][v] || s3_move[p][v]) &&
                             (s2_route[p][v] == o[ROUTE_W-1:0]) &&
                             (s2_hdr[p][v] ? !res_vld[o][v]
                                           : (res_vld[o][v] && (res_p[o][v] == p[ROUTE_W-1:0])));

    for (o = 0; o < NUM_PORTS; o++) begin
      sa_hit[o] = 1'b0;
      sa_p[o]   = '0;
      sa_v[o]   = '0;
      port_found = 1'b0;
      for (k = 0; k < NUM_PORTS; k++) begin
        pp = int'(sa_rr_p[o]) + k;
        if (pp >= NUM_PORTS) pp = pp - NUM_PORTS;
        if (!port_found) begin
          qual = 1'b0;
          for (v = 0; v < NUM_VCS; v++)
            if (sa_elig[o][pp][v] && (age[pp][v] >= AGE_W'(AGE_THRESH))) qual = 1'b1;
          vc_found  = 1'b0;
          best      = 0;
          best_rank = 3'd4;
          best_age  = '0;
          for (v = 0; v < NUM_VCS; v++) begin
            if (sa_elig[o][pp][v] && (!qual || (age[pp][v] >= AGE_W'(AGE_THRESH)))) begin
              if (!vc_found ||
                  (qual ? ((age[pp][v] > best_age) ||
                           ((age[pp][v] == best_age) && (vc_rank(v[VC_W-1:0]) < best_rank)))
                       : (vc_rank(v[VC_W-1:0]) < best_rank))) begin
                vc_found  = 1'b1;
                best      = v;
                best_rank = vc_rank(v[VC_W-1:0]);
                best_age  = age[pp][v];
              end
            end
          end
          if (vc_found) begin
            port_found = 1'b1;
            sa_hit[o]  = 1'b1;
            sa_p[o]    = pp[ROUTE_W-1:0];
            sa_v[o]    = best[VC_W-1:0];
          end
        end
      end
    end

    // the grant of every (port, VC) whose s2 flit won its output
    for (int p = 0; p < NUM_PORTS; p++)
      for (v = 0; v < NUM_VCS; v++)
        sa_grant[p][v] = s2_vld[p][v] && sa_hit[s2_route[p][v]] &&
                         (sa_p[s2_route[p][v]] == p[ROUTE_W-1:0]) &&
                         (sa_v[s2_route[p][v]] == v[VC_W-1:0]);
  end

  // ── ST: the traversal into the output VC FIFO ───────────────────────────
  always_comb begin : comb_st
    int o, v, p, best;
    logic found;

    for (int q = 0; q < NUM_PORTS; q++)
      for (int w = 0; w < NUM_VCS; w++) s3_move[q][w] = 1'b0;

    for (o = 0; o < NUM_PORTS; o++)
      for (v = 0; v < NUM_VCS; v++) begin
        found = 1'b0;
        best  = 0;
        for (p = 0; p < NUM_PORTS; p++)
          if (!found && s3_vld[p][v] && (s3_route[p][v] == o[ROUTE_W-1:0]) &&
              (res_vld[o][v] ? (res_p[o][v] == p[ROUTE_W-1:0]) : 1'b1)) begin
            found = 1'b1;
            best  = p;
          end
        st_p[o][v]      = best[ROUTE_W-1:0];
        st_push[o][v]   = found && (credit[o][v] != '0) &&
                          (out_cnt[o][v] != CNT_W'(VC_DEPTH));
      end

    // the traversal move of the winning (port, VC) of every (output, VC)
    for (o = 0; o < NUM_PORTS; o++)
      for (v = 0; v < NUM_VCS; v++)
        if (st_push[o][v]) s3_move[st_p[o][v]][v] = 1'b1;
  end

  // ── the output link: one VC at a time (packet atomic) ───────────────────
  always_comb begin : comb_link
    int o, v, best;
    logic found;
    logic [VC_W-1:0] dmod, best_dmod;

    for (o = 0; o < NUM_PORTS; o++) begin
      out_valid[o] = 1'b0;
      out_flit[o]  = '0;
      out_vc[o]    = '0;

      // the VC the link picks when it is idle: the round robin over the VCs
      found     = 1'b0;
      best      = 0;
      best_dmod = '0;
      for (v = 0; v < NUM_VCS; v++) begin
        dmod = v[VC_W-1:0] - link_rr[o];   // the distance modulo NUM_VCS
        if ((out_cnt[o][v] != '0) && (!found || (dmod < best_dmod))) begin
          found     = 1'b1;
          best      = v;
          best_dmod = dmod;
        end
      end
      link_pick[o]    = found;
      link_pick_vc[o] = found ? best[VC_W-1:0] : '0;

      // the VC the link serves: the active one, or the one it picks now
      link_served[o] = link_act[o] ? link_vc[o] : link_pick_vc[o];
      out_valid[o]   = link_act[o] ? 1'b0 : link_pick[o];
      for (v = 0; v < NUM_VCS; v++)
        if (link_served[o] == v[VC_W-1:0]) begin
          if (link_act[o]) out_valid[o] = (out_cnt[o][v] != '0);
          // an empty VC must not expose the uninitialised FIFO entry
          out_flit[o] = (out_cnt[o][v] != '0) ? out_head[o][v] : '0;
          out_vc[o]   = v[VC_W-1:0];
        end
    end
  end

  // ── the output pop: the downstream link's ready ─────────────────────────
  // The pop is in its own combinational block: the VC and the valid of the
  // link are computed WITHOUT the downstream's ready. Otherwise the mesh's
  // ready path closes a combinational loop - the receiver's in_ready depends
  // on the VC that the sender is presenting, and the sender's out_ready is
  // the receiver's in_ready.
  always_comb begin : comb_pop
    for (int o = 0; o < NUM_PORTS; o++)
      for (int v = 0; v < NUM_VCS; v++)
        out_pop[o][v] = (link_served[o] == v[VC_W-1:0]) &&
                         out_ready[o] && out_valid[o];
  end

  // ── the elastic pipeline moves ──────────────────────────────────────────
  always_comb begin : comb_pipe
    for (int p = 0; p < NUM_PORTS; p++)
      for (int v = 0; v < NUM_VCS; v++) begin
        // the VA stage: s1 -> s2 (the s2 slot is free, or is freed by the SA
        // grant in this very cycle)
        s2_move[p][v] = s1_vld[p][v] && (!s2_vld[p][v] || sa_grant[p][v]);
        s1_move[p][v] = s1_vld[p][v] && (!s2_vld[p][v] || s2_move[p][v]);
        cap_ok[p][v]  = !s1_vld[p][v] || s1_move[p][v];
      end
  end

  // ── the sequential core ─────────────────────────────────────────────────
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      in_credit_ret <= '0;
      for (int p = 0; p < NUM_PORTS; p++) begin
        sa_rr_p[p]  <= '0;
        link_rr[p]  <= '0;
        link_vc[p]  <= '0;
        link_act[p] <= 1'b0;
        for (int v = 0; v < NUM_VCS; v++) begin
          in_wr[p][v]   <= '0;
          in_rd[p][v]   <= '0;
          in_cnt[p][v]  <= '0;
          age[p][v]     <= '0;
          route[p][v]   <= '0;
          pkt_vld[p][v] <= 1'b0;
          rem[p][v]     <= '0;
          s1_vld[p][v]  <= 1'b0;
          s1_hdr[p][v]  <= 1'b0;
          s1_flit[p][v] <= '0;
          s1_route[p][v] <= '0;
          s2_vld[p][v]  <= 1'b0;
          s2_hdr[p][v]  <= 1'b0;
          s2_flit[p][v] <= '0;
          s2_route[p][v] <= '0;
          s3_vld[p][v]  <= 1'b0;
          s3_flit[p][v] <= '0;
          s3_route[p][v] <= '0;
          out_wr[p][v]  <= '0;
          out_rd[p][v]  <= '0;
          out_cnt[p][v] <= '0;
          credit[p][v]  <= CREDIT_W'(VC_DEPTH);
          res_vld[p][v] <= 1'b0;
          res_p[p][v]   <= '0;
          res_rem[p][v] <= '0;
        end
      end
    end else begin
      // ---- the input VC FIFOs: the push and the capture (the pop) ----
      for (int p = 0; p < NUM_PORTS; p++) begin
        for (int v = 0; v < NUM_VCS; v++) begin
          if (in_push[p][v]) begin
            in_fifo[p][v][in_wr[p][v]] <= in_flit[p];
            in_wr[p][v] <= in_wr[p][v] + 1'b1;
          end
          if (capture[p][v]) begin
            in_rd[p][v] <= in_rd[p][v] + 1'b1;
            // the wormhole state of the packet on this VC
            if (pkt_vld[p][v]) begin
              rem[p][v] <= rem[p][v] - LEN_W'(1);
              if (rem[p][v] == LEN_W'(1)) pkt_vld[p][v] <= 1'b0;
            end else begin
              rem[p][v]     <= in_head[p][v][HDR_LEN_HI:HDR_LEN_LO] - LEN_W'(1);
              pkt_vld[p][v] <= (in_head[p][v][HDR_LEN_HI:HDR_LEN_LO] > LEN_W'(1));
              route[p][v]   <= cap_route[p][v];
            end
          end
          in_cnt[p][v] <= in_cnt[p][v]
                        + (in_push[p][v]  ? CNT_W'(1) : CNT_W'(0))
                        - (capture[p][v] ? CNT_W'(1) : CNT_W'(0));

          // ---- the age counter of every (port, VC) ----
          if (capture[p][v] || sa_grant[p][v]) begin
            age[p][v] <= '0;
          end else if ((in_cnt[p][v] != '0) || in_push[p][v] ||
                       s1_vld[p][v] || s2_vld[p][v] || s3_vld[p][v]) begin
            age[p][v] <= (age[p][v] == AGE_W'(7)) ? age[p][v] : age[p][v] + 1'b1;
          end else begin
            age[p][v] <= '0;
          end
        end
      end

      // ---- the pipeline: RC -> s1, VA -> s2, SA -> s3 ----
      for (int p = 0; p < NUM_PORTS; p++) begin
        for (int v = 0; v < NUM_VCS; v++) begin
          if (s3_move[p][v]) s3_vld[p][v] <= 1'b0;
          if (sa_grant[p][v]) begin
            s3_vld[p][v]   <= 1'b1;
            s3_flit[p][v]  <= s2_flit[p][v];
            s3_route[p][v] <= s2_route[p][v];
            s2_vld[p][v]   <= 1'b0;
          end
          if (s2_move[p][v]) begin
            s2_vld[p][v]   <= 1'b1;
            s2_hdr[p][v]   <= s1_hdr[p][v];
            s2_flit[p][v]  <= s1_flit[p][v];
            s2_route[p][v] <= s1_route[p][v];
          end
          if (s1_move[p][v]) s1_vld[p][v] <= 1'b0;
          if (capture[p][v]) begin
            s1_vld[p][v]   <= 1'b1;
            s1_hdr[p][v]   <= !pkt_vld[p][v];
            s1_flit[p][v]  <= in_head[p][v];
            s1_route[p][v] <= cap_route[p][v];
          end
        end
      end

      // ---- ST: the granted flit enters the output VC FIFO ----
      for (int p = 0; p < NUM_PORTS; p++) begin
        for (int v = 0; v < NUM_VCS; v++) begin
          if (s3_move[p][v]) begin
            out_fifo[s3_route[p][v]][v][out_wr[s3_route[p][v]][v]] <= s3_flit[p][v];
            out_wr[s3_route[p][v]][v] <= out_wr[s3_route[p][v]][v] + 1'b1;
          end
        end
      end

      // ---- the wormhole reservation: the header reserves the output path --
      for (int p = 0; p < NUM_PORTS; p++) begin
        for (int v = 0; v < NUM_VCS; v++) begin
          if (sa_grant[p][v] && s2_hdr[p][v]) begin
            res_vld[s2_route[p][v]][v] <= 1'b1;
            res_p[s2_route[p][v]][v]   <= p[ROUTE_W-1:0];
            res_rem[s2_route[p][v]][v] <= (s2_flit[p][v][HDR_LEN_HI:HDR_LEN_LO] == LEN_W'(0))
                                          ? LEN_W'(1)
                                          : s2_flit[p][v][HDR_LEN_HI:HDR_LEN_LO];
          end
        end
      end

      // ---- the output VC FIFO: the pop to the link returns the credit ----
      for (int o = 0; o < NUM_PORTS; o++) begin
        for (int v = 0; v < NUM_VCS; v++) begin
          if (out_pop[o][v]) begin
            out_rd[o][v] <= out_rd[o][v] + 1'b1;
            // the path is released when the packet's final flit is transmitted
            if (res_rem[o][v] == LEN_W'(1)) begin
              res_vld[o][v] <= 1'b0;
              res_rem[o][v] <= '0;
            end else begin
              res_rem[o][v] <= res_rem[o][v] - LEN_W'(1);
            end
          end
          out_cnt[o][v] <= out_cnt[o][v]
                         + (st_push[o][v]  ? CNT_W'(1) : CNT_W'(0))
                         - (out_pop[o][v]  ? CNT_W'(1) : CNT_W'(0));
          credit[o][v]  <= credit[o][v]
                         + (out_pop[o][v] ? CREDIT_W'(1) : CREDIT_W'(0))
                         - (st_push[o][v] ? CREDIT_W'(1) : CREDIT_W'(0));
        end
      end

      // ---- the pointers ----
      for (int o = 0; o < NUM_PORTS; o++) begin
        if (sa_hit[o])
          sa_rr_p[o] <= (sa_p[o] == ROUTE_W'(NUM_PORTS-1)) ? '0 : sa_p[o] + 1'b1;
        if (link_act[o]) begin
          if (out_cnt[o][link_vc[o]] == '0) link_act[o] <= 1'b0;
        end else if (link_pick[o]) begin
          link_act[o] <= 1'b1;
          link_vc[o]  <= link_pick_vc[o];
          link_rr[o]  <= (link_pick_vc[o] == VC_W'(NUM_VCS-1)) ? '0
                                                                : link_pick_vc[o] + 1'b1;
        end
      end

      // ---- the credit returns to the upstream links ----
      in_credit_ret <= cr_next;
    end
  end

endmodule
`endif
