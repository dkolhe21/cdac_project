SIM      ?= icarus
MODULE   ?= test_dir_array
TOPLEVEL ?= tb_dir_array

# PROBE=0 compiles the bench against a dir_ctrl WITHOUT the step-3.2 probe
# ports (the red-first baseline: the pre-3.2 dir_ctrl).
PROBE    ?= 1
COMPILE_ARGS += -Ptb_dir_array.PROBE_PRESENT=$(PROBE)

# DIR_CTRL can point at another dir_ctrl (the red-first baseline build).
DIR_CTRL ?= ../../rtl/directory/dir_ctrl.sv

VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    $(DIR_CTRL) \
    tb_dir_array.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
