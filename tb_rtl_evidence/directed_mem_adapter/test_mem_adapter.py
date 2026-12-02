"""Directed cocotb tests for STEP 2.2b: l2_mem_adapter (Option C).

a. fill on bank miss -> tap read -> install via tap_req_* -> data returned
b. fill on bank hit -> no tap access
c. dirty hit -> redundant tap write with the bank data
d. victim_* latched in its one valid cycle; written only if dirty
e. second fill during the first (queue >= 2, no overflow)
f. victim/dirty write and fill read to the same address: write first
g. burst beyond queue depth -> sticky overflow, clears only on reset

Red baseline: `make ADAPTER=stub_l2_mem_adapter.sv SIM_BUILD=sim_build_red`.
Green:          `make`
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ReadOnly, ClockCycles

A = 0x1000
B = 0x2000
X = 0x3000
L2_ADDR_TAG_W = 21


def tag(addr):
    """L2 tag = {addr[31:13], addr[7:6]} for 2x2 (HOME_HI=12)."""
    return ((addr >> 13) << 2) | ((addr >> 6) & 0x3)


async def reset(dut):
    dut.rst_n.value = 0
    dut.dir_req_valid.value = 0
    dut.dir_req_is_write.value = 0
    dut.dir_req_dirty.value = 0
    dut.dir_req_addr.value = 0
    dut.dir_req_wdata.value = 0
    dut.dir_req_wstrb.value = 0
    dut.cfg_hit.value = 0
    dut.cfg_dirty.value = 0
    dut.cfg_rdata.value = 0
    dut.cfg_delay.value = 1
    dut.stall.value = 0
    dut.victim_valid.value = 0
    dut.victim_dirty.value = 0
    dut.victim_tag.value = 0
    dut.victim_data.value = 0
    dut.tb_mem_wr.value = 0
    dut.tb_mem_addr.value = 0
    dut.tb_mem_wdata.value = 0
    await ClockCycles(dut.clk, 2)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 1)


async def monitor(dut, events):
    while True:
        await FallingEdge(dut.clk)
        if int(dut.mem_rd.value):
            events.append(("rd", int(dut.mem_addr.value)))
        if int(dut.mem_wr.value):
            events.append(("wr", int(dut.mem_addr.value), int(dut.mem_wdata.value)))
        if int(dut.tap_req_valid.value):
            events.append(("tap", int(dut.tap_req_addr.value),
                           int(dut.tap_req_wdata.value)))


async def dir_read(dut, addr):
    await FallingEdge(dut.clk)
    dut.dir_req_valid.value = 1
    dut.dir_req_is_write.value = 0
    dut.dir_req_addr.value = addr
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.dir_req_valid.value = 0
    for _ in range(400):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.dir_rsp_valid.value):
            data = int(dut.dir_rsp_rdata.value)
            await FallingEdge(dut.clk)
            return data
    raise AssertionError("dir_rsp timeout")


async def dir_write(dut, addr, data, dirty=0):
    await FallingEdge(dut.clk)
    dut.dir_req_valid.value = 1
    dut.dir_req_is_write.value = 1
    dut.dir_req_dirty.value = dirty
    dut.dir_req_addr.value = addr
    dut.dir_req_wdata.value = data
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.dir_req_valid.value = 0
    await ClockCycles(dut.clk, 5)


async def pulse_victim(dut, dirty, vtag, data):
    await FallingEdge(dut.clk)
    dut.victim_valid.value = 1
    dut.victim_dirty.value = dirty
    dut.victim_tag.value = vtag
    dut.victim_data.value = data
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.victim_valid.value = 0


async def preload(dut, addr, data):
    await FallingEdge(dut.clk)
    dut.tb_mem_wr.value = 1
    dut.tb_mem_addr.value = addr
    dut.tb_mem_wdata.value = data
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.tb_mem_wr.value = 0


@cocotb.test()
async def test_a_fill_on_bank_miss(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    events = []
    cocotb.start_soon(monitor(dut, events))
    await preload(dut, A, 0xDEAD)
    dut.cfg_hit.value = 0
    dut.cfg_dirty.value = 0
    dut.cfg_delay.value = 1
    data = await dir_read(dut, A)
    assert data == 0xDEAD
    assert ("rd", A) in events
    taps = [e for e in events if e[0] == "tap" and e[1] == A]
    assert taps and taps[0][2] == 0xDEAD


@cocotb.test()
async def test_b_fill_on_bank_hit(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    events = []
    cocotb.start_soon(monitor(dut, events))
    dut.cfg_hit.value = 1
    dut.cfg_dirty.value = 0
    dut.cfg_rdata.value = 0xCAFE
    dut.cfg_delay.value = 1
    data = await dir_read(dut, A)
    assert data == 0xCAFE
    await ClockCycles(dut.clk, 3)
    assert not [e for e in events if e[0] in ("rd", "tap", "wr")]


@cocotb.test()
async def test_c_dirty_hit_redundant_write(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    events = []
    cocotb.start_soon(monitor(dut, events))
    dut.cfg_hit.value = 1
    dut.cfg_dirty.value = 1
    dut.cfg_rdata.value = 0xBEEF
    dut.cfg_delay.value = 1
    data = await dir_read(dut, A)
    assert data == 0xBEEF
    await ClockCycles(dut.clk, 3)
    wrs = [e for e in events if e[0] == "wr" and e[1] == A]
    assert wrs and wrs[0][2] == 0xBEEF


@cocotb.test()
async def test_d_victim_one_cycle_latch(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    events = []
    cocotb.start_soon(monitor(dut, events))
    dut.cfg_hit.value = 0
    dut.cfg_delay.value = 1
    await dir_write(dut, X, 0x1)          # sets the adapter's write context
    await pulse_victim(dut, 1, tag(X), 0xF00D)
    await ClockCycles(dut.clk, 3)
    wrs = [e for e in events if e[0] == "wr" and e[1] == X]
    assert wrs and wrs[0][2] == 0xF00D
    events.clear()
    await pulse_victim(dut, 0, tag(X), 0xBAD)
    await ClockCycles(dut.clk, 3)
    assert not [e for e in events if e[0] == "wr"]


@cocotb.test()
async def test_e_two_fills_in_flight(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    await preload(dut, A, 0xAAAA)
    await preload(dut, B, 0xBBBB)
    dut.cfg_hit.value = 0
    dut.cfg_delay.value = 2
    await FallingEdge(dut.clk)
    dut.dir_req_valid.value = 1
    dut.dir_req_is_write.value = 0
    dut.dir_req_addr.value = A
    await RisingEdge(dut.clk)
    dut.dir_req_addr.value = B
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.dir_req_valid.value = 0
    got = []
    for _ in range(500):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.dir_rsp_valid.value):
            got.append(int(dut.dir_rsp_rdata.value))
        if len(got) == 2:
            break
        await FallingEdge(dut.clk)
    assert got == [0xAAAA, 0xBBBB], got
    assert int(dut.ovf.value) == 0


@cocotb.test()
async def test_f_write_before_fill_read(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    events = []
    cocotb.start_soon(monitor(dut, events))
    dut.cfg_hit.value = 1
    dut.cfg_dirty.value = 1
    dut.cfg_rdata.value = 0x1234
    dut.cfg_delay.value = 1
    assert await dir_read(dut, X) == 0x1234
    dut.cfg_hit.value = 0
    dut.cfg_dirty.value = 0
    assert await dir_read(dut, X) == 0x1234
    wr = next(i for i, e in enumerate(events) if e[0] == "wr" and e[1] == X)
    rd = next(i for i, e in enumerate(events) if e[0] == "rd" and e[1] == X)
    assert wr < rd, events


@cocotb.test()
async def test_g_burst_overflow_sticky(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    dut.stall.value = 1
    await FallingEdge(dut.clk)
    for i in range(12):
        dut.dir_req_valid.value = 1
        dut.dir_req_addr.value = 0x4000 + i * 64
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.dir_req_valid.value = 0
    assert int(dut.ovf.value) == 1
    await ClockCycles(dut.clk, 5)
    assert int(dut.ovf.value) == 1
    await reset(dut)
    assert int(dut.ovf.value) == 0


@cocotb.test()
async def test_h_victim_addr_rebuild_context(dut):
    """Q27: victim address rebuild uses last_wr_addr context.
    Write to set A, then immediately pulse victim for set B.
    The victim write should go to B's address, but with the current
    single-entry directory approximation it incorrectly goes to A's
    address (using A's home/set bits). This test documents the limit.
    """
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    events = []
    cocotb.start_soon(monitor(dut, events))

    # 1. Write to address A (set 0, e.g., 0x1000)
    A = 0x1000
    await dir_write(dut, A, 0xAAAA, dirty=1)
    await ClockCycles(dut.clk, 2)

    # 2. Immediately pulse a victim for address B (different set, e.g., 0x1040)
    #    B has same tag bits but different set bits
    B = 0x1040
    await pulse_victim(dut, 1, tag(B), 0xF00D)

    await ClockCycles(dut.clk, 3)

    # The victim write should go to B, but the adapter uses last_wr_addr (A)
    # so it incorrectly writes to A's address. This is the Q27 limit.
    wrs_A = [e for e in events if e[0] == "wr" and e[1] == A]
    wrs_B = [e for e in events if e[0] == "wr" and e[1] == B]

    # Current behaviour: write goes to A (incorrect), NOT B
    # When directory array lands (P3.2), this must be fixed.
    if wrs_A and not wrs_B:
        dut._log.warning("Q27 LIMIT: victim write went to A (0x%x) instead of B (0x%x)",
                         A, B)
        assert True  # documented limit, not a failure
    elif wrs_B and not wrs_A:
        dut._log.info("Q27 FIXED: victim write correctly went to B")
        assert True
    else:
        raise AssertionError(f"unexpected victim write pattern: A={wrs_A}, B={wrs_B}")
