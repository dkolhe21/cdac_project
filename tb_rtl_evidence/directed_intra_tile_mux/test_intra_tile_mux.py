"""Directed cocotb tests for STEP 2.3: intra_tile_mux (+ home_decode).

T1  the route follows the header DEST, never the address home
T2  a 9-flit PUTM leaves as one packet on the directory port
T3  two 9-flit packets back-to-back: no body-flit mixing
T4  single-flit control messages: GETS -> dir, INV/PUTACK -> L1
T5  per-VC independence: a stalled VC_REQ does not block VC_RESP
T6  all six source/destination paths
T7  sticky overflow flag when a source FIFO is full
T8  sticky length-mismatch flag (HDR_LEN != msg_to_len(type)); the mux flags,
    it never repairs the packet
T9  TILE_ID_W=4 (4x4) build - separate compile, see test_intra_tile_mux_4x4.py
T10 DATAFWD: exactly one copy, to the directory (ruling still open - see Q29)
T11 directory metering: the mux stops a VC at dir_ctrl's RXQ_DEPTH and
    restarts it when the directory reports that VC's mailbox empty
T12 the credit is released per VC (dir_ctrl.rx_vc_occ_o, R-A): a busy
    mailbox on another VC must not hold this VC's lane
T13 the LEN check applies to packet HEADERS only (Q32): a body flit whose
    line data has bit 41 set must NOT raise len_mismatch

The mux is buffered: a flit offered on an input port is latched, and the
matching output shows it one clock edge later. Every assertion below is
written against that behaviour.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

# tile_pkg encodings
FLIT_W = 64
LINE_BITS = 512

MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM = 0x0, 0x1, 0x2, 0x3
MSG_UNBLOCK, MSG_INV, MSG_INVACK = 0x4, 0x5, 0x6
MSG_DATA, MSG_FWD_GETS, MSG_FWD_GETM, MSG_DATAFWD, MSG_PUTACK = 0x7, 0x8, 0x9, 0xA, 0xB

VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3

HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO = 56, 48, 44, 42
HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_LEN_HI = 41, 40, 39, 38, 32, 37
HDR_ADDR_LO = 0

# tile_pkg: HOME_LO = 11, HOME_HI = 12 for the 2x2 build
TILE_ID_W = 2
TILE_ID = 0                       # this tile
ADDR_HOME0 = 0x0040               # addr[12:11] = 00 -> home tile 0 (local)
ADDR_HOME1 = 0x0800               # addr[12:11] = 01 -> home tile 1 (remote)

# the mux FIFO depth, in flits, per (source, VC)
QDEPTH = 4 * 9                    # 4 packets of 9 flits


def _hdr(msg, src, dst, vc, addr, we=0, excl=0, length=1):
    h = 0
    h |= (dst & ((1 << TILE_ID_W) - 1)) << HDR_DEST_LO
    h |= (src & ((1 << TILE_ID_W) - 1)) << HDR_SRC_LO
    h |= (msg & 0xF) << HDR_MSG_LO
    h |= (vc & 0x3) << HDR_VC_LO
    h |= 1 << HDR_HEAD
    h |= (1 if length == 1 else 0) << HDR_TAIL
    h |= (we & 1) << HDR_WE
    h |= (excl & 1) << HDR_EXCL
    h |= (length & 0x3F) << HDR_LEN_LO
    h |= (addr & 0xFFFF_FFFF) << HDR_ADDR_LO
    return h


def _body_flits(data):
    return [(data >> (i * 64)) & ((1 << 64) - 1) for i in range(8)]


def msg_to_len(m):
    if m in (MSG_PUTM, MSG_DATA, MSG_DATAFWD):
        return 9
    return 1


async def reset(dut):
    dut.rst_n.value = 0
    dut.l1_req_valid.value = 0
    dut.l1_req_flit.value = 0
    dut.l1_rsp_ready.value = 1
    dut.dir_req_ready.value = 1
    dut.dir_rsp_valid.value = 0
    dut.dir_rsp_flit.value = 0
    dut.dir_rsp_ready.value = 1
    dut.dir_rx_vc_occ.value = 0        # the directory's mailboxes are empty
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


class DirModel:
    """Plays dir_ctrl's four per-VC mailboxes for the unit bench.

    The mux meters the directory lane against the occupancy the directory
    reports (dir_ctrl.rx_vc_occ_o, R-A). Here the test is the directory: it
    counts the messages the mux hands over and decides when a mailbox drains.
    """

    def __init__(self, dut):
        self.dut = dut
        self.occ = [0, 0, 0, 0]

    def drive(self):
        val = 0
        for v in range(4):
            val |= (self.occ[v] & 0xFF) << (8 * v)
        self.dut.dir_rx_vc_occ.value = val

    async def watch(self):
        """Count the messages the mux hands to the directory."""
        while True:
            await RisingEdge(self.dut.clk)
            await Timer(1, unit="ns")
            if int(self.dut.dir_req_valid.value):
                f = int(self.dut.dir_req_flit.value)
                if (f >> HDR_HEAD) & 1:
                    self.occ[(f >> HDR_VC_LO) & 3] += 1
                    self.drive()

    def drain(self, vc):
        """The directory consumed every message of that VC's mailbox."""
        self.occ[vc] = 0
        self.drive()


