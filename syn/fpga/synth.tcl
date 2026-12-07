# synth.tcl - non-project synthesis of the 2x2 FPGA build on the ZedBoard part
#
# Run from the repository root:
#   source /mnt/Code/vivado/2026.1/Vivado/settings64.sh
#   vivado -mode batch -source syn/fpga/synth.tcl \
#          -log syn/fpga/vivado.log -journal syn/fpga/vivado.jou
#
# The part is xc7z020clg484-1: the ZedBoard's XC7Z020-CLG484 (WP 6.1, and the
# package the board XDC's pin LOCs belong to). The round's prompt said
# clg400-1; that package does not carry the board file's pins, so the
# documented board part is used here.

set part "xc7z020clg484-1"
set top  "fpga_top"
set n    "2"    ;# 2x2 build (fpga_top hardwired for 2x2)

# Sources (all synthesizable RTL), submodules before parents.
read_verilog -sv \
    rtl/pkg/tile_pkg.sv \
    rtl/l1/l1_mesi_ctrl.sv \
    rtl/l2/l2_bank.sv \
    rtl/l2/l2_ctrl.sv \
    rtl/l2/l2_mem_adapter.sv \
    rtl/mem_tap/mem_tap.sv \
    rtl/router/router.sv \
    rtl/nic/nic.sv \
    rtl/directory/dir_ctrl.sv \
    rtl/tile/home_decode.sv \
    rtl/tile/intra_tile_mux.sv \
    rtl/tile/cpu_tile.sv \
    rtl/mesh/fpga_mem.sv \
    rtl/mesh/mesh_top.sv \
    rtl/mesh/fpga_top.sv
    ;# dma_tile/dma_mesh_tile are 4x4-only (DMA_EN=0 in 2x2) - omit from the 2x2 build

# l2_ctrl.sv carries `include "tile_pkg.sv"` - give the parser the package dir.
set_property include_dirs [list rtl/pkg] [current_fileset]

# Constraints
read_xdc syn/fpga/design.xdc
read_xdc syn/fpga/zc702_board.xdc

# Synthesis
synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt

# Reports
report_utilization -file syn/fpga/reports/utilization.rpt -hierarchical
report_utilization -file syn/fpga/reports/utilization_summary.rpt
report_utilization -hierarchical -file syn/fpga/reports/utilization_hier.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file syn/fpga/reports/utilization_hier_depth3.rpt
report_timing_summary -file syn/fpga/reports/timing.rpt -delay_type max
report_clock_utilization -file syn/fpga/reports/clock_utilization.rpt
report_design_analysis -file syn/fpga/reports/design_analysis.rpt -complexity -congestion

# Optional: bitstream (uncomment only if timing closes and the supervisor approves)
# write_bitstream -force syn/fpga/fpga_top.bit

exit
