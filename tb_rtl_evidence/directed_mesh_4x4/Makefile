SIM       ?= icarus
MODULE    ?= test_mesh_4x4
TOPLEVEL  ?= tb_mesh_4x4
TILE_PKG  ?= ../../rtl/pkg/tile_pkg.sv
SIM_BUILD ?= sim_build

# the 4x4 build defines a rule below; keep cocotb's default goal
.DEFAULT_GOAL := all

# The 4x4 build (Phase F2): the mesh is parameterised on N (rtl/pkg/tile_pkg.sv)
# and the 4x4 configuration is compiled against a build-local copy of tile_pkg
# with N = 4 - the canonical rtl/pkg/tile_pkg.sv is never touched. The same
# rule pattern as tb_rtl_evidence/directed_dma_write/Makefile.
#
# rtl/l2/l2_ctrl.sv pulls the package in with `include "tile_pkg.sv"; the
# build-local copy is compiled FIRST, so its include guard makes that pull a
# no-op and the 4x4 (N = 4) package is the one every module sees.
COMPILE_ARGS += -I../../rtl/pkg

# The mesh can be pointed at another implementation (the red-first baseline
# build: the pre-F2 mesh_top, which is the 2x2-only mesh).
MESH_TOP ?= ../../rtl/mesh/mesh_top.sv

VERILOG_SOURCES = \
    $(SIM_BUILD)/tile_pkg_4x4.sv \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    ../../rtl/tile/home_decode.sv \
    ../../rtl/tile/intra_tile_mux.sv \
    ../../rtl/directory/dir_ctrl.sv \
    ../../rtl/l2/l2_bank.sv \
    ../../rtl/l2/l2_ctrl.sv \
    ../../rtl/l2/l2_mem_adapter.sv \
    ../../rtl/nic/nic.sv \
    ../../rtl/router/router.sv \
    ../../rtl/tile/cpu_tile.sv \
    ../../rtl/dma/dma_tile.sv \
    ../../rtl/dma/dma_mesh_tile.sv \
    $(MESH_TOP) \
    tb_mesh_4x4.sv

$(SIM_BUILD)/tile_pkg_4x4.sv: $(TILE_PKG)
	@mkdir -p $(SIM_BUILD)
	sed 's/parameter int N = 2;/parameter int N = 4;/' $(TILE_PKG) > $@

include $(shell cocotb-config --makefiles)/Makefile.sim
