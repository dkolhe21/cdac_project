// dma_mesh_tile.sv — the DMA device tile as a MESH SLOT (WP §3.11).
//
// The DMA tile is a structural VARIANT of a cpu_tile, not an identical one
// (WP §3.1/§3.11): "a core-less DMA engine with two channels and a
// memory-mapped register file, an L1-lite cache (2 sets x 2 ways x 64 B), a
// NIC and a router. It has no L2 bank, no directory and no memory tap. It is
// a consumer of coherence, not a provider."
//
// IT OCCUPIES ONE MESH SLOT. WP §3.11: "the DMA tile is the 16th tile of a
// 4x4 mesh" and "4x4 with DMA: 15 CPU tiles + 1 DMA tile = 15 L2 banks = 30
// KB; the 16-bit sharer vector is exactly saturated (15 CPU L1s + 1 DMA
// L1-lite)". The slot's home code is therefore reserved/unmapped (WP §3.6).
// The mesh top level instantiates this module for the LAST slot of a 4x4
// build.
//
// THE TILE-LOCAL MASTER PORT IS THE DMA'S REGISTER PORT. The DMA has no
// core, so its "core" is the register file: core_req_valid is the access's
// strobe, core_req_is_write the direction, core_req_addr the register's byte
// address, core_req_wdata[31:0] the write data; core_rsp_valid is the
// access's completion (the register port is always ready) and
// core_rsp_rdata[31:0] the read data.
//
// THE NOC SHIM. The dma_tile's NoC port is a fire-and-forget flit stream
// (noc_req_valid with NO ready: the DMA advances its flit counter every
// cycle) while the router's LOCAL port is a ready/valid port. The shim
// buffers the flits and carries the packet's VC per flit: the header flit
// carries the VC in the flit itself (HDR_VC), a body flit is raw line data
// and inherits the header's VC.
//
// The reverse direction needs no shim: the router's LOCAL output is
// packet-atomic and the DMA tile is the only endpoint in its slot, so every
// packet that arrives on it is for the DMA.
//
// The memory channel and the cache/directory observability are tied off: the
// DMA tile has no L2 bank, no directory and no memory tap (WP §3.11).
`ifndef DMA_MESH_TILE_SV
`define DMA_MESH_TILE_SV

