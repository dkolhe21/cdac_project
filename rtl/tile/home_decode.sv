// home_decode.sv — intra-tile home decode (step 2.3).
//
// The only routing input: the header DEST field compared with this tile's
// id. No address decode - the mux never looks at the address.
//
// The header DEST field is [63:56]; the tile id occupies the low TILE_ID_W
// bits (2 in the 2x2 build, 4 in the 4x4 build) and the high bits are zero.
`ifndef HOME_DECODE_SV
`define HOME_DECODE_SV

module home_decode import tile_pkg::*; #(
    parameter bit [TILE_ID_W-1:0] TILE_ID = '0
) (
    input  logic [FLIT_W-1:0] flit,
    output logic              is_local
);

    localparam int DEST_BIT_LO = 56;
    localparam int DEST_BIT_HI = 56 + TILE_ID_W - 1;

    assign is_local = (flit[DEST_BIT_HI:DEST_BIT_LO] == TILE_ID);

endmodule
`endif
