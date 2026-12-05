SIM      ?= icarus
MODULE   ?= test_nic
TOPLEVEL ?= tb_nic

# NIC can point at another NIC implementation (the red-first baseline build:
# a stub with the same port list and no behaviour).
NIC ?= ../../rtl/nic/nic.sv

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    $(NIC) \
    tb_nic.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
