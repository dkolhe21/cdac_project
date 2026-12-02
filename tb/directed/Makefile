# tb/directed — directed cocotb suites for the L2 bank (and, from step 1.4, the
# joint dir_ctrl + l2_ctrl + l2_bank coherence path).
#
#   make -C tb/directed                      # bank suite
#   make -C tb/directed MODULE=tb_l2_joint_direct   # joint suite (step 1.4, direct cocotb)
SIM        ?= icarus
MODULE     ?= tb_l2_bank
TOPLEVEL   ?= l2_bank
SIM_BUILD  ?= sim_build

# the wrapper rule below must not become the default goal
.DEFAULT_GOAL := all

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l2/l2_bank.sv

COMPILE_ARGS += -I../../rtl/pkg

# ---- joint suite (step 1.4: dir_ctrl + l2_ctrl + l2_bank, DIRECT cocotb) ---
# tb/directed/tb_l2_joint_direct.py + tb_l2_joint_direct.sv own the test.
# No generated adapter: the R3 adapter is PYTHON (a list with push/pop) in
# tb_l2_joint_direct.py, breakpoint-able in isolation.
# L2_CTRL can be pointed at another l2_ctrl to reproduce a regression - use a
# fresh SIM_BUILD with it, the simulator image is not rebuilt on a changed
# source list alone.
L2_CTRL ?= ../../rtl/l2/l2_ctrl.sv

ifeq ($(MODULE),tb_l2_joint_direct)
TOPLEVEL  = tb_l2_joint_direct
SIM_BUILD = sim_build_joint_direct
VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/directory/dir_ctrl.sv \
    $(L2_CTRL) \
    ../../rtl/l2/l2_bank.sv \
    tb_l2_joint_direct.sv
endif

# ---- joint mem adapter suite (step 2.2b) ----
ifeq ($(MODULE),tb_l2_joint_mem)
TOPLEVEL  = tb_l2_joint_mem
SIM_BUILD = sim_build_joint_mem
VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/directory/dir_ctrl.sv \
    ../../rtl/l2/l2_ctrl.sv \
    ../../rtl/l2/l2_bank.sv \
    ../../rtl/l2/l2_mem_adapter.sv \
    ../../rtl/mem_tap/mem_tap.sv \
    tb_l2_joint_mem.sv
endif

include $(shell cocotb-config --makefiles)/Makefile.sim
