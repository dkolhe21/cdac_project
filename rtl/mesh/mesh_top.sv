// mesh_top.sv — the N x N mesh of cpu_tiles (step 5.1; generalised in Phase
// F2 to every N the package allows: 2x2 on the FPGA, 4x4 in simulation).
//
// SPEC (white_papers/final/FINAL_whitepaper_v3.0.md §3.5 and §3.6, normative):
//   "Topology. 2D mesh. One 5-port router module is instantiated at every
//    tile position; unused edge/corner ports are tied off and synthesis prunes
//    the tied-off logic (a corner tile has 3 active ports but uses the same
//    module)."
//   "Tile-ID encoding, numbering, and corner ports. The home-tile field is
//    the concatenation {X, Y} with X in the higher-order bits and Y in the
//    lower-order bits: for 2x2, X = addr[12], Y = addr[11], so TILE_ID = 2*X
//    + Y ... Tile numbering follows: T0 = (X=0, Y=0), T1 = (0,1), T2 = (1,0),
//    T3 = (1,1) for 2x2 ... The X axis runs west->east (X=0 is the west edge);
//    the Y axis runs south->north (Y=0 is the south edge). Corner-tile active
//    ports follow: T0:N,E, T1:S,E, T2:N,W, T3:S,W (LOCAL on every tile). These
//    assignments are normative and match the approved LLD."
//   "Mesh position: tile T at (X, Y) sits at mesh row Y, column X; X = 0 is
//    the west edge, Y = 0 is the south edge; TILE_ID = N·X + Y. The static
//    TILE_ID input (§5) is tied off to this value at the mesh top level."
//
// THE MESH. The tile T sits at (X = T/N, Y = T%N): X grows west->east, Y
// grows south->north, and the N port is +Y, the S port is -Y, the E port is
// +X and the W port is -X. The 2x2 mesh of §3.6 is
//
//        N          S          N          S
//        |          |          |          |
//   T1 (NW) --- E --- T3 (NE)
//        |                      |
//        |                      |
//   T0 (SW) --- E --- T2 (SE)
//
//   T0 = (X=0,Y=0)  active N,E   tied off S,W
//   T1 = (X=0,Y=1)  active S,E   tied off N,W
//   T2 = (X=1,Y=0)  active N,W   tied off S,E
//   T3 = (X=1,Y=1)  active S,W   tied off N,E
//
// and the 4x4 mesh of §3.6 ("T0-T15 in the same {X, Y} order") is
//
//        T3 --- T7 --- T11 --- T15      Y=3 (north)
//         |     |     |      |
//        T2 --- T6 --- T10 --- T14      Y=2
//         |     |     |      |
//        T1 --- T5 --- T9  --- T13      Y=1
//         |     |     |      |
//        T0 --- T4 --- T8  --- T12      Y=0 (south)
//
// so the corners are T0:N,E, T3:S,E, T12:N,W, T15:S,W and the edges are
// T1,T2 off W, T4,T8 off S, T7,T11 off N, T13,T14 off E. The peer table is
// computed from the coordinates, so the 2x2 table above is reproduced
// exactly.
//
// THE TIE-OFF: a port with no neighbour carries no flit and accepts no flit:
// its in_valid is 0 and its out_ready is 0. The router therefore can never
// put a flit on it, and its per-VC output credit stays at 4 - which is the
// observable proof that the tie-off worked.
//
// THE LINK IS READY/VALID: the sender's output credit is its own output FIFO
// slot count and the pop is gated by the receiver's in_ready, so a credit
// returns exactly when the downstream FIFO advances (§3.5).
//
// THE MEMORY TAP STAYS OUT: rtl/mem_tap/mem_tap.sv:5 is simulation-only, so
// the mesh exposes the per-tile LLD memory channels and the parent (the
// directed bench, the FPGA build) connects the backing stores.
//
// THE DMA TILE. WP §3.11: the DMA tile is a structural VARIANT of a cpu_tile
// and it occupies one mesh slot ("the DMA tile is the 16th tile of a 4x4
// mesh"; 15 CPU tiles + 1 DMA tile). With DMA_EN = 1 the LAST slot is the
// DMA tile (rtl/dma/dma_mesh_tile.sv) and the other slots are cpu_tiles; the
// DMA slot's home code is then reserved/unmapped (WP §3.6). The DMA is a
// 4x4-only extension (ruling B4), so the default is 1 only for N = 4.
`ifndef MESH_TOP_SV
`define MESH_TOP_SV

