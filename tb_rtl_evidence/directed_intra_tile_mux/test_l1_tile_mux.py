"""Real L1 + intra_tile_mux + dir_ctrl integration tests (step 2.3 F3).

Step 3.1.2 adds the two occupancy tests: the directory's per-VC mailbox
occupancy (dir_ctrl.rx_vc_occ_o, R-A) is what the mux meters, so the tests
watch it rise to 1 when a message lands in the mailbox and fall back to 0
when the directory consumes it.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

L1_S = 1
L1_E = 2
MSG_GETS = 0
HDR_DEST_LO = 56
HDR_SRC_LO = 48
HDR_MSG_LO = 44
HDR_VC_LO = 42
HDR_HEAD = 41
HDR_TAIL = 40
ADDR_LOCAL = 0x0040       # home tile 0
ADDR_REMOTE = 0x0800      # home tile 1 (bits 12:11 = 1)
DIR_E = 2
VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3
TILE_ID = 0
REMOTE_TILE = 1


def _hdr(msg, src, dst, vc, addr, length=1):
    h = 0
    h |= (dst & 0x3) << HDR_DEST_LO
    h |= (src & 0x3) << HDR_SRC_LO
    h |= (msg & 0xF) << HDR_MSG_LO
    h |= (vc & 0x3) << HDR_VC_LO
    h |= 1 << HDR_HEAD
    h |= (1 if length == 1 else 0) << HDR_TAIL
    h |= (length & 0x3F) << 32
    h |= (addr & 0xFFFF_FFFF)
    return h


def _occ(dut, vc):
    return (int(dut.dir_rx_vc_occ.value) >> (8 * vc)) & 0xFF


def assert_clean(dut):
    """F5/Q30: a mux test must end with no overflow flag - a dropped flit
    fails the suite instead of passing quietly.

    len_mismatch is checked too: since step 4.1 the LEN check applies to
    packet HEADERS only (Q32), so a well-formed packet can no longer raise
    the flag by accident (the bank stub returns an all-ones line, so every
    body flit has bit 41 set - the exact false positive Q32 filed).
    """
    assert int(dut.ovf_l1.value) == 0, \
        f"ovf_l1 = {int(dut.ovf_l1.value):04b} (a source FIFO overflowed)"
    assert int(dut.ovf_dir.value) == 0, \
        f"ovf_dir = {int(dut.ovf_dir.value):04b} (a directory FIFO overflowed)"
    assert int(dut.ovf_nic.value) == 0, \
        f"ovf_nic = {int(dut.ovf_nic.value):04b} (a NIC FIFO overflowed)"
    assert int(dut.len_mismatch.value) == 0, \
        f"len_mismatch = {int(dut.len_mismatch.value):04b} " \
        "(a well-formed packet must not raise the length flag)"
    assert int(dut.rx_oflow.value) == 0, \
        "the tile reported an overflow (the directory included)"


async def reset(dut):
    dut.rst_n.value = 0
    dut.core_req_valid.value = 0
    dut.core_req_is_write.value = 0
    dut.core_req_addr.value = 0
    dut.core_req_wdata.value = 0
    dut.nic_rsp_valid.value = 0
    dut.nic_rsp_flit.value = 0
    await ClockCycles(dut.clk, 4)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)


@cocotb.test()
async def test_L1_local_gets_reaches_dir_and_returns_DATA(dut):
    """Local GETS: L1 -> mux -> dir -> DATA -> L1, then UNBLOCK -> dir."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    dut.core_req_valid.value = 1
    dut.core_req_is_write.value = 0
    dut.core_req_addr.value = ADDR_LOCAL
    await RisingEdge(dut.clk)
    dut.core_req_valid.value = 0

    seen_rsp = False
    for _ in range(300):
        await RisingEdge(dut.clk)
        assert int(dut.nic_req_valid.value) == 0, "local GETS must not leave on NIC"
        if int(dut.core_rsp_valid.value):
            seen_rsp = True
            break
    assert seen_rsp, "no DATA response reached L1"
    # the bank returns all ones (tb_l1_tile_mux.sv): the whole 512-bit line
    # must arrive through the mux, body flits included
    assert int(dut.core_rsp_rdata.value) == (1 << 512) - 1, (
        f"the DATA line was corrupted in transit: {int(dut.core_rsp_rdata.value):x}")

    # the directory grants the sole clean line exclusively on a DIR_I miss
    # (rtl/directory/dir_ctrl.sv:235), so the L1 installs E, not S
    for _ in range(60):
        await RisingEdge(dut.clk)
        if int(dut.l1_state.value) == L1_E:
            break
    else:
        raise AssertionError(f"L1 did not reach E (state={int(dut.l1_state.value)})")

    # the L1 answers with UNBLOCK, which must reach the directory through the
    # mux and complete the DIR_I -> DIR_E transition
    for _ in range(60):
        await RisingEdge(dut.clk)
        if int(dut.dir_state_o.value) == DIR_E:
            break
    else:
        raise AssertionError(
            f"directory did not reach DIR_E (state={int(dut.dir_state_o.value)})")

    assert_clean(dut)


