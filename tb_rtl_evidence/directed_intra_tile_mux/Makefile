SIM       ?= icarus
MODULE    ?= test_intra_tile_mux
TOPLEVEL  ?= tb_intra_tile_mux
MUX       ?= ../../rtl/tile/intra_tile_mux.sv
TILE_PKG  ?= ../../rtl/pkg/tile_pkg.sv
SIM_BUILD ?= sim_build

# the 4x4 build defines a rule below; keep cocotb's default goal
.DEFAULT_GOAL := all

VERILOG_SOURCES = \
    $(TILE_PKG) \
    ../../rtl/tile/home_decode.sv \
    $(MUX) \
    tb_intra_tile_mux.sv

# the L1 + intra_tile_mux + dir_ctrl joint bench (step 2.3, evidence F3)
ifeq ($(MODULE),test_l1_tile_mux)
TOPLEVEL = tb_l1_tile_mux
VERILOG_SOURCES = \
    $(TILE_PKG) \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    ../../rtl/directory/dir_ctrl.sv \
    ../../rtl/tile/home_decode.sv \
    $(MUX) \
    tb_l1_tile_mux.sv
endif

# the 4x4 build (T9): tile_pkg's package parameter N is overridden by
# generating a build-local copy with N=4 - the canonical tile_pkg.sv is never
# touched - and by overriding the harness tile id to 3.
ifeq ($(MODULE),test_intra_tile_mux_4x4)
TOPLEVEL = tb_intra_tile_mux
VERILOG_SOURCES = \
    $(SIM_BUILD)/tile_pkg_4x4.sv \
    ../../rtl/tile/home_decode.sv \
    $(MUX) \
    tb_intra_tile_mux.sv
COMPILE_ARGS += -Ptb_intra_tile_mux.TILE=3
$(SIM_BUILD)/tile_pkg_4x4.sv: $(TILE_PKG)
	@mkdir -p $(SIM_BUILD)
	sed 's/parameter int N = 2;/parameter int N = 4;/' $(TILE_PKG) > $@
endif

include $(shell cocotb-config --makefiles)/Makefile.sim
