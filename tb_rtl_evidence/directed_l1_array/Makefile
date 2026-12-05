SIM      ?= icarus
MODULE   ?= test_l1_array
TOPLEVEL ?= tb_l1_array

# DIR_CTRL can point at another dir_ctrl (the red-first baseline build).
DIR_CTRL ?= ../../rtl/directory/dir_ctrl.sv

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    $(DIR_CTRL) \
    tb_l1_array.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
