SIM      ?= icarus
MODULE   ?= test_intra_tile_mux
TOPLEVEL ?= tb_intra_tile_mux

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/tile/home_decode.sv \
    ../../rtl/tile/intra_tile_mux.sv \
    tb_intra_tile_mux.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
