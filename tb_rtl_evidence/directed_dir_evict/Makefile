SIM      ?= icarus
MODULE   ?= tb_dir_evict
TOPLEVEL ?= tb_dir_evict

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    ../../rtl/directory/dir_ctrl.sv \
    tb_dir_evict.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
