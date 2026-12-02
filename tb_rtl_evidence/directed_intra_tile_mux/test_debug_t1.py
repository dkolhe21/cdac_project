import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

FLIT_W = 64
TILE_ID_W = 2
VC_RESP = 2
MSG_DATA = 0x7
HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO = 56, 48, 44, 42
HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_LEN_HI = 41, 40, 39, 38, 32, 37
HDR_ADDR_LO = 0

def _hdr(msg, src, dst, vc, addr, we=0, excl=0, length=1):
    h = 0
    h |= (dst & 0x3) << HDR_DEST_LO
    h |= (src & 0x3) << HDR_SRC_LO
    h |= (msg & 0xF) << HDR_MSG_LO
    h |= (vc & 0x3) << HDR_VC_LO
    h |= 1 << HDR_HEAD
    h |= (1 if length == 1 else 0) << HDR_TAIL
    h |= (we & 1) << HDR_WE
    h |= (excl & 1) << HDR_EXCL
    h |= (length & 0x3F) << HDR_LEN_LO
    h |= (addr & 0xFFFF_FFFF) << HDR_ADDR_LO
    return h

@cocotb.test()
async def test_debug_t1(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst_n.value = 0
    dut.l1_req_valid.value = 0
    dut.l1_req_flit.value = 0
    dut.l1_rsp_ready.value = 1
    dut.dir_req_ready.value = 1
    dut.dir_rsp_valid.value = 0
    dut.dir_rsp_flit.value = 0
    dut.dir_rsp_ready.value = 1
    dut.nic_req_ready.value = 1
    dut.nic_rsp_valid.value = 0
    dut.nic_rsp_flit.value = 0
    dut.nic_rsp_ready.value = 1
    await ClockCycles(dut.clk, 4)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)

    # Dir sends DATA to L1 (dest=0) but address is 0x2000 (home=1)
    await _send_packet(dut, 'dir_rsp', 0x7, src=0, dst=0, vc=2, addr=0x2000, data=0xDEAD)
    await RisingEdge(dut.clk)

    # Check L1 receives it (local)
    await RisingEdge(dut.clk)
    dut._log.info(f"l1_rsp_valid={int(dut.l1_rsp_valid.value)}, l1_rsp_flit={dut.l1_rsp_flit.value:#x}")

async def reset(dut):
    dut.rst_n.value = 0
    dut.l1_req_valid.value = 0
    dut.l1_req_flit.value = 0
    dut.l1_rsp_ready.value = 1
    dut.dir_req_ready.value = 1
    dut.dir_rsp_valid.value = 0
    dut.dir_rsp_flit.value = 0
    dut.dir_rsp_ready.value = 1
    dut.nic_req_ready.value = 1
    dut.nic_rsp_valid.value = 0
    dut.nic_rsp_flit.value = 0
    dut.nic_rsp_ready.value = 1
    await ClockCycles(dut.clk, 4)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)

def _hdr(msg, src, dst, vc, addr, we=0, excl=0, length=1):
    h = 0
    h |= (dst & 0x3) << 56
    h |= (src & 0x3) << 48
    h |= (msg & 0xF) << 44
    h |= (vc & 0x3) << 42
    h |= 1 << 41
    h |= (1 if length == 1 else 0) << 40
    h |= (we & 1) << 39
    h |= (excl & 1) << 38
    h |= (length & 0x3F) << 32
    h |= (addr & 0xFFFF_FFFF)
    return h

async def _send_flit(dut, port, flit):
    valid_port = getattr(dut, port + '_valid')
    flit_port = getattr(dut, port + '_flit')
    ready_port = getattr(dut, port + '_ready')
    valid_port.value = 1
    flit_port.value = flit
    await RisingEdge(dut.clk)
    while int(ready_port.value) == 0:
        await RisingEdge(dut.clk)
    valid_port.value = 0
    flit_port.value = 0

async def _send_packet(dut, port, msg, src, dst, vc, addr, data=0, we=0, excl=0, length=9):
    await _send_flit(dut, port, _hdr(msg, src, dst, vc, addr, we, excl, length))
    for bf in _body_flits(data):
        await _send_flit(dut, port, bf)

def _body_flits(data):
    return [(data >> (i * 64)) & ((1 << 64) - 1) for i in range(8)]

