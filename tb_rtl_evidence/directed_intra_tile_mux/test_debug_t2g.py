import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

FLIT_W = 64
TILE_ID_W = 2
VC_REQ = 0
MSG_PUTM = 0x3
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

@cocotb.test()
async def test_debug_t2g(dut):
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

    # Send 9-flit PUTM packet
    hdr = _hdr(0x3, 0, 0, 0, 0x1000, we=1, excl=1, length=9)
    dut._log.info(f"Sending HEAD: {hdr:#x}, DEST={(hdr>>56)&0x3}")
    
    seen = 0
    for i in range(9):
        if i == 0:
            flit = hdr
        else:
            flit = 0xDEADBEEF + i
        
        dut.l1_req_valid.value = 1
        dut.l1_req_flit.value = flit
        await RisingEdge(dut.clk)
        while int(dut.l1_req_ready.value) == 0:
            await RisingEdge(dut.clk)
        dut._log.info(f"Flit {i}: l1_req_ready={int(dut.l1_req_ready.value)}, dir_req_valid={int(dut.dir_req_valid.value)}, dir_req_flit={dut.dir_req_flit.value:#x}")
        if int(dut.dir_req_valid.value):
            seen += 1
        dut.l1_req_valid.value = 0
        dut.l1_req_flit.value = 0
        await RisingEdge(dut.clk)

    dut._log.info(f"Total flits seen at dir: {seen}")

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