module mesh_top import tile_pkg::*; #(
    // the DMA tile occupies the last mesh slot (WP §3.11). It is a 4x4-only
    // extension (ruling B4), so it is off in the committed 2x2 FPGA build.
    parameter bit DMA_EN = (N == 4)
) (
    input  logic                         clk,
    input  logic                         rst_n,

    // ---- the per-tile core interface (one master port per tile) -----------
    input  logic [TILE_COUNT-1:0]              core_req_valid,
    input  logic [TILE_COUNT-1:0]              core_req_is_write,
    input  logic [TILE_COUNT-1:0][ADDR_W-1:0]  core_req_addr,
    input  logic [TILE_COUNT-1:0][LINE_BITS-1:0] core_req_wdata,
    input  logic [TILE_COUNT-1:0]              core_evict_valid,
    output logic [TILE_COUNT-1:0]              core_rsp_valid,
    output logic [TILE_COUNT-1:0][LINE_BITS-1:0] core_rsp_rdata,

    // ---- the per-tile memory channel (the parent owns the backing store) ---
    output logic [TILE_COUNT-1:0]               mem_rd,
    output logic [TILE_COUNT-1:0]               mem_wr,
    output logic [TILE_COUNT-1:0][ADDR_W-1:0]   mem_addr,
    output logic [TILE_COUNT-1:0][LINE_BITS-1:0] mem_wdata,
    input  logic [TILE_COUNT-1:0][LINE_BITS-1:0] mem_rdata,
    input  logic [TILE_COUNT-1:0]               mem_ready,

    // ---- the per-tile observability ----------------------------------------
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0]   ovf_l1,
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0]   ovf_dir,
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0]   ovf_nic,
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0]   len_mismatch,
    output logic [TILE_COUNT-1:0]                rx_oflow,
    output logic [TILE_COUNT-1:0]                nic_len_mismatch,
    output logic [TILE_COUNT-1:0]                nic_vc_mismatch,
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0][CREDIT_W-1:0] nic_credit,
    output logic [TILE_COUNT-1:0][NUM_PORTS-1:0][NUM_VCS-1:0][CREDIT_W-1:0]
                                                       router_credit,
    output logic [TILE_COUNT-1:0][3:0]            mesi_state,
    output logic [TILE_COUNT-1:0][2:0]            dir_state,
    output logic [TILE_COUNT-1:0][TILE_ID_W-1:0] dir_owner,
    output logic [TILE_COUNT-1:0][TILE_COUNT-1:0] dir_sharers,
    output logic [TILE_COUNT-1:0]                dir_valid,
    // the credit-return pulse of every mesh input port (the proof that the
    // downstream router captured the flit)
    output logic [TILE_COUNT-1:0][3:0][NUM_VCS-1:0] mesh_in_credit_ret
);

    // the mesh port index inside a tile: 0 = N, 1 = S, 2 = E, 3 = W (§3.6)
    localparam int MP_N = 0, MP_S = 1, MP_E = 2, MP_W = 3;

    // ── the neighbour of a tile on a mesh port (-1 = the port is tied off) ──
    // TILE_ID = N·X + Y (§3.6): X = T/N (west->east), Y = T%N (south->north).
    // The N port is +Y, the S port is -Y, the E port is +X, the W port is -X.
    // The formula reproduces the 2x2 corner table of §3.6 exactly (T0:N,E,
    // T1:S,E, T2:N,W, T3:S,W) and extends it to every N.
    function automatic int peer_of(input int t, input int p);
        int x, y;
        begin
            x = t / N;
            y = t % N;
            case (p)
                MP_N: peer_of = (y + 1 < N) ? (N * x + y + 1) : -1;
                MP_S: peer_of = (y > 0)     ? (N * x + y - 1) : -1;
                MP_E: peer_of = (x + 1 < N) ? (N * (x + 1) + y) : -1;
                default: peer_of = (x > 0) ? (N * (x - 1) + y) : -1;
            endcase
        end
    endfunction

    // the port of the NEIGHBOUR that faces this one
    function automatic int opp_of(input int p);
        case (p)
            MP_N: opp_of = MP_S;
            MP_S: opp_of = MP_N;
            MP_E: opp_of = MP_W;
            default: opp_of = MP_E;   // MP_W faces MP_E
        endcase
    endfunction

    // ── the four links ─────────────────────────────────────────────────────
    // One signal per (tile, mesh port). The outer dimension is UNPACKED on
    // purpose: iverilog 13 refuses a variable index into a multi-dimensional
    // PACKED array.
    logic                l_in_valid  [TILE_COUNT][4];
    logic [1:0]          l_in_vc     [TILE_COUNT][4];
    logic [FLIT_W-1:0]   l_in_flit   [TILE_COUNT][4];
    logic                l_out_valid [TILE_COUNT][4];
    logic [FLIT_W-1:0]   l_out_flit  [TILE_COUNT][4];
    logic [1:0]          l_out_vc    [TILE_COUNT][4];
    logic                l_out_ready [TILE_COUNT][4];

    // the tile's own port vectors (the four mesh ports packed together)
    logic [3:0]              t_in_valid  [TILE_COUNT];
    logic [3:0][1:0]         t_in_vc     [TILE_COUNT];
    logic [3:0][FLIT_W-1:0]  t_in_flit   [TILE_COUNT];
    logic [3:0]              t_in_ready  [TILE_COUNT];
    logic [3:0][NUM_VCS-1:0] t_in_cr     [TILE_COUNT];
    logic [3:0]              t_out_valid [TILE_COUNT];
    logic [3:0][FLIT_W-1:0]  t_out_flit  [TILE_COUNT];
    logic [3:0][1:0]         t_out_vc    [TILE_COUNT];
    logic [3:0]              t_out_ready [TILE_COUNT];

    // the links: the continuous assignments keep every signal single-driven
    for (genvar t = 0; t < TILE_COUNT; t++) begin : g_link
        for (genvar p = 0; p < 4; p++) begin : g_port
            localparam int PEER   = peer_of(t, p);
            localparam int FACING = opp_of(p);
            if (PEER < 0) begin : g_off
                // the tie-off: no flit arrives and none is accepted
                assign l_in_valid[t][p]  = 1'b0;
                assign l_in_vc[t][p]     = '0;
                assign l_in_flit[t][p]   = '0;
                assign l_out_ready[t][p] = 1'b0;
            end else begin : g_on
                assign l_in_valid[t][p]  = l_out_valid[PEER][FACING];
                assign l_in_vc[t][p]     = l_out_vc[PEER][FACING];
                assign l_in_flit[t][p]   = l_out_flit[PEER][FACING];
                assign l_out_ready[t][p] = t_in_ready[PEER][FACING];
            end
        end
    end

    // the packing of the four mesh ports into the tile's port vectors
    // (port 0 = N, 1 = S, 2 = E, 3 = W)
    for (genvar t = 0; t < TILE_COUNT; t++) begin : g_pack
        assign t_in_valid[t]  = {l_in_valid[t][3], l_in_valid[t][2],
                                  l_in_valid[t][1], l_in_valid[t][0]};
        assign t_in_vc[t]     = {l_in_vc[t][3], l_in_vc[t][2],
                                  l_in_vc[t][1], l_in_vc[t][0]};
        assign t_in_flit[t]   = {l_in_flit[t][3], l_in_flit[t][2],
                                  l_in_flit[t][1], l_in_flit[t][0]};
        assign t_out_ready[t] = {l_out_ready[t][3], l_out_ready[t][2],
                                  l_out_ready[t][1], l_out_ready[t][0]};
    end

    // the unpacking of the tile's output ports
    for (genvar t = 0; t < TILE_COUNT; t++) begin : g_unpack
        for (genvar p = 0; p < 4; p++) begin : g_p
            assign l_out_valid[t][p] = t_out_valid[t][p];
            assign l_out_flit[t][p]  = t_out_flit[t][p];
            assign l_out_vc[t][p]    = t_out_vc[t][p];
        end
    end

    // ── the tiles ───────────────────────────────────────────────────────────
    // The LAST slot is the DMA tile when DMA_EN is set (WP §3.11: the DMA tile
    // is the 16th tile of a 4x4 mesh, 15 CPU tiles + 1 DMA tile); every other
    // slot is a cpu_tile.
    for (genvar t = 0; t < TILE_COUNT; t++) begin : g_tile
        localparam int TID_I = t;      // the static tile id (TILE_ID = N·X + Y)

        if (DMA_EN && (t == TILE_COUNT - 1)) begin : g_dma
            // the DMA tile: the LAST slot (WP §3.11). Its tile-local master
            // port is the DMA's REGISTER port (the DMA has no core) and it has
            // no memory channel and no directory (WP §3.11) - those outputs
            // are tied off inside the tile.
            dma_mesh_tile #(.TILE_ID(TID_I[TILE_ID_W-1:0])) u_dma_tile (
                .clk                (clk),
                .rst_n              (rst_n),
                .core_req_valid     (core_req_valid[t]),
                .core_req_is_write  (core_req_is_write[t]),
                .core_req_addr      (core_req_addr[t]),
                .core_req_wdata     (core_req_wdata[t]),
                .core_evict_valid   (core_evict_valid[t]),
                .core_rsp_valid     (core_rsp_valid[t]),
                .core_rsp_rdata     (core_rsp_rdata[t]),
                .mesh_in_valid      (t_in_valid[t]),
                .mesh_in_ready      (t_in_ready[t]),
                .mesh_in_vc         (t_in_vc[t]),
                .mesh_in_flit       (t_in_flit[t]),
                .mesh_in_credit_ret (t_in_cr[t]),
                .mesh_out_valid     (t_out_valid[t]),
                .mesh_out_ready     (t_out_ready[t]),
                .mesh_out_flit      (t_out_flit[t]),
                .mesh_out_vc        (t_out_vc[t]),
                .mem_rd             (mem_rd[t]),
                .mem_wr             (mem_wr[t]),
                .mem_addr           (mem_addr[t]),
                .mem_wdata          (mem_wdata[t]),
                .mem_rdata          (mem_rdata[t]),
                .mem_ready          (mem_ready[t]),
                .ovf_l1             (ovf_l1[t]),
                .ovf_dir            (ovf_dir[t]),
                .ovf_nic            (ovf_nic[t]),
                .len_mismatch       (len_mismatch[t]),
                .rx_oflow           (rx_oflow[t]),
                .nic_len_mismatch   (nic_len_mismatch[t]),
                .nic_vc_mismatch    (nic_vc_mismatch[t]),
                .nic_credit         (nic_credit[t]),
                .router_credit      (router_credit[t]),
                .mesi_state         (mesi_state[t]),
                .dir_state          (dir_state[t]),
                .dir_owner          (dir_owner[t]),
                .dir_sharers        (dir_sharers[t]),
                .dir_valid          (dir_valid[t])
            );
        end else begin : g_cpu
            cpu_tile #(.TILE_ID(TID_I[TILE_ID_W-1:0])) u_cpu_tile (
                .clk                (clk),
                .rst_n              (rst_n),
                .core_req_valid     (core_req_valid[t]),
                .core_req_is_write  (core_req_is_write[t]),
                .core_req_addr      (core_req_addr[t]),
                .core_req_wdata     (core_req_wdata[t]),
                .core_evict_valid   (core_evict_valid[t]),
                .core_rsp_valid     (core_rsp_valid[t]),
                .core_rsp_rdata     (core_rsp_rdata[t]),
                .mesh_in_valid      (t_in_valid[t]),
                .mesh_in_ready      (t_in_ready[t]),
                .mesh_in_vc         (t_in_vc[t]),
                .mesh_in_flit       (t_in_flit[t]),
                .mesh_in_credit_ret (t_in_cr[t]),
                .mesh_out_valid     (t_out_valid[t]),
                .mesh_out_ready     (t_out_ready[t]),
                .mesh_out_flit      (t_out_flit[t]),
                .mesh_out_vc        (t_out_vc[t]),
                .mem_rd             (mem_rd[t]),
                .mem_wr             (mem_wr[t]),
                .mem_addr           (mem_addr[t]),
                .mem_wdata          (mem_wdata[t]),
                .mem_rdata          (mem_rdata[t]),
                .mem_ready          (mem_ready[t]),
                .ovf_l1             (ovf_l1[t]),
                .ovf_dir            (ovf_dir[t]),
                .ovf_nic            (ovf_nic[t]),
                .len_mismatch       (len_mismatch[t]),
                .rx_oflow           (rx_oflow[t]),
                .nic_len_mismatch   (nic_len_mismatch[t]),
                .nic_vc_mismatch    (nic_vc_mismatch[t]),
                .nic_credit         (nic_credit[t]),
                .router_credit      (router_credit[t]),
                .mesi_state         (mesi_state[t]),
                .dir_state          (dir_state[t]),
                .dir_owner          (dir_owner[t]),
                .dir_sharers        (dir_sharers[t]),
                .dir_valid          (dir_valid[t])
            );
        end
    end

    for (genvar t = 0; t < TILE_COUNT; t++) begin : g_cr
        assign mesh_in_credit_ret[t] = t_in_cr[t];
    end

`ifndef SYNTHESIS
    // ── Assertion A_MESH_N ──────────────────────────────────────────────────
    // The peer table is computed from the coordinates, so the mesh is correct
    // for every N the package allows: 2x2 on the FPGA and 4x4 in simulation
    // (WP §3.6, §6.1). At any other N the home-tile field does not fit the
    // package's encoding, so the mesh refuses to run and says so.
    // Assertion ID: A_MESH_N
    logic mesh_assert_fired;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mesh_assert_fired <= 1'b0;
        end else begin
            if ((N != 2 && N != 4) && !mesh_assert_fired) begin
                mesh_assert_fired <= 1'b1;
                $error("[A_MESH_N] mesh_top is the 2x2 or the 4x4 mesh (WP §3.6) but N=%0d — the tile-id encoding is wrong",
                       N);
            end
        end
    end
`endif

endmodule
`endif
