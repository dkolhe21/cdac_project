SIM      ?= icarus
MODULE   ?= test_mem_tap
TOPLEVEL ?= tb_mem_tap
# RTL=stub_mem_tap.sv gives the deliberate red baseline (test first).
RTL      ?= ../../rtl/mem_tap/mem_tap.sv

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    $(RTL) \
    tb_mem_tap.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
