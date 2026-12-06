"""Stale UNBLOCK test suite for dir_ctrl (Phase D).
Four directed tests against rtl/directory/dir_ctrl.sv:
  1. DIR_E with stale UNBLOCK in VC_RESP: GETS for different line must complete
  2. DIR_MEM_WAIT with stale UNBLOCK in VC_RESP: matching UNBLOCK must reach
  3. Stale UNBLOCK drained without side-effects (no state change, no bank write)
  4. Two remote transactions through one home directory with a stale UNBLOCK
     in between: both must complete
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer
from cocotb.regression import TestFactory

async def reset_dut(dut):
    dut.rst_n.value = 0
    dut.test_valid.value = 0
    dut.test_id.value = 0
    await Timer(20, units="ns")
    dut.rst_n.value = 1
    await Timer(20, units="ns")

async def run_test(dut, test_id, timeout_cycles=5000):
    """Run a single test by ID and return (pass, cycles)"""
    dut.test_id.value = test_id
    dut.test_valid.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")
    dut.test_valid.value = 0

    for i in range(timeout_cycles):
        await RisingEdge(dut.clk)
        await Timer(1, units="ps")
        if int(dut.test_done.value):
            return (int(dut.test_result.value) == 0xCAFEBABE, i)

    return (False, timeout_cycles)

@cocotb.test()
async def test_t1_dir_e_stale_unblock(dut):
    """T1: DIR_E with stale UNBLOCK in VC_RESP — GETS for different line must complete"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 0, 5000)
    assert passed, f"T1 FAILED after {cycles} cycles: stale UNBLOCK blocked different-line GETS"
    dut._log.info(f"T1 PASSED in {cycles} cycles")

@cocotb.test()
async def test_t2_mem_wait_stale_unblock(dut):
    """T2: DIR_MEM_WAIT with stale UNBLOCK — matching UNBLOCK must reach"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 1, 5000)
    assert passed, f"T2 FAILED after {cycles} cycles: matching UNBLOCK blocked by stale"
    dut._log.info(f"T2 PASSED in {cycles} cycles")

@cocotb.test()
async def test_t3_drain_no_side_effects(dut):
    """T3: Stale UNBLOCK drained without side-effects"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 2, 1000)
    assert passed, f"T3 FAILED after {cycles} cycles: UNBLOCK drain caused side effects"
    dut._log.info(f"T3 PASSED in {cycles} cycles")

@cocotb.test()
async def test_t4_two_remote_transactions(dut):
    """T4: Two remote transactions through one home directory (previously avoided)"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 3, 5000)
    assert passed, f"T4 FAILED after {cycles} cycles: second remote transaction blocked"
    dut._log.info(f"T4 PASSED in {cycles} cycles")
