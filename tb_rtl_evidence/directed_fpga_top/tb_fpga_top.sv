`timescale 1ns/1ps
// tb_fpga_top.sv — the bench of the ZedBoard wrapper (step 6.1).
//
// The bench owns the two board inputs (the clock and the reset button) and
// exposes the LEDs. Everything else - the 2x2 mesh, the BRAM main memories
// and the on-chip self-test stimulus - is inside rtl/mesh/fpga_top.sv, which
// is the module under test.
//
// The bench also carries a STANDALONE fpga_mem instance (u_umem): the mesh
// only reads the main memory (a dirty line lives in the L2 bank until it is
// evicted or remotely read), so the memory's write path is driven directly
// here. Its reset is the button itself (active low).
`ifndef TB_FPGA_TOP_SV
`define TB_FPGA_TOP_SV

module tb_fpga_top import tile_pkg::*; (
    input  logic                 clk,
    input  logic                 reset_btn,
    output logic [3:0]           led,
    // the standalone fpga_mem under test
    input  logic                 umem_rd,
    input  logic                 umem_wr,
    input  logic [ADDR_W-1:0]    umem_addr,
    input  logic [LINE_BITS-1:0] umem_wdata,
    output logic [LINE_BITS-1:0] umem_rdata,
    output logic                 umem_ready,
    // the misuse instance's LEDs (its config LED must report the illegal
    // configuration)
    output logic [3:0]           bad_led
);

    fpga_top u_dut (
        .clk_100mhz(clk),
        .reset_btn(reset_btn),
        .led(led)
    );

    // The misuse instance: the same wrapper with DMA_EN = 1 in the 2x2 build.
    // The tripwire must fire (the A_FPGA_NO_DMA_2X2 error, once) and the
    // configuration LED must report the illegal configuration. Icarus 13
    // cannot parse a parameter override list for a module whose header
    // carries an import declaration AND more than one parameter, so the
    // parameters are set with defparam (the same idiom as the DMA bench).
    fpga_top u_bad (
        .clk_100mhz(clk),
        .reset_btn(reset_btn),
        .led(bad_led)
    );
    defparam u_bad.DMA_EN = 1'b1;

    fpga_mem u_umem (
        .clk(clk),
        .rst_n(reset_btn),
        .mem_rd(umem_rd),
        .mem_wr(umem_wr),
        .mem_addr(umem_addr),
        .mem_wdata(umem_wdata),
        .mem_rdata(umem_rdata),
        .mem_ready(umem_ready)
    );

endmodule
`endif
