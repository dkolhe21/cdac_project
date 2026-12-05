SIM      ?= icarus
MODULE   ?= test_router
TOPLEVEL ?= tb_router

# The router can be pointed at another implementation (the red-first baseline
# build: a stub with the same port list and no behaviour).
ROUTER ?= ../../rtl/router/router.sv

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    $(ROUTER) \
    tb_router.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
