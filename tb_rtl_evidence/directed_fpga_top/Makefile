SIM      ?= icarus
MODULE   ?= test_fpga_top
TOPLEVEL ?= tb_fpga_top

# rtl/l2/l2_ctrl.sv pulls the package in with `include "tile_pkg.sv"
COMPILE_ARGS += -I../../rtl/pkg

# The wrapper can be pointed at another implementation (the red-first
# baseline build: a stub with the same port list and no behaviour).
FPGA_TOP ?= ../../rtl/mesh/fpga_top.sv
FPGA_MEM ?= ../../rtl/mesh/fpga_mem.sv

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
    ../../rtl/tile/cpu_tile.sv \
    ../../rtl/mesh/mesh_top.sv \
    $(FPGA_MEM) \
    $(FPGA_TOP) \
    tb_fpga_top.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
