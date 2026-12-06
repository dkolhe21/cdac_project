// fpga_top.sv — the ZedBoard (XC7Z020) wrapper of the 2x2 mesh (step 6.1).
//
// BOARD: AMD ZedBoard, XC7Z020-CLG484, 100 MHz (WP §6.1). The wrapper's
// ports are exactly the board pins the constraints use:
//
//   clk_100mhz   the GCLK oscillator (Y9)
//   reset_btn    the BTNC push button (P16), ACTIVE LOW
//   led[3:0]     the user LEDs LD0..LD3 (T22, T21, U22, U21)
//
// The constraints are syn/fpga/zc702_board.xdc (board scope) and
// syn/fpga/design.xdc (design scope); the DIP switch SW0 is deliberately NOT
// a port of this design (design.xdc says so) - the board file keeps its LOC
// because that file is board scope and is reused unchanged.
//
// WHAT IS INSIDE:
//   * the reset synchroniser: the button is asynchronous, the release is
//     synchronous (two clock edges) - the standard FPGA reset practice;
//   * the 2x2 mesh (rtl/mesh/mesh_top.sv, step 5.1) with its four tiles;
//   * the main memory: one BRAM-backed memory per tile (rtl/mesh/fpga_mem.sv)
//     behind the LLD memory channel. The simulation-only mem_tap (4M lines)
//     cannot be mapped to an FPGA;
//   * an on-chip self-test stimulus. The board has no CPU - the tile's core
//     port is the L1's master port and the WP leaves the JTAG bridge as
//     future scope (§6.1) - so the wrapper drives tile 0's core port itself
//     with a three-step check:
//       1. write line A with a known pattern  (the L1 misses, the L2 fills
//          from the BRAM memory, the L1 takes the line in M);
//       2. read line A                        (the L1 hit must return the
//          pattern);
//       3. read line B (cold)                 (the L2 misses again, the BRAM
//          memory returns a zero line - a clean fill);
//   * the LEDs, the only observable on the board.
//
// THE DMA IS OFF: the DMA engine is a 4x4-only tile (WP §3.11, ruling B4) and
// the committed FPGA configuration is 2x2, so DMA_EN is 0 here. LED3 lights
// only when the configuration is legal.
`ifndef FPGA_TOP_SV
`define FPGA_TOP_SV

module fpga_top import tile_pkg::*; #(
    parameter int   MEM_LINES = 256,     // the main memory lines per tile
    parameter logic DMA_EN    = 1'b0     // the DMA engine is a 4x4-only tile (ruling B4)
) (
    input  logic       clk_100mhz,
    input  logic       reset_btn,       // ACTIVE LOW (the ZedBoard's BTNC)
    output logic [3:0] led
);

    // ── the reset synchroniser (async assert, synchronous release) ──────────
    // Two separate flops (not one 2-bit vector): in the vector form the lint
    // tool sees one signal used both as a synchronous data input and as an
    // asynchronous reset source (SYNCASYNCNET).
    logic rst_n_meta;
    logic rst_n;

    always_ff @(posedge clk_100mhz or negedge reset_btn) begin
      if (!reset_btn) rst_n_meta <= 1'b0;
      else            rst_n_meta <= 1'b1;
    end

    always_ff @(posedge clk_100mhz or negedge rst_n_meta) begin
      if (!rst_n_meta) rst_n <= 1'b0;
      else             rst_n <= 1'b1;
    end

    // ── the configuration check: the DMA engine is a 4x4-only tile ─────────
    // The DMA tile is the 16th tile of a 4x4 mesh (WP §3.11, ruling B4), so
    // the committed FPGA configuration (2x2) must have the DMA off. There is
    // no DMA instance in this wrapper at all: DMA_EN is the configuration
    // declaration, and flipping it is a build mistake - the tripwire below
    // catches it (once) and LED3 reports it.
    wire  dma_config_error = DMA_EN;
    logic cfg_error_fired;

    always_ff @(posedge clk_100mhz or negedge rst_n) begin
      if (!rst_n)      cfg_error_fired <= 1'b0;
      else if (DMA_EN) cfg_error_fired <= 1'b1;
    end

