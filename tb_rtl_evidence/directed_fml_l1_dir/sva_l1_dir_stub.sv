// sva_l1_dir_stub.sv - a SIMULATION-ONLY stand-in for
// tb_rtl_evidence/sby_k64/sva_l1_dir.sv.
//
// Icarus cannot parse the SVA file: it rejects the enum comparisons inside the
// immediate assertions and it has no $past outside a concurrent assertion. The
// step-5.2 directed suite targets the HARNESS (the L1->directory merge, the
// per-VC credit model and the Q29 tracker), not the SVA's properties, so the
// checker is stubbed here with the SAME port list. The properties themselves
// are checked by the formal run (deferred to the college machine).
//
// The stub is NEVER used by the formal flow: the .sby script reads the real
// sva_l1_dir.sv.
`ifndef SVA_L1_DIR_STUB_SV
`define SVA_L1_DIR_STUB_SV

module sva_l1_dir import tile_pkg::*; (
    input logic                  clk,
    input logic                  rst_n,
    input l1_state_t             l1_0_state,
    input l1_state_t             l1_1_state,
    input dir_state_t            dir_state,
    input logic [TILE_COUNT-1:0] dir_sharers,
    input logic [TILE_ID_W-1:0]  dir_owner,
    input pending_op_t           dir_pending_op,
    input logic [TILE_ID_W-1:0]  dir_req_tile,
    input logic                  dir_rsp_valid,
    input logic [FLIT_W-1:0]     dir_rsp_flit,
    input logic                  dir_rxq_empty,
    input msg_type_t             dir_rx_msg,
    input logic [TILE_ID_W-1:0]  dir_rx_src,
    input logic                  l1_0_dispatch,
    input msg_type_t             l1_0_rx_msg,
    input logic                  l1_1_dispatch,
    input msg_type_t             l1_1_rx_msg,
    // the concurrent B5 revision of the SVA adds the L1 request streams; the
    // stub accepts them so that BOTH harness revisions elaborate against it
    input logic                  l1_0_req_valid,
    input logic [FLIT_W-1:0]     l1_0_req_flit,
    input logic                  l1_1_req_valid,
    input logic [FLIT_W-1:0]     l1_1_req_flit
);
  // no properties: see the file header
endmodule
`endif
