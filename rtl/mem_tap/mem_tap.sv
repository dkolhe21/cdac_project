// mem_tap.sv — behavioural backing store for this tile's home slice (WP §3.9).
//
// SIMULATION ONLY — NOT SYNTHESIZABLE. The storage is a flat 4M-line array
// (512-bit data + 1 written flag per line = 256 MB / 64 B); it must never be
// mapped to FPGA/ASIC. It is off the NoC datapath (R4): the only ports are the
// LLD memory channel (mem_rd/mem_wr/mem_addr/mem_wdata/mem_rdata/mem_ready).
//
// Contract: 1-cycle registered read; synchronous write; always ready.
// A line never written reads as zero (clean fill); addresses outside the
// modelled 256 MB window are ignored on write and read as zero.
`ifndef MEM_TAP_SV
`define MEM_TAP_SV

module mem_tap import tile_pkg::*; (
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic                 mem_rd,
    input  logic                 mem_wr,
    input  logic [ADDR_W-1:0]    mem_addr,
    input  logic [LINE_BITS-1:0] mem_wdata,
    output logic [LINE_BITS-1:0] mem_rdata,
    output logic                 mem_ready
);

    localparam int  MEM_LINES  = 1 << 22;               // 256 MB / 64 B
    localparam int  IDX_W      = 22;
    localparam logic [ADDR_W-1:0] WINDOW_END = 32'h1000_0000;

    // {written, data}. One array, one driver; an unwritten line has X in the
    // flag bit, and the === compare below treats X as "not written".
    logic [LINE_BITS:0] mem [0:MEM_LINES-1];
    logic [LINE_BITS-1:0] rdata_q;

    logic             in_window;
    logic [IDX_W-1:0] idx;

    assign in_window = (mem_addr < WINDOW_END);
    assign idx       = mem_addr[IDX_W+5:6];             // addr[27:6]

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rdata_q <= '0;
        end else begin
            if (mem_wr && in_window)
                mem[idx] <= {1'b1, mem_wdata};
            if (mem_rd) begin
                if (in_window && (mem[idx][LINE_BITS] === 1'b1))
                    rdata_q <= mem[idx][LINE_BITS-1:0];
                else
                    rdata_q <= '0;
            end
        end
    end

    assign mem_rdata = rdata_q;
    assign mem_ready = 1'b1;

endmodule
`endif
