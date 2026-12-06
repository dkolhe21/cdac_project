SIM       ?= icarus
MODULE    ?= test_dma_4x4
TOPLEVEL  ?= tb_dma_4x4
TILE_PKG  ?= ../../rtl/pkg/tile_pkg.sv
SIM_BUILD ?= sim_build

# the 4x4 build defines a rule below; keep cocotb's default goal
.DEFAULT_GOAL := all

# The 4x4 build (step 6.2, ruling B4): the DMA tile is the 16th tile of a 4x4
# mesh, so the bench is compiled against a build-local copy of tile_pkg with
# N = 4 - the canonical rtl/pkg/tile_pkg.sv is never touched. The same rule
# pattern as tb_rtl_evidence/directed_intra_tile_mux/Makefile.
#
# The DMA engine can be pointed at another implementation (the red-first
# baseline builds: a stub with the same port list and no behaviour, and the
# pre-gate engine that has no B4 check).
DMA_TILE ?= ../../rtl/dma/dma_tile.sv

VERILOG_SOURCES = \
    $(SIM_BUILD)/tile_pkg_4x4.sv \
    ../../rtl/l2/l2_bank.sv \
    $(DMA_TILE) \
    tb_dma_4x4.sv

$(SIM_BUILD)/tile_pkg_4x4.sv: $(TILE_PKG)
	@mkdir -p $(SIM_BUILD)
	sed 's/parameter int N = 2;/parameter int N = 4;/' $(TILE_PKG) > $@

include $(shell cocotb-config --makefiles)/Makefile.sim
