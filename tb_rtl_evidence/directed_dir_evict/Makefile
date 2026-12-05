SIM      ?= icarus
MODULE   ?= tb_dir_evict
TOPLEVEL ?= tb_dir_evict

# PROBE=0 compiles the bench against a dir_ctrl WITHOUT the step-3.2 probe
# ports (the red-first baseline: the pre-3.2 dir_ctrl).
PROBE    ?= 1
COMPILE_ARGS += -Ptb_dir_evict.PROBE_PRESENT=$(PROBE)

# DIR_CTRL can point at another dir_ctrl (the red-first baseline build).
DIR_CTRL ?= ../../rtl/directory/dir_ctrl.sv

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    $(DIR_CTRL) \
    tb_dir_evict.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
