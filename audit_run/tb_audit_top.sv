// Ad-hoc end-to-end smoke run: clock/reset fpga_top and wait for its built-in
// 3-step self-test (write A, read A, read B) to report pass or fail on the LEDs.
module tb_audit_top;
  logic clk = 1'b0;
  logic reset_btn = 1'b0;   // BTNC, active low
  logic [3:0] led;

  fpga_top dut (.clk_100mhz(clk), .reset_btn(reset_btn), .led(led));

  always #5 clk = ~clk;     // 100 MHz

  initial begin
    repeat (8) @(posedge clk);
    reset_btn = 1'b1;
    fork
      begin : wait_done
        wait (led[1] === 1'b1 || led[2] === 1'b1);
        if (led[1] === 1'b1) $display("AUDIT: SELF-TEST PASS led=%b", led);
        else                $display("AUDIT: SELF-TEST FAIL led=%b", led);
      end
      begin : timeout
        repeat (200000) @(posedge clk);
        $display("AUDIT: TIMEOUT led=%b", led);
      end
    join_any
    disable fork;
    $finish;
  end
endmodule
