"""Run the committed cocotb suites through the cocotb runner API (no make needed)."""
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

ROOT = Path("/mnt/c/Users/VLSI-User/Downloads/synth")
TB = ROOT / "tb" / "directed"
SMOKE = ROOT / "tb" / "smoke"
RTL = ROOT / "rtl"
PKG = RTL / "pkg"
OUT = ROOT / "audit_run"

SUITES = {
    "test_clocked": dict(top="dff_async", module="test_clocked",
                         sources=[SMOKE / "tb_smoke.sv", SMOKE / "dff_async.sv"],
                         includes=[], test_dir=SMOKE),
    "test_smoke": dict(top="tb_smoke", module="test_smoke",
                       sources=[SMOKE / "tb_smoke.sv", SMOKE / "dff_async.sv"],
                       includes=[], test_dir=SMOKE),
    "tb_l2_bank": dict(top="l2_bank", module="tb_l2_bank",
                       sources=[PKG / "tile_pkg.sv", RTL / "l2" / "l2_bank.sv"],
                       includes=[PKG], test_dir=TB),
    "tb_l2_joint_direct": dict(top="tb_l2_joint_direct", module="tb_l2_joint_direct",
                               sources=[PKG / "tile_pkg.sv", RTL / "directory" / "dir_ctrl.sv",
                                        RTL / "l2" / "l2_ctrl.sv", RTL / "l2" / "l2_bank.sv",
                                        TB / "tb_l2_joint_direct.sv"],
                               includes=[PKG], test_dir=TB),
    "tb_l2_joint_mem": dict(top="tb_l2_joint_mem", module="tb_l2_joint_mem",
                            sources=[PKG / "tile_pkg.sv", RTL / "directory" / "dir_ctrl.sv",
                                     RTL / "l2" / "l2_ctrl.sv", RTL / "l2" / "l2_bank.sv",
                                     RTL / "l2" / "l2_mem_adapter.sv", RTL / "mem_tap" / "mem_tap.sv",
                                     TB / "tb_l2_joint_mem.sv"],
                            includes=[PKG], test_dir=TB),
}


def main() -> int:
    name = sys.argv[1]
    cfg = SUITES[name]
    build_dir = OUT / f"sim_{name}"
    runner = get_runner("icarus")
    runner.build(
        sources=cfg["sources"],
        includes=cfg["includes"],
        build_args=["-g2012"],
        hdl_toplevel=cfg["top"],
        build_dir=build_dir,
        timescale=("1ns", "1ps"),
        always=True,
    )
    xml = runner.test(
        test_module=cfg["module"],
        hdl_toplevel=cfg["top"],
        build_dir=build_dir,
        test_dir=cfg["test_dir"],
        timescale=("1ns", "1ps"),
        results_xml=str(build_dir / "results.xml"),
    )
    print("results:", xml)
    return 0


if __name__ == "__main__":
    sys.exit(main())
