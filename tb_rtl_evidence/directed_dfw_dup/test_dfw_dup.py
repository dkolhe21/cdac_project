"""
Directed cocotb regression for ruling R-B (Q29): the duplicate-DATAFWD check.

Q29 (interim) = reject-with-error: a second DATAFWD for the same line from the
same requester, while the first is still in flight, is a protocol violation.
The directory must CONSUME it but NOT apply it (no bank write, no DATA) and
must report it with the A_DATAFWD_SINGLE $error
(rtl/directory/dir_ctrl.sv:861).

The test asserts all four things the ruling names:
  1. the first DATAFWD is accepted  -> exactly one bank write
  2. the second DATAFWD is dropped  -> still exactly one bank write
  3. A_DATAFWD_SINGLE fires         -> dup_fired_o (the trigger condition
                                       u_dir.dfw_dup, which is what the $error
                                       is written on) is set; the simulator
                                       prints the $error line in the log
  4. the first DATAFWD did NOT trip it (dup_fired_o == 0 before the duplicate)

Run:  cd tb_rtl_evidence/directed_dfw_dup && make SIM=icarus
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

# ---- tile_pkg encodings (must stay in sync with tile_pkg.sv) -----------
DIR_I, DIR_S, DIR_E, DIR_M = 0, 1, 2, 3
DIR_MEM_WAIT, DIR_FWD_WAIT = 4, 5

MSG_GETS    = 0x0
MSG_UNBLOCK = 0x4
MSG_DATAFWD = 0xA

VC_REQ  = 0
VC_RESP = 2

HDR_DEST_LO = 56
HDR_SRC_LO  = 48
HDR_MSG_LO  = 44
HDR_VC_LO   = 42
HDR_HEAD    = 41
HDR_TAIL    = 40
HDR_WE      = 39
HDR_LEN_LO  = 32
HDR_ADDR_LO = 0

TEST_ADDR = 0x0000_0040          # arbitrary aligned address
PAYLOAD_A = 0xA5A5_A5A5_A5A5_A5A5_A5A5_A5A5_A5A5_A5A5_A5A5_A5A5_A5A5_A5A5
PAYLOAD_B = 0x5A5A_5A5A_5A5A_5A5A_5A5A_5A5A_5A5A_5A5A_5A5A_5A5A_5A5A_5A5A_5A5A


def _hdr(msg, src, dst, vc, addr, we=0, length=1):
    h  = (dst & 0xFF) << HDR_DEST_LO
    h |= (src & 0xFF) << HDR_SRC_LO
    h |= (msg & 0xF)  << HDR_MSG_LO
    h |= (vc  & 0x3)  << HDR_VC_LO
    h |= 1            << HDR_HEAD
    h |= (1 if length == 1 else 0) << HDR_TAIL
    h |= (we & 1)     << HDR_WE
    h |= (length & 0x3F) << HDR_LEN_LO
    h |= (addr & 0xFFFF_FFFF) << HDR_ADDR_LO
    return h


def _body_flits(data):
    """8 body flits (64-bit each) for a 512-bit line, LSflit first."""
    return [(data >> (i * 64)) & 0xFFFF_FFFF_FFFF_FFFF for i in range(8)]


async def _reset(dut):
    dut.rst_n.value    = 0
    dut.noc_valid.value = 0
    dut.noc_flit.value  = 0
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    for _ in range(2):
        await RisingEdge(dut.clk)


async def _send_flit(dut, flit):
    """Drive a single flit on the NoC port for one cycle."""
    dut.noc_valid.value = 1
    dut.noc_flit.value  = flit
    await RisingEdge(dut.clk)
    dut.noc_valid.value = 0
    dut.noc_flit.value  = 0


async def _send_datafwd(dut, src, addr, we, data):
    """Send a DATAFWD packet (1 header + 8 body flits)."""
    await _send_flit(dut, _hdr(MSG_DATAFWD, src=src, dst=0, vc=VC_RESP,
                               addr=addr, we=we, length=9))
    for bf in _body_flits(data):
        await _send_flit(dut, bf)


async def _wait_state(dut, target_state, timeout=200):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if int(dut.dir_state_o.value) == target_state:
            return True
    return False


async def _wait_writes(dut, expected, timeout=200):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if int(dut.bank_writes_o.value) >= expected:
            return True
    return False


async def _wait_dup(dut, timeout=200):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if int(dut.dup_fired_o.value) == 1:
            return True
    return False


@cocotb.test()
async def test_dfw_dup(dut):
    """
    The duplicate DATAFWD is rejected with an error, not applied.
    """
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)

    # ---- setup: GETS(tile0) -> DIR_MEM_WAIT -> UNBLOCK -> DIR_E ----------
    await _send_flit(dut, _hdr(MSG_GETS, src=0, dst=0, vc=VC_REQ, addr=TEST_ADDR))
    assert await _wait_state(dut, DIR_MEM_WAIT, 50), \
        "setup: no DIR_MEM_WAIT after the GETS"
    for _ in range(6):
        await RisingEdge(dut.clk)
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=0, dst=0, vc=VC_RESP, addr=TEST_ADDR))
    assert await _wait_state(dut, DIR_E, 50), \
        f"setup: no DIR_E after the UNBLOCK; state={int(dut.dir_state_o.value)}"
    assert int(dut.dir_owner_o.value) == 0, \
        f"setup: owner must be tile 0, got {int(dut.dir_owner_o.value)}"

    # ---- setup: GETS(tile1) from DIR_E -> DIR_FWD_WAIT -------------------
    await _send_flit(dut, _hdr(MSG_GETS, src=1, dst=0, vc=VC_REQ, addr=TEST_ADDR))
    assert await _wait_state(dut, DIR_FWD_WAIT, 50), \
        f"setup: no DIR_FWD_WAIT after the second GETS; state={int(dut.dir_state_o.value)}"

    # ---- step 3: the first DATAFWD is accepted ----------------------------
    await _send_datafwd(dut, src=0, addr=TEST_ADDR, we=1, data=PAYLOAD_A)
    assert await _wait_writes(dut, 1, 50), \
        "the first DATAFWD must be applied (one bank write)"
    assert int(dut.bank_writes_o.value) == 1, \
        f"expected exactly 1 bank write, got {int(dut.bank_writes_o.value)}"
    assert int(dut.dup_fired_o.value) == 0, \
        "the first DATAFWD must NOT trip A_DATAFWD_SINGLE"
    dut._log.info("step 3: first DATAFWD accepted (bank_writes=%d, A_DATAFWD_SINGLE not fired)",
                  int(dut.bank_writes_o.value))

    # ---- step 4: the duplicate is dropped, A_DATAFWD_SINGLE fires --------
    await _send_datafwd(dut, src=0, addr=TEST_ADDR, we=1, data=PAYLOAD_B)
    assert await _wait_dup(dut, 50), \
        "A_DATAFWD_SINGLE did not fire for the duplicate DATAFWD"
    dut._log.info("step 4: A_DATAFWD_SINGLE fired for the duplicate DATAFWD")
    for _ in range(10):
        await RisingEdge(dut.clk)
    assert int(dut.bank_writes_o.value) == 1, \
        f"the duplicate DATAFWD must not reach the bank; bank_writes={int(dut.bank_writes_o.value)}"
    assert int(dut.dir_state_o.value) == DIR_FWD_WAIT, \
        f"the directory must stay in DIR_FWD_WAIT; state={int(dut.dir_state_o.value)}"

    dut._log.info("RESULT: PASS - the duplicate DATAFWD was dropped (exactly 1 bank write)")
