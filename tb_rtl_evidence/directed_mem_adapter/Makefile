SIM      ?= icarus
MODULE   ?= test_mem_adapter
TOPLEVEL ?= tb_mem_adapter
# ADAPTER=stub_l2_mem_adapter.sv gives the deliberate red baseline (test first).
ADAPTER  ?= ../../rtl/l2/l2_mem_adapter.sv

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/mem_tap/mem_tap.sv \
    $(ADAPTER) \
    mock_l2_rem.sv \
    tb_mem_adapter.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
