`timescale 1ns/1ps
// tb_fml_l1_dir.sv - the top of the step-5.2 directed suite.
//
// The harness fml_l1_dir.sv is the formal model of the F1-F8 forward slice
// (two L1s, the directory, one L2 line). Its core stimulus is free in the
// formal run, so the directed suite drives it directly: cXv/cXw/cXe are the
// two L1s' core ports and cXd their 512-bit write data.
module tb_fml_l1_dir;

  localparam int LINE_BITS = 512;

  logic clk = 1'b0;
  logic c0v = 1'b0, c0w = 1'b0, c0e = 1'b0;
  logic c1v = 1'b0, c1w = 1'b0, c1e = 1'b0;
  logic [LINE_BITS-1:0] c0d = '0, c1d = '0;

  fml_l1_dir dut (
    .clk(clk), .c0v(c0v), .c0w(c0w), .c0e(c0e),
    .c1v(c1v), .c1w(c1w), .c1e(c1e), .c0d(c0d), .c1d(c1d)
  );

endmodule
