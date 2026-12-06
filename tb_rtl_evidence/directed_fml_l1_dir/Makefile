SIM      ?= icarus
MODULE   ?= test_fml_l1_dir
TOPLEVEL ?= tb_fml_l1_dir

# rtl/l2/l2_ctrl.sv pulls the package in with `include "tile_pkg.sv"
COMPILE_ARGS += -I../../rtl/pkg

# The harness under test. The red-first baseline build points this at the
# pre-step-5.2 harness (git show HEAD:tb_rtl_evidence/sby_k64/fml_l1_dir.sv).
HARNESS ?= ../sby_k64/fml_l1_dir.sv
export HARNESS

# The SVA checker cannot be parsed by Icarus (the enum comparisons inside the
# immediate assertions and $past outside a concurrent assertion), so the
# simulation uses a port-compatible stub. The properties themselves are checked
# by the formal run, which is deferred to the college machine.
VERILOG_SOURCES = \
    ../../rtl/pkg/tile_pkg.sv \
    ../../rtl/l1/l1_mesi_ctrl.sv \
    ../../rtl/directory/dir_ctrl.sv \
    sva_l1_dir_stub.sv \
    $(HARNESS) \
    tb_fml_l1_dir.sv

include $(shell cocotb-config --makefiles)/Makefile.sim
