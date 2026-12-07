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


async def collision_monitor(dut, collisions):
    """A1: mem_rd and mem_wr must never be high in the same cycle - the
    channel mux would drive the fill's address with the writeback's data."""
    while True:
        await FallingEdge(dut.clk)
        if int(dut.mem_rd.value) and int(dut.mem_wr.value):
            collisions.append((int(dut.mem_addr.value),
                               int(dut.mem_wdata.value)))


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
    """Q27: victim address rebuild must use the in-flight entry's context,
    not last_wr_addr. Write to set A (0x1000), then fill-miss read to set B
    (0x1080) which evicts a dirty line. The victim write must go to B's
    address, not A's.
    """
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    events = []
    cocotb.start_soon(monitor(dut, events))

    # 1. Write to address A (set 0: 0x1000) - makes it dirty
    A = 0x1000
    await dir_write(dut, A, 0xAAAA, dirty=1)
    await ClockCycles(dut.clk, 2)

    # 2. Fill-miss read to address B (set 1: 0x1080) - same upper tag, different L2 set
    #    This will be a bank miss, tap read, then tap write install which evicts
    #    the dirty line in set 1. The victim should be from set B.
    B = 0x1080  # set 1 (0x1080 has L2 set = 1)
    await preload(dut, B, 0xBBBB)  # preload memory so fill gets data
    dut.cfg_hit.value = 0
    dut.cfg_dirty.value = 0
    dut.cfg_delay.value = 2
    read_task = cocotb.start_soon(dir_read(dut, B))

    # Wait for the tap install (tap_req_valid) which is the bank write that causes eviction
    for _ in range(200):
        await RisingEdge(dut.clk)
        if int(dut.tap_req_valid.value) == 1 and int(dut.tap_req_ready.value) == 1:
            break
    else:
        raise AssertionError("tap install never happened")

    # Next cycle: bank presents victim for the tap write's set (B)
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    await pulse_victim(dut, 1, tag(B), 0xF00D)

    await read_task
    await ClockCycles(dut.clk, 3)

    # The victim write must go to B's address (set 1), NOT A's address (set 0)
    wrs_A = [e for e in events if e[0] == "wr" and e[1] == A]
    wrs_B = [e for e in events if e[0] == "wr" and e[1] == B]

    # CORRECT behavior: victim write goes to B
    if wrs_B and not wrs_A:
        dut._log.info("Q27 CORRECT: victim write went to B (0x%x)", B)
        assert True
    elif wrs_A and not wrs_B:
        dut._log.error("Q27 DEFECT: victim write went to A (0x%x) instead of B (0x%x)",
                       A, B)
        assert False, "victim write went to wrong address"
    else:
        raise AssertionError(f"unexpected victim write pattern: A={wrs_A}, B={wrs_B}")