async def send_flit(dut, port, flit):
    """Offer one flit on `port`; the mux latches it at the next clock edge."""
    getattr(dut, port + "_valid").value = 1
    getattr(dut, port + "_flit").value = flit
    await Timer(1, unit="ns")
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    getattr(dut, port + "_valid").value = 0
    getattr(dut, port + "_flit").value = 0


async def send_packet(dut, port, msg, src, dst, vc, addr, data=0, we=0, excl=0, length=9):
    await send_flit(dut, port, _hdr(msg, src, dst, vc, addr, we, excl, length))
    if length > 1:
        for bf in _body_flits(data):
            await send_flit(dut, port, bf)


async def collect(dut, port, cycles):
    """Sample the flits presented on `port` for `cycles` clock cycles."""
    out = []
    for _ in range(cycles):
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        if int(getattr(dut, port + "_valid").value) == 1:
            out.append(int(getattr(dut, port + "_flit").value))
    return out


async def idle(dut, cycles=3):
    """Let the mux drain."""
    for _ in range(cycles):
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")


def assert_clean(dut, len_flag=False):
    """F5/Q30: a mux test must end with no overflow flag - a dropped flit
    fails the suite instead of passing quietly.

    len_flag=True for the NEGATIVE CONTROL (T8): the length flag is expected
    to be set there, so it is not checked for zero. Every other test must end
    with len_mismatch == 0 as well: since step 4.1 the LEN check applies to
    packet HEADERS only (Q32), so a well-formed packet can no longer raise
    the flag by accident.
    """
    assert int(dut.ovf_l1.value) == 0, \
        f"ovf_l1 = {int(dut.ovf_l1.value):04b} (a source FIFO overflowed)"
    assert int(dut.ovf_dir.value) == 0, \
        f"ovf_dir = {int(dut.ovf_dir.value):04b} (a directory FIFO overflowed)"
    assert int(dut.ovf_nic.value) == 0, \
        f"ovf_nic = {int(dut.ovf_nic.value):04b} (a NIC FIFO overflowed)"
    if not len_flag:
        assert int(dut.len_mismatch.value) == 0, \
            f"len_mismatch = {int(dut.len_mismatch.value):04b} " \
            "(a well-formed packet must not raise the length flag)"


