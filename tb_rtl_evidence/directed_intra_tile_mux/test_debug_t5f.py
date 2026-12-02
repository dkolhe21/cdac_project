import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

FLIT_W = 64
TILE_ID_W = 2
VC_REQ = 0
VC_RESP = 2
MSG_PUTM = 0x3
MSG_DATA = 0x7
HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO = 56, 48, 44, 42
HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_LEN_HI = 41, 40, 39, 38, 32, 37
HDR_ADDR_LO = 0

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

@cocotb.test()
async def test_debug_t5f(dut):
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

    # Flood VC_REQ with PUTMs
    for i in range(4):
        await _send_packet(dut, 'l1_req', 0x3, src=0, dst=0, vc=0, addr=0x1000 + i * 64, data=0xAAAA, length=9)
        await RisingEdge(dut.clk)

    # Meanwhile, send DATA on VC_RESP (should pass through)
    hdr = _hdr(0x7, 1, 0, 2, 0x2000)
    dut._log.info(f"Sending HEAD: {hdr:#x}, DEST={(hdr>>56)&0x3}")
    
    dut.dir_rsp_valid.value = 1
    dut.dir_rsp_flit.value = hdr
    await RisingEdge(dut.clk)
    dut._log.info(f"During HEAD: dir_rsp_valid={int(dut.dir_rsp_valid.value)}, dir_rsp_ready={int(dut.dir_rsp_ready.value)}, l1_rsp_valid={int(dut.l1_rsp_valid.value)}, l1_rsp_ready={int(dut.l1_rsp_ready.value)}")
    
    # Send body flits
    for i in range(1, 9):
        dut.dir_rsp_valid.value = 1
        dut.dir_rsp_flit.value = 0xDEADBEEF + i
        await RisingEdge(dut.clk)
        dut._log.info(f"Body {i}: dir_rsp_valid={int(dut.dir_rsp_valid.value)}, l1_rsp_valid={int(dut.l1_rsp_valid.value)}")
    
    dut.dir_rsp_valid.value = 0
    dut.dir_rsp_flit.value = 0
    await RisingEdge(dut.clk)
    dut._log.info(f"After packet: l1_rsp_valid={int(dut.l1_rsp_valid.value)}")

