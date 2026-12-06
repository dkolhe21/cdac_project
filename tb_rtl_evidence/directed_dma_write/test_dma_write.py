"""DMA_WRITE coherence path test suite (Phase F1, WP §3.11 / §16.11).

Four directed tests against the REAL RTL (rtl/dma/dma_tile.sv in its
coherence build, rtl/directory/dir_ctrl.sv, and two rtl/l1/l1_mesi_ctrl.sv
CPU tiles) in a 4x4 build:

  T1 - DMA_WRITE to a clean line: the DMA's read is a GETS issued by the
       L1-lite, the write is a DMA_WRITE with the line inline, the directory
       acks with DMA_ACK, the bank holds the copied line, and the L1-lite
       then answers a FWD_GETS with a DATAFWD carrying the right data.
  T2 - DMA_WRITE to a line held SHARED by two remote L1s: the directory
       invalidates both (INV -> INVACK) and then commits the DMA's data.
  T3 - DMA_WRITE to a line held MODIFIED by a remote L1: the directory
       forwards (FWD_GETM), the owner's write-back reaches the bank first and
       the DMA's data is the final value in the bank (WP §3.11 "Ordering").
  T4 - Two DMA writes to the same line in sequence: no lost update.
  T5 - Three DMA writes from three different sources in the SAME L1-lite set:
       the third fill evicts a victim from the 2-way L1-lite, and the last
       write is still the value in the bank (no lost update).
"""
import cocotb
from cocotb.triggers import RisingEdge, Timer

# the first source line of T5 (the victim that the third fill evicts)
LINE_A = 0x400


async def reset_dut(dut):
    dut.rst_n.value = 0
    dut.test_valid.value = 0
    dut.test_id.value = 0
    await Timer(20, units="ns")
    dut.rst_n.value = 1
    await Timer(20, units="ns")


async def run_test(dut, test_id, timeout_cycles=20000):
    """Run a single test by ID and return (pass, cycles)."""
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
    passed, cycles = await run_test(dut, 0, 20000)
    assert passed, f"T1 FAILED after {cycles} cycles: DMA_WRITE to a clean line failed"
    dut._log.info(f"T1 PASSED in {cycles} cycles")


@cocotb.test()
async def test_t2_dma_write_shared_line(dut):
    """T2: DMA_WRITE to a line held S in two remote L1s"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 1, 20000)
    assert passed, f"T2 FAILED after {cycles} cycles: DMA_WRITE to a shared line failed"
    dut._log.info(f"T2 PASSED in {cycles} cycles")


@cocotb.test()
async def test_t3_dma_write_modified_line(dut):
    """T3: DMA_WRITE to a line held M in a remote L1"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 2, 20000)
    assert passed, f"T3 FAILED after {cycles} cycles: DMA_WRITE to a modified line failed"
    dut._log.info(f"T3 PASSED in {cycles} cycles")


@cocotb.test()
async def test_t4_two_writes_same_line(dut):
    """T4: Two DMA writes to the same line in sequence"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 3, 20000)
    assert passed, f"T4 FAILED after {cycles} cycles: two writes to the same line failed"
    dut._log.info(f"T4 PASSED in {cycles} cycles")


@cocotb.test()
async def test_t5_three_writes_l1lite_eviction(dut):
    """T5: Three DMA writes from three sources in one L1-lite set (the victim path)"""
    await reset_dut(dut)
    passed, cycles = await run_test(dut, 4, 20000)
    assert passed, f"T5 FAILED after {cycles} cycles: the L1-lite eviction path failed"
    # The third fill evicts a victim from the 2-way L1-lite. The victim must be
    # RELEASED (a PUTS), or the directory keeps forwarding to a tile that no
    # longer holds the line (the L1-lite dropped it): the directory's entry for
    # the evicted line must end up released (DIR_I, no owner).
    rel = None
    for i in range(32):
        if int(dut.u_dir.ent_tag[i].value) == LINE_A:
            rel = int(dut.u_dir.ent_word[i].value)
            break
    assert rel is not None, "T5 FAILED: the directory does not track LINE_A"
    state = rel & 0x7            # the state field (DIR_I = 0)
    owner = (rel >> 3) & 0xf    # the owner field
    assert state == 0 and owner == 0, (
        f"T5 FAILED: the evicted line was not released "
        f"(dir state={state}, owner={owner}) - the directory would still "
        f"forward to the DMA tile that dropped the line")
    dut._log.info(f"T5 PASSED in {cycles} cycles")
