// home_decode.sv — intra-tile home decode (step 2.3).
//
// Routes a request based on header DEST == TILE_ID (local) vs remote.
// No address-based routing; the header DEST field is the authority.
// Parameterized by TILE_ID_W for 2x2 (2) and 4x4 (4).
`ifndef HOME_DECODE_SV
`define HOME_DECODE_SV

module home_decode import tile_pkg::*; #(
    parameter bit [TILE_ID_W-1:0] TILE_ID = '0
) (
    input  logic                  clk,
    input  logic                  rst_n,
    // Flit input (from L1 or NIC)
    input  logic                  flit_valid,
    input  logic [FLIT_W-1:0]     flit,
    // Route decision
    output logic                  route_local,   // 1 = to dir_ctrl, 0 = to NIC
    // Pass-through flit
    output logic                  flit_valid_out,
    output logic [FLIT_W-1:0]     flit_out
);

    // DEST field in header: [HDR_DEST_HI:HDR_DEST_LO] = [56+TILE_ID_W-1:56]
    localparam int DEST_LO = 56;
    localparam int DEST_HI = 56 + TILE_ID_W - 1;

    logic [TILE_ID_W-1:0] dest_tile;

    assign dest_tile = flit[DEST_HI:DEST_LO];

    // Combinational route decision
    logic route_local_c;
    assign route_local_c = (dest_tile == TILE_ID);

    // Registered outputs (1-cycle latency)
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            route_local    <= 1'b0;
            flit_valid_out <= 1'b0;
            flit_out       <= '0;
        end else begin
            route_local    <= route_local_c;
            flit_valid_out <= flit_valid;
            flit_out       <= flit;
        end
    end

endmodule
`endif