"""Step 6.2 — the DMA device tile's engine core (WP §3.11, ruling B4).

Three directed tests against rtl/dma/dma_tile.sv:

  1. a single-line copy: the source line is written into the SOURCE l2_bank,
     channel 0 copies it (SRC_LO, DST_LO, LEN = 64 bytes, CTRL.start), the
     channel reaches done with COUNT == 1 and the DESTINATION bank holds the
     source pattern;
  2. two channels at the same time: channel 0 copies line A and channel 1
     copies line B, both reach done independently, both COUNTs are 1 and both
     destinations hold the right data;
  3. the B4 gate (negative control): the DMA_EN=1/TILE_COUNT_P=4 instance
     fires A_B4_NO_DMA_2X2 and its data path never asserts; the DMA_EN=0
     instance keeps gate_fired == 0, stays inactive and still answers
     register reads.

LEN is a BYTE length and the baseline value is 64 bytes = one cache line
(WP §3.11: "LEN 0x08 (must be 64 in baseline)"). The 9 of WP §3.8 is the
PACKET flit count (1 header + 8 body flits), not the register value.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

# ── the register map (per channel, byte addresses; channel 1 at +0x20) ─────
CH0 = 0x00
CH1 = 0x20
REG_SRC_LO = 0x00
REG_DST_LO = 0x04
REG_LEN = 0x08
REG_CTRL = 0x0C
REG_STATUS = 0x10
REG_COUNT = 0x14

ST_BUSY = 1 << 0
ST_DONE = 1 << 1
ST_ERROR = 1 << 2

LEN_BYTES = 64          # WP §3.11: the baseline LEN is 64 bytes (one line)

# ── the test lines ──────────────────────────────────────────────────────────
# The L2 tag is {addr[31:15], addr[7:6]} and the set is addr[10:8], so the
# two source lines (0x40 / 0x80) and the two destination lines are distinct
# lines of their bank.
SRC_A = 0x0000_0040
DST_A = 0x0002_0040
SRC_B = 0x0000_0080
DST_B = 0x0002_0080


def pattern(seed):
    """A known 64-byte pattern; byte 0 is the least significant byte."""
    return int.from_bytes(
        bytes(((seed * 37 + i * 13 + 5) & 0xFF) for i in range(64)), "little"
    )


async def reset(dut):
    dut.rst_n.value = 0
    dut.reg_valid.value = 0
    dut.reg_we.value = 0
    dut.reg_addr.value = 0
    dut.reg_wdata.value = 0
    dut.off_reg_valid.value = 0
    dut.off_reg_we.value = 0
    dut.off_reg_addr.value = 0
    dut.off_reg_wdata.value = 0
    dut.dbg_valid.value = 0
    dut.dbg_we.value = 0
    dut.dbg_bank_sel.value = 0
    dut.dbg_addr.value = 0
    dut.dbg_wdata.value = 0
    dut.bad_reg_valid.value = 0
    dut.bad_reg_we.value = 0
    dut.bad_reg_addr.value = 0
    dut.bad_reg_wdata.value = 0
    await Timer(22, unit="ns")
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")


async def boot(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await Timer(1, unit="ns")
    await reset(dut)


async def reg_write(dut, addr, data):
    """One register write (the port is always ready)."""
    dut.reg_addr.value = addr
    dut.reg_wdata.value = data
    dut.reg_we.value = 1
    dut.reg_valid.value = 1
    while True:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        if int(dut.reg_ready.value):
            break
    dut.reg_we.value = 0
    dut.reg_valid.value = 0
    await Timer(1, unit="ps")


async def reg_read(dut, addr):
    """One register read."""
    dut.reg_addr.value = addr
    dut.reg_we.value = 0
    dut.reg_valid.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    dut.reg_valid.value = 0
    return int(dut.reg_rdata.value)


async def off_reg_write(dut, addr, data):
    dut.off_reg_addr.value = addr
    dut.off_reg_wdata.value = data
    dut.off_reg_we.value = 1
    dut.off_reg_valid.value = 1
    while True:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        if int(dut.off_reg_ready.value):
            break
    dut.off_reg_we.value = 0
    dut.off_reg_valid.value = 0
    await Timer(1, unit="ps")


async def bad_reg_write(dut, addr, data):
    """One register write to the 2x2 misuse instance."""
    dut.bad_reg_addr.value = addr
    dut.bad_reg_wdata.value = data
    dut.bad_reg_we.value = 1
    dut.bad_reg_valid.value = 1
    while True:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        if int(dut.bad_reg_ready.value):
            break
    dut.bad_reg_we.value = 0
    dut.bad_reg_valid.value = 0
    await Timer(1, unit="ps")


async def bad_reg_read(dut, addr):
    """One register read from the 2x2 misuse instance."""
    dut.bad_reg_addr.value = addr
    dut.bad_reg_we.value = 0
    dut.bad_reg_valid.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    dut.bad_reg_valid.value = 0
    return int(dut.bad_reg_rdata.value)


async def off_reg_read(dut, addr):
    dut.off_reg_addr.value = addr
    dut.off_reg_we.value = 0
    dut.off_reg_valid.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    dut.off_reg_valid.value = 0
    return int(dut.off_reg_rdata.value)


async def bank_access(dut, bank_sel, addr, data=0, write=False):
    """One direct access to a bank (0 = source, 1 = destination).

    The bank accepts on valid && ready and presents its response one cycle
    later, so the response pulse (dbg_rvalid) marks the accept and the data
    is sampled in that cycle.
    """
    dut.dbg_bank_sel.value = bank_sel
    dut.dbg_addr.value = addr
    dut.dbg_wdata.value = data
    dut.dbg_we.value = 1 if write else 0
    dut.dbg_valid.value = 1
    while True:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        if int(dut.dbg_rvalid.value):
            break
    dut.dbg_valid.value = 0
    dut.dbg_we.value = 0
    await Timer(1, unit="ps")
    return int(dut.dbg_rdata.value)


async def program_channel(dut, base, src, dst, length=LEN_BYTES):
    await reg_write(dut, base + REG_SRC_LO, src)
    await reg_write(dut, base + REG_DST_LO, dst)
    await reg_write(dut, base + REG_LEN, length)


async def wait_done(dut, base, cycles=200):
    """Poll STATUS until the channel reports done; returns the status word."""
    for _ in range(cycles):
        st = await reg_read(dut, base + REG_STATUS)
        if st & ST_DONE:
            return st
    raise AssertionError(f"the channel at {base:#x} never reached done")


@cocotb.test()
async def test_single_line_copy(dut):
    """1. one line copied from the source bank to the destination bank."""
    await boot(dut)
    src_pat = pattern(1)

    # the source line goes into the SOURCE bank
    await bank_access(dut, 0, SRC_A, src_pat, write=True)

    await program_channel(dut, CH0, SRC_A, DST_A)
    await reg_write(dut, CH0 + REG_CTRL, 1)          # start

    st = await wait_done(dut, CH0)
    assert not (st & ST_ERROR), f"the channel reported an error: {st:#x}"
    assert not (st & ST_BUSY), f"the channel is still busy: {st:#x}"

    count = await reg_read(dut, CH0 + REG_COUNT)
    assert count == 1, f"COUNT is {count} (want 1)"

    # the destination bank must hold the source pattern
    got = await bank_access(dut, 1, DST_A)
    assert got == src_pat, (
        f"the destination line is wrong: {got:#x} != {src_pat:#x}"
    )


@cocotb.test()
async def test_two_channels_concurrent(dut):
    """2. two channels copy two lines at the same time."""
    await boot(dut)
    pat_a = pattern(2)
    pat_b = pattern(3)

    await bank_access(dut, 0, SRC_A, pat_a, write=True)
    await bank_access(dut, 0, SRC_B, pat_b, write=True)

    await program_channel(dut, CH0, SRC_A, DST_A)
    await program_channel(dut, CH1, SRC_B, DST_B)
    await reg_write(dut, CH0 + REG_CTRL, 1)          # start channel 0
    await reg_write(dut, CH1 + REG_CTRL, 1)          # start channel 1

    st0 = await wait_done(dut, CH0)
    st1 = await wait_done(dut, CH1)
    assert not (st0 & ST_ERROR), f"channel 0 reported an error: {st0:#x}"
    assert not (st1 & ST_ERROR), f"channel 1 reported an error: {st1:#x}"
    assert not (st0 & ST_BUSY) and not (st1 & ST_BUSY), \
        f"a channel is still busy: {st0:#x} {st1:#x}"

    count0 = await reg_read(dut, CH0 + REG_COUNT)
    count1 = await reg_read(dut, CH1 + REG_COUNT)
    assert count0 == 1, f"channel 0 COUNT is {count0} (want 1)"
    assert count1 == 1, f"channel 1 COUNT is {count1} (want 1)"

    got_a = await bank_access(dut, 1, DST_A)
    got_b = await bank_access(dut, 1, DST_B)
    assert got_a == pat_a, f"destination A is wrong: {got_a:#x} != {pat_a:#x}"
    assert got_b == pat_b, f"destination B is wrong: {got_b:#x} != {pat_b:#x}"


@cocotb.test()
async def test_b4_gate(dut):
    """3. the B4 gate: the 2x2 misuse fires, the gated-off tile stays dead."""
    await boot(dut)

    # the misuse instance (DMA_EN=1, TILE_COUNT_P=4) fires the assertion
    assert int(dut.bad_gate_fired.value) == 1, \
        "the 2x2 misuse did not fire A_B4_NO_DMA_2X2"
    # the working 4x4 instance and the gated-off instance do not
    assert int(dut.dma_gate_fired.value) == 0, \
        "the 4x4 instance fired the B4 gate"
    assert int(dut.off_gate_fired.value) == 0, \
        "the DMA_EN=0 instance fired the B4 gate"

    # the gated-off instance still answers register reads
    await off_reg_write(dut, CH0 + REG_SRC_LO, 0x1234_5678)
    got = await off_reg_read(dut, CH0 + REG_SRC_LO)
    assert got == 0x1234_5678, f"the gated-off register read {got:#x}"

    # a start on the gated-off instance must not move any data
    await off_reg_write(dut, CH0 + REG_DST_LO, DST_A)
    await off_reg_write(dut, CH0 + REG_LEN, LEN_BYTES)
    await off_reg_write(dut, CH0 + REG_CTRL, 1)

    for _ in range(50):
        assert int(dut.bad_rd_valid.value) == 0, \
            "the 2x2 misuse asserted rd_valid"
        assert int(dut.bad_wr_valid.value) == 0, \
            "the 2x2 misuse asserted wr_valid"
        assert int(dut.off_rd_valid.value) == 0, \
            "the gated-off tile asserted rd_valid"
        assert int(dut.off_wr_valid.value) == 0, \
            "the gated-off tile asserted wr_valid"
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")

    # the gated-off channel never went busy
    st = await off_reg_read(dut, CH0 + REG_STATUS)
    assert st == 0, f"the gated-off channel is not idle: {st:#x}"

    # the same for the MISUSE instance: its registers are driven and it is
    # started, but the gate must keep its data path unreachable (the gate is
    # not only an assertion - it disarms the engine)
    await bad_reg_write(dut, CH0 + REG_SRC_LO, SRC_A)
    await bad_reg_write(dut, CH0 + REG_DST_LO, DST_A)
    await bad_reg_write(dut, CH0 + REG_LEN, LEN_BYTES)
    await bad_reg_write(dut, CH0 + REG_CTRL, 1)          # start

    for _ in range(50):
        assert int(dut.bad_rd_valid.value) == 0, \
            "the 2x2 misuse asserted rd_valid after the start"
        assert int(dut.bad_wr_valid.value) == 0, \
            "the 2x2 misuse asserted wr_valid after the start"
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")

    st = await bad_reg_read(dut, CH0 + REG_STATUS)
    assert st == 0, f"the 2x2 misuse channel is not idle: {st:#x}"

    # a second negative control on the working tile: a LEN that is not 64
    # bytes sets STATUS.error and aborts the channel without any data path
    # activity (WP §3.11: "LEN ... must be 64 in baseline")
    await program_channel(dut, CH0, SRC_A, DST_A, length=32)
    await reg_write(dut, CH0 + REG_CTRL, 1)
    st = await reg_read(dut, CH0 + REG_STATUS)
    assert st & ST_ERROR, f"the invalid LEN did not set the error bit: {st:#x}"
    assert not (st & ST_BUSY), f"the aborted channel is still busy: {st:#x}"
    assert not (st & ST_DONE), f"the aborted channel reports done: {st:#x}"
    for _ in range(20):
        assert int(dut.dma_rd_valid.value) == 0, \
            "the aborted channel asserted rd_valid"
        assert int(dut.dma_wr_valid.value) == 0, \
            "the aborted channel asserted wr_valid"
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
