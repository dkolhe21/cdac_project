SIM      ?= icarus
MODULE   ?= test_l1_array
TOPLEVEL ?= tb_l1_array

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    ../../rtl/directory/dir_ctrl.sv \
    tb_l1_array.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
