"""DMA_WRITE coherence path test suite (Phase F1).
Four directed tests against rtl/dma/dma_tile.sv with coherence path:
  T1 — DMA_WRITE to a clean line
  T2 — DMA_WRITE to line held S in remote L1
  T3 — DMA_WRITE to line held M in remote L1
  T4 — Two DMA channels writing same line in sequence
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

async def reset_dut(dut):
    dut.rst_n.value = 0
    dut.test_valid.value = 0
    dut.test_id.value = 0
    await Timer(20, units="ns")
    dut.rst_n.value = 1
    await Timer(20, units="ns")

async def run_test(dut, test_id, timeout_cycles=5000):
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
async def test_t1_dma_write_clean_line(dut):
    """T1: DMA_WRITE to a clean line"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 0, 5000)
    assert passed, f"T1 FAILED after {cycles} cycles: DMA_WRITE to clean line failed"
    dut._log.info(f"T1 PASSED in {cycles} cycles")

@cocotb.test()
async def test_t2_dma_write_shared_line(dut):
    """T2: DMA_WRITE to line held S in remote L1"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 1, 5000)
    assert passed, f"T2 FAILED after {cycles} cycles: DMA_WRITE to S line failed"
    dut._log.info(f"T2 PASSED in {cycles} cycles")

@cocotb.test()
async def test_t3_dma_write_modified_line(dut):
    """T3: DMA_WRITE to line held M in remote L1"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 2, 5000)
    assert passed, f"T3 FAILED after {cycles} cycles: DMA_WRITE to M line failed"
    dut._log.info(f"T3 PASSED in {cycles} cycles")

@cocotb.test()
async def test_t4_two_writes_same_line(dut):
    """T4: Two DMA channels writing same line in sequence"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 3, 5000)
    assert passed, f"T4 FAILED after {cycles} cycles: two writes to same line failed"
    dut._log.info(f"T4 PASSED in {cycles} cycles")
