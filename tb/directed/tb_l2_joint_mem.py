"""tb_l2_joint_mem.py — step 2.2b joint test: dir_ctrl + l2_mem_adapter +
l2_ctrl + l2_bank + mem_tap. Reuses the stimuli from tb_l2_joint_direct.py.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge
import sys
sys.path.insert(0, "/mnt/Code/visualstudio/Design-arch_multi-core/tb/directed")

# Reuse all constants and helpers from the direct joint test
from tb_l2_joint_direct import (
    DIR_I, DIR_E, DIR_M, DIR_MEM_WAIT,
    FLIT_W, LINE_BITS, MASK64,
    MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM,
    MSG_UNBLOCK, MSG_DATA, MSG_PUTACK,
    VC_REQ, VC_RESP,
    HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO,
    HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_ADDR_LO,
    ADDR_A, ADDR_B, ADDR_C,
    PAYLOAD, PAYLOAD_C,
    _hdr, _body_flits,
    _send_flit, _send_packet,
    _TxLog, _wait_state, _wait_msg,
    _gets_to_dir_e, _getm_to_dir_m,
)


async def _reset_mem(dut):
    """Reset for the joint_mem top: no l2_rem_req_valid etc."""
    dut.rst_n.value = 0
    dut.noc_valid.value = 0
    dut.noc_flit.value = 0
    dut.burst_en.value = 0
    dut.burst_valid.value = 0
    dut.burst_addr.value = 0
    dut.stall.value = 0
    dut.tap_req_ready.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    for _ in range(2):
        await RisingEdge(dut.clk)


async def _send_gets(dut, addr, src=1):
    await _send_flit(dut, _hdr(MSG_GETS, src=src, dst=0, vc=VC_REQ, addr=addr))


async def _send_unblock(dut, addr, src=1):
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=addr))


@cocotb.test()
async def test_JM1_gets_miss_mem_fill(dut):
    """JM1: GETS miss -> adapter issues tap read -> installs via tap -> DATA(0)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset_mem(dut)
    tx = _TxLog(dut)
    tx.start()
    dut.burst_en.value = 0
    dut.stall.value = 0
    dut.tap_req_ready.value = 1
    await _gets_to_dir_e(dut, tx, ADDR_A)
    data = tx.of_type(MSG_DATA)
    assert len(data) == 1
    assert data[0]["data"] == 0


@cocotb.test()
async def test_JM2_getm_mem_fill(dut):
    """JM2: GETM miss -> tap read -> install -> DATA(excl)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset_mem(dut)
    tx = _TxLog(dut)
    tx.start()
    dut.burst_en.value = 0
    dut.stall.value = 0
    dut.tap_req_ready.value = 1
    await _getm_to_dir_m(dut, tx, ADDR_B)
    data = tx.of_type(MSG_DATA)
    assert len(data) == 1
    assert data[0]["excl"] == 1
    assert data[0]["data"] == 0


@cocotb.test()
async def test_JM3_putm_owner(dut):
    """JM3: owner PUTM - dirty write-back into the bank, Valid stays 1 (B10).
    Directory goes to DIR_I, owner=0, but Valid=1 (line stays allocated in bank)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset_mem(dut)
    tx = _TxLog(dut)
    tx.start()
    dut.burst_en.value = 0
    dut.stall.value = 0
    dut.tap_req_ready.value = 1
    await _getm_to_dir_m(dut, tx, ADDR_B)
    await _send_flit(dut, _hdr(MSG_PUTM, src=1, dst=0, vc=VC_REQ, addr=ADDR_B,
                           we=1, excl=1, length=9))
    for bf in _body_flits(PAYLOAD):
        await _send_flit(dut, bf)
    ok = await _wait_state(dut, DIR_I, timeout=100)
    assert ok, f"the directory did not reach DIR_I (state={int(dut.dir_state_o.value)})"
    assert int(dut.dir_valid_o.value) == 1, "Valid must stay 1 after an owner PUTM (B10)"
    ok = await _wait_msg(tx, MSG_PUTACK, timeout=100)
    assert ok, "the owner did not get a PUTACK"
    ack = tx.of_type(MSG_PUTACK)[-1]
    assert ack["dst"] == 1, "the PUTACK must go to the owner"
    assert ack["addr"] == ADDR_B, "the PUTACK must carry the released line"


@cocotb.test()
async def test_JM4_readback_after_putm(dut):
    """JM4: the line the owner wrote is read back through the bank."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset_mem(dut)
    tx = _TxLog(dut)
    tx.start()
    dut.burst_en.value = 0
    dut.stall.value = 0
    dut.tap_req_ready.value = 1
    await _getm_to_dir_m(dut, tx, ADDR_B)
    await _send_flit(dut, _hdr(MSG_PUTM, src=1, dst=0, vc=VC_REQ, addr=ADDR_B,
                           we=1, excl=1, length=9))
    for bf in _body_flits(PAYLOAD):
        await _send_flit(dut, bf)
    ok = await _wait_state(dut, DIR_I, timeout=100)
    assert ok, f"the directory did not reach DIR_I (state={int(dut.dir_state_o.value)})"
    ok = await _wait_msg(tx, MSG_PUTACK, timeout=100)
    assert ok, "the owner did not get a PUTACK"
    # the write must have reached the bank before the read is issued
    for _ in range(200):
        await RisingEdge(dut.clk)
        if int(dut.ovf.value) == 0 and int(dut.mem_wr.value) == 0:
            break
    # now read it back
    before = len(tx.of_type(MSG_DATA))
    await _send_gets(dut, ADDR_B, src=2)
    for _ in range(200):
        await RisingEdge(dut.clk)
        if len(tx.of_type(MSG_DATA)) > before:
            break
    else:
        raise AssertionError("no DATA on read-back")
    data = tx.of_type(MSG_DATA)[-1]["data"]
    assert data == PAYLOAD


@cocotb.test()
async def test_JM5_adapter_ovf_stays_zero(dut):
    """JM5: normal joint run must not overflow the adapter queue.
    Single-entry directory only has one outstanding request; sequential
    requests to the same address exercise the queue without eviction."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset_mem(dut)
    dut.burst_en.value = 0
    dut.stall.value = 0
    dut.tap_req_ready.value = 1
    tx = _TxLog(dut)
    tx.start()
    for _ in range(5):
        await _gets_to_dir_e(dut, tx, ADDR_A)
    assert int(dut.ovf.value) == 0


@cocotb.test()
async def test_JM6_burst_overflow_sticky(dut):
    """JM6: burst_en=1 with stall=1 raises ovf; it stays 1 across traffic."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset_mem(dut)
    dut.burst_en.value = 1
    dut.stall.value = 1
    dut.tap_req_ready.value = 1
    for i in range(12):
        dut.burst_valid.value = 1
        dut.burst_addr.value = 0x4000 + i * 64
        await RisingEdge(dut.clk)
    dut.burst_valid.value = 0
    assert int(dut.ovf.value) == 1
    await RisingEdge(dut.clk)
    dut.burst_en.value = 0
    await RisingEdge(dut.clk)
    assert int(dut.ovf.value) == 1
    # reset clears it
    await _reset_mem(dut)
    assert int(dut.ovf.value) == 0
