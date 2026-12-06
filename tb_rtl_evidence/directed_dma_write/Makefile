SIM       ?= icarus
MODULE    ?= test_dma_write
TOPLEVEL  ?= tb_dma_write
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
    ../../rtl/dma/dma_tile.sv \
    tb_dma_write.sv

COMPILE_ARGS = -I../../rtl/pkg

include $(shell cocotb-config --makefiles)/Makefile.sim
