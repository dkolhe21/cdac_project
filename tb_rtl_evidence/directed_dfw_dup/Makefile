SIM      ?= icarus
MODULE   ?= test_dfw_dup
TOPLEVEL ?= tb_dfw_dup

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/directory/dir_ctrl.sv \
    tb_dfw_dup.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
