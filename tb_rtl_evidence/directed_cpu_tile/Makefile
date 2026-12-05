SIM      ?= icarus
MODULE   ?= test_cpu_tile
TOPLEVEL ?= tb_cpu_tile

# rtl/l2/l2_ctrl.sv pulls the package in with `include "tile_pkg.sv"
COMPILE_ARGS += -I../../rtl/pkg

# The cpu_tile can be pointed at another implementation (the red-first
# baseline build: a stub with the same port list and no behaviour).
CPU_TILE ?= ../../rtl/tile/cpu_tile.sv

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    ../../rtl/tile/home_decode.sv \
    ../../rtl/tile/intra_tile_mux.sv \
    ../../rtl/directory/dir_ctrl.sv \
    ../../rtl/l2/l2_bank.sv \
    ../../rtl/l2/l2_ctrl.sv \
    ../../rtl/l2/l2_mem_adapter.sv \
    ../../rtl/nic/nic.sv \
    ../../rtl/router/router.sv \
    $(CPU_TILE) \
    ../../rtl/mem_tap/mem_tap.sv \
    tb_cpu_tile.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