@cocotb.test()
async def test_i_two_requests_different_sets_victim(dut):
    """E2: two fill-miss reads to different sets, each followed by victim.
    Each victim write must use the tap install's address context (rem_accept_addr),
    not a stale address.
    """
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    events = []
    cocotb.start_soon(monitor(dut, events))

    # 1. Fill-miss read to C (set 0: 0x1100) - tap install for C
    C = 0x1100  # set 0
    await preload(dut, C, 0xCCCC)
    dut.cfg_hit.value = 0
    dut.cfg_dirty.value = 0
    dut.cfg_delay.value = 2
    read_task_c = cocotb.start_soon(dir_read(dut, C))

    # Wait for tap install for C
    for _ in range(200):
        await RisingEdge(dut.clk)
        if int(dut.tap_req_valid.value) == 1 and int(dut.tap_req_ready.value) == 1:
            break
    else:
        raise AssertionError("tap install for C never happened")

    # Next cycle: bank presents victim for C's set (set 0)
    # Test provides a victim with a DIFFERENT tag (simulating old line A)
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    await pulse_victim(dut, 1, 0xABCD, 0xF00D)  # victim_tag = 0xABCD (not C's tag)

    await read_task_c
    await ClockCycles(dut.clk, 2)

    # 2. Fill-miss read to D (set 1: 0x1180) - tap install for D
    D = 0x1180  # set 1
    await preload(dut, D, 0xDDDD)
    dut.cfg_hit.value = 0
    dut.cfg_dirty.value = 0
    dut.cfg_delay.value = 2
    read_task_d = cocotb.start_soon(dir_read(dut, D))

    # Wait for tap install for D
    for _ in range(200):
        await RisingEdge(dut.clk)
        if int(dut.tap_req_valid.value) == 1 and int(dut.tap_req_ready.value) == 1:
            break
    else:
        raise AssertionError("tap install for D never happened")

    # Next cycle: bank presents victim for D's set (set 1)
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    await pulse_victim(dut, 1, 0xEF12, 0xF00E)  # victim_tag = 0xEF12 (not D's tag)

    await read_task_d
    await ClockCycles(dut.clk, 10)

    # Check victim writes have correct HOME (tile 0) and L2_SET
    # C = 0x1100 -> L2 set = bits 10:8 = 001 (set 1), HOME = bits 12:11 = 00 (tile 0)
    # D = 0x1180 -> L2 set = bits 10:8 = 011 (set 3), HOME = bits 12:11 = 00 (tile 0)
    def home(addr): return (addr >> 11) & 0x3
    def l2_set(addr): return (addr >> 8) & 0x7

    wrs_C = [e for e in events if e[0] == "wr" and l2_set(e[1]) == l2_set(C) and home(e[1]) == home(C)]
    wrs_D = [e for e in events if e[0] == "wr" and l2_set(e[1]) == l2_set(D) and home(e[1]) == home(D)]

    # CORRECT: victim writes go to addresses with C and D's HOME/L2_SET
    if wrs_C and wrs_D:
        dut._log.info("E2 CORRECT: victim writes went to C (0x%x) and D (0x%x)", C, D)
        assert True
    else:
        raise AssertionError(f"E2 FAIL: victim writes went to C={wrs_C}, D={wrs_D}")


@cocotb.test()
async def test_j_rd_wr_collision(dut):
    """D1: a dirty-victim writeback overlapping a fill miss must never drive
    mem_rd and mem_wr together, and the writeback must land at its own
    address.

    Seed: A is the victim's line, C the fill address. C shares its home and
    L2 set with A, so the victim address rebuilt from victim_tag(A) and the
    bank-accepted context C is exactly A. The dirty victim is pulsed in the
    cycle the REM response is sampled: its WB entry is pushed at the edge
    that enters S_MEM_RD, so it sits at the WB head exactly while the fill
    read is active (!wb_empty && !wb_busy).
    """
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    A = 0x1000        # the victim's line
    C = 0x1040        # the fill address: same home + L2 set as A
    PAT_A = 0xA5A5
    PAT_C = 0xC3C3
    PAT_VICTIM = 0x5A5A
    await preload(dut, A, PAT_A)
    await preload(dut, C, PAT_C)

    dut.cfg_hit.value = 0
    dut.cfg_dirty.value = 0
    dut.cfg_delay.value = 2

    events = []
    collisions = []
    cocotb.start_soon(monitor(dut, events))
    cocotb.start_soon(collision_monitor(dut, collisions))

    read_task = cocotb.start_soon(dir_read(dut, C))
    for _ in range(200):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.rem_resp_valid_obs.value):
            break
    else:
        raise AssertionError("no REM response")
    # the adapter samples the response at the end of this cycle and enters
    # S_MEM_RD; the victim pulse is sampled at the same edge
    await pulse_victim(dut, 1, tag(A), PAT_VICTIM)

    fill = await read_task
    await ClockCycles(dut.clk, 5)

    # A1: no cycle drove both channels
    assert not collisions, \
        f"A1: mem_rd and mem_wr were high together: {collisions}"
    # A2: the fill installed C's memory contents, not A's
    assert fill == PAT_C, f"A2: fill data {fill:#x} != memory at C {PAT_C:#x}"
    taps = [e for e in events if e[0] == "tap" and e[1] == C]
    assert taps and taps[-1][2] == PAT_C, f"A2: install events {taps}"
    # A3: the writeback landed at A (and nothing wrote the victim data to C)
    wrs_A = [e for e in events if e[0] == "wr" and e[1] == A]
    wrs_C = [e for e in events if e[0] == "wr" and e[1] == C
             and e[2] == PAT_VICTIM]
    assert wrs_A and wrs_A[0][2] == PAT_VICTIM, \
        f"A3: no writeback to A with the victim data (events {events})"
    assert not wrs_C, f"A3: the victim data was written to C: {wrs_C}"
    assert await dir_read(dut, A) == PAT_VICTIM, \
        "A3: memory at A does not hold the victim data"
