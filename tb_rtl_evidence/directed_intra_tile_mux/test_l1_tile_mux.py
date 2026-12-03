"""Real L1 + intra_tile_mux + dir_ctrl integration tests (step 2.3 F3)."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

L1_S = 1
L1_E = 2
MSG_GETS = 0
HDR_DEST_LO = 56
HDR_MSG_LO = 44
ADDR_LOCAL = 0x0040       # home tile 0
ADDR_REMOTE = 0x0800      # home tile 1 (bits 12:11 = 1)
DIR_E = 2


async def reset(dut):
    dut.rst_n.value = 0
    dut.core_req_valid.value = 0
    dut.core_req_is_write.value = 0
    dut.core_req_addr.value = 0
    dut.core_req_wdata.value = 0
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