@cocotb.test()
async def test_T1_dest_routing_not_address_home(dut):
    """T1: the route follows header DEST; the address home is never decoded."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    # holder-class response for THIS tile (DEST=0) but with an address whose
    # home tile is 1 -> it must go to the L1 sink, not out to the NIC.
    f_local = _hdr(MSG_PUTACK, src=1, dst=TILE_ID, vc=VC_RESP, addr=ADDR_HOME1)
    await send_flit(dut, 'dir_rsp', f_local)
    assert int(dut.l1_rsp_valid.value) == 1, "DEST=0 must reach the L1"
    assert int(dut.l1_rsp_flit.value) == f_local
    assert int(dut.nic_req_valid.value) == 0, "DEST=0 must not leave on the NIC"
    assert int(dut.dir_req_valid.value) == 0

    await idle(dut)

    # the same message with DEST=1 (another tile) must leave on the NIC side
    f_remote = _hdr(MSG_PUTACK, src=0, dst=1, vc=VC_RESP, addr=ADDR_HOME0)
    await send_flit(dut, 'dir_rsp', f_remote)
    assert int(dut.nic_req_valid.value) == 1, "DEST=1 must leave on the NIC"
    assert int(dut.nic_req_flit.value) == f_remote
    assert int(dut.l1_rsp_valid.value) == 0
    assert int(dut.dir_req_valid.value) == 0

    assert_clean(dut)
    dut._log.info("T1 PASS: routing follows DEST, not the address home")


@cocotb.test()
async def test_T2_putm_packet_to_dir(dut):
    """T2: a 9-flit PUTM leaves as one packet on the directory port."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    hdr = _hdr(MSG_PUTM, src=TILE_ID, dst=TILE_ID, vc=VC_REQ,
               addr=ADDR_HOME0, we=1, excl=1, length=9)
    body = _body_flits(0xDEADBEEFCAFEF00D)
    task = cocotb.start_soon(collect(dut, 'dir_req', 20))
    await send_flit(dut, 'l1_req', hdr)
    for bf in body:
        await send_flit(dut, 'l1_req', bf)
    seen = await task
    assert seen == [hdr] + body, f"expected the whole packet in order, got {len(seen)} flits"

    assert_clean(dut)
    dut._log.info("T2 PASS: 9-flit packet routed atomically to the directory")


@cocotb.test()
async def test_T3_no_interleave(dut):
    """T3: two 9-flit packets back-to-back on one VC: no body-flit mixing."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    hdr1 = _hdr(MSG_PUTM, src=TILE_ID, dst=TILE_ID, vc=VC_REQ,
                addr=ADDR_HOME0, we=1, excl=1, length=9)
    body1 = _body_flits(0xAAAA)
    hdr2 = _hdr(MSG_PUTM, src=TILE_ID, dst=TILE_ID, vc=VC_REQ,
                addr=ADDR_HOME0 + 0x40, we=1, excl=1, length=9)
    body2 = _body_flits(0xBBBB)
    task = cocotb.start_soon(collect(dut, 'dir_req', 40))
    await send_flit(dut, 'l1_req', hdr1)
    for bf in body1:
        await send_flit(dut, 'l1_req', bf)
    await send_flit(dut, 'l1_req', hdr2)
    for bf in body2:
        await send_flit(dut, 'l1_req', bf)
    seen = await task
    assert seen == [hdr1] + body1 + [hdr2] + body2, \
        f"expected 18 flits in packet order, got {len(seen)}"

    assert_clean(dut)
    dut._log.info("T3 PASS: no interleave between back-to-back packets")


@cocotb.test()
async def test_T4_single_flit_control(dut):
    """T4: single-flit control messages: GETS -> dir, INV/PUTACK -> L1."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    gets = _hdr(MSG_GETS, src=TILE_ID, dst=TILE_ID, vc=VC_REQ, addr=ADDR_HOME0)
    await send_flit(dut, 'l1_req', gets)
    assert int(dut.dir_req_valid.value) == 1, "GETS is a request-class message"
    assert int(dut.dir_req_flit.value) == gets
    assert int(dut.l1_rsp_valid.value) == 0
    assert int(dut.nic_req_valid.value) == 0

    await idle(dut)

    inv = _hdr(MSG_INV, src=1, dst=TILE_ID, vc=VC_INV, addr=ADDR_HOME0)
    await send_flit(dut, 'dir_rsp', inv)
    assert int(dut.l1_rsp_valid.value) == 1, "INV is a holder-class message"
    assert int(dut.l1_rsp_flit.value) == inv
    assert int(dut.dir_req_valid.value) == 0
    assert int(dut.nic_req_valid.value) == 0

    await idle(dut)

    ack = _hdr(MSG_PUTACK, src=1, dst=TILE_ID, vc=VC_RESP, addr=ADDR_HOME0)
    await send_flit(dut, 'dir_rsp', ack)
    assert int(dut.l1_rsp_valid.value) == 1, "PUTACK is a holder-class message"
    assert int(dut.l1_rsp_flit.value) == ack
    assert int(dut.dir_req_valid.value) == 0
    assert int(dut.nic_req_valid.value) == 0

    assert_clean(dut)
    dut._log.info("T4 PASS: single-flit control messages routed by class")


