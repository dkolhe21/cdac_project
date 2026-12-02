`timescale 1ns/1ps
// mock_l2_rem.sv — test-only L2 REM/TAP responder for the adapter unit suite.
// One request in flight; response after `delay` cycles (delay=0 -> next cycle).
// tap_req_* is accepted immediately unless `stall` is high. `stall` also stops
// REM acceptance, which is how the burst-overflow test fills the adapter queue.
module mock_l2_rem import tile_pkg::*; (
    input  logic                    clk,
    input  logic                    rst_n,
    // REM request/response (l2_ctrl shape)
    input  logic                    req_valid,
    input  logic [ADDR_W-1:0]       req_addr,
    input  logic                    req_we,
    input  logic                    req_dirty,
    input  logic [LINE_BITS-1:0]    req_wdata,
    output logic                    req_ready,
    output logic                    resp_valid,
    output logic                    resp_hit,
    output logic [LINE_BITS-1:0]    resp_data,
    output logic                    resp_dirty,
    // response payload controls
    input  logic                    cfg_hit,
    input  logic                    cfg_dirty,
    input  logic [LINE_BITS-1:0]    cfg_rdata,
    input  logic [3:0]              cfg_delay,
    input  logic                    stall,
    // TAP request (fill install into the bank)
    input  logic                    tap_req_valid,
    input  logic [ADDR_W-1:0]       tap_req_addr,
    input  logic                    tap_req_we,
    input  logic                    tap_req_dirty,
    input  logic [LINE_BITS-1:0]    tap_req_wdata,
    output logic                    tap_req_ready
);
    logic       busy;
    logic [3:0] cnt;

    assign req_ready     = !busy && !stall;
    assign tap_req_ready = !stall;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy       <= 1'b0;
            cnt        <= 4'd0;
            resp_valid <= 1'b0;
            resp_hit   <= 1'b0;
            resp_data  <= '0;
            resp_dirty <= 1'b0;
        end else begin
            resp_valid <= 1'b0;
            if (!busy) begin
                if (req_valid && req_ready) begin
                    if (cfg_delay == 4'd0) begin
                        resp_valid <= 1'b1;
                        resp_hit   <= cfg_hit;
                        resp_data  <= cfg_rdata;
                        resp_dirty <= cfg_dirty;
                    end else begin
                        busy <= 1'b1;
                        cnt  <= cfg_delay - 4'd1;
                    end
                end
            end else begin
                if (cnt == 4'd0) begin
                    busy       <= 1'b0;
                    resp_valid <= 1'b1;
                    resp_hit   <= cfg_hit;
                    resp_data  <= cfg_rdata;
                    resp_dirty <= cfg_dirty;
                end else begin
                    cnt <= cnt - 4'd1;
                end
            end
        end
    end

    wire _unused = &{1'b0, req_addr, req_we, req_dirty, req_wdata,
                     tap_req_valid, tap_req_addr, tap_req_we,
                     tap_req_dirty, tap_req_wdata, 1'b0};
endmodule
