// fpga_mem.sv — the FPGA build's main memory (one instance per tile).
//
// WHY NOT THE mem_tap: rtl/mem_tap/mem_tap.sv:5 is explicitly SIMULATION ONLY
// - it is a flat 4M-line array (512-bit data + 1 written flag per line =
// 256 MB) and must never be mapped to an FPGA. The FPGA build therefore
// carries a small BRAM-backed main memory per tile, behind exactly the same
// LLD memory channel (mem_rd/mem_wr/mem_addr/mem_wdata/mem_rdata/mem_ready)
// and with exactly the same contract as the mem_tap:
//
//   * 1-cycle registered read - the data is valid in the cycle AFTER mem_rd
//     (the l2_mem_adapter issues mem_rd in S_MEM_RD and samples mem_rdata in
//     S_FILL_WAIT, rtl/l2/l2_mem_adapter.sv:182 and :271);
//   * synchronous write - the data is written on the mem_wr pulse;
//   * always ready;
//   * a line that was never written reads as ZERO (a clean fill).
//
// THE WINDOW: the first MEM_LINES lines (MEM_LINES * 64 bytes). An address
// outside the window is ignored on a write and reads as zero, exactly like
// the mem_tap's 256 MB window. For the 2x2 build a tile's whole home region
// (32 lines, WP §3.2) fits inside the window, so no address aliases.
//
// The "written" flags are flops (one per line) and are cleared by the reset;
// the data array itself is the BRAM (no reset, no initial block - CR04).
`ifndef FPGA_MEM_SV
`define FPGA_MEM_SV

module fpga_mem import tile_pkg::*; #(
    parameter int MEM_LINES = 256
) (
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic                 mem_rd,
    input  logic                 mem_wr,
    input  logic [ADDR_W-1:0]    mem_addr,
    input  logic [LINE_BITS-1:0] mem_wdata,
    output logic [LINE_BITS-1:0] mem_rdata,
    output logic                 mem_ready
);

    localparam int IDX_W = $clog2(MEM_LINES);
    // the window end, in bytes: MEM_LINES lines of 64 bytes
    localparam logic [ADDR_W-1:0] WINDOW_END = 64 * MEM_LINES;

    (* ram_style = "block" *) logic [LINE_BITS-1:0] mem [0:MEM_LINES-1];   // the BRAM
    logic [MEM_LINES-1:0] written;                // one flag per line
    logic [IDX_W-1:0]     idx;
    logic [LINE_BITS-1:0] rdata_q;
    logic                 rd_valid_q;            // the read data is meaningful
    logic                 in_window;

    assign in_window = (mem_addr < WINDOW_END);
    assign idx       = mem_addr[IDX_W+5:6];      // the line number (addr >> 6)
    assign mem_ready = 1'b1;

    always_ff @(posedge clk) begin
      // The data register has NO reset: BRAM cannot reset its contents, and
      // the output is gated by rd_valid_q (reset below), so a cold read as
      // zero is still guaranteed.
      if (mem_wr && in_window) mem[idx] <= mem_wdata;
      if (mem_rd) rdata_q <= mem[idx];
    end

    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        written    <= '0;
        rd_valid_q <= 1'b0;
      end else begin
        if (mem_wr && in_window) begin
          written[idx] <= 1'b1;
        end
        if (mem_rd) begin
          rd_valid_q <= in_window && written[idx];
        end
      end
    end

    assign mem_rdata = rd_valid_q ? rdata_q : '0;

endmodule
`endif