@cocotb.test()
async def test_T5_per_VC_independence(dut):
    """T5: a stalled VC_REQ lane does not block a VC_RESP response."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    # stall the directory sink and fill the VC_REQ lane to its depth
    dut.dir_req_ready.value = 0
    for i in range(4):
        await send_flit(dut, 'l1_req',
                        _hdr(MSG_PUTM, src=TILE_ID, dst=TILE_ID, vc=VC_REQ,
                             addr=ADDR_HOME0, we=1, excl=1, length=9))
        for bf in _body_flits(0xCCCC):
            await send_flit(dut, 'l1_req', bf)

    assert int(dut.dir_req_valid.value) == 1, "the mux offers the stalled packet"
    assert int(dut.l1_req_ready.value) == 0, "the VC_REQ lane is full"

    # a VC_RESP response must still reach the L1 while VC_REQ is stuck
    rsp = _hdr(MSG_PUTACK, src=1, dst=TILE_ID, vc=VC_RESP, addr=ADDR_HOME0)
    await send_flit(dut, 'dir_rsp', rsp)
    assert int(dut.l1_rsp_valid.value) == 1, "VC_RESP must not wait for VC_REQ"
    assert int(dut.l1_rsp_flit.value) == rsp

    assert_clean(dut)
    dut._log.info("T5 PASS: VC independence works")


@cocotb.test()
async def test_T6_all_6_paths(dut):
    """T6: all six source/destination paths."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    # 1. L1 -> dir (local request)
    f = _hdr(MSG_GETS, src=TILE_ID, dst=TILE_ID, vc=VC_REQ, addr=ADDR_HOME0)
    await send_flit(dut, 'l1_req', f)
    assert int(dut.dir_req_valid.value) == 1 and int(dut.dir_req_flit.value) == f
    assert int(dut.nic_req_valid.value) == 0 and int(dut.l1_rsp_valid.value) == 0

    await idle(dut)

    # 2. L1 -> NIC (remote request)
    f = _hdr(MSG_GETS, src=TILE_ID, dst=1, vc=VC_REQ, addr=ADDR_HOME1)
    await send_flit(dut, 'l1_req', f)
    assert int(dut.nic_req_valid.value) == 1 and int(dut.nic_req_flit.value) == f
    assert int(dut.dir_req_valid.value) == 0 and int(dut.l1_rsp_valid.value) == 0

    await idle(dut)

    # 3. NIC -> dir (remote request for this tile's directory)
    f = _hdr(MSG_GETM, src=1, dst=TILE_ID, vc=VC_REQ, addr=ADDR_HOME0)
    await send_flit(dut, 'nic_rsp', f)
    assert int(dut.dir_req_valid.value) == 1 and int(dut.dir_req_flit.value) == f
    assert int(dut.nic_req_valid.value) == 0 and int(dut.l1_rsp_valid.value) == 0

    await idle(dut)

    # 4. NIC -> L1 (remote response for this tile's holder)
    f = _hdr(MSG_PUTACK, src=1, dst=TILE_ID, vc=VC_RESP, addr=ADDR_HOME0)
    await send_flit(dut, 'nic_rsp', f)
    assert int(dut.l1_rsp_valid.value) == 1 and int(dut.l1_rsp_flit.value) == f
    assert int(dut.nic_req_valid.value) == 0 and int(dut.dir_req_valid.value) == 0

    await idle(dut)

    # 5. dir -> L1 (local response)
    f = _hdr(MSG_PUTACK, src=TILE_ID, dst=TILE_ID, vc=VC_RESP, addr=ADDR_HOME0)
    await send_flit(dut, 'dir_rsp', f)
    assert int(dut.l1_rsp_valid.value) == 1 and int(dut.l1_rsp_flit.value) == f
    assert int(dut.dir_req_valid.value) == 0 and int(dut.nic_req_valid.value) == 0

    await idle(dut)

    # 6. dir -> NIC (remote response)
    f = _hdr(MSG_PUTACK, src=TILE_ID, dst=1, vc=VC_RESP, addr=ADDR_HOME0)
    await send_flit(dut, 'dir_rsp', f)
    assert int(dut.nic_req_valid.value) == 1 and int(dut.nic_req_flit.value) == f
    assert int(dut.l1_rsp_valid.value) == 0 and int(dut.dir_req_valid.value) == 0

    assert_clean(dut)
    dut._log.info("T6 PASS: all 6 paths exercised")


