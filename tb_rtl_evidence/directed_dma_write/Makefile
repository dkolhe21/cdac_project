SIM       ?= icarus
MODULE    ?= test_dma_write
TOPLEVEL  ?= tb_dma_write
TILE_PKG  ?= ../../rtl/pkg/tile_pkg.sv
SIM_BUILD ?= sim_build

# the 4x4 build defines a rule below; keep cocotb's default goal
.DEFAULT_GOAL := all

# The F1 bench is a 4x4 build (Phase F1, WP §3.11): the DMA tile is the 16th
# tile of the 4x4 mesh, so the bench is compiled against a build-local copy of
# tile_pkg with N = 4 - the canonical rtl/pkg/tile_pkg.sv is never touched.
# The same rule pattern as tb_rtl_evidence/directed_dma_4x4/Makefile.
#
# The sources are the REAL RTL: the DMA tile (the coherence path), the
# directory (the DMA_WRITE service) and two CPU L1s (the remote sharers and
# the owner).
VERILOG_SOURCES = \
    $(SIM_BUILD)/tile_pkg_4x4.sv \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    ../../rtl/directory/dir_ctrl.sv \
    ../../rtl/dma/dma_tile.sv \
    tb_dma_write.sv

$(SIM_BUILD)/tile_pkg_4x4.sv: $(TILE_PKG)
	@mkdir -p $(SIM_BUILD)
	sed 's/parameter int N = 2;/parameter int N = 4;/' $(TILE_PKG) > $@

include $(shell cocotb-config --makefiles)/Makefile.sim
