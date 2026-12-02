"""Directed cocotb tests for STEP 2.2a: the memory tap (LLD memory channel).

Contract (plan.md:95; LLD_2x2_mesh.md:51):
  * 1-cycle registered read: mem_rd + mem_addr at edge T -> mem_rdata at T+1
  * synchronous write: mem_wr + mem_addr + mem_wdata committed at the edge
  * a never-written line reads 0 (clean fill)
  * 256 MB window at 0x0000_0000; outside reads 0 and writes are ignored
  * off the NoC: only the LLD mem_* channel exists

Red baseline: `make RTL=stub_mem_tap.sv` (wrong constant, writes ignored).
Green:          `make`
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ReadOnly, ClockCycles

WINDOW_END = 0x1000_0000
LINE_BITS = 512
LINE_BYTES = 64


async def _reset(dut):
    dut.rst_n.value = 0
    dut.mem_rd.value = 0
    dut.mem_wr.value = 0
    dut.mem_addr.value = 0
    dut.mem_wdata.value = 0
    await ClockCycles(dut.clk, 2)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 1)


async def _write(dut, addr, data):
    await FallingEdge(dut.clk)
    dut.mem_wr.value = 1
    dut.mem_addr.value = addr
    dut.mem_wdata.value = data
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.mem_wr.value = 0


async def _read(dut, addr):
    await FallingEdge(dut.clk)
    dut.mem_rd.value = 1
    dut.mem_addr.value = addr
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.mem_rd.value = 0
    return int(dut.mem_rdata.value)


@cocotb.test()
async def test_T1_store_then_load_one_cycle(dut):
    """A written line is readable one cycle after the read is accepted."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    await _write(dut, 0x1000, 0xDEAD_BEEF)
    assert await _read(dut, 0x1000) == 0xDEAD_BEEF


@cocotb.test()
async def test_T2_clean_fill_reads_zero(dut):
    """A line never written reads as zero (clean fill)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    assert await _read(dut, 0x2000) == 0


@cocotb.test()
async def test_T3_address_independence(dut):
    """Two lines do not alias."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    await _write(dut, 0x1000, 0xAAAA)
    await _write(dut, 0x1000 + LINE_BYTES, 0xBBBB)
    assert await _read(dut, 0x1000) == 0xAAAA
    assert await _read(dut, 0x1000 + LINE_BYTES) == 0xBBBB


@cocotb.test()
async def test_T4_overwrite(dut):
    """A second write replaces the line."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    await _write(dut, 0x1000, 0x1111)
    await _write(dut, 0x1000, 0x2222)
    assert await _read(dut, 0x1000) == 0x2222


@cocotb.test()
async def test_T5_lld_channel_only_no_noc(dut):
    """Structural guard: LLD channel present, no NoC ports."""
    for name in ("mem_rd", "mem_wr", "mem_addr", "mem_wdata",
                 "mem_rdata", "mem_ready"):
        assert hasattr(dut, name), f"missing LLD signal {name}"
    for name in ("noc_req_valid", "noc_rsp_valid", "noc_valid", "flit"):
        assert not hasattr(dut, name), f"NoC signal {name} present"


@cocotb.test()
async def test_T6_window_decode(dut):
    """Last in-window line works; outside the 256 MB window is ignored."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    last = WINDOW_END - LINE_BYTES
    await _write(dut, last, 0xCAFE)
    assert await _read(dut, last) == 0xCAFE
    assert await _read(dut, WINDOW_END) == 0
    await _write(dut, WINDOW_END, 0xFEED)
    assert await _read(dut, WINDOW_END) == 0


@cocotb.test()
async def test_T7_registered_read_timing(dut):
    """The read is registered: data appears the cycle after the accept edge."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    await _write(dut, 0x1000, 0x1234)
    await FallingEdge(dut.clk)
    dut.mem_rd.value = 1
    dut.mem_addr.value = 0x1000
    # same cycle, before the accept edge: the previous value is still on the bus
    assert int(dut.mem_rdata.value) != 0x1234
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert int(dut.mem_rdata.value) == 0x1234
    await FallingEdge(dut.clk)
    dut.mem_rd.value = 0