@cocotb.test()
async def test_L1_remote_gets_leaves_on_NIC(dut):
    """Remote GETS leaves on NIC with DEST=1; local dir sees no request."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    dut.core_req_valid.value = 1
    dut.core_req_is_write.value = 0
    dut.core_req_addr.value = ADDR_REMOTE
    await RisingEdge(dut.clk)
    dut.core_req_valid.value = 0

    seen_nic = False
    for _ in range(100):
        await RisingEdge(dut.clk)
        assert int(dut.dir_noc_req_valid.value) == 0, "remote GETS must not enter local dir"
        if int(dut.nic_req_valid.value):
            seen_nic = True
            assert ((int(dut.nic_req_flit.value) >> HDR_DEST_LO) & 0xF) == 1
            assert ((int(dut.nic_req_flit.value) >> HDR_MSG_LO) & 0xF) == MSG_GETS
            break
    assert seen_nic, "remote GETS did not leave on NIC"

    assert_clean(dut)


async def _local_read(dut):
    """A local read: the L1 misses, the directory fills, the L1 ends up E."""
    dut.core_req_valid.value = 1
    dut.core_req_is_write.value = 0
    dut.core_req_addr.value = ADDR_LOCAL
    await RisingEdge(dut.clk)
    dut.core_req_valid.value = 0
    for _ in range(300):
        await RisingEdge(dut.clk)
        if int(dut.core_rsp_valid.value):
            break
    else:
        raise AssertionError("no DATA response reached the L1")
    for _ in range(120):
        await RisingEdge(dut.clk)
        if int(dut.l1_state.value) == L1_E and int(dut.dir_state_o.value) == DIR_E:
            break
    else:
        raise AssertionError(
            f"L1/dir did not reach E (l1={int(dut.l1_state.value)}, "
            f"dir={int(dut.dir_state_o.value)})")


@cocotb.test()
async def test_L1_gets_occupies_dir_req_vc(dut):
    """A GETS from tile 0 occupies the directory's VC_REQ mailbox; after the
    DATA response the mailbox is empty again and the lane's credit is back."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    dut.core_req_valid.value = 1
    dut.core_req_is_write.value = 0
    dut.core_req_addr.value = ADDR_LOCAL
    await RisingEdge(dut.clk)
    dut.core_req_valid.value = 0

    saw_one = False
    got_rsp = False
    for _ in range(300):
        await RisingEdge(dut.clk)
        if _occ(dut, VC_REQ) == 1:
            saw_one = True
        if int(dut.core_rsp_valid.value):
            got_rsp = True
            break
    assert saw_one, "the GETS never occupied the directory's VC_REQ mailbox"
    assert got_rsp, "no DATA response reached the L1"

    # the directory consumed the GETS: the mailbox is empty again, so the
    # VC_REQ lane's credit is released
    for _ in range(120):
        await RisingEdge(dut.clk)
        if _occ(dut, VC_REQ) == 0:
            break
    else:
        raise AssertionError("the VC_REQ mailbox never drained")
    assert int(dut.mux_dir_credit_req.value) == 0, \
        f"the VC_REQ credit was not released: {int(dut.mux_dir_credit_req.value)}"

    assert_clean(dut)


@cocotb.test()
async def test_L1_datafwd_occupies_dir_resp_vc(dut):
    """A forward: the owner's DATAFWD occupies the directory's VC_RESP
    mailbox; after the DATA the mailbox is empty again."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    await _local_read(dut)          # the L1 owns the line (DIR_E)

    # a remote tile asks for the line: the directory forwards to the owner,
    # the owner answers with a DATAFWD (VC_RESP) and the directory sends the
    # DATA to the requester
    f = _hdr(MSG_GETS, src=REMOTE_TILE, dst=TILE_ID, vc=VC_REQ, addr=ADDR_LOCAL)
    dut.nic_rsp_flit.value = f
    dut.nic_rsp_valid.value = 1
    await RisingEdge(dut.clk)
    dut.nic_rsp_valid.value = 0
    dut.nic_rsp_flit.value = 0

    saw_one = False
    saw_data = False
    for _ in range(400):
        await RisingEdge(dut.clk)
        if _occ(dut, VC_RESP) == 1:
            saw_one = True
        if int(dut.nic_req_valid.value) and \
                ((int(dut.nic_req_flit.value) >> HDR_MSG_LO) & 0xF) == 0x7:
            saw_data = True
        if saw_one and saw_data:
            break
    assert saw_one, "the DATAFWD never occupied the directory's VC_RESP mailbox"
    assert saw_data, "the directory never sent the DATA to the requester"

    # the DATAFWD was consumed: the VC_RESP mailbox is empty again
    for _ in range(120):
        await RisingEdge(dut.clk)
        if _occ(dut, VC_RESP) == 0:
            break
    else:
        raise AssertionError("the VC_RESP mailbox never drained")

    assert_clean(dut)