@cocotb.test()
async def test_debug_t1(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    await _send_packet(dut, 'dir_rsp', 0x7, src=0, dst=0, vc=2, addr=0x2000, data=0xDEAD)
    await RisingEdge(dut.clk)
    dut._log.info(f"After packet: l1_rsp_valid={int(dut.l1_rsp_valid.value)}, l1_rsp_flit={dut.l1_rsp_flit.value:#x}")

async def reset(dut):
    dut.rst_n.value = 0
    dut.l1_req_valid.value = 0
    dut.l1_req_flit.value = 0
    dut.l1_rsp_ready.value = 1
    dut.dir_req_ready.value = 1
    dut.dir_rsp_valid.value = 0
    dut.dir_rsp_flit.value = 0
    dut.dir_rsp_ready.value = 1
    dut.nic_req_ready.value = 1
    dut.nic_rsp_valid.value = 0
    dut.nic_rsp_flit.value = 0
    dut.nic_rsp_ready.value = 1
    await ClockCycles(dut.clk, 4)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)

def _hdr(msg, src, dst, vc, addr, we=0, excl=0, length=1):
    h = 0
    h |= (dst & 0x3) << 56
    h |= (src & 0x3) << 48
    h |= (msg & 0xF) << 44
    h |= (vc & 0x3) << 42
    h |= 1 << 41
    h |= (1 if length == 1 else 0) << 40
    h |= (we & 1) << 39
    h |= (excl & 1) << 38
    h |= (length & 0x3F) << 32
    h |= (addr & 0xFFFF_FFFF)
    return h

async def _send_flit(dut, port, flit):
    valid_port = getattr(dut, port + '_valid')
    flit_port = getattr(dut, port + '_flit')
    ready_port = getattr(dut, port + '_ready')
    valid_port.value = 1
    flit_port.value = flit
    await RisingEdge(dut.clk)
    while int(ready_port.value) == 0:
        await RisingEdge(dut.clk)
    valid_port.value = 0
    flit_port.value = 0

async def _send_packet(dut, port, msg, src, dst, vc, addr, data=0, we=0, excl=0, length=9):
    await _send_flit(dut, port, _hdr(msg, src, dst, vc, addr, we, excl, length))
    for bf in _body_flits(data):
        await _send_flit(dut, port, bf)

def _body_flits(data):
    return [(data >> (i * 64)) & ((1 << 64) - 1) for i in range(8)]

@cocotb.test()
async def test_debug_t1(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    await _send_packet(dut, 'dir_rsp', 0x7, src=0, dst=0, vc=2, addr=0x2000, data=0xDEAD)
    await RisingEdge(dut.clk)
    dut._log.info(f"After packet: l1_rsp_valid={int(dut.l1_rsp_valid.value)}, l1_rsp_flit={dut.l1_rsp_flit.value:#x}")

async def reset(dut):
    dut.rst_n.value = 0
    dut.l1_req_valid.value = 0
    dut.l1_req_flit.value = 0
    dut.l1_rsp_ready.value = 1
    dut.dir_req_ready.value = 1
    dut.dir_rsp_valid.value = 0
    dut.dir_rsp_flit.value = 0
    dut.dir_rsp_ready.value = 1
    dut.nic_req_ready.value = 1
    dut.nic_rsp_valid.value = 0
    dut.nic_rsp_flit.value = 0
    dut.nic_rsp_ready.value = 1
    await ClockCycles(dut.clk, 4)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)

def _hdr(msg, src, dst, vc, addr, we=0, excl=0, length=1):
    h = 0
    h |= (dst & 0x3) << 56
    h |= (src & 0x3) << 48
    h |= (msg & 0xF) << 44
    h |= (vc & 0x3) << 42
    h |= 1 << 41
    h |= (1 if length == 1 else 0) << 40
    h |= (we & 1) << 39
    h |= (excl & 1) << 38
    h |= (length & 0x3F) << 32
    h |= (addr & 0xFFFF_FFFF)
    return h

async def _send_flit(dut, port, flit):
    valid_port = getattr(dut, port + '_valid')
    flit_port = getattr(dut, port + '_flit')
    ready_port = getattr(dut, port + '_ready')
    valid_port.value = 1
    flit_port.value = flit
    await RisingEdge(dut.clk)
    while int(ready_port.value) == 0:
        await RisingEdge(dut.clk)
    valid_port.value = 0
    flit_port.value = 0

async def _send_packet(dut, port, msg, src, dst, vc, addr, data=0, we=0, excl=0, length=9):
    await _send_flit(dut, port, _hdr(msg, src, dst, vc, addr, we, excl, length))
    for bf in _body_flits(data):
        await _send_flit(dut, port, bf)

def _body_flits(data):
    return [(data >> (i * 64)) & ((1 << 64) - 1) for i in range(8)]