module dma_mesh_tile import tile_pkg::*; #(
    parameter logic [TILE_ID_W-1:0] TILE_ID = '0
) (
    input  logic                     clk,
    input  logic                     rst_n,

    // ---- the tile-local master port: the DMA's REGISTER port ---------------
    input  logic                     core_req_valid,
    input  logic                     core_req_is_write,
    input  logic [ADDR_W-1:0]        core_req_addr,
    input  logic [LINE_BITS-1:0]     core_req_wdata,
    input  logic                     core_evict_valid,
    output logic                     core_rsp_valid,
    output logic [LINE_BITS-1:0]     core_rsp_rdata,

    // ---- the mesh ports: 0 = N, 1 = S, 2 = E, 3 = W --------------------------
    input  logic [3:0]               mesh_in_valid,
    output logic [3:0]               mesh_in_ready,
    input  logic [3:0][1:0]          mesh_in_vc,
    input  logic [3:0][FLIT_W-1:0]   mesh_in_flit,
    output logic [3:0][NUM_VCS-1:0]  mesh_in_credit_ret,
    output logic [3:0]               mesh_out_valid,
    input  logic [3:0]               mesh_out_ready,
    output logic [3:0][FLIT_W-1:0]   mesh_out_flit,
    output logic [3:0][1:0]          mesh_out_vc,

    // ---- the memory channel: the DMA tile has NO memory tap ----------------
    output logic                     mem_rd,
    output logic                     mem_wr,
    output logic [ADDR_W-1:0]        mem_addr,
    output logic [LINE_BITS-1:0]     mem_wdata,
    input  logic [LINE_BITS-1:0]     mem_rdata,
    input  logic                     mem_ready,

    // ---- the observability -------------------------------------------------
    output logic [NUM_VCS-1:0]       ovf_l1,
    output logic [NUM_VCS-1:0]       ovf_dir,
    output logic [NUM_VCS-1:0]       ovf_nic,
    output logic [NUM_VCS-1:0]       len_mismatch,
    output logic                     rx_oflow,
    output logic                     nic_len_mismatch,
    output logic                     nic_vc_mismatch,
    output logic [NUM_VCS-1:0][CREDIT_W-1:0] nic_credit,
    output logic [NUM_PORTS-1:0][NUM_VCS-1:0][CREDIT_W-1:0] router_credit,
    output l1_state_t                mesi_state,
    output dir_state_t               dir_state,
    output logic [TILE_ID_W-1:0]     dir_owner,
    output logic [TILE_COUNT-1:0]    dir_sharers,
    output logic                     dir_valid
);

    // ── the router ──────────────────────────────────────────────────────────
    logic [NUM_PORTS-1:0]              rt_in_valid;
    logic [NUM_PORTS-1:0]              rt_in_ready;
    logic [NUM_PORTS-1:0][1:0]         rt_in_vc;
    logic [NUM_PORTS-1:0][FLIT_W-1:0]  rt_in_flit;
    logic [NUM_PORTS-1:0][NUM_VCS-1:0] rt_in_credit_ret;
    logic [NUM_PORTS-1:0]              rt_out_valid;
    logic [NUM_PORTS-1:0]              rt_out_ready;
    logic [NUM_PORTS-1:0][FLIT_W-1:0]  rt_out_flit;
    logic [NUM_PORTS-1:0][1:0]         rt_out_vc;

    router u_router (
        .clk             (clk),
        .rst_n           (rst_n),
        .tile_id         (TILE_ID),
        .in_valid        (rt_in_valid),
        .in_ready        (rt_in_ready),
        .in_vc           (rt_in_vc),
        .in_flit         (rt_in_flit),
        .in_credit_ret   (rt_in_credit_ret),
        .out_valid       (rt_out_valid),
        .out_ready       (rt_out_ready),
        .out_flit        (rt_out_flit),
        .out_vc          (rt_out_vc),
        .out_credit      (router_credit)
    );

    // the mesh ports map onto the router's N, S, E, W ports (1..4)
    generate
        for (genvar g = 0; g < 4; g++) begin : g_mesh
            assign rt_in_valid[g+1]        = mesh_in_valid[g];
            assign rt_in_vc[g+1]           = mesh_in_vc[g];
            assign rt_in_flit[g+1]         = mesh_in_flit[g];
            assign mesh_in_ready[g]        = rt_in_ready[g+1];
            assign mesh_in_credit_ret[g]   = rt_in_credit_ret[g+1];
            assign mesh_out_valid[g]       = rt_out_valid[g+1];
            assign mesh_out_flit[g]        = rt_out_flit[g+1];
            assign mesh_out_vc[g]          = rt_out_vc[g+1];
            assign rt_out_ready[g+1]       = mesh_out_ready[g];
        end
    endgenerate

    // ── the DMA engine + its L1-lite ─────────────────────────────────────────
    logic        dma_reg_valid, dma_reg_ready;
    logic [15:0] dma_reg_addr;
    logic [31:0] dma_reg_wdata;
    logic        dma_reg_we;
    logic [31:0] dma_reg_rdata;
    logic [1:0][7:0]  dma_status_o;
    logic [1:0][15:0] dma_count_o;
    logic        dma_gate_fired;
    logic        dma_noc_req_valid;
    logic [FLIT_W-1:0] dma_noc_req_flit;
    logic        dma_noc_rsp_valid;
    logic [FLIT_W-1:0] dma_noc_rsp_flit;

    // the direct request/ack path of the engine is unused in the mesh tile
    // (the DMA is a coherence consumer, WP §3.11): its outputs go nowhere
    logic                 dma_rd_valid;
    logic [ADDR_W-1:0]    dma_rd_addr;
    logic                 dma_wr_valid;
    logic [ADDR_W-1:0]    dma_wr_addr;
    logic [LINE_BITS-1:0] dma_wr_data;
    logic [LINE_BITS/8-1:0] dma_wr_strb;

    dma_tile #(
        .DMA_EN       (1'b1),
        .TILE_COUNT_P (TILE_COUNT),
        .COHERENCE_EN (1'b1)
    ) u_dma (
        .clk          (clk),
        .rst_n        (rst_n),
        .tile_id      (TILE_ID),
        .reg_valid    (dma_reg_valid),
        .reg_ready    (dma_reg_ready),
        .reg_addr     (dma_reg_addr),
        .reg_wdata    (dma_reg_wdata),
        .reg_we       (dma_reg_we),
        .reg_rdata    (dma_reg_rdata),
        // the direct request/ack path is unused: the mesh tile's DMA is a
        // coherence consumer (WP §3.11), so its data comes from the NoC
        .rd_valid     (dma_rd_valid),
        .rd_ready     (1'b0),
        .rd_addr      (dma_rd_addr),
        .rd_rvalid    (1'b0),
        .rd_rdata     ('0),
        .wr_valid     (dma_wr_valid),
        .wr_ready     (1'b0),
        .wr_addr      (dma_wr_addr),
        .wr_data      (dma_wr_data),
        .wr_strb      (dma_wr_strb),
        .wr_ack       (1'b0),
        .noc_req_valid(dma_noc_req_valid),
        .noc_req_flit (dma_noc_req_flit),
        .noc_rsp_valid(dma_noc_rsp_valid),
        .noc_rsp_flit (dma_noc_rsp_flit),
        .status_o     (dma_status_o),
        .count_o      (dma_count_o),
        .gate_fired   (dma_gate_fired)
    );

    // the register port: the DMA's register file IS the tile's master port
    assign dma_reg_valid = core_req_valid;
    assign dma_reg_we    = core_req_is_write;
    assign dma_reg_addr  = core_req_addr[15:0];
    assign dma_reg_wdata = core_req_wdata[31:0];
    assign core_rsp_valid  = dma_reg_ready;
    assign core_rsp_rdata  = {{(LINE_BITS-32){1'b0}}, dma_reg_rdata};

    // ── the TX shim: the DMA's flit stream -> the router's LOCAL port ───────
    // shortcut: the shim is 64 entries deep and cannot overflow - the DMA's
    //     TX queue holds at most two messages (one engine message and one
    //     L1-lite answer, rtl/dma/dma_tile.sv), each at most 9 flits, so at
    //     most 18 flits can be in flight; grow the shim if the DMA ever
    //     queues more than two messages.
    localparam int SHIM_DEPTH = 64;
    localparam int SHIM_PTR_W = $clog2(SHIM_DEPTH);
    localparam int SHIM_CNT_W = $clog2(SHIM_DEPTH + 1);

    logic [FLIT_W-1:0] shim_flit [SHIM_DEPTH];
    logic [1:0]        shim_vc   [SHIM_DEPTH];
    logic [SHIM_PTR_W-1:0] shim_wr, shim_rd;
    logic [SHIM_CNT_W-1:0] shim_cnt;
    logic [1:0]        cur_vc;      // the VC of the packet being pushed
    logic [5:0]        cur_rem;     // its body flits still to come (LEN is 6 b)

    logic shim_pop;
    assign shim_pop            = rt_in_ready[PORT_LOCAL] && (shim_cnt != 0);
    assign rt_in_valid[PORT_LOCAL] = (shim_cnt != 0);
    assign rt_in_vc[PORT_LOCAL]    = shim_vc[shim_rd];
    assign rt_in_flit[PORT_LOCAL]  = shim_flit[shim_rd];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            shim_wr  <= '0;
            shim_rd  <= '0;
            shim_cnt <= '0;
            cur_vc   <= '0;
            cur_rem  <= '0;
        end else begin
            if (dma_noc_req_valid) begin
                shim_flit[shim_wr] <= dma_noc_req_flit;
                // the header flit carries the VC; a body flit is raw data and
                // inherits the header's VC
                shim_vc[shim_wr] <= (cur_rem == 6'd0)
                                    ? dma_noc_req_flit[HDR_VC_HI:HDR_VC_LO]
                                    : cur_vc;
                if (cur_rem == 6'd0) begin
                    cur_vc  <= dma_noc_req_flit[HDR_VC_HI:HDR_VC_LO];
                    cur_rem <= dma_noc_req_flit[HDR_LEN_HI:HDR_LEN_LO] - 6'd1;
                end else begin
                    cur_rem <= cur_rem - 6'd1;
                end
                shim_wr <= shim_wr + 1'b1;
            end
            if (shim_pop) shim_rd <= shim_rd + 1'b1;
            shim_cnt <= shim_cnt + (dma_noc_req_valid ? SHIM_CNT_W'(1) : SHIM_CNT_W'(0))
                                   - (shim_pop           ? SHIM_CNT_W'(1) : SHIM_CNT_W'(0));
        end
    end

    // ── the router's LOCAL output -> the DMA's receive path ─────────────────
    // The DMA tile is the only endpoint in its slot, so every packet that
    // arrives on the LOCAL port is for the DMA. The router's output is
    // packet-atomic, so the DMA's reassembly sees a whole packet.
    assign dma_noc_rsp_valid        = rt_out_valid[PORT_LOCAL];
    assign dma_noc_rsp_flit         = rt_out_flit[PORT_LOCAL];
    assign rt_out_ready[PORT_LOCAL] = 1'b1;

    // ── the tied-off outputs: no L2 bank, no directory, no memory tap ───────
    assign mem_rd    = 1'b0;
    assign mem_wr    = 1'b0;
    assign mem_addr  = '0;
    assign mem_wdata = '0;

    assign ovf_l1           = '0;
    assign ovf_dir          = '0;
    assign ovf_nic          = '0;
    assign len_mismatch     = '0;
    assign rx_oflow         = 1'b0;
    assign nic_len_mismatch = 1'b0;
    assign nic_vc_mismatch  = 1'b0;
    assign nic_credit       = {NUM_VCS{CREDIT_W'(4)}};  // no NIC: every VC is full
    assign mesi_state       = L1_I;
    assign dir_state        = DIR_I;
    assign dir_owner        = '0;
    assign dir_sharers      = '0;
    assign dir_valid        = 1'b0;

    // ── the unused-signal sink (the house pattern) ──────────────────────────
    logic _unused_ok;
    assign _unused_ok = &{1'b0, core_evict_valid, mem_rdata, mem_ready,
                           dma_status_o, dma_count_o, dma_gate_fired,
                           rt_out_vc[PORT_LOCAL], shim_cnt, cur_vc, cur_rem,
                           dma_rd_valid, dma_rd_addr, dma_wr_valid,
                           dma_wr_addr, dma_wr_data, dma_wr_strb};

endmodule
`endif
