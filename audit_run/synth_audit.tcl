# audit copy of syn/fpga/synth.tcl - same sources, part and options;
# reports go to audit_run/reports so the committed reports are not overwritten.
set part "xc7z020clg484-1"
set top  "fpga_top"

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

set_property include_dirs [list rtl/pkg] [current_fileset]
read_xdc syn/fpga/design.xdc
read_xdc syn/fpga/zc702_board.xdc

synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt

file mkdir audit_run/reports
report_utilization -file audit_run/reports/utilization_summary.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file audit_run/reports/utilization_hier_depth3.rpt
report_timing_summary -file audit_run/reports/timing.rpt -delay_type max
report_design_analysis -file audit_run/reports/design_analysis.rpt -complexity -congestion
exit
