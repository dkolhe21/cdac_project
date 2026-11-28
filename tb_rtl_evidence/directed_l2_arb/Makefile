SIM      ?= icarus
MODULE   ?= test_l2_arb
TOPLEVEL ?= l2_ctrl

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l2/l2_ctrl.sv \
    mock_l2_bank.sv

COMPILE_ARGS += -I../../rtl/pkg

include $(shell cocotb-config --makefiles)/Makefile.sim