@cocotb.test()
async def test_T7_overflow_flag(dut):
    """T7: a source FIFO that is full sets a sticky overflow flag."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    # stall the directory sink so the L1 lane cannot drain, then push more
    # flits than the lane can hold (depth = 36 flits = 4 packets)
    dut.dir_req_ready.value = 0
    for i in range(5):
        await send_flit(dut, 'l1_req',
                        _hdr(MSG_PUTM, src=TILE_ID, dst=TILE_ID, vc=VC_REQ,
                             addr=ADDR_HOME0 + i * 0x40, we=1, excl=1, length=9))
        for _ in range(8):
            await send_flit(dut, 'l1_req', 0xDEADBEEF)

    assert int(dut.ovf_l1.value) & (1 << VC_REQ), "the full lane must be reported"
    assert int(dut.l1_req_ready.value) == 0, "the full lane must show backpressure"

    # the flag is sticky: it survives further traffic
    await idle(dut, 5)
    assert int(dut.ovf_l1.value) & (1 << VC_REQ)

    # only a reset clears it
    dut.rst_n.value = 0
    await Timer(1, unit="ns")
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    assert not (int(dut.ovf_l1.value) & (1 << VC_REQ)), "reset must clear the flag"

    dut._log.info("T7 PASS: sticky overflow flag works")


@cocotb.test()
async def test_T8_length_mismatch(dut):
    """T8: HDR_LEN != msg_to_len(type) sets a sticky flag; the mux flags only."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    # PUTM with LEN=1 (msg_to_len(PUTM) = 9)
    bad = _hdr(MSG_PUTM, src=TILE_ID, dst=TILE_ID, vc=VC_REQ,
               addr=ADDR_HOME0, we=1, excl=1, length=1)
    await send_flit(dut, 'l1_req', bad)
    assert int(dut.len_mismatch.value) & (1 << VC_REQ), "a bad LEN must be flagged"

    # the packet is still routed (the mux flags, it never repairs)
    assert int(dut.dir_req_valid.value) == 1
    assert int(dut.dir_req_flit.value) == bad

    await idle(dut)
    assert int(dut.len_mismatch.value) & (1 << VC_REQ), "the flag is sticky"

    # T8 is the negative control for len_mismatch: the overflow flags must
    # still be clear, and the length flag is EXPECTED to be set.
    assert_clean(dut, len_flag=True)
    dut._log.info("T8 PASS: length mismatch flag works")


@cocotb.test()
async def test_T10_datafwd_single_copy_to_dir(dut):
    """T10: DATAFWD is delivered exactly once, to the directory.

    The ruling on the second (directory-side) copy of a DATAFWD is still open
    (Q29), so the test name pins today's behaviour: if the ruling changes the
    receiver, this test must change with it and cannot pass unchanged.
    """
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    hdr = _hdr(MSG_DATAFWD, src=1, dst=TILE_ID, vc=VC_RESP,
               addr=ADDR_HOME0, we=1, excl=0, length=9)
    body = _body_flits(0x5A5A5A5A)
    task_dir = cocotb.start_soon(collect(dut, 'dir_req', 20))
    task_l1 = cocotb.start_soon(collect(dut, 'l1_rsp', 20))
    await send_flit(dut, 'nic_rsp', hdr)
    for bf in body:
        await send_flit(dut, 'nic_rsp', bf)
    seen_dir = await task_dir
    seen_l1 = await task_l1
    assert seen_dir == [hdr] + body, f"one copy to the directory, got {len(seen_dir)}"
    assert seen_l1 == [], f"no copy to the L1, got {len(seen_l1)}"

    assert_clean(dut)
    dut._log.info("T10 PASS: DATAFWD delivered once, to the directory")