`ifndef SYNTHESIS
    always_ff @(posedge clk_100mhz) begin
      // the guard rst_n keeps the tripwire quiet while the design is in
      // reset: it fires exactly once, when the design comes up illegal
      if (rst_n && DMA_EN && !cfg_error_fired)
        $error("[A_FPGA_NO_DMA_2X2] the DMA engine is enabled in the 2x2 FPGA build - the DMA tile is a 4x4-only tile (ruling B4)");
    end
`endif

    // ── the core interface: the demo drives tile 0, the rest are idle ──────
    logic [TILE_COUNT-1:0]              core_req_valid;
    logic [TILE_COUNT-1:0]              core_req_is_write;
    logic [TILE_COUNT-1:0][ADDR_W-1:0]  core_req_addr;
    logic [TILE_COUNT-1:0][LINE_BITS-1:0] core_req_wdata;
    logic [TILE_COUNT-1:0]              core_evict_valid;
    logic [TILE_COUNT-1:0]              core_rsp_valid;
    logic [TILE_COUNT-1:0][LINE_BITS-1:0] core_rsp_rdata;

    // ── the mesh's memory channel (the BRAM memories sit behind it) ────────
    logic [TILE_COUNT-1:0]               mem_rd;
    logic [TILE_COUNT-1:0]               mem_wr;
    logic [TILE_COUNT-1:0][ADDR_W-1:0]   mem_addr;
    logic [TILE_COUNT-1:0][LINE_BITS-1:0] mem_wdata;
    logic [TILE_COUNT-1:0][LINE_BITS-1:0] mem_rdata;
    logic [TILE_COUNT-1:0]               mem_ready;

    // ── the mesh's observability ───────────────────────────────────────────
    logic [TILE_COUNT-1:0][NUM_VCS-1:0]  ovf_l1;
    logic [TILE_COUNT-1:0][NUM_VCS-1:0]  ovf_dir;
    logic [TILE_COUNT-1:0][NUM_VCS-1:0]  ovf_nic;
    logic [TILE_COUNT-1:0][NUM_VCS-1:0]  len_mismatch;
    logic [TILE_COUNT-1:0]               rx_oflow;
    logic [TILE_COUNT-1:0]               nic_len_mismatch;
    logic [TILE_COUNT-1:0]               nic_vc_mismatch;
    logic [TILE_COUNT-1:0][NUM_VCS-1:0][CREDIT_W-1:0] nic_credit;
    logic [TILE_COUNT-1:0][NUM_PORTS-1:0][NUM_VCS-1:0][CREDIT_W-1:0] router_credit;
    logic [TILE_COUNT-1:0][3:0]         mesi_state;
    logic [TILE_COUNT-1:0][2:0]         dir_state;
    logic [TILE_COUNT-1:0][TILE_ID_W-1:0] dir_owner;
    logic [TILE_COUNT-1:0][TILE_COUNT-1:0] dir_sharers;
    logic [TILE_COUNT-1:0]               dir_valid;
    logic [TILE_COUNT-1:0][3:0][NUM_VCS-1:0] mesh_in_credit_ret;

    // ── the 2x2 mesh ───────────────────────────────────────────────────────
    mesh_top u_mesh (
        .clk(clk_100mhz), .rst_n(rst_n),
        .core_req_valid(core_req_valid), .core_req_is_write(core_req_is_write),
        .core_req_addr(core_req_addr), .core_req_wdata(core_req_wdata),
        .core_evict_valid(core_evict_valid),
        .core_rsp_valid(core_rsp_valid), .core_rsp_rdata(core_rsp_rdata),
        .mem_rd(mem_rd), .mem_wr(mem_wr), .mem_addr(mem_addr), .mem_wdata(mem_wdata),
        .mem_rdata(mem_rdata), .mem_ready(mem_ready),
        .ovf_l1(ovf_l1), .ovf_dir(ovf_dir), .ovf_nic(ovf_nic),
        .len_mismatch(len_mismatch), .rx_oflow(rx_oflow),
        .nic_len_mismatch(nic_len_mismatch), .nic_vc_mismatch(nic_vc_mismatch),
        .nic_credit(nic_credit), .router_credit(router_credit),
        .mesi_state(mesi_state), .dir_state(dir_state), .dir_owner(dir_owner),
        .dir_sharers(dir_sharers), .dir_valid(dir_valid),
        .mesh_in_credit_ret(mesh_in_credit_ret)
    );

    // ── the main memory: one BRAM-backed memory per tile ───────────────────
    for (genvar gt = 0; gt < TILE_COUNT; gt++) begin : g_mem
        fpga_mem #(.MEM_LINES(MEM_LINES)) u_mem (
            .clk(clk_100mhz), .rst_n(rst_n),
            .mem_rd(mem_rd[gt]), .mem_wr(mem_wr[gt]),
            .mem_addr(mem_addr[gt]), .mem_wdata(mem_wdata[gt]),
            .mem_rdata(mem_rdata[gt]), .mem_ready(mem_ready[gt])
        );
    end

    // ── the on-chip self-test stimulus ─────────────────────────────────────
    // The demo's two lines live in tile 0's home region (the home bits are
    // addr[12:11] for the 2x2 build, WP §3.6) and in different L1 sets
    // (addr[7:6]), so neither aliases the other.
    localparam logic [ADDR_W-1:0]    DEMO_ADDR_A = 32'h0000_0040;
    localparam logic [ADDR_W-1:0]    DEMO_ADDR_B = 32'h0000_0080;
    localparam logic [LINE_BITS-1:0] DEMO_PATTERN = {8{64'hA5A5_5A5A_1234_5678}};
    localparam logic [15:0]          DEMO_TIMEOUT = 16'd512;

    typedef enum logic [2:0] {
        D_IDLE     = 3'd0,
        D_WR_REQ   = 3'd1,
        D_WR_WAIT  = 3'd2,
        D_RD1_REQ  = 3'd3,
        D_RD1_WAIT = 3'd4,
        D_RD2_REQ  = 3'd5,
        D_RD2_WAIT = 3'd6,
        D_DONE     = 3'd7
    } demo_state_t;

    demo_state_t demo_state;
    logic [15:0] demo_timer;
    logic        demo_done;
    logic        demo_fail;
    logic        chk_data;      // the L1 hit returned the written pattern
    logic        chk_miss;      // the cold read returned the memory's zero line
    logic        rsp_data_ok;
    logic        rsp_miss_ok;

    always_comb begin
      rsp_data_ok = (core_rsp_rdata[0] == DEMO_PATTERN);
      rsp_miss_ok = (core_rsp_rdata[0] == '0);
    end

    // the core request: presented for one cycle in the REQ states
    always_comb begin
      core_req_valid    = '0;
      core_req_is_write = '0;
      core_req_addr     = '0;
      core_req_wdata    = '0;
      core_evict_valid  = '0;
      case (demo_state)
        D_WR_REQ: begin
          core_req_valid[0]    = 1'b1;
          core_req_is_write[0] = 1'b1;
          core_req_addr[0]     = DEMO_ADDR_A;
          core_req_wdata[0]    = DEMO_PATTERN;
        end
        D_RD1_REQ: begin
          core_req_valid[0] = 1'b1;
          core_req_addr[0]  = DEMO_ADDR_A;
        end
        D_RD2_REQ: begin
          core_req_valid[0] = 1'b1;
          core_req_addr[0]  = DEMO_ADDR_B;
        end
        default: ;
      endcase
    end

    always_ff @(posedge clk_100mhz or negedge rst_n) begin
      if (!rst_n) begin
        demo_state <= D_IDLE;
        demo_timer <= '0;
        demo_done  <= 1'b0;
        demo_fail  <= 1'b0;
        chk_data   <= 1'b0;
        chk_miss   <= 1'b0;
      end else begin
        case (demo_state)
          D_IDLE: demo_state <= D_WR_REQ;
          D_WR_REQ: begin
            demo_timer <= '0;
            demo_state <= D_WR_WAIT;
          end
          D_WR_WAIT: begin
            if (core_rsp_valid[0]) begin
              demo_state <= D_RD1_REQ;
            end else if (demo_timer == DEMO_TIMEOUT) begin
              demo_fail <= 1'b1;
              demo_state <= D_DONE;
            end else begin
              demo_timer <= demo_timer + 1'b1;
            end
          end
          D_RD1_REQ: begin
            demo_timer <= '0;
            demo_state <= D_RD1_WAIT;
          end
          D_RD1_WAIT: begin
            if (core_rsp_valid[0]) begin
              chk_data   <= rsp_data_ok;
              demo_state <= D_RD2_REQ;
            end else if (demo_timer == DEMO_TIMEOUT) begin
              demo_fail <= 1'b1;
              demo_state <= D_DONE;
            end else begin
              demo_timer <= demo_timer + 1'b1;
            end
          end
          D_RD2_REQ: begin
            demo_timer <= '0;
            demo_state <= D_RD2_WAIT;
          end
          D_RD2_WAIT: begin
            if (core_rsp_valid[0]) begin
              chk_miss   <= rsp_miss_ok;
              demo_state <= D_DONE;
            end else if (demo_timer == DEMO_TIMEOUT) begin
              demo_fail <= 1'b1;
              demo_state <= D_DONE;
            end else begin
              demo_timer <= demo_timer + 1'b1;
            end
          end
          D_DONE: demo_done <= 1'b1;
          default: demo_state <= D_IDLE;
        endcase
      end
    end

    // ── the heartbeat and the LEDs ─────────────────────────────────────────
    logic [15:0] hb_cnt;
    logic        mesh_healthy;

    always_ff @(posedge clk_100mhz or negedge rst_n) begin
      if (!rst_n) hb_cnt <= '0;
      else        hb_cnt <= hb_cnt + 1'b1;
    end

    assign mesh_healthy = ~(|{ovf_l1, ovf_dir, ovf_nic, len_mismatch, rx_oflow,
                              nic_len_mismatch, nic_vc_mismatch});

    // LED0 the heartbeat, LED1 the self-test passed, LED2 the design is
    // unhealthy, LED3 the configuration is legal (the DMA is off in 2x2).
    assign led = {~dma_config_error,
                  demo_fail | ~mesh_healthy,
                  demo_done & chk_data & chk_miss & ~demo_fail,
                  hb_cnt[15]};

    // the observability the LEDs do not use (the demo drives tile 0 only, so
    // the other tiles' responses are unused too)
    wire _unused = &{1'b0, nic_credit, router_credit, mesi_state, dir_state,
                     dir_owner, dir_sharers, dir_valid, mesh_in_credit_ret,
                     core_rsp_valid[3:1], core_rsp_rdata[3:1], 1'b0};

endmodule
`endif
