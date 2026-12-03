"""STEP 2.3, T9: the 4x4 build (tile_pkg.N = 4, TILE_ID_W = 4).

The Makefile generates a build-local tile_pkg copy with N=4 (the canonical
file is untouched) and overrides the harness tile id to 3, so this is a real
4x4 run of the same mux, not an inspection.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

FLIT_W = 64
MSG_GETS, MSG_PUTACK = 0x0, 0xB
VC_REQ, VC_RESP = 0, 2

HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO = 56, 48, 44, 42
HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_LEN_HI = 41, 40, 39, 38, 32, 37
HDR_ADDR_LO = 0

TILE_ID_W = 4
TILE_ID = 3                       # this tile in the 4x4 build
ADDR_HOME0 = 0x0040               # addr[14:11] = 0000 -> home tile 0


def _hdr(msg, src, dst, vc, addr, length=1):
    h = 0
    h |= (dst & ((1 << TILE_ID_W) - 1)) << HDR_DEST_LO
    h |= (src & ((1 << TILE_ID_W) - 1)) << HDR_SRC_LO
    h |= (msg & 0xF) << HDR_MSG_LO
    h |= (vc & 0x3) << HDR_VC_LO
    h |= 1 << HDR_HEAD
    h |= (1 if length == 1 else 0) << HDR_TAIL
    h |= (length & 0x3F) << HDR_LEN_LO
    h |= (addr & 0xFFFF_FFFF) << HDR_ADDR_LO
    return h


async def reset(dut):
    dut.rst_n.value = 0
    dut.l1_req_valid.value = 0
    dut.l1_req_flit.value = 0
    dut.l1_rsp_ready.value = 1
    dut.dir_req_ready.value = 1
    dut.dir_rsp_valid.value = 0
    dut.dir_rsp_flit.value = 0
    dut.dir_rsp_ready.value = 1
    dut.dir_rx_vc_occ.value = 0
    dut.dir_rx_oflow.value = 0
    dut.nic_req_ready.value = 1
    dut.nic_rsp_valid.value = 0
    dut.nic_rsp_flit.value = 0
    dut.nic_rsp_ready.value = 1
    await Timer(1, unit="ns")
    for _ in range(4):
        await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.rst_n.value = 1
    for _ in range(2):
        await RisingEdge(dut.clk)
    await Timer(1, unit="ns")


async def send_flit(dut, port, flit):
    getattr(dut, port + "_valid").value = 1
    getattr(dut, port + "_flit").value = flit
    await Timer(1, unit="ns")
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    getattr(dut, port + "_valid").value = 0
    getattr(dut, port + "_flit").value = 0


@cocotb.test()
async def test_T9_4x4_dest_routing(dut):
    """T9: the 4x4 build routes on the 4-bit DEST field."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    # a request for THIS tile (DEST=3) goes to the local directory
    f = _hdr(MSG_GETS, src=TILE_ID, dst=TILE_ID, vc=VC_REQ, addr=ADDR_HOME0)
    await send_flit(dut, 'l1_req', f)
    assert int(dut.dir_req_valid.value) == 1, "DEST=3 must reach the directory"
    assert int(dut.dir_req_flit.value) == f
    assert int(dut.nic_req_valid.value) == 0

    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")

    # a request for another tile (DEST=2) leaves on the NIC
    f = _hdr(MSG_GETS, src=TILE_ID, dst=2, vc=VC_REQ, addr=ADDR_HOME0)
    await send_flit(dut, 'l1_req', f)
    assert int(dut.nic_req_valid.value) == 1, "DEST=2 must leave on the NIC"
    assert int(dut.nic_req_flit.value) == f
    assert int(dut.dir_req_valid.value) == 0

    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")

    # a holder-class response for THIS tile reaches the L1
    f = _hdr(MSG_PUTACK, src=1, dst=TILE_ID, vc=VC_RESP, addr=ADDR_HOME0)
    await send_flit(dut, 'dir_rsp', f)
    assert int(dut.l1_rsp_valid.value) == 1, "DEST=3 must reach the L1"
    assert int(dut.l1_rsp_flit.value) == f

    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")

    # DEST=15 proves the 4-bit field: in a 2x2 build DEST is only two bits
    # wide, so 15 would be truncated to 3 and wrongly read as this tile
    f = _hdr(MSG_GETS, src=TILE_ID, dst=15, vc=VC_REQ, addr=ADDR_HOME0)
    await send_flit(dut, 'l1_req', f)
    assert int(dut.nic_req_valid.value) == 1, "DEST=15 must leave on the NIC"
    assert int(dut.nic_req_flit.value) == f
    assert int(dut.dir_req_valid.value) == 0

    # F5/Q30: no overflow flag and no length mismatch may be left behind.
    # T9 sends headers only, so the len_mismatch flag is meaningful here
    # (elsewhere a body flit with bit 41 set raises it - see Q32).
    assert int(dut.ovf_l1.value) == 0, f"ovf_l1 = {int(dut.ovf_l1.value):04b}"
    assert int(dut.ovf_dir.value) == 0, f"ovf_dir = {int(dut.ovf_dir.value):04b}"
    assert int(dut.ovf_nic.value) == 0, f"ovf_nic = {int(dut.ovf_nic.value):04b}"
    assert int(dut.len_mismatch.value) == 0, \
        f"len_mismatch = {int(dut.len_mismatch.value):04b}"

    dut._log.info("T9 PASS: 4x4 build routes on the 4-bit DEST field")