@cocotb.test()
async def test_T11_dir_metering_credit(dut):
    """T11: the mux meters the directory lane at dir_ctrl's RXQ_DEPTH and
    restarts it when the directory reports that VC's mailbox empty."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    model = DirModel(dut)
    model.drive()
    cocotb.start_soon(model.watch())

    # the directory holds the messages it received (it does not drain them)
    reqs = [_hdr(MSG_GETS, src=TILE_ID, dst=TILE_ID, vc=VC_REQ, addr=ADDR_HOME0)
            for _ in range(5)]
    task = cocotb.start_soon(collect(dut, 'dir_req', 20))
    for f in reqs:
        await send_flit(dut, 'l1_req', f)
    seen = await task
    assert seen == reqs[:4], \
        f"only 4 messages may be handed over (dir_ctrl RXQ_DEPTH), got {len(seen)}"

    # the directory reports its VC_REQ mailbox empty -> the credit is released
    model.drain(VC_REQ)
    task = cocotb.start_soon(collect(dut, 'dir_req', 10))
    seen = await task
    assert seen == [reqs[4]], f"the held message must go out, got {len(seen)}"

    assert_clean(dut)
    dut._log.info("T11 PASS: directory metering credit works")


@cocotb.test()
async def test_T12_per_VC_credit_release(dut):
    """T12: the credit is released per VC (dir_ctrl.rx_vc_occ_o).

    The directory's VC_RESP mailbox still holds a message, so the coarse
    "all mailboxes empty" credit kept the VC_REQ lane blocked. With the
    per-VC occupancy the VC_REQ lane restarts as soon as its own mailbox is
    empty - the head message of that VC has been consumed.
    """
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)
    model = DirModel(dut)
    model.drive()
    cocotb.start_soon(model.watch())

    reqs = [_hdr(MSG_GETS, src=TILE_ID, dst=TILE_ID, vc=VC_REQ, addr=ADDR_HOME0)
            for _ in range(5)]
    task = cocotb.start_soon(collect(dut, 'dir_req', 20))
    for f in reqs:
        await send_flit(dut, 'l1_req', f)
    seen = await task
    assert seen == reqs[:4], \
        f"only 4 messages may be handed over (dir_ctrl RXQ_DEPTH), got {len(seen)}"

    # VC_REQ drains, VC_RESP stays busy: the VC_REQ credit must come back
    model.drain(VC_REQ)
    model.occ[VC_RESP] = 1
    model.drive()
    task = cocotb.start_soon(collect(dut, 'dir_req', 10))
    seen = await task
    assert seen == [reqs[4]], \
        f"the held VC_REQ message must go out, got {len(seen)}"

    assert_clean(dut)
    dut._log.info("T12 PASS: the credit is released per VC")


@cocotb.test()
async def test_T13_len_mismatch_checks_headers_only(dut):
    """T13 (Q32): the LEN check applies to packet HEADERS only.

    A body flit is pure payload (WP §3.8): its bit 41 is DATA, not framing.
    The mux's own header comment says a body flit's framing bits cannot be
    read as framing, but the sticky flag used to read them anyway, so a
    well-formed 9-flit packet raised len_mismatch whenever the line data
    happened to have bit 41 set.

    The body flit below is crafted to be a false positive: bit 41 set, the
    MSG field says PUTM (msg_to_len = 9) and the LEN field says 1. A mux
    that checks every flit with the HEAD bit set flags it; a mux that
    checks the HEADERS only does not.
    """
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset(dut)

    hdr = _hdr(MSG_PUTM, src=TILE_ID, dst=TILE_ID, vc=VC_REQ,
               addr=ADDR_HOME0, we=1, excl=1, length=9)
    # a body flit whose bit 41 is set: DATA, not a framing bit
    body_bad = (1 << HDR_HEAD) | (1 << HDR_LEN_LO) | (MSG_PUTM << HDR_MSG_LO)
    body = [body_bad] + [0] * 7

    task = cocotb.start_soon(collect(dut, 'dir_req', 20))
    await send_flit(dut, 'l1_req', hdr)
    for bf in body:
        await send_flit(dut, 'l1_req', bf)
    seen = await task

    # the packet itself is unaffected: it leaves as one 9-flit packet
    assert seen == [hdr] + body, \
        f"expected the whole packet in order, got {len(seen)} flits"

    # ... and the flag must NOT be raised by a BODY flit
    assert int(dut.len_mismatch.value) == 0, (
        f"len_mismatch = {int(dut.len_mismatch.value):04b}: the LEN check ran on a "
        "BODY flit (its bit 41 is line data, not framing) - Q32")

    assert_clean(dut)
    dut._log.info("T13 PASS: the LEN check applies to headers only")
