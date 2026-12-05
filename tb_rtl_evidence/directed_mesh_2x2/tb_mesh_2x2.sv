`timescale 1ns/1ps
// tb_mesh_2x2.sv — the 2x2 mesh wrapper (step 5.1).
//
// The wrapper is the PARENT of the mesh: it owns the four memory backing
// stores (the mem_tap is simulation-only, rtl/mem_tap/mem_tap.sv:5, so it is
// NOT inside the synthesisable mesh) and it exposes every mesh signal with
// the mesh's own name so the cocotb test drives and samples the real module
// (rtl/mesh/mesh_top.sv).
//
// The memory backdoor (tb_mem_*) lets the test preload a line before the
// transaction: the test's write wins over the tile's write when it is
// asserted. It is testbench-only and never reaches the mesh.
`ifndef TB_MESH_2X2_SV
`define TB_MESH_2X2_SV

module tb_mesh_2x2 import tile_pkg::*; (
    input  logic                         clk,
    input  logic                         rst_n,

    // ---- the per-tile core interface ---------------------------------------
    input  logic [TILE_COUNT-1:0]              core_req_valid,
    input  logic [TILE_COUNT-1:0]              core_req_is_write,
    input  logic [TILE_COUNT-1:0][ADDR_W-1:0]  core_req_addr,
    input  logic [TILE_COUNT-1:0][LINE_BITS-1:0] core_req_wdata,
    input  logic [TILE_COUNT-1:0]              core_evict_valid,
    output logic [TILE_COUNT-1:0]              core_rsp_valid,
    output logic [TILE_COUNT-1:0][LINE_BITS-1:0] core_rsp_rdata,

    // ---- the memory backdoor (the testbench only) --------------------------
    input  logic [TILE_COUNT-1:0]              tb_mem_we,
    input  logic [TILE_COUNT-1:0][ADDR_W-1:0]  tb_mem_addr,
    input  logic [TILE_COUNT-1:0][LINE_BITS-1:0] tb_mem_wdata,

    // ---- the observability -------------------------------------------------
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0]   ovf_l1,
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0]   ovf_dir,
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0]   ovf_nic,
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0]   len_mismatch,
    output logic [TILE_COUNT-1:0]                rx_oflow,
    output logic [TILE_COUNT-1:0]                nic_len_mismatch,
    output logic [TILE_COUNT-1:0]                nic_vc_mismatch,
    output logic [TILE_COUNT-1:0][NUM_VCS-1:0][CREDIT_W-1:0] nic_credit,
    output logic [TILE_COUNT-1:0][NUM_PORTS-1:0][NUM_VCS-1:0][CREDIT_W-1:0]
                                                       router_credit,
    output logic [TILE_COUNT-1:0][3:0]            mesi_state,
    output logic [TILE_COUNT-1:0][2:0]            dir_state,
    output logic [TILE_COUNT-1:0][TILE_ID_W-1:0] dir_owner,
    output logic [TILE_COUNT-1:0][TILE_COUNT-1:0] dir_sharers,
    output logic [TILE_COUNT-1:0]                dir_valid,
    output logic [TILE_COUNT-1:0][3:0][NUM_VCS-1:0] mesh_in_credit_ret
);

    logic [TILE_COUNT-1:0]              m_rd;
    logic [TILE_COUNT-1:0]              m_wr;
    logic [TILE_COUNT-1:0][ADDR_W-1:0]  m_addr;
    logic [TILE_COUNT-1:0][LINE_BITS-1:0] m_wdata;
    logic [TILE_COUNT-1:0][LINE_BITS-1:0] m_rdata;
    logic [TILE_COUNT-1:0]              m_ready;

    mesh_top u_mesh (
        .clk                (clk),
        .rst_n              (rst_n),
        .core_req_valid     (core_req_valid),
        .core_req_is_write  (core_req_is_write),
        .core_req_addr      (core_req_addr),
        .core_req_wdata     (core_req_wdata),
        .core_evict_valid   (core_evict_valid),
        .core_rsp_valid     (core_rsp_valid),
        .core_rsp_rdata     (core_rsp_rdata),
        .mem_rd             (m_rd),
        .mem_wr             (m_wr),
        .mem_addr           (m_addr),
        .mem_wdata          (m_wdata),
        .mem_rdata          (m_rdata),
        .mem_ready          (m_ready),
        .ovf_l1             (ovf_l1),
        .ovf_dir            (ovf_dir),
        .ovf_nic            (ovf_nic),
        .len_mismatch       (len_mismatch),
        .rx_oflow           (rx_oflow),
        .nic_len_mismatch   (nic_len_mismatch),
        .nic_vc_mismatch    (nic_vc_mismatch),
        .nic_credit         (nic_credit),
        .router_credit      (router_credit),
        .mesi_state         (mesi_state),
        .dir_state          (dir_state),
        .dir_owner          (dir_owner),
        .dir_sharers        (dir_sharers),
        .dir_valid          (dir_valid),
        .mesh_in_credit_ret (mesh_in_credit_ret)
    );

    // the four memory channels: the tile's port, with the test's write in front
    logic [TILE_COUNT-1:0]              t_rd;
    logic [TILE_COUNT-1:0]              t_wr;
    logic [TILE_COUNT-1:0][ADDR_W-1:0]  t_addr;
    logic [TILE_COUNT-1:0][LINE_BITS-1:0] t_wdata;

    for (genvar g = 0; g < TILE_COUNT; g++) begin : g_mem
        assign t_rd[g]   = m_rd[g];
        assign t_wr[g]   = m_wr[g] | tb_mem_we[g];
        assign t_addr[g] = tb_mem_we[g] ? tb_mem_addr[g] : m_addr[g];
        assign t_wdata[g]= tb_mem_we[g] ? tb_mem_wdata[g] : m_wdata[g];

        mem_tap u_tap (
            .clk      (clk),
            .rst_n    (rst_n),
            .mem_rd   (t_rd[g]),
            .mem_wr   (t_wr[g]),
            .mem_addr (t_addr[g]),
            .mem_wdata(t_wdata[g]),
            .mem_rdata(m_rdata[g]),
            .mem_ready(m_ready[g])
        );
    end

endmodule
`endif
