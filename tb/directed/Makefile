# tb/directed — directed cocotb suites for the L2 bank (and, from step 1.4, the
# joint dir_ctrl + l2_ctrl + l2_bank coherence path).
#
#   make -C tb/directed                      # bank suite
#   make -C tb/directed MODULE=tb_l2_joint   # joint suite (added in step 1.4)
SIM        ?= icarus
MODULE     ?= tb_l2_bank
TOPLEVEL   ?= l2_bank
SIM_BUILD  ?= sim_build

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l2/l2_bank.sv

COMPILE_ARGS += -I../../rtl/pkg

include $(shell cocotb-config --makefiles)/Makefile.sim
